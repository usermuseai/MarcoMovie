// Copyright (C) 2026 Pilipala. SPDX-License-Identifier: GPL-3.0-only
// 直播录制: 直链 (FLV/MP4/TS 等) 边下边存; m3u8 拉取分片顺序拼接存 .ts。
// 文件落在 Documents/MarcoMovie录制 (Info.plist 已开文件共享, 可在「文件」App 取出)。

import Foundation

final class LiveStreamRecorder: NSObject {
    private(set) var isRecording = false
    /// 录制结束 (停止/流结束/出错) 时在主线程回调提示文案。
    var onFinish: ((String) -> Void)?

    private var fileHandle: FileHandle?
    private var fileURL: URL?
    private var bytesWritten: Int64 = 0
    private var startedAt: Date?
    private var directTask: URLSessionDataTask?
    private var directSession: URLSession?
    private var hlsTask: Task<Void, Never>?
    private var stopRequested = false

    func toggle(title: String, urlString: String, headers: [String: String]) -> String {
        if isRecording {
            stop()
            return "正在停止录制…"
        }
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            return "当前线路不支持录制"
        }
        let isHls = url.path.lowercased().hasSuffix(".m3u8")
        let ext: String = {
            if isHls { return "ts" }
            let pathExt = url.pathExtension.lowercased()
            return ["flv", "mp4", "mkv", "ts", "mov"].contains(pathExt) ? pathExt : "ts"
        }()
        guard let target = makeFileURL(title: title, ext: ext),
              FileManager.default.createFile(atPath: target.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: target)
        else {
            return "录制文件创建失败"
        }
        fileURL = target
        fileHandle = handle
        bytesWritten = 0
        startedAt = Date()
        stopRequested = false
        isRecording = true
        if isHls {
            hlsTask = Task { [weak self] in
                await self?.recordHls(url: url, headers: headers)
            }
        } else {
            var request = URLRequest(url: url)
            for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
            directSession = session
            let task = session.dataTask(with: request)
            directTask = task
            task.resume()
        }
        return "开始录制 · \(target.lastPathComponent)"
    }

    func stop() {
        guard isRecording else { return }
        stopRequested = true
        directTask?.cancel()
        hlsTask?.cancel()
        // HLS 循环在下一次检查 stopRequested 时自行收尾; 直链在 delegate 完成回调收尾。
        if directTask == nil {
            finish(error: nil)
        }
    }

    private func makeFileURL(title: String, ext: String) -> URL? {
        guard let documents = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask
        ).first else { return nil }
        let dir = documents.appendingPathComponent("MarcoMovie录制", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        var safeTitle = title.components(separatedBy: illegal).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if safeTitle.isEmpty { safeTitle = "直播" }
        if safeTitle.count > 40 { safeTitle = String(safeTitle.prefix(40)) }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = "\(safeTitle)_\(formatter.string(from: Date())).\(ext)"
        return dir.appendingPathComponent(name)
    }

    private func append(_ data: Data) {
        guard let handle = fileHandle, !data.isEmpty else { return }
        handle.write(data)
        bytesWritten += Int64(data.count)
    }

    private func finish(error: Error?) {
        guard isRecording else { return }
        isRecording = false
        directTask = nil
        directSession?.invalidateAndCancel()
        directSession = nil
        hlsTask = nil
        try? fileHandle?.close()
        fileHandle = nil
        let name = fileURL?.lastPathComponent ?? ""
        let megabytes = Double(bytesWritten) / 1_048_576.0
        let seconds = Int(Date().timeIntervalSince(startedAt ?? Date()))
        fileURL = nil
        let message: String
        if let error, !stopRequested {
            message = "录制中断: \(error.localizedDescription) · 已存 \(name) (\(String(format: "%.1f", megabytes)) MB)"
        } else {
            message = "录制完成 · \(name) (\(String(format: "%.1f", megabytes)) MB, \(seconds) 秒)"
        }
        DispatchQueue.main.async { [weak self] in
            self?.onFinish?(message)
        }
    }

    // MARK: - HLS 分片拼接

    private func recordHls(url: URL, headers: [String: String]) async {
        var playlistURL = url
        var seenSegments = Set<String>()
        while !stopRequested && !Task.isCancelled {
            do {
                let text = try await fetchText(url: playlistURL, headers: headers)
                var variant: String?
                var segments: [String] = []
                var isEndList = false
                var nextIsVariant = false
                for rawLine in text.components(separatedBy: .newlines) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.isEmpty { continue }
                    if line.hasPrefix("#EXT-X-STREAM-INF") {
                        nextIsVariant = true
                    } else if line.hasPrefix("#EXT-X-ENDLIST") {
                        isEndList = true
                    } else if line.hasPrefix("#") {
                        continue
                    } else if nextIsVariant {
                        variant = line
                        nextIsVariant = false
                    } else {
                        segments.append(line)
                    }
                }
                if let variant, segments.isEmpty,
                   let resolved = URL(string: variant, relativeTo: playlistURL)?.absoluteURL
                {
                    playlistURL = resolved
                    continue
                }
                for segment in segments {
                    if stopRequested || Task.isCancelled { break }
                    guard let segmentURL = URL(string: segment, relativeTo: playlistURL)?.absoluteURL,
                          seenSegments.insert(segmentURL.absoluteString).inserted
                    else { continue }
                    if let data = try? await fetchData(url: segmentURL, headers: headers) {
                        append(data)
                    }
                }
                if isEndList { break }
            } catch {
                if !stopRequested && !Task.isCancelled {
                    finish(error: error)
                    return
                }
                break
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
        }
        finish(error: nil)
    }

    private func fetchData(url: URL, headers: [String: String]) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, _, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: data ?? Data())
                }
            }.resume()
        }
    }

    private func fetchText(url: URL, headers: [String: String]) async throws -> String {
        let data = try await fetchData(url: url, headers: headers)
        return String(decoding: data, as: UTF8.self)
    }
}

extension LiveStreamRecorder: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        append(data)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        finish(error: error)
    }
}
