import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Local loopback HTTP server (127.0.0.1) that transparently unscrambles
/// the first 4 KB (4096 bytes) of DATA PLUS XOR-scrambled video files on-the-fly
/// using native Stream backpressure (addStream) so playback never spikes RAM
/// or stutters during high-bitrate 1080p streaming and seeking.
class DpStreamProxy {
  static final DpStreamProxy _instance = DpStreamProxy._internal();
  factory DpStreamProxy() => _instance;
  DpStreamProxy._internal();

  static const int headerSize = 4096;
  static const String baseSecret = 'DP_MEDIA_LOCK_2026_KEY_#9481@X7!';

  HttpServer? _server;
  final Map<String, File> _registeredFiles = {};
  final Map<String, bool> _scrambledCache = {};
  late final String _sessionToken = _generateToken();
  String? _cachedDeviceId;
  Uint8List? _cachedKeyBytes;

  String _generateToken() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(12, (_) => rnd.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  /// Resolves the persistent device_id from SharedPreferences or
  /// /storage/emulated/0/Download/.Dataplus/device_id.txt (hidden system folder)
  /// so it survives app data/cache clears and stays protected from accidental deletion.
  Future<String> getDeviceId() async {
    if (_cachedDeviceId != null && _cachedDeviceId!.isNotEmpty) {
      return _cachedDeviceId!;
    }

    String? deviceId;
    try {
      final prefs = await SharedPreferences.getInstance();
      deviceId = prefs.getString('device_id')?.trim();
    } catch (_) {}

    final hiddenDir = Directory('/storage/emulated/0/Download/.Dataplus');
    final hiddenFile = File('${hiddenDir.path}/device_id.txt');
    final oldVisibleFile = File('/storage/emulated/0/Download/DataPlus/device_id.txt');
    final legacyDotFile = File('/storage/emulated/0/Download/.Dataplus/.device_id');

    try {
      if (deviceId == null || deviceId.isEmpty) {
        if (await hiddenFile.exists()) {
          final content = (await hiddenFile.readAsString()).trim();
          if (content.isNotEmpty) deviceId = content;
        }
      }
      if (deviceId == null || deviceId.isEmpty) {
        if (await oldVisibleFile.exists()) {
          final content = (await oldVisibleFile.readAsString()).trim();
          if (content.isNotEmpty) deviceId = content;
        }
      }
      if (deviceId == null || deviceId.isEmpty) {
        if (await legacyDotFile.exists()) {
          final content = (await legacyDotFile.readAsString()).trim();
          if (content.isNotEmpty) deviceId = content;
        }
      }
    } catch (_) {}

    if (deviceId == null || deviceId.isEmpty) {
      final rand = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      deviceId = 'dp_${rand}_${DateTime.now().millisecond}';
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('device_id', deviceId);
    } catch (_) {}

    try {
      if (!await hiddenDir.exists()) {
        await hiddenDir.create(recursive: true);
      }
      final noMedia = File('${hiddenDir.path}/.nomedia');
      if (!await noMedia.exists()) {
        try { await noMedia.create(); } catch (_) {}
      }
      await hiddenFile.writeAsString(deviceId);
      if (await oldVisibleFile.exists()) {
        try { await oldVisibleFile.delete(); } catch (_) {}
      }
      if (await legacyDotFile.exists()) {
        try { await legacyDotFile.delete(); } catch (_) {}
      }
    } catch (_) {}

    _cachedDeviceId = deviceId;
    return deviceId;
  }

  Future<Uint8List> getDeviceKeyBytes() async {
    if (_cachedKeyBytes != null && _cachedKeyBytes!.isNotEmpty) {
      return _cachedKeyBytes!;
    }
    final devId = await getDeviceId();
    final digest = sha256.convert(utf8.encode('$baseSecret::$devId'));
    _cachedKeyBytes = Uint8List.fromList(digest.bytes);
    return _cachedKeyBytes!;
  }

  Future<void> _ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest);
  }

  Future<String> getPlayableUrl(File file) async {
    await _ensureStarted();
    await getDeviceKeyBytes();
    final id = base64UrlEncode(utf8.encode(file.path)).replaceAll('=', '');
    _registeredFiles[id] = file;
    _scrambledCache.remove(id);
    final ext = _extractExtension(file.path);
    return 'http://127.0.0.1:${_server!.port}/v/$_sessionToken/$id$ext';
  }

  String _extractExtension(String path) {
    final name = path.split('/').last;
    final dot = name.lastIndexOf('.');
    if (dot != -1 && dot < name.length - 1) {
      return name.substring(dot).toLowerCase();
    }
    return '.mp4';
  }

  String _guessMimeType(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.mp4') || lower.endsWith('.m4v')) return 'video/mp4';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.avi')) return 'video/x-msvideo';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.flv')) return 'video/x-flv';
    if (lower.endsWith('.ts')) return 'video/mp2t';
    if (lower.endsWith('.wmv')) return 'video/x-ms-wmv';
    if (lower.endsWith('.mp3')) return 'audio/mpeg';
    if (lower.endsWith('.m4a')) return 'audio/mp4';
    return 'application/octet-stream';
  }

  bool _hasKnownMediaMagic(Uint8List b) {
    if (b.length < 12) return false;
    final box = String.fromCharCodes(b.sublist(4, 8));
    if (box == 'ftyp' || box == 'moov' || box == 'mdat' || box == 'free' || box == 'wide') {
      return true;
    }
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) {
      return true;
    }
    if (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46) {
      return true;
    }
    if (b[0] == 0x46 && b[1] == 0x4C && b[2] == 0x56) {
      return true;
    }
    if (b[0] == 0x30 && b[1] == 0x26 && b[2] == 0xB2 && b[3] == 0x75) {
      return true;
    }
    if (b[0] == 0x00 && b[1] == 0x00 && b[2] == 0x01 && (b[3] == 0xBA || b[3] == 0xB3)) {
      return true;
    }
    if (b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) {
      return true;
    }
    if (b[0] == 0x47 && (b.length <= 188 || b[188] == 0x47)) {
      return true;
    }
    return false;
  }

  Future<bool> _detectIsScrambled(String id, File file, Uint8List keyBytes) async {
    final cached = _scrambledCache[id];
    if (cached != null) return cached;

    bool scrambled = false;
    RandomAccessFile? raf;
    try {
      raf = await file.open(mode: FileMode.read);
      final raw = await raf.read(256);
      if (raw.length >= 12) {
        final rawValid = _hasKnownMediaMagic(raw);
        if (rawValid) {
          scrambled = false;
        } else {
          final xored = Uint8List(raw.length);
          final keyLen = keyBytes.length;
          for (int i = 0; i < raw.length; i++) {
            xored[i] = raw[i] ^ keyBytes[i % keyLen];
          }
          scrambled = _hasKnownMediaMagic(xored);
        }
      }
    } catch (_) {
      scrambled = false;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }

    _scrambledCache[id] = scrambled;
    return scrambled;
  }

  Future<void> _handleRequest(HttpRequest req) async {
    final resp = req.response;
    resp.bufferOutput = false;
    try {
      final segs = req.uri.pathSegments;
      if (segs.length < 3 || segs[0] != 'v' || segs[1] != _sessionToken) {
        resp.statusCode = HttpStatus.forbidden;
        await resp.close();
        return;
      }

      String id = segs[2];
      final dotIdx = id.indexOf('.');
      if (dotIdx != -1) {
        id = id.substring(0, dotIdx);
      }

      final file = _registeredFiles[id];
      if (file == null || !await file.exists()) {
        resp.statusCode = HttpStatus.notFound;
        await resp.close();
        return;
      }

      final keyBytes = await getDeviceKeyBytes();
      final totalLength = await file.length();
      final isScrambled = await _detectIsScrambled(id, file, keyBytes);
      final mime = _guessMimeType(file.path);

      resp.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      resp.headers.set(HttpHeaders.contentTypeHeader, mime);

      int start = 0;
      int end = totalLength - 1;
      bool isPartial = false;

      final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final rangeSpec = rangeHeader.substring(6).split(',').first.trim();
        final parts = rangeSpec.split('-');
        if (parts.length == 2) {
          final parsedStart = int.tryParse(parts[0].trim());
          final parsedEnd = int.tryParse(parts[1].trim());
          if (parsedStart != null) {
            start = parsedStart;
            end = (parsedEnd != null && parsedEnd < totalLength) ? parsedEnd : (totalLength - 1);
          } else if (parsedEnd != null) {
            start = (totalLength - parsedEnd).clamp(0, totalLength - 1);
            end = totalLength - 1;
          }
          isPartial = true;
        }
      }

      if (totalLength == 0 || start < 0 || start >= totalLength || end < start) {
        resp.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        resp.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
        await resp.close();
        return;
      }

      final contentLength = end - start + 1;
      resp.statusCode = isPartial ? HttpStatus.partialContent : HttpStatus.ok;
      if (isPartial) {
        resp.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalLength');
      }
      resp.headers.set(HttpHeaders.contentLengthHeader, contentLength.toString());

      if (req.method == 'HEAD') {
        await resp.close();
        return;
      }

      // Fast path: unscrambled file OR range starts past the 4 KB XOR header.
      // Native addStream() provides kernel-level flow control / backpressure so
      // mpv reads only what its demuxer buffer needs without RAM bloat.
      if (!isScrambled || start >= headerSize) {
        try {
          await resp.addStream(file.openRead(start, end + 1));
        } catch (_) {
          // Client aborted range request during seek; safe to ignore.
        }
        try {
          await resp.close();
        } catch (_) {}
        return;
      }

      // Scrambled file overlapping [0 .. headerSize - 1]:
      // 1. Decrypt only the small header slice in memory (<= 4096 bytes)
      final int headerEnd = (end < headerSize - 1) ? end : (headerSize - 1);
      final int headerLen = headerEnd - start + 1;
      RandomAccessFile? raf;
      try {
        raf = await file.open(mode: FileMode.read);
        await raf.setPosition(start);
        final headerBytes = await raf.read(headerLen);
        final int keyLen = keyBytes.length;
        for (int i = 0; i < headerBytes.length; i++) {
          headerBytes[i] = headerBytes[i] ^ keyBytes[(start + i) % keyLen];
        }
        resp.add(headerBytes);
      } catch (_) {
        try {
          await raf?.close();
        } catch (_) {}
        try {
          await resp.close();
        } catch (_) {}
        return;
      } finally {
        try {
          await raf?.close();
        } catch (_) {}
      }

      // 2. Pipe the remaining unscrambled body [headerSize .. end] with native backpressure
      if (end >= headerSize) {
        try {
          await resp.addStream(file.openRead(headerSize, end + 1));
        } catch (_) {
          // Client aborted range request during seek; safe to ignore.
        }
      }

      try {
        await resp.close();
      } catch (_) {}
    } catch (_) {
      try {
        await resp.close();
      } catch (_) {}
    }
  }
}
