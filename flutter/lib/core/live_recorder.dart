import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 直播录制: 直链 (FLV/MP4/MKV/TS) 边下边存; m3u8 轮询拉新分片顺序拼接存 .ts。
/// 保存到用户下载目录 MarcoMovie录制 文件夹。同一时间只录一路。
class LiveRecorder {
  LiveRecorder._();
  static final LiveRecorder instance = LiveRecorder._();

  bool _recording = false;
  bool _stopRequested = false;
  HttpClient? _client;
  Process? _ffmpeg;
  String _filePath = '';
  int _bytes = 0;
  DateTime? _startedAt;

  bool get isRecording => _recording;

  /// 开始或停止录制。返回提示文案 (开始/已保存/失败原因)。
  Future<String> toggle({
    required String title,
    required String url,
    Map<String, String> headers = const {},
    String preferredDir = '',
  }) async {
    if (_recording) {
      _stopRequested = true;
      _client?.close(force: true);
      try {
        _ffmpeg?.stdin.writeln('q');
        await _ffmpeg?.stdin.flush();
      } catch (_) {}
      return '正在停止录制…';
    }
    if (url.trim().isEmpty) return '没有可录制的直播地址';
    _recording = true;
    _stopRequested = false;
    _bytes = 0;
    _startedAt = DateTime.now();
    // 后台运行, 完成/中断时通过 onFinished 通知 UI。
    unawaited(_run(title, url.trim(), headers, preferredDir));
    return '开始录制 · 保存到 ${_resolveOutputDir(preferredDir)}';
  }

  void Function(String message)? onFinished;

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

  Future<Directory> _outputDir(String preferredDir) async {
    final dir = Directory(_resolveOutputDir(preferredDir));
    await dir.create(recursive: true);
    return dir;
  }

  String _extension(String url) {
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    for (final ext in ['.flv', '.mp4', '.mkv', '.mov', '.ts']) {
      if (path.endsWith(ext)) return ext;
    }
    return '.ts';
  }

  Future<void> _run(String title, String url, Map<String, String> headers,
      String preferredDir) async {
    IOSink? sink;
    try {
      final dir = await _outputDir(preferredDir);
      final safe = title.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
      final name = safe.isEmpty ? '直播' : safe.substring(0, safe.length > 40 ? 40 : safe.length);
      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final ext = _findFfmpeg() != null ? '.ts' : _extension(url);
      final file = File(
          '${dir.path}${Platform.pathSeparator}${name}_$stamp$ext');
      _filePath = file.path;
      sink = file.openWrite();
      _client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        ..userAgent =
            'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36';
      _client!.badCertificateCallback = (cert, host, port) => true;
      final ffmpeg = _findFfmpeg();
      if (ffmpeg != null) {
        await sink.close();
        sink = null;
        await _recordFfmpeg(ffmpeg, url, headers, file.path);
        _bytes = await file.length();
      } else if (url.toLowerCase().contains('.m3u8')) {
        await _recordHls(url, headers, sink);
      } else {
        await _recordDirect(url, headers, sink);
      }
      await sink?.flush();
      await sink?.close();
      final secs = DateTime.now().difference(_startedAt!).inSeconds;
      final mb = (_bytes / 1024 / 1024).toStringAsFixed(1);
      onFinished?.call('录制已保存 · ${file.path.split(Platform.pathSeparator).last} · ${mb}MB · ${secs}s');
    } catch (e) {
      try {
        await sink?.flush();
        await sink?.close();
      } catch (_) {}
      final mb = (_bytes / 1024 / 1024).toStringAsFixed(1);
      onFinished?.call(_stopRequested
          ? '录制已保存 · ${_filePath.split(Platform.pathSeparator).last} · ${mb}MB'
          : '录制中断 · 已保存 ${mb}MB · $e');
    } finally {
      _recording = false;
      _client?.close(force: true);
      _client = null;
    }
  }

  Future<HttpClientResponse> _get(String url, Map<String, String> headers) async {
    final req = await _client!.getUrl(Uri.parse(url));
    headers.forEach(req.headers.set);
    return req.close();
  }

  Future<void> _recordDirect(
      String url, Map<String, String> headers, IOSink sink) async {
    final resp = await _get(url, headers);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException('HTTP ${resp.statusCode}');
    }
    await for (final chunk in resp) {
      if (_stopRequested) break;
      sink.add(chunk);
      _bytes += chunk.length;
    }
  }

  Future<void> _recordHls(
      String url, Map<String, String> headers, IOSink sink) async {
    final seen = <String>{};
    var playlistUrl = url;
    while (!_stopRequested) {
      final resp = await _get(playlistUrl, headers);
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException('HTTP ${resp.statusCode}');
      }
      final text = await resp.transform(utf8.decoder).join();
      final lines = text.split('\n').map((l) => l.trim()).toList();
      // 主播放列表: 跟随第一个 variant。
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
        if (_stopRequested) break;
        if (line.isEmpty || line.startsWith('#')) continue;
        final segUrl = Uri.parse(playlistUrl).resolve(line).toString();
        if (!seen.add(segUrl)) continue;
        final seg = await _get(segUrl, headers);
        if (seg.statusCode < 200 || seg.statusCode >= 300) continue;
        await for (final chunk in seg) {
          sink.add(chunk);
          _bytes += chunk.length;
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
    final candidates = [
      '$exeDir${sep}ffmpeg.exe',
      '$exeDir${sep}ffmpeg',
      'ffmpeg',
    ];
    for (final c in candidates) {
      if (c == 'ffmpeg' || File(c).existsSync()) return c;
    }
    return null;
  }

  Future<void> _recordFfmpeg(String ffmpeg, String url,
      Map<String, String> headers, String outPath) async {
    final headerLines = headers.entries
        .map((e) => '${e.key}: ${e.value}')
        .join('\r\n');
    final args = <String>[
      '-hide_banner', '-loglevel', 'error', '-y',
      '-reconnect', '1', '-reconnect_streamed', '1',
      '-reconnect_delay_max', '5',
      '-user_agent',
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36',
      if (headerLines.isNotEmpty) ...['-headers', '$headerLines\r\n'],
      '-i', url,
      '-c', 'copy', '-f', 'mpegts', outPath,
    ];
    final proc = await Process.start(ffmpeg, args);
    _ffmpeg = proc;
    final err = StringBuffer();
    proc.stderr.transform(utf8.decoder).listen((t) {
      if (err.length < 500) err.write(t);
    });
    proc.stdout.drain<void>();
    final code = await proc.exitCode;
    _ffmpeg = null;
    final len = await File(outPath).length().catchError((_) => 0);
    if (!_stopRequested && len < 102400) {
      throw HttpException('ffmpeg 退出码 $code · ${err.toString().trim()}');
    }
  }
}
