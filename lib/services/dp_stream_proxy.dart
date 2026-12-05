import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// Local loopback HTTP server (127.0.0.1) that transparently unscrambles
/// the first 4 KB (4096 bytes) of DATA PLUS XOR-scrambled video files on-the-fly.
/// - Supports HTTP 206 Partial Content (Range requests) for instant seeking.
/// - Auto-detects whether a file is 4KB-scrambled or legacy unscrambled so both play seamlessly.
class DpStreamProxy {
  static final DpStreamProxy _instance = DpStreamProxy._internal();
  factory DpStreamProxy() => _instance;
  DpStreamProxy._internal();

  static const int headerSize = 4096;
  static const String scrambleKey = 'DP_MEDIA_LOCK_2026_KEY_#9481@X7!';
  static final Uint8List _keyBytes = Uint8List.fromList(utf8.encode(scrambleKey));

  HttpServer? _server;
  final Map<String, File> _registeredFiles = {};
  final Map<String, bool> _scrambledCache = {};
  late final String _sessionToken = _generateToken();

  String _generateToken() {
    final rnd = Random.secure();
    final bytes = List<int>.generate(12, (_) => rnd.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  Future<void> _ensureStarted() async {
    if (_server != null) return;
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.listen(_handleRequest);
  }

  /// Registers a local file and returns a playable http://127.0.0.1:<port>/... URL.
  Future<String> getPlayableUrl(File file) async {
    await _ensureStarted();
    final id = base64UrlEncode(utf8.encode(file.path)).replaceAll('=', '');
    _registeredFiles[id] = file;
    _scrambledCache.remove(id); // re-check in case file was overwritten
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

  /// Checks known container magic bytes (MP4, MKV, AVI, FLV, WMV, TS, OGG, ID3).
  bool _hasKnownMediaMagic(Uint8List b) {
    if (b.length < 12) return false;
    // MP4 / MOV / M4V / 3GP: bytes 4..7 == 'ftyp' or 'moov' or 'mdat' or 'free' or 'wide'
    final box = String.fromCharCodes(b.sublist(4, 8));
    if (box == 'ftyp' || box == 'moov' || box == 'mdat' || box == 'free' || box == 'wide') {
      return true;
    }
    // Matroska / MKV / WebM (EBML): 1A 45 DF A3
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) {
      return true;
    }
    // AVI / WAV: 'RIFF'
    if (b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46) {
      return true;
    }
    // FLV: 'FLV'
    if (b[0] == 0x46 && b[1] == 0x4C && b[2] == 0x56) {
      return true;
    }
    // ASF / WMV: 30 26 B2 75 8E 66 CF 11
    if (b[0] == 0x30 && b[1] == 0x26 && b[2] == 0xB2 && b[3] == 0x75) {
      return true;
    }
    // MPEG-PS / VOB: 00 00 01 BA
    if (b[0] == 0x00 && b[1] == 0x00 && b[2] == 0x01 && (b[3] == 0xBA || b[3] == 0xB3)) {
      return true;
    }
    // OGG: 'OggS'
    if (b[0] == 0x4F && b[1] == 0x67 && b[2] == 0x67 && b[3] == 0x53) {
      return true;
    }
    // MPEG-TS sync byte 0x47 at 0 (and optionally 188)
    if (b[0] == 0x47 && (b.length <= 188 || b[188] == 0x47)) {
      return true;
    }
    return false;
  }

  Future<bool> _detectIsScrambled(String id, File file) async {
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
          final keyLen = _keyBytes.length;
          for (int i = 0; i < raw.length; i++) {
            xored[i] = raw[i] ^ _keyBytes[i % keyLen];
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

      final totalLength = await file.length();
      final isScrambled = await _detectIsScrambled(id, file);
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
            // suffix range: bytes=-500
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

      final raf = await file.open(mode: FileMode.read);
      try {
        await raf.setPosition(start);
        int currentPos = start;
        int remaining = contentLength;
        const int chunkSize = 256 * 1024; // 256 KB streaming chunks
        final int keyLen = _keyBytes.length;

        while (remaining > 0) {
          final toRead = remaining < chunkSize ? remaining : chunkSize;
          final bytes = await raf.read(toRead);
          if (bytes.isEmpty) break;

          if (isScrambled && currentPos < headerSize) {
            final int limit = (headerSize - currentPos < bytes.length)
                ? (headerSize - currentPos)
                : bytes.length;
            for (int i = 0; i < limit; i++) {
              bytes[i] = bytes[i] ^ _keyBytes[(currentPos + i) % keyLen];
            }
          }

          resp.add(bytes);
          currentPos += bytes.length;
          remaining -= bytes.length;
        }
        await resp.flush();
      } catch (_) {
        // Client closed connection early (normal during seeking)
      } finally {
        try {
          await raf.close();
        } catch (_) {}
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
