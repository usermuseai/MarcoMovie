import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 直播录制: 优先内置 ffmpeg 拉流 -c copy 转封装 .ts (1号录播同款),
/// 无 ffmpeg 时直链边下边存 / m3u8 轮询拼接。支持多个直播间同时录制,
/// 每个直播间一个独立会话 (独立 ffmpeg 进程 / 连接 / 文件)。
class LiveRecorder {
  LiveRecorder._();
  static final LiveRecorder instance = LiveRecorder._();

  final Map<String, _Session> _sessions = {};

  void Function(String message)? onFinished;

  /// 录制清晰度: 0=原画(-c copy), 1080/720/480=转码缩放。
  int qualityHeight = 0;

  bool get isRecording => _sessions.isNotEmpty;
  int get recordingCount => _sessions.length;
  bool isRecordingTitle(String title) => _sessions.containsKey(title.trim());

  /// 正在录制的直播间列表 (标题 + 已录时长秒)。
  List<({String title, int seconds})> get activeRecordings => _sessions.values
      .map((s) => (
            title: s.title,
            seconds: DateTime.now().difference(s.startedAt).inSeconds
          ))
      .toList();

  /// 停止指定直播间的录制。
  Future<String> stopTitle(String title) async {
    final session = _sessions[title.trim()];
    if (session == null) return '该直播间未在录制';
    session.stopRequested = true;
    session.client?.close(force: true);
    try {
      session.ffmpeg?.stdin.writeln('q');
      await session.ffmpeg?.stdin.flush();
    } catch (_) {}
    return '正在停止录制 · ${session.title}';
  }

  /// 开始或停止某个直播间的录制。返回提示文案。
  Future<String> toggle({
    required String title,
    required String url,
    Map<String, String> headers = const {},
    String preferredDir = '',
  }) async {
    final key = title.trim();
    final existing = _sessions[key];
    if (existing != null) {
      existing.stopRequested = true;
      existing.client?.close(force: true);
      try {
        existing.ffmpeg?.stdin.writeln('q');
        await existing.ffmpeg?.stdin.flush();
      } catch (_) {}
      return '正在停止录制 · $key';
    }
    if (url.trim().isEmpty) return '没有可录制的直播地址';
    final session = _Session(key, DateTime.now());
    _sessions[key] = session;
    unawaited(_run(session, url.trim(), headers, preferredDir));
    return '开始录制 · $key · 共${_sessions.length}路 · 保存到 ${_resolveOutputDir(preferredDir)}';
  }

  /// 录制目录: 优先用户在设置里选的下载目录; 没设则自动选第一个
  /// 非 C 盘 (D/E/F...) 根目录下的 MarcoMovie录制; 都没有才用下载文件夹。
  String _resolveOutputDir(String preferredDir) {
    final sep = Platform.pathSeparator;
    if (preferredDir.trim().isNotEmpty) {
      return '${preferredDir.trim()}$sep''MarcoMovie录制';
    }
    if (Platform.isWindows) {
      for (var c = 68; c <= 90; c++) {
        final root = '${String.fromCharCode(c)}:$sep';
        if (Directory(root).existsSync()) {
          return '${root}MarcoMovie录制';
        }
      }
    }
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? '.';
    return '$home${sep}Downloads${sep}MarcoMovie录制';
  }

  String _extension(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    for (final ext in ['.flv', '.mp4', '.mkv', '.mov', '.ts']) {
      if (path.endsWith(ext)) return ext;
    }
    return '.ts';
  }

  Future<void> _run(_Session session, String url,
      Map<String, String> headers, String preferredDir) async {
    IOSink? sink;
    try {
      final dir = Directory(_resolveOutputDir(preferredDir));
      await dir.create(recursive: true);
      final safe =
          session.title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
      final name = safe.isEmpty
          ? '直播'
          : safe.substring(0, safe.length > 40 ? 40 : safe.length);
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final ffmpeg = _findFfmpeg();
      final ext = ffmpeg != null ? '.ts' : _extension(url);
      final file =
          File('${dir.path}${Platform.pathSeparator}${name}_$stamp$ext');
      session.filePath = file.path;
      if (ffmpeg != null) {
        await _recordFfmpeg(session, ffmpeg, url, headers, file.path);
        session.bytes = await file.length();
      } else {
        sink = file.openWrite();
        session.client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 15)
          ..userAgent =
              'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36';
        session.client!.badCertificateCallback = (cert, host, port) => true;
        if (url.toLowerCase().contains('.m3u8')) {
          await _recordHls(session, url, headers, sink);
        } else {
          await _recordDirect(session, url, headers, sink);
        }
        await sink.flush();
        await sink.close();
        sink = null;
      }
      final secs = DateTime.now().difference(session.startedAt).inSeconds;
      final mb = (session.bytes / 1024 / 1024).toStringAsFixed(1);
      onFinished?.call(
          '录制已保存 · ${file.path.split(Platform.pathSeparator).last} · ${mb}MB · ${secs}s');
    } catch (e) {
      try {
        await sink?.flush();
        await sink?.close();
      } catch (_) {}
      final mb = (session.bytes / 1024 / 1024).toStringAsFixed(1);
      onFinished?.call(session.stopRequested
          ? '录制已保存 · ${session.filePath.split(Platform.pathSeparator).last} · ${mb}MB'
          : '录制中断 · ${session.title} · 已保存 ${mb}MB · $e');
    } finally {
      _sessions.remove(session.title);
      session.client?.close(force: true);
    }
  }

  Future<HttpClientResponse> _get(
      _Session session, String url, Map<String, String> headers) async {
    final req = await session.client!.getUrl(Uri.parse(url));
    headers.forEach(req.headers.set);
    return req.close();
  }

  Future<void> _recordDirect(_Session session, String url,
      Map<String, String> headers, IOSink sink) async {
    final resp = await _get(session, url, headers);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}');
    }
    await for (final chunk in resp) {
      if (session.stopRequested) break;
      sink.add(chunk);
      session.bytes += chunk.length;
    }
  }

  Future<void> _recordHls(_Session session, String url,
      Map<String, String> headers, IOSink sink) async {
    final seen = <String>{};
    var playlistUrl = url;
    while (!session.stopRequested) {
      final resp = await _get(session, playlistUrl, headers);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final text = await resp.transform(utf8.decoder).join();
      final lines = text.split('\n').map((l) => l.trim()).toList();
      final variantIdx =
          lines.indexWhere((l) => l.startsWith('#EXT-X-STREAM-INF'));
      if (variantIdx >= 0) {
        final next = lines.skip(variantIdx + 1).firstWhere(
            (l) => l.isNotEmpty && !l.startsWith('#'),
            orElse: () => '');
        if (next.isEmpty) throw const FormatException('m3u8 无 variant');
        playlistUrl = Uri.parse(playlistUrl).resolve(next).toString();
        continue;
      }
      var added = false;
      for (final line in lines) {
        if (session.stopRequested) break;
        if (line.isEmpty || line.startsWith('#')) continue;
        final segUrl = Uri.parse(playlistUrl).resolve(line).toString();
        if (!seen.add(segUrl)) continue;
        final seg = await _get(session, segUrl, headers);
        if (seg.statusCode < 200 || seg.statusCode >= 300) continue;
        await for (final chunk in seg) {
          sink.add(chunk);
          session.bytes += chunk.length;
        }
        added = true;
      }
      if (!added) {
        await Future<void>.delayed(const Duration(seconds: 2));
      }
    }
  }

  String? _findFfmpeg() {
    final sep = Platform.pathSeparator;
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    for (final c in ['$exeDir${sep}ffmpeg.exe', '$exeDir${sep}ffmpeg']) {
      if (File(c).existsSync()) return c;
    }
    return Platform.isWindows ? null : 'ffmpeg';
  }

  Future<void> _recordFfmpeg(_Session session, String ffmpeg, String url,
      Map<String, String> headers, String outPath) async {
    final headerLines =
        headers.entries.map((e) => '${e.key}: ${e.value}').join('\r\n');
    final args = <String>[
      '-hide_banner', '-loglevel', 'error', '-y',
      '-reconnect', '1', '-reconnect_streamed', '1',
      '-reconnect_delay_max', '5',
      '-user_agent',
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      if (headerLines.isNotEmpty) ...['-headers', '$headerLines\r\n'],
      '-i', url,
      if (qualityHeight > 0) ...[
        '-vf', 'scale=-2:$qualityHeight',
        '-c:v', 'libx264', '-preset', 'veryfast',
        '-b:v', qualityHeight >= 1080 ? '4000k' : (qualityHeight >= 720 ? '2500k' : '1200k'),
        '-c:a', 'aac', '-b:a', '128k',
      ] else ...[
        '-c', 'copy',
      ],
      '-f', 'mpegts', outPath,
    ];
    final proc = await Process.start(ffmpeg, args);
    session.ffmpeg = proc;
    final err = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen((t) {
      if (err.length < 500) err.write(t);
    });
    proc.stdout.drain<void>();
    final code = await proc.exitCode;
    session.ffmpeg = null;
    final len = await File(outPath).length().catchError((_) => 0);
    if (!session.stopRequested && len < 102400) {
      throw HttpException('ffmpeg 退出码 $code · ${err.toString().trim()}');
    }
  }
}

class _Session {
  _Session(this.title, this.startedAt);
  final String title;
  final DateTime startedAt;
  bool stopRequested = false;
  HttpClient? client;
  Process? ffmpeg;
  String filePath = '';
  int bytes = 0;
}
