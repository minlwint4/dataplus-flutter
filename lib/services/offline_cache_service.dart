import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:image/image.dart' as img;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';


Uint8List _compressPosterBytesIsolate(Uint8List rawBytes) {
  try {
    final decoded = img.decodeImage(rawBytes);
    if (decoded == null) return rawBytes;

    img.Image working = decoded;
    if (decoded.width > OfflineCacheService._posterTargetMaxWidth) {
      working = img.copyResize(
        decoded,
        width: OfflineCacheService._posterTargetMaxWidth,
        interpolation: img.Interpolation.linear,
      );
    }
    final jpgBytes = img.encodeJpg(
      working,
      quality: OfflineCacheService._posterJpegQuality,
    );
    if (jpgBytes.isNotEmpty && jpgBytes.length < rawBytes.length) {
      return Uint8List.fromList(jpgBytes);
    }
  } catch (_) {}
  return rawBytes;
}

class OfflineCacheService {
  OfflineCacheService._();
  static final OfflineCacheService instance = OfflineCacheService._();

  static const int localProxyPort = 18888;
  static const int maxCacheBytes = 250 * 1024 * 1024; // 250 MB Max Limit (with 340px JPEG compression)
  static const int _posterTargetMaxWidth = 340;
  static const int _posterJpegQuality = 74;
  static const int _posterCompressThresholdBytes = 65 * 1024; // Compress any image > 65 KB
  static const List<String> _candidateHosts = [
    '127.0.0.1',
    '10.10.10.10',
    '192.168.1.50',
  ];

  static const String _hiddenSystemDir = '/storage/emulated/0/Download/.Dataplus';
  static const String _userNameFilePath = '/storage/emulated/0/Download/.Dataplus/user_name.txt';
  static const String _oldUserNameFilePath = '/storage/emulated/0/Download/DataPlus/user_name.txt';
  static const String _updateApkPath = '/storage/emulated/0/Download/.Dataplus/dataplus_update.apk';
  static const String _legacyUpdateApkPath = '/storage/emulated/0/Download/DataPlus/dataplus_update.apk';
  static const String _prefCacheEpoch = 'dp_applied_cache_epoch';
  static const String _prefClearToken = 'dp_applied_clear_token';

  final ValueNotifier<bool> onlineNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<int> posterIndexVersion = ValueNotifier<int>(0);

  HttpServer? _server;
  bool _posterIndexLoaded = false;
  bool _isBuildingPosterIndex = false;
  final Map<String, String> _thumbMap = {};
  final Map<String, String> _copiedPathPosterMap = {};
  final List<_ManifestPosterEntry> _manifestPosterEntries = [];
  final Map<String, File?> _resolvedPosterCache = {};
  Directory? _cacheRoot;
  Directory? _pagesDir;
  Directory? _postersDir;

  String? _activeUpstreamHost;
  bool _isOnline = false;
  bool _isSyncing = false;
  bool _isClearingCache = false;
  bool _cancelSyncRequested = false;
  DateTime _lastRemoteClearTime = DateTime.fromMillisecondsSinceEpoch(0);
  int _syncDoneCount = 0;
  int _syncTotalCount = 0;
  static const MethodChannel _networkChannel = MethodChannel('com.dataplus/storage');
  Timer? _monitorTimer;
  Timer? _wifiChangeDebounce;
  bool _isCheckingConnectivity = false;

  bool get isOnline => _isOnline;
  bool get isSyncing => _isSyncing;
  String? get activeUpstreamHost => _activeUpstreamHost;
  String get localBaseUrl => 'http://127.0.0.1:$localProxyPort';

  Future<void> init() async {
    if (_server != null) return;

    await _initDirectories();
    await buildPosterIndex();
    await _startLocalProxyServer();
    _listenNativeWifiChanges();
    await _ensureWifiBound();
    await checkConnectivityAndSync(forceSync: true);

    _monitorTimer?.cancel();
    _monitorTimer = Timer.periodic(const Duration(seconds: 8), (_) {
      checkConnectivityAndSync(forceSync: false);
    });
  }

  Future<void> _initDirectories() async {
    try {
      final hiddenParent = Directory(_hiddenSystemDir);
      if (!await hiddenParent.exists()) {
        await hiddenParent.create(recursive: true);
      }
      final parentNoMedia = File('${hiddenParent.path}/.nomedia');
      if (!await parentNoMedia.exists()) {
        try { await parentNoMedia.writeAsString(''); } catch (_) {}
      }

      final base = Directory('$_hiddenSystemDir/.cache');
      final oldBase = Directory('/storage/emulated/0/Download/DataPlus/.cache');

      // Migrate existing cache folder from Download/DataPlus/.cache to Download/.Dataplus/.cache
      if (!await base.exists() && await oldBase.exists()) {
        try {
          await oldBase.rename(base.path);
        } catch (_) {}
      }

      if (!await base.exists()) {
        await base.create(recursive: true);
      }
      _cacheRoot = base;
    } catch (_) {
      final fallback = Directory('${Directory.systemTemp.path}/dataplus_cache');
      if (!await fallback.exists()) {
        await fallback.create(recursive: true);
      }
      _cacheRoot = fallback;
    }

    _pagesDir = Directory('${_cacheRoot!.path}/pages');
    _postersDir = Directory('${_cacheRoot!.path}/posters');

    if (!await _pagesDir!.exists()) await _pagesDir!.create(recursive: true);
    if (!await _postersDir!.exists()) await _postersDir!.create(recursive: true);

    try {
      final nomedia = File('${_cacheRoot!.path}/.nomedia');
      if (!await nomedia.exists()) {
        await nomedia.writeAsString('');
      }
    } catch (_) {}
  }

  void _markOfflineNow() {
    _activeUpstreamHost = null;
    _isOnline = false;
    if (onlineNotifier.value != false) {
      onlineNotifier.value = false;
    }
  }

  String _hashKey(String input) {
    int h1 = 0x4bf29ce484222325;
    int h2 = 0x24222325cbf29ce4;
    final bytes = utf8.encode(input);
    for (int i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      h1 ^= b;
      h1 = (h1 * 0x100000001b3) & 0x7FFFFFFFFFFFFFFF;
      h2 ^= (b + i) & 0xFF;
      h2 = (h2 * 0x100000001b3) & 0x7FFFFFFFFFFFFFFF;
    }
    return '${h1.toRadixString(16).padLeft(16, '0')}${h2.toRadixString(16).padLeft(16, '0')}';
  }

  String _unescapeHtmlAttr(String raw) {
    return raw
        .replaceAll('&amp;', '&')
        .replaceAll('&#39;', "'")
        .replaceAll('&quot;', '"')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>');
  }

  String _normalizeRouteKey(Uri uri) {
    String decodedPath = uri.path;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
    } catch (_) {}
    decodedPath = decodedPath.replaceAll('\\', '/').trim();
    while (decodedPath.contains('//')) {
      decodedPath = decodedPath.replaceAll('//', '/');
    }
    if (decodedPath.length > 1 && decodedPath.endsWith('/')) {
      decodedPath = decodedPath.substring(0, decodedPath.length - 1);
    }
    decodedPath = decodedPath.toLowerCase();

    final cleanQuery = Map<String, String>.from(uri.queryParameters);
    cleanQuery.remove('device_id');
    if (decodedPath == '/' || decodedPath.startsWith('/folder/')) {
      cleanQuery.remove('f');
      cleanQuery.remove('bookmarks');
      cleanQuery.remove('search');
    }

    final sortedKeys = cleanQuery.keys.toList()..sort();
    final normQuery = sortedKeys
        .map((k) => '${k.toLowerCase()}=${(cleanQuery[k] ?? '').trim().toLowerCase()}')
        .join('&');

    return normQuery.isEmpty ? decodedPath : '$decodedPath?$normQuery';
  }

  String _normalizeMediaRelPath(String rawPath) {
    String p = rawPath.trim();
    for (int i = 0; i < 2; i++) {
      if (p.contains('%')) {
        try {
          final dec = Uri.decodeComponent(p);
          if (dec == p) break;
          p = dec;
        } catch (_) {
          break;
        }
      } else {
        break;
      }
    }
    p = p.replaceAll('\\', '/').replaceAll('+', ' ').trim();
    while (p.contains('//')) {
      p = p.replaceAll('//', '/');
    }
    while (p.startsWith('/')) {
      p = p.substring(1);
    }

    // Strip absolute disk/media root prefixes (e.g., D:/media/MOVIES/... -> MOVIES/...)
    final lower = p.toLowerCase();
    final mIdx = lower.indexOf('/movies/');
    if (mIdx != -1) {
      p = p.substring(mIdx + 1);
    } else {
      final sIdx = lower.indexOf('/series/');
      if (sIdx != -1) {
        p = p.substring(sIdx + 1);
      }
    }
    return p.toLowerCase();
  }

  String _normalizeBinaryKey(Uri uri) {
    String decodedPath = uri.path;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
    } catch (_) {}
    decodedPath = decodedPath.replaceAll('\\', '/').trim().toLowerCase();

    final pVal = (uri.queryParameters['path'] ?? '')
        .replaceAll('\\', '/')
        .replaceAll('+', ' ')
        .trim();
    if (pVal.isNotEmpty) {
      String cleanP = pVal;
      while (cleanP.contains('//')) {
        cleanP = cleanP.replaceAll('//', '/');
      }
      while (cleanP.startsWith('/')) {
        cleanP = cleanP.substring(1);
      }
      return '$decodedPath?path=${cleanP.toLowerCase()}';
    }
    return decodedPath;
  }

  String _normalizeCanonicalBinaryKey(Uri uri) {
    String decodedPath = uri.path;
    try {
      decodedPath = Uri.decodeComponent(uri.path);
    } catch (_) {}
    decodedPath = decodedPath.replaceAll('\\', '/').trim().toLowerCase();

    final rawP = uri.queryParameters['path'] ?? '';
    if (rawP.isNotEmpty) {
      final canonP = _normalizeMediaRelPath(rawP);
      if (canonP.isNotEmpty) {
        // Unify /api/thumbnail and /api/poster for image files so folder.jpg is never cached twice
        if (decodedPath == '/api/thumbnail' &&
            (canonP.endsWith('.jpg') ||
                canonP.endsWith('.jpeg') ||
                canonP.endsWith('.png') ||
                canonP.endsWith('.webp'))) {
          decodedPath = '/api/poster';
        }
        return '$decodedPath?path=$canonP';
      }
    }
    return decodedPath;
  }

  List<Uri> _extractImageUrisFromHtml(String host, String html) {
    final results = <Uri>[];
    final seen = <String>{};

    void addCandidate(String rawMatch) {
      String raw = _unescapeHtmlAttr(rawMatch).trim();
      if (raw.isEmpty) return;
      final qIdx = raw.indexOf('/api/');
      if (qIdx == -1) return;
      raw = raw.substring(qIdx);
      while (raw.isNotEmpty &&
          (raw.endsWith("'") || raw.endsWith('"') || raw.endsWith(')') || raw.endsWith(';'))) {
        raw = raw.substring(0, raw.length - 1);
      }
      final safeRaw = raw.replaceAll(' ', '%20');
      final uri = Uri.tryParse('http://$host:1000$safeRaw');
      if (uri == null) return;
      final dedup = _normalizeCanonicalBinaryKey(uri);
      if (seen.add(dedup)) {
        results.add(uri);
      }
    }

    final patterns = [
      RegExp(r'"(?:https?://[^"/]+)?(/api/(?:poster|thumbnail)\?[^"<>]+)"'),
      RegExp(r"'(?:https?://[^'/]+)?(/api/(?:poster|thumbnail)\?[^'<>]+)'"),
      RegExp(r'''url\(\s*(?:https?://[^/\)\s]+)?(/api/(?:poster|thumbnail)\?[^\)\s"'<>]+)\s*\)'''),
    ];
    for (final re in patterns) {
      for (final m in re.allMatches(html)) {
        final g = m.group(1);
        if (g != null && g.isNotEmpty) {
          addCandidate(g);
        }
      }
    }
    return results;
  }

  Map<String, dynamic>? _findCachedBinaryOnDisk(Uri uri, String defaultMime, {String? referer}) {
    if (_postersDir == null) return null;

    Map<String, dynamic>? tryKey(String normalizedKey) {
      if (normalizedKey.isEmpty) return null;
      final key = _hashKey(normalizedKey);
      final bin = File('${_postersDir!.path}/$key.bin');
      if (!bin.existsSync()) return null;
      try {
        if (bin.lengthSync() <= 0) return null;
      } catch (_) {
        return null;
      }
      Map<String, String> meta = {'mime': defaultMime, 'v': '', 'last_modified': '', 'etag': ''};
      final metaFile = File('${_postersDir!.path}/$key.meta');
      if (metaFile.existsSync()) {
        try {
          meta = _parseBinaryMeta(metaFile.readAsStringSync(), defaultMime);
        } catch (_) {}
      }
      return {'file': bin, 'meta': meta};
    }

    // 1. Canonical relative key match first (single deduplicated cache file per image)
    final canonKey = _normalizeCanonicalBinaryKey(uri);
    final canonHit = tryKey(canonKey);
    if (canonHit != null) return canonHit;

    // 2. Legacy exact key fallback (backward compatibility for pre-existing cache entries)
    final exactKey = _normalizeBinaryKey(uri);
    if (exactKey != canonKey) {
      final exactHit = tryKey(exactKey);
      if (exactHit != null) return exactHit;
    }

    // 3. Cross-endpoint (/api/poster <-> /api/thumbnail) and folder.jpg fallback
    final rawP = uri.queryParameters['path'] ?? '';
    if (rawP.isNotEmpty) {
      final canonP = _normalizeMediaRelPath(rawP);
      if (canonP.isNotEmpty) {
        final lowerEndpoint = uri.path.toLowerCase();
        if (lowerEndpoint.startsWith('/api/thumbnail')) {
          final crossHit = tryKey('/api/poster?path=$canonP');
          if (crossHit != null) return crossHit;
        } else if (lowerEndpoint.startsWith('/api/poster')) {
          final crossHit = tryKey('/api/thumbnail?path=$canonP');
          if (crossHit != null) return crossHit;
        }

        // Resolve folder.jpg from the file's directory or parent directory
        String dir = canonP;
        if (!dir.endsWith('/folder.jpg')) {
          final lastSlash = dir.lastIndexOf('/');
          if (lastSlash > 0) {
            dir = dir.substring(0, lastSlash);
            if (dir.contains('/')) {
              final dirHit = tryKey('/api/poster?path=$dir/folder.jpg');
              if (dirHit != null) return dirHit;
            }
          }
        } else {
          dir = dir.substring(0, dir.length - '/folder.jpg'.length);
        }

        // Walk up nested subfolders (e.g., series/show/season 1 -> series/show)
        while (dir.contains('/')) {
          final idx = dir.lastIndexOf('/');
          if (idx <= 0) break;
          dir = dir.substring(0, idx);
          if (!dir.contains('/')) break;
          final parentHit = tryKey('/api/poster?path=$dir/folder.jpg');
          if (parentHit != null) return parentHit;
        }
      }
    }

    // 4. Referer fallback: if viewing /folder/MOVIES/<Show> or /folder/SERIES/<Show>, serve its cached folder.jpg
    if (referer != null && referer.isNotEmpty) {
      final refUri = Uri.tryParse(referer);
      if (refUri != null) {
        String refPath = refUri.path;
        try {
          refPath = Uri.decodeComponent(refPath);
        } catch (_) {}
        refPath = refPath.replaceAll('\\', '/').trim();
        if (refPath.toLowerCase().startsWith('/folder/')) {
          String relDir = refPath.substring('/folder/'.length);
          while (relDir.startsWith('/')) {
            relDir = relDir.substring(1);
          }
          while (relDir.endsWith('/')) {
            relDir = relDir.substring(0, relDir.length - 1);
          }
          final canonDir = _normalizeMediaRelPath(relDir);
          if (canonDir.contains('/')) {
            final refHit = tryKey('/api/poster?path=$canonDir/folder.jpg');
            if (refHit != null) return refHit;

            String pDir = canonDir;
            while (pDir.contains('/')) {
              final idx = pDir.lastIndexOf('/');
              if (idx <= 0) break;
              pDir = pDir.substring(0, idx);
              if (!pDir.contains('/')) break;
              final parentRefHit = tryKey('/api/poster?path=$pDir/folder.jpg');
              if (parentRefHit != null) return parentRefHit;
            }
          }
        }
      }
    }

    return null;
  }

  Map<String, String> _parseBinaryMeta(String raw, String defaultMime) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map) {
          return {
            'mime': (decoded['mime'] ?? defaultMime).toString(),
            'v': (decoded['v'] ?? '').toString(),
            'last_modified': (decoded['last_modified'] ?? '').toString(),
            'etag': (decoded['etag'] ?? '').toString(),
          };
        }
      } catch (_) {}
    }
    return {
      'mime': trimmed.isNotEmpty ? trimmed : defaultMime,
      'v': '',
      'last_modified': '',
      'etag': '',
    };
  }

  Future<Uint8List> _readAllBytes(Stream<dynamic> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk as List<int>);
    }
    return builder.takeBytes();
  }

  // ==================== PERSISTENT USER HELPERS ====================
  bool _isInvalidUserName(String? name) {
    if (name == null) return true;
    final u = name.trim().toUpperCase();
    return u.isEmpty ||
        u == 'GUEST' ||
        u == 'CUSTOMER' ||
        u == 'UNKNOWN' ||
        u == 'NULL' ||
        u == 'UNDEFINED';
  }

  Future<String> _getSavedUserName() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final pName = prefs.getString('customer_name')?.trim() ?? '';
      if (!_isInvalidUserName(pName)) {
        return pName;
      }
    } catch (_) {}

    try {
      final f = File(_userNameFilePath);
      if (await f.exists()) {
        final fName = (await f.readAsString()).trim();
        if (!_isInvalidUserName(fName)) {
          try {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString('customer_name', fName);
          } catch (_) {}
          return fName;
        }
      }

      final oldF = File(_oldUserNameFilePath);
      if (await oldF.exists()) {
        final fName = (await oldF.readAsString()).trim();
        if (!_isInvalidUserName(fName)) {
          await _saveUserName(fName);
          return fName;
        }
      }
    } catch (_) {}

    return '';
  }

  Future<void> _saveUserName(String rawName) async {
    final clean = rawName.trim();
    if (_isInvalidUserName(clean)) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('customer_name', clean);
    } catch (_) {}

    try {
      final dir = Directory(_hiddenSystemDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      await File(_userNameFilePath).writeAsString(clean);
      final oldF = File(_oldUserNameFilePath);
      if (await oldF.exists()) {
        try { await oldF.delete(); } catch (_) {}
      }
    } catch (_) {}
  }

  // ==================== OFFLINE CART ENGINE ====================
  File get _offlineCartFile => File('${_cacheRoot!.path}/offline_cart.json');

  Future<List> _readOfflineCart() async {
    try {
      if (await _offlineCartFile.exists()) {
        final raw = jsonDecode(await _offlineCartFile.readAsString());
        if (raw is List) {
          return raw.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList();
        }
      }
    } catch (_) {}
    return List<String>.empty(growable: true);
  }

  Future<void> _writeOfflineCart(List items) async {
    try {
      await _offlineCartFile.writeAsString(jsonEncode(items));
    } catch (_) {}
  }

  Map<String, dynamic> _buildCartSummary(List items) {
    int mc = 0;
    int sc = 0;
    for (final rawP in items) {
      final p = rawP.toString();
      if (p.toUpperCase().contains('SERIES')) {
        sc++;
      } else {
        mc++;
      }
    }
    final int mPrice = (mc ~/ 4) * 1000 + (mc % 4) * 300;
    final int sPrice = (sc >= 40) ? (sc * 100) : ((sc >= 10) ? (sc * 120) : (sc * 150));
    final int totalPrice = mPrice + sPrice;
    final int approxMb = mc * 1500 + sc * 450;
    final double approxGb = approxMb / 1024.0;
    final String sizeStr = approxGb >= 1.0 ? '${approxGb.toStringAsFixed(2)} GB' : '$approxMb MB';

    return {
      'count': items.length,
      'movies_count': mc,
      'series_count': sc,
      'total_price': totalPrice,
      'size_str': sizeStr,
      'total_mb': approxMb,
      'total_gb': double.parse(approxGb.toStringAsFixed(2)),
      'offline': true,
    };
  }

  Future<void> _flushOfflineCartToServer(String host) async {
    try {
      final items = await _readOfflineCart();
      if (items.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      final uri = Uri.parse(
          'http://$host:1000/api/cart/add_batch${devId.isNotEmpty ? '?device_id=${Uri.encodeComponent(devId)}' : ''}');

      final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      final req = await client.postUrl(uri);
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({'paths': items})));
      final resp = await req.close().timeout(const Duration(seconds: 4));
      await resp.drain();
      client.close();

      if (resp.statusCode == 200) {
        await _writeOfflineCart(List<String>.empty());
      }
    } catch (_) {}
  }

  // ==================== CONNECTIVITY & UPSTREAM (OFFLINE/ONLINE WI-FI BIND) ====================
  void _listenNativeWifiChanges() {
    if (!Platform.isAndroid) return;
    try {
      _networkChannel.setMethodCallHandler((call) async {
        if (call.method == 'onWifiNetworkChanged') {
          _wifiChangeDebounce?.cancel();
          _wifiChangeDebounce = Timer(const Duration(milliseconds: 300), () {
            _activeUpstreamHost = null;
            unawaited(checkConnectivityAndSync(forceSync: false));
          });
        }
      });
    } catch (_) {}
  }

  Future<bool> _ensureWifiBound() async {
    if (!Platform.isAndroid) return false;
    try {
      final bound = await _networkChannel
          .invokeMethod<bool>('bindToWifi')
          .timeout(const Duration(milliseconds: 1200));
      return bound == true;
    } catch (_) {
      return false;
    }
  }

  Future<String?> _detectLiveUpstream() async {
    // Bind process to active Wi-Fi (works for both 10.10.10.xx offline Wi-Fi and 192.168.1.xx online Wi-Fi)
    await _ensureWifiBound();

    if (_activeUpstreamHost != null) {
      final fastMs = _activeUpstreamHost == '127.0.0.1' ? 400 : 1200;
      if (await _pingHost(_activeUpstreamHost!, connectTimeoutMs: fastMs, totalTimeoutMs: fastMs + 350)) {
        return _activeUpstreamHost;
      }
    }

    // 1. Check USB ADB Reverse (127.0.0.1) first with fast timeout
    if (await _pingHost('127.0.0.1', connectTimeoutMs: 350, totalTimeoutMs: 550)) {
      return '127.0.0.1';
    }

    // 2. Check Wi-Fi LAN servers (10.10.10.10 and 192.168.1.50) in parallel
    final lanHosts = _candidateHosts.where((h) => h != '127.0.0.1').toList();
    final results = await Future.wait(
      lanHosts.map((h) => _pingHost(h, connectTimeoutMs: 1500, totalTimeoutMs: 1900)),
    );
    for (int i = 0; i < lanHosts.length; i++) {
      if (results[i]) {
        return lanHosts[i];
      }
    }
    return null;
  }

  Future<bool> _pingHost(
    String host, {
    int connectTimeoutMs = 1200,
    int totalTimeoutMs = 1600,
  }) async {
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = Duration(milliseconds: connectTimeoutMs);
      final req = await client.getUrl(Uri.parse('http://$host:1000/health'));
      final resp = await req.close().timeout(Duration(milliseconds: totalTimeoutMs));
      await resp.drain();
      client.close();
      return resp.statusCode == 200;
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
      return false;
    }
  }

  Future<void> checkConnectivityAndSync({bool forceSync = false}) async {
    if (_isCheckingConnectivity && !forceSync) return;
    _isCheckingConnectivity = true;
    try {
      final liveHost = await _detectLiveUpstream();
      final wasOnline = _isOnline;

      if (liveHost != null) {
        _activeUpstreamHost = liveHost;
        _isOnline = true;
        await _flushOfflineCartToServer(liveHost);
        if (onlineNotifier.value != true) {
          onlineNotifier.value = true;
        }
        if (!wasOnline || forceSync) {
          unawaited(syncCatalogInBackground(liveHost));
        }
      } else {
        _markOfflineNow();
      }
    } finally {
      _isCheckingConnectivity = false;
    }
  }

  // ==================== EMBEDDED LOCAL CACHE PROXY SERVER ====================
  Future<void> _startLocalProxyServer() async {
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, localProxyPort, shared: true);
      _server!.listen(_handleIncomingRequest);
    } catch (e) {
      debugPrint('[OfflineCache] Server bind error: $e');
    }
  }

  bool _isNeverCachedMedia(String path) {
    final lower = path.toLowerCase();
    return lower.startsWith('/api/video') ||
        lower.startsWith('/api/download/file') ||
        lower.startsWith('/download') ||
        lower.endsWith('.mp4') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.avi') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.m4v') ||
        lower.endsWith('.apk');
  }

  bool _isImageAsset(String path) {
    final lower = path.toLowerCase();
    return lower.startsWith('/api/poster') ||
        lower.startsWith('/api/thumbnail') ||
        lower.startsWith('/static/') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp');
  }

  Future<void> _handleIncomingRequest(HttpRequest request) async {
    final uri = request.uri;
    final path = uri.path;

    if (path == '/__cache_status') {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'online': _isOnline,
        'syncing': _isSyncing,
        'done': _syncDoneCount,
        'total': _syncTotalCount,
        'host': _activeUpstreamHost ?? '',
      }));
      await request.response.close();
      return;
    }

    if (_isNeverCachedMedia(path)) {
      await _streamWithoutCaching(request);
      return;
    }

    if (request.method != 'GET' && request.method != 'HEAD') {
      await _handleMutationRequest(request);
      return;
    }

    if (path == '/api/cart/get' || path == '/api/cart/count') {
      await _handleCartGetRequest(request);
      return;
    }

    if (_isImageAsset(path)) {
      await _handleCachedBinary(request);
      return;
    }

    await _handleCachedTextOrHtml(request);
  }

  Future<void> _handleCartGetRequest(HttpRequest request) async {
    final uri = request.uri;
    final host = _isOnline ? _activeUpstreamHost : null;

    if (host != null) {
      await _flushOfflineCartToServer(host);
      HttpClient? client;
      try {
        client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
        final targetUri =
            Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
        final upReq = await client.getUrl(targetUri);
        final upResp = await upReq.close().timeout(const Duration(seconds: 3));
        if (upResp.statusCode == 200) {
          final bodyBytes = await _readAllBytes(upResp);
          request.response.statusCode = 200;
          request.response.headers.contentType = ContentType.json;
          request.response.add(bodyBytes);
          await request.response.close();
          client.close();
          return;
        }
        client.close();
      } catch (_) {
        _markOfflineNow();
        try {
          client?.close();
        } catch (_) {}
      }
    }

    final items = await _readOfflineCart();
    request.response.statusCode = 200;
    request.response.headers.contentType = ContentType.json;
    if (uri.path == '/api/cart/get') {
      request.response.write(jsonEncode(items));
    } else {
      request.response.write(jsonEncode(_buildCartSummary(items)));
    }
    await request.response.close();
  }

  Future<void> _streamWithoutCaching(HttpRequest request) async {
    final host = _isOnline ? _activeUpstreamHost : await _detectLiveUpstream();
    if (host == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
      request.response.write('ဆိုင် Wi-Fi ချိတ်ဆက်ထားမှ ကြည့်ရှု/ဒေါင်းလုဒ်ဆွဲနိုင်ပါမည်');
      await request.response.close();
      return;
    }

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 5);
      final targetUri = Uri.parse(
          'http://$host:1000${request.uri.path}${request.uri.hasQuery ? '?${request.uri.query}' : ''}');
      final upReq = await client.openUrl(request.method, targetUri);

      final rangeHeader = request.headers.value('range');
      if (rangeHeader != null) {
        upReq.headers.set('Range', rangeHeader);
      }

      final upResp = await upReq.close();
      request.response.statusCode = upResp.statusCode;

      upResp.headers.forEach((name, values) {
        final lower = name.toLowerCase();
        if (lower != 'transfer-encoding' && lower != 'connection') {
          for (final v in values) {
            request.response.headers.add(name, v);
          }
        }
      });

      await upResp.pipe(request.response);
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
      try {
        request.response.statusCode = HttpStatus.badGateway;
        await request.response.close();
      } catch (_) {}
    }
  }

  Future<void> _handleMutationRequest(HttpRequest request) async {
    final path = request.uri.path;
    final bodyBytes = await _readAllBytes(request);
    final bodyText = utf8.decode(bodyBytes, allowMalformed: true);

    Map<String, dynamic> payload = {};
    if (bodyText.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(bodyText);
        if (decoded is Map) {
          payload = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    final host = _isOnline ? _activeUpstreamHost : null;
    if (host != null) {
      // Online ဖြစ်နေချိန်မှသာ User Name အသစ်ကို သိမ်းဆည်းခွင့်ပြုမည်
      if (path == '/api/user/sync_device' ||
          path == '/api/user/identify' ||
          path == '/api/user/update_name') {
        final incomingName = (payload['name'] ?? '').toString().trim();
        if (!_isInvalidUserName(incomingName)) {
          await _saveUserName(incomingName);
        }
      }

      if (path.startsWith('/api/cart/') && path != '/api/cart/clear') {
        await _flushOfflineCartToServer(host);
      }
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 2);
        final targetUri = Uri.parse(
            'http://$host:1000${request.uri.path}${request.uri.hasQuery ? '?${request.uri.query}' : ''}');
        final upReq = await client.openUrl(request.method, targetUri);
        final ct = request.headers.contentType;
        if (ct != null) upReq.headers.contentType = ct;
        upReq.add(bodyBytes);

        final upResp = await upReq.close().timeout(const Duration(seconds: 4));
        final respBytes = await _readAllBytes(upResp);
        final respText = utf8.decode(respBytes, allowMalformed: true);

        if (path == '/api/user/sync_device' ||
            path == '/api/user/identify' ||
            path == '/api/user/update_name') {
          try {
            final d = jsonDecode(respText);
            if (d is Map && d['name'] != null) {
              await _saveUserName(d['name'].toString());
            }
          } catch (_) {}
        }

        if (path == '/api/cart/clear') {
          await _writeOfflineCart(List<String>.empty());
        }

        request.response.statusCode = upResp.statusCode;
        if (upResp.headers.contentType != null) {
          request.response.headers.contentType = upResp.headers.contentType;
        }
        request.response.add(respBytes);
        await request.response.close();
        client.close();
        return;
      } catch (_) {
        _markOfflineNow();
        try {
          client?.close();
        } catch (_) {}
      }
    }

    // ==================== OFFLINE MUTATION HANDLERS ====================
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.json;

    if (path == '/api/user/sync_device') {
      final savedName = await _getSavedUserName();
      request.response.write(jsonEncode({
        'success': true,
        'offline': true,
        'name': savedName,
        'is_new': savedName.isEmpty,
      }));
      await request.response.close();
      return;
    }

    if (path == '/api/user/identify' || path == '/api/user/update_name') {
      final savedName = await _getSavedUserName();
      request.response.write(jsonEncode({
        'success': true,
        'offline': true,
        'name': savedName,
      }));
      await request.response.close();
      return;
    }

    if (path == '/api/user/check_name') {
      request.response.write(jsonEncode({
        'exists': false,
        'offline': true,
      }));
      await request.response.close();
      return;
    }

    if (path == '/api/cart/add') {
      final p = (payload['path'] ?? '').toString().trim();
      final items = await _readOfflineCart();
      if (p.isNotEmpty && !items.contains(p)) {
        items.add(p);
        await _writeOfflineCart(items);
      }
      request.response.write(jsonEncode(_buildCartSummary(items)));
      await request.response.close();
      return;
    }

    if (path == '/api/cart/add_batch') {
      final rawPaths = payload['paths'];
      final items = await _readOfflineCart();
      if (rawPaths is List) {
        for (final rp in rawPaths) {
          final p = rp.toString().trim();
          if (p.isNotEmpty && !items.contains(p)) {
            items.add(p);
          }
        }
        await _writeOfflineCart(items);
      }
      request.response.write(jsonEncode(_buildCartSummary(items)));
      await request.response.close();
      return;
    }

    if (path == '/api/cart/remove') {
      final p = (payload['path'] ?? '').toString().trim();
      final items = await _readOfflineCart();
      items.removeWhere((x) => x == p);
      await _writeOfflineCart(items);
      request.response.write(jsonEncode(_buildCartSummary(items)));
      await request.response.close();
      return;
    }

    if (path == '/api/cart/clear') {
      await _writeOfflineCart(List<String>.empty());
      request.response.write(jsonEncode({'status': 'ok', 'offline': true}));
      await request.response.close();
      return;
    }

    request.response.write(jsonEncode({
      'success': true,
      'status': 'offline_queued',
      'offline': true,
      'message': 'Offline ဖြစ်နေသဖြင့် ဖုန်းထဲတွင် ယာယီမှတ်သားထားပါသည်',
    }));
    await request.response.close();
  }

  Future<void> _handleCachedBinary(HttpRequest request) async {
    final uri = request.uri;
    final referer = request.headers.value('referer');
    final canonNorm = _normalizeCanonicalBinaryKey(uri);
    final primaryKey = _hashKey(canonNorm);
    final cachedFile = File('${_postersDir!.path}/$primaryKey.bin');
    final metaFile = File('${_postersDir!.path}/$primaryKey.meta');
    final defaultMime = uri.path.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg';

    final localHit = _findCachedBinaryOnDisk(uri, defaultMime, referer: referer);
    final File? localFile = localHit != null ? localHit['file'] as File : null;
    final Map<String, String> localMeta = localHit != null
        ? Map<String, String>.from(localHit['meta'] as Map)
        : {'mime': defaultMime, 'v': '', 'last_modified': '', 'etag': ''};

    final bool hasPrimaryCache = await cachedFile.exists() && await cachedFile.length() > 0;
    Map<String, String> meta = {'mime': defaultMime, 'v': '', 'last_modified': '', 'etag': ''};
    if (await metaFile.exists()) {
      try {
        meta = _parseBinaryMeta(await metaFile.readAsString(), defaultMime);
      } catch (_) {}
    } else if (localHit != null) {
      meta = localMeta;
    }

    final host = _isOnline ? _activeUpstreamHost : null;

    // 1. Offline ဖြစ်နေပါက Disk Cache ထဲမှ ချက်ချင်း ထုတ်ပေးမည် (Absolute/Relative/Folder Fallback အားလုံး ပါဝင်သည်)
    if (host == null) {
      if (localFile != null) {
        request.response.headers.set('Content-Type', localMeta['mime'] ?? defaultMime);
        request.response.headers.set('Cache-Control', 'public, max-age=604800');
        await localFile.openRead().pipe(request.response);
        return;
      }
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    // 2. Online ဖြစ်နေပါက folder.jpg အသစ်ပြောင်း/မပြောင်း စစ်ဆေးပြီး Update လုပ်ပေးမည်
    final incomingV = (uri.queryParameters['v'] ?? '').trim();
    final storedV = (meta['v'] ?? '').trim();
    final bool versionChanged = incomingV.isNotEmpty && incomingV != storedV;

    final bytes = await _fetchBytesFromUpstream(
      host,
      uri,
      saveToFile: cachedFile,
      metaFile: metaFile,
      ifModifiedSince: (hasPrimaryCache && !versionChanged) ? meta['last_modified'] : null,
      ifNoneMatch: (hasPrimaryCache && !versionChanged) ? meta['etag'] : null,
      existingFile: hasPrimaryCache ? cachedFile : null,
      existingMeta: meta,
      timeoutMs: (hasPrimaryCache || localFile != null) ? 1800 : 5000,
    );

    if (bytes != null && bytes.isNotEmpty) {
      String finalMime = meta['mime'] ?? defaultMime;
      if (await metaFile.exists()) {
        try {
          finalMime =
              _parseBinaryMeta(await metaFile.readAsString(), defaultMime)['mime'] ?? finalMime;
        } catch (_) {}
      }
      request.response.headers.set('Content-Type', finalMime);
      request.response.headers.set('Cache-Control', 'no-cache');
      request.response.add(bytes);
      await request.response.close();
      return;
    }

    if (localFile != null) {
      request.response.headers.set('Content-Type', localMeta['mime'] ?? defaultMime);
      await localFile.openRead().pipe(request.response);
      return;
    }

    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Future<void> _handleCachedTextOrHtml(HttpRequest request) async {
    final uri = request.uri;
    final cacheKey = _hashKey(_normalizeRouteKey(uri));
    final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');

    final host = _isOnline ? _activeUpstreamHost : null;
    if (host != null) {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 2);
        final targetUri =
            Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
        final upReq = await client.getUrl(targetUri);
        final cookieHeader = request.headers.value('cookie');
        if (cookieHeader != null) {
          upReq.headers.set('Cookie', cookieHeader);
        }

        final upResp = await upReq.close().timeout(const Duration(seconds: 5));
        if (upResp.statusCode == 200) {
          final bodyBytes = await _readAllBytes(upResp);
          final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
          final contentType = upResp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';

          unawaited(_savePageCache(cacheFile, contentType, bodyStr));

          request.response.statusCode = 200;
          request.response.headers.set('Content-Type', contentType);
          request.response.add(bodyBytes);
          await request.response.close();
          client.close();
          return;
        }
        client.close();
      } catch (_) {
        _markOfflineNow();
        try {
          client?.close();
        } catch (_) {}
      }
    }

    if (await cacheFile.exists()) {
      try {
        final raw = jsonDecode(await cacheFile.readAsString());
        final String contentType = raw['content_type'] ?? 'text/html; charset=utf-8';
        String bodyStr = raw['body'] ?? '';

        if (contentType.contains('text/html')) {
          bodyStr = _injectOfflineBanner(bodyStr);
        }

        request.response.statusCode = 200;
        request.response.headers.set('Content-Type', contentType);
        request.response.write(bodyStr);
        await request.response.close();
        return;
      } catch (_) {}
    }

    if (uri.path.startsWith('/api/')) {
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      if (uri.path == '/api/user/copied_movies') {
        request.response.write(jsonEncode({'paths': [], 'names': [], 'folders': []}));
      } else if (uri.path == '/api/user/history') {
        final savedName = await _getSavedUserName();
        request.response.write(jsonEncode({
          'name': savedName.isEmpty ? 'Customer' : savedName,
          'orders': [],
          'stats': {'total_orders': 0, 'total_movies': 0, 'total_series': 0, 'total_spent': 0},
        }));
      } else if (uri.path == '/api/user/ongoing_updates') {
        request.response.write(jsonEncode({'has_updates': false, 'updates': []}));
      } else if (uri.path == '/api/user/notifications') {
        request.response.write(jsonEncode({'has_notification': false}));
      } else {
        request.response.write(jsonEncode({'offline': true, 'items': [], 'orders': []}));
      }
      await request.response.close();
      return;
    }

    request.response.statusCode = 200;
    request.response.headers.set('Content-Type', 'text/html; charset=utf-8');
    request.response.write(_buildOfflineFallbackHtml());
    await request.response.close();
  }

  Future<void> _savePageCache(File file, String contentType, String body) async {
    try {
      await file.writeAsString(jsonEncode({
        'content_type': contentType,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
        'body': body,
      }));
    } catch (_) {}
  }

  String _injectOfflineBanner(String html) {
    const banner = '''
<div id="dpOfflinePill" style="position:fixed;top:6px;right:8px;z-index:999999;background:rgba(180,83,9,0.92);color:#fff;border:1px solid #fbbf24;padding:3px 10px;border-radius:14px;font-size:11px;font-weight:bold;box-shadow:0 2px 10px rgba(0,0,0,0.6);pointer-events:none;">
  Offline (Cached)
</div>
''';
    if (html.contains('</body>')) {
      return html.replaceFirst('</body>', '$banner</body>');
    }
    return html + banner;
  }

  String _buildOfflineFallbackHtml() {
    return '''
<!DOCTYPE html>
<html>
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0">
<style>
  body { background:#0a0a0a; color:#eee; font-family:-apple-system,sans-serif; display:flex; flex-direction:column; align-items:center; justify-content:center; height:100vh; text-align:center; padding:20px; }
  .box { background:#161b26; border:1px solid #334155; border-radius:18px; padding:24px; max-width:360px; }
  h3 { color:#fbbf24; margin-bottom:8px; }
  p { color:#94a3b8; font-size:0.85rem; margin-bottom:18px; line-height:1.5; }
  a { display:inline-block; background:#2563eb; color:#fff; text-decoration:none; padding:10px 24px; border-radius:20px; font-weight:bold; font-size:0.9rem; }
</style>
</head>
<body>
  <div class="box">
    <h3>Offline ဖြစ်နေပါသည်</h3>
    <p>ဤစာမျက်နှာကို ဖုန်းထဲတွင် Cache မသိမ်းရသေးပါ။ သိမ်းပြီးသား ဇာတ်ကားများကို ကြည့်ရှုရန် ပင်မစာမျက်နှာသို့ ပြန်သွားပါ။</p>
    <a href="/">HOME သို့ ပြန်မည်</a>
  </div>
</body>
</html>
''';
  }

  Future<void> _syncSingleBinaryAsset(String host, Uri assetUri, {bool forceRefresh = false}) async {
    final key = _hashKey(_normalizeCanonicalBinaryKey(assetUri));
    final binFile = File('${_postersDir!.path}/$key.bin');
    final metaFile = File('${_postersDir!.path}/$key.meta');
    final defaultMime = assetUri.path.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg';

    final bool exists = await binFile.exists() && await binFile.length() > 0;
    Map<String, String> meta = {'mime': defaultMime, 'v': '', 'last_modified': '', 'etag': ''};
    if (await metaFile.exists()) {
      try {
        meta = _parseBinaryMeta(await metaFile.readAsString(), defaultMime);
      } catch (_) {}
    }

    await _fetchBytesFromUpstream(
      host,
      assetUri,
      saveToFile: binFile,
      metaFile: metaFile,
      ifModifiedSince: (exists && !forceRefresh) ? meta['last_modified'] : null,
      ifNoneMatch: (exists && !forceRefresh) ? meta['etag'] : null,
      existingFile: exists ? binFile : null,
      existingMeta: meta,
      timeoutMs: 4000,
    );
  }

  /// Refreshes cached user copied_movies & history data from the live server
  /// so Offline mode stays up-to-date after login, name change, or checkout.
  Future<void> refreshUserCopiedCache() async {
    try {
      final host = _isOnline ? _activeUpstreamHost : await _detectLiveUpstream();
      if (host == null || host.isEmpty) return;

      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      final userName = await _getSavedUserName();
      if (userName.isEmpty) return;

      await _prefetchTextPath(
        host,
        '/api/user/copied_movies?name=${Uri.encodeComponent(userName)}',
        devId,
      );
      await _prefetchTextPath(
        host,
        '/api/user/history?name=${Uri.encodeComponent(userName)}',
        devId,
      );
    } catch (_) {}
  }

  // ==================== BACKGROUND FULL-CATALOG SYNC ENGINE ====================
  Future<void> syncCatalogInBackground(String host) async {
    if (_isSyncing || _isClearingCache || _cacheRoot == null || _pagesDir == null || _postersDir == null) return;
    _isSyncing = true;
    _cancelSyncRequested = false;
    _syncDoneCount = 0;
    _syncTotalCount = 0;
    bool reportedCacheSync = false;
    String activeDevId = '';

    try {
      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      activeDevId = devId;
      final userName = await _getSavedUserName();

      final corePaths = [
        '/',
        '/folder/MOVIES',
        '/folder/SERIES',
        '/cart',
        '/profile',
        '/api/folders/all',
        if (userName.isNotEmpty) '/api/user/history?name=${Uri.encodeComponent(userName)}',
        if (userName.isNotEmpty) '/api/user/copied_movies?name=${Uri.encodeComponent(userName)}',
      ];

      final Map cachedHtmlMap = {};
      for (final p in corePaths) {
        if (!_isOnline || _cancelSyncRequested) break;
        final html = await _prefetchTextPath(host, p, devId);
        if (html != null) {
          cachedHtmlMap[p] = html;
        }
      }

      final staticAssets = [
        '/static/logo.png',
        '/static/welcome.jpg',
        '/static/animation/folder.jpg',
        '/static/folder.jpg',
      ];
      for (final staticPath in staticAssets) {
        if (!_isOnline || _cancelSyncRequested) break;
        final sUri = Uri.parse('http://$host:1000$staticPath');
        await _syncSingleBinaryAsset(host, sUri, forceRefresh: false);
      }

      for (final corePage in ['/', '/folder/MOVIES', '/folder/SERIES']) {
        final pageHtml = (cachedHtmlMap[corePage] ?? '').toString();
        if (pageHtml.isEmpty) continue;
        for (final imgUri in _extractImageUrisFromHtml(host, pageHtml)) {
          if (!_isOnline || _cancelSyncRequested) break;
          await _syncSingleBinaryAsset(host, imgUri, forceRefresh: false);
        }
      }

      final Map uniqueFolders = {};

      for (final catPath in ['/folder/MOVIES', '/folder/SERIES']) {
        final html = (cachedHtmlMap[catPath] ?? '').toString();
        final cardMatches =
            RegExp(r'data-rel="([^"]+)"[^>]*data-mod="([^"]*)"').allMatches(html);
        for (final m in cardMatches) {
          final rel = _unescapeHtmlAttr(m.group(1) ?? '').replaceAll('\\', '/').trim();
          final mod = (m.group(2) ?? '0').trim();
          if (rel.isNotEmpty) {
            uniqueFolders[rel] = {
              'relative_path': rel,
              'modified_time': mod,
              'poster': '$rel/folder.jpg',
            };
          }
        }
      }

      try {
        final foldersUri = Uri.parse('http://$host:1000/api/folders/all');
        final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
        final req = await client.getUrl(foldersUri);
        final resp = await req.close().timeout(const Duration(seconds: 6));
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join();
          final folders = jsonDecode(body);
          if (folders is List) {
            for (final rawItem in folders) {
              if (rawItem is! Map) continue;
              final rel = (rawItem['relative_path'] ?? '').toString().replaceAll('\\', '/').trim();
              if (rel.isEmpty) continue;
              final modTime = (rawItem['modified_time'] ?? 0).toString();
              final rawPosterStr = (rawItem['poster'] ?? '').toString().trim();
              final poster = rawPosterStr.isNotEmpty ? rawPosterStr : '$rel/folder.jpg';
              uniqueFolders[rel] = {
                'relative_path': rel,
                'modified_time': modTime,
                'poster': poster,
              };
            }
          }
        }
        client.close();
      } catch (_) {}

      final manifestFile = File('${_cacheRoot!.path}/manifest.json');
      final Map manifest = {};
      if (await manifestFile.exists()) {
        try {
          final parsedManifest = jsonDecode(await manifestFile.readAsString());
          if (parsedManifest is Map) {
            manifest.addAll(parsedManifest);
          }
        } catch (_) {}
      }

      final List itemsToSync = [];
      final List existingItemsForPosterCheck = [];

      for (final entry in uniqueFolders.entries) {
        final rel = entry.key.toString();
        final item = entry.value as Map;
        final modTime = item['modified_time'].toString();

        final cleanRel = rel.replaceAll('\\', '/');
        final encodedRel = cleanRel.split('/').map(Uri.encodeComponent).join('/');
        final pageKey =
            _hashKey(_normalizeRouteKey(Uri.parse('http://$host:1000/folder/$encodedRel')));
        final pageExists = await File('${_pagesDir!.path}/$pageKey.json').exists();

        final prev = manifest[rel];
        final isChanged =
            prev == null || prev['modified_time'].toString() != modTime || !pageExists;
        if (isChanged) {
          itemsToSync.add(item);
        } else {
          existingItemsForPosterCheck.add(item);
        }
      }

      _syncTotalCount = itemsToSync.length;
      _syncDoneCount = 0;
      if (_syncTotalCount > 0) {
        reportedCacheSync = true;
        unawaited(_reportCacheProgress(
          host,
          devId,
          done: 0,
          total: _syncTotalCount,
          syncing: true,
        ));
      }

      // 1. အသစ်တိုးလာသော / ပြောင်းလဲထားသော ဇာတ်ကားများ၏ Poster နှင့် စာမျက်နှာများကို ဆွဲသိမ်းခြင်း
      const int batchSize = 5;
      for (int i = 0; i < itemsToSync.length; i += batchSize) {
        if (!_isOnline || _cancelSyncRequested) break;
        final end = (i + batchSize < itemsToSync.length) ? i + batchSize : itemsToSync.length;
        final batch = itemsToSync.sublist(i, end);

        await Future.wait(batch.map((item) async {
          final rel = item['relative_path'].toString();
          final mod = item['modified_time'];
          final poster = (item['poster'] ?? '').toString();

          if (poster.isNotEmpty) {
            final posterQuery = 'path=${Uri.encodeComponent(poster)}${mod != null ? '&v=$mod' : ''}';
            final posterUri = Uri.parse('http://$host:1000/api/poster?$posterQuery');
            await _syncSingleBinaryAsset(host, posterUri, forceRefresh: true);
          }

          final cleanRel = rel.replaceAll('\\', '/');
          final encodedRel = cleanRel.split('/').map(Uri.encodeComponent).join('/');
          final detailHtml = await _prefetchTextPath(
            host,
            '/folder/$encodedRel',
            devId,
            cacheDone: _syncDoneCount,
            cacheTotal: _syncTotalCount,
          );

          if (detailHtml != null && detailHtml.isNotEmpty) {
            manifest[rel] = {'modified_time': mod.toString(), 'poster': poster};
            if (poster.isNotEmpty) {
              _indexDetailHtmlFiles(detailHtml, poster);
            }

            // Sync ALL /api/poster and /api/thumbnail images referenced inside the detail/synopsis page
            final detailImages = _extractImageUrisFromHtml(host, detailHtml);
            for (final imgUri in detailImages) {
              if (!_isOnline || _cancelSyncRequested) break;
              await _syncSingleBinaryAsset(host, imgUri, forceRefresh: false);
            }
          }
          _syncDoneCount++;
        }));

        if (_syncTotalCount > 0 && _isOnline) {
          unawaited(_reportCacheProgress(
            host,
            devId,
            done: _syncDoneCount,
            total: _syncTotalCount,
            syncing: true,
          ));
        }

        if (i % 10 == 0) {
          try {
            await manifestFile.writeAsString(jsonEncode(manifest));
          } catch (_) {}
        }
        await Future.delayed(const Duration(milliseconds: 40));
      }

      // 2. ရှိပြီးသား ဇာတ်ကားအဟောင်းများတွင် folder.jpg ပိုစတာ အစားထိုးလဲထားခြင်း ရှိ/မရှိ စစ်ဆေးခြင်း
      const int checkBatchSize = 8;
      for (int i = 0; i < existingItemsForPosterCheck.length; i += checkBatchSize) {
        if (!_isOnline || _cancelSyncRequested) break;
        final end = (i + checkBatchSize < existingItemsForPosterCheck.length)
            ? i + checkBatchSize
            : existingItemsForPosterCheck.length;
        final batch = existingItemsForPosterCheck.sublist(i, end);

        await Future.wait(batch.map((item) async {
          final rel = item['relative_path'].toString();
          final mod = item['modified_time'];
          final rawPoster = (item['poster'] ?? '').toString().trim();
          final poster = rawPoster.isNotEmpty ? rawPoster : '$rel/folder.jpg';
          if (poster.isNotEmpty) {
            final posterQuery = 'path=${Uri.encodeComponent(poster)}${mod != null ? '&v=$mod' : ''}';
            final posterUri = Uri.parse('http://$host:1000/api/poster?$posterQuery');
            await _syncSingleBinaryAsset(host, posterUri, forceRefresh: false);
          }

          // Also ensure any missing /api/poster or /api/thumbnail inside already-cached detailHtml is fetched
          try {
            final cleanRel = rel.replaceAll('\\', '/');
            final encodedRel = cleanRel.split('/').map(Uri.encodeComponent).join('/');
            final pageKey = _hashKey(_normalizeRouteKey(Uri.parse('http://$host:1000/folder/$encodedRel')));
            final pFile = File('${_pagesDir!.path}/$pageKey.json');
            if (await pFile.exists()) {
              final rawJson = jsonDecode(await pFile.readAsString());
              final bodyHtml = (rawJson is Map ? rawJson['body'] : '')?.toString() ?? '';
              if (bodyHtml.isNotEmpty) {
                for (final imgUri in _extractImageUrisFromHtml(host, bodyHtml)) {
                  if (!_isOnline || _cancelSyncRequested) break;
                  final k = _hashKey(_normalizeCanonicalBinaryKey(imgUri));
                  final bin = File('${_postersDir!.path}/$k.bin');
                  if (!bin.existsSync() || bin.lengthSync() <= 0) {
                    await _syncSingleBinaryAsset(host, imgUri, forceRefresh: true);
                  }
                }
              }
            }
          } catch (_) {}
        }));

        await Future.delayed(const Duration(milliseconds: 25));
      }

      if (!_cancelSyncRequested) {
        await manifestFile.writeAsString(jsonEncode(manifest));
        await _saveThumbMap();
        await buildPosterIndex();
        await _shrinkOversizedCachedPosters();
        await _enforceCacheSizeLimit();
      }
    } catch (e) {
      debugPrint('[OfflineCache] Sync error: $e');
    } finally {
      if (reportedCacheSync) {
        unawaited(_reportCacheProgress(
          host,
          activeDevId,
          done: _syncDoneCount,
          total: _syncTotalCount,
          syncing: false,
        ));
      }
      _isSyncing = false;
    }
  }

  Future<void> _reportCacheProgress(
    String host,
    String devId, {
    required int done,
    required int total,
    required bool syncing,
  }) async {
    HttpClient? client;
    try {
      final int cacheBytes = syncing ? 0 : await getCacheSizeBytes();
      final double cacheMb = double.parse((cacheBytes / (1024 * 1024)).toStringAsFixed(1));
      client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
      final req = await client.postUrl(Uri.parse('http://$host:1000/api/user/cache_progress'));
      req.headers.contentType = ContentType.json;
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      req.add(utf8.encode(jsonEncode({
        'device_id': devId,
        'done': done,
        'total': total,
        'syncing': syncing,
        if (!syncing) 'cache_mb': cacheMb,
      })));
      final resp = await req.close().timeout(const Duration(milliseconds: 1500));
      if (resp.statusCode == 200) {
        final body = await resp.transform(utf8.decoder).join();
        client.close();
        if (body.trim().startsWith('{')) {
          try {
            final parsed = jsonDecode(body);
            if (parsed is Map) {
              unawaited(applyRemoteMaintenanceCommands(
                Map<String, dynamic>.from(parsed),
                serverHost: host,
                deviceId: devId,
                allowApkClean: true,
              ));
            }
          } catch (_) {}
        }
      } else {
        await resp.drain();
        client.close();
      }
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
  }

  Future<String?> _prefetchTextPath(
    String host,
    String pathWithQuery,
    String devId, {
    int cacheDone = 0,
    int cacheTotal = 0,
  }) async {
    HttpClient? client;
    try {
      final parsed = Uri.parse('http://$host:1000$pathWithQuery');
      final cacheKey = _hashKey(_normalizeRouteKey(parsed));
      final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');

      final fetchQuery = Map<String, String>.from(parsed.queryParameters);
      if (devId.isNotEmpty) fetchQuery['device_id'] = devId;
      final fetchUri = parsed.replace(queryParameters: fetchQuery.isEmpty ? null : fetchQuery);

      client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final req = await client.getUrl(fetchUri);
      req.headers.set('X-DP-Cache-Sync', '1');
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      if (cacheTotal > 0) {
        req.headers.set('X-DP-Cache-Done', '$cacheDone');
        req.headers.set('X-DP-Cache-Total', '$cacheTotal');
      }
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final bytes = await _readAllBytes(resp);
        final bodyStr = utf8.decode(bytes, allowMalformed: true);
        final ct = resp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';
        await _savePageCache(cacheFile, ct, bodyStr);
        client.close();
        return bodyStr;
      }
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
    return null;
  }

  Future<Uint8List?> _fetchBytesFromUpstream(
    String host,
    Uri uri, {
    required File saveToFile,
    required File metaFile,
    String? ifModifiedSince,
    String? ifNoneMatch,
    File? existingFile,
    Map<String, String>? existingMeta,
    int timeoutMs = 5000,
  }) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
      final targetUri =
          Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
      final req = await client.getUrl(targetUri);

      if (ifModifiedSince != null && ifModifiedSince.isNotEmpty) {
        req.headers.set('If-Modified-Since', ifModifiedSince);
      }
      if (ifNoneMatch != null && ifNoneMatch.isNotEmpty) {
        req.headers.set('If-None-Match', ifNoneMatch);
      }

      final resp = await req.close().timeout(Duration(milliseconds: timeoutMs));

      if (resp.statusCode == HttpStatus.notModified &&
          existingFile != null &&
          await existingFile.exists()) {
        await resp.drain();
        client.close();

        final incomingV = uri.queryParameters['v'] ?? '';
        if (incomingV.isNotEmpty && existingMeta != null && existingMeta['v'] != incomingV) {
          existingMeta['v'] = incomingV;
          try {
            await metaFile.writeAsString(jsonEncode(existingMeta));
          } catch (_) {}
        }
        return await existingFile.readAsBytes();
      }

      if (resp.statusCode == 200) {
        final rawBytes = await _readAllBytes(resp);
        Uint8List finalBytes = rawBytes;
        if (rawBytes.isNotEmpty) {
          final lowerPath = uri.path.toLowerCase();
          final isLogo = lowerPath.endsWith('/logo.png') || lowerPath.endsWith('logo.png');
          String mime = resp.headers.contentType?.toString() ?? 'image/jpeg';

          if (!isLogo && rawBytes.length > _posterCompressThresholdBytes) {
            try {
              final compressed = await Isolate.run(() => _compressPosterBytesIsolate(rawBytes));
              if (compressed.isNotEmpty && compressed.length < rawBytes.length) {
                finalBytes = compressed;
                mime = 'image/jpeg';
              }
            } catch (_) {}
          }

          final metaObj = {
            'mime': mime,
            'v': uri.queryParameters['v'] ?? '',
            'last_modified': resp.headers.value('last-modified') ?? '',
            'etag': resp.headers.value('etag') ?? '',
          };
          await saveToFile.writeAsBytes(finalBytes);
          await metaFile.writeAsString(jsonEncode(metaObj));
        }
        client.close();
        return finalBytes;
      }
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
    return null;
  }

  /// Compresses any existing oversized (> 75 KB) poster .bin files on disk in-place
  /// so legacy 500 KB+ full-resolution posters shrink down to ~30 KB JPEG thumbnails.
  Future<void> _shrinkOversizedCachedPosters() async {
    try {
      if (_postersDir == null || !await _postersDir!.exists()) return;
      final files = await _postersDir!
          .list()
          .where((e) => e is File && e.path.endsWith('.bin'))
          .cast<File>()
          .toList();

      for (final binFile in files) {
        if (_cancelSyncRequested || _isClearingCache) break;
        try {
          final len = await binFile.length();
          if (len <= 75 * 1024) continue;

          final rawBytes = await binFile.readAsBytes();
          final compressed = await Isolate.run(() => _compressPosterBytesIsolate(rawBytes));
          if (compressed.isNotEmpty && compressed.length < rawBytes.length) {
            await binFile.writeAsBytes(compressed);
            final metaPath = '${binFile.path.substring(0, binFile.path.length - 4)}.meta';
            final mFile = File(metaPath);
            if (await mFile.exists()) {
              try {
                final meta = _parseBinaryMeta(await mFile.readAsString(), 'image/jpeg');
                meta['mime'] = 'image/jpeg';
                await mFile.writeAsString(jsonEncode(meta));
              } catch (_) {}
            }
          }
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 10));
      }
    } catch (_) {}
  }

  Future<void> _enforceCacheSizeLimit() async {
    try {
      if (_postersDir == null || !await _postersDir!.exists()) return;
      final files = await _postersDir!
          .list()
          .where((e) => e is File && e.path.endsWith('.bin'))
          .cast<File>()
          .toList();
      int total = 0;
      final List stats = [];
      for (final f in files) {
        final st = await f.stat();
        total += st.size;
        stats.add(MapEntry(f, st));
      }
      if (total <= maxCacheBytes) return;

      stats.sort((a, b) => (a.value as FileStat).modified.compareTo((b.value as FileStat).modified));
      for (final entry in stats) {
        if (total <= (maxCacheBytes * 0.8).toInt()) break;
        try {
          final binFile = entry.key as File;
          final metaPath = '${binFile.path.substring(0, binFile.path.length - 4)}.meta';
          await binFile.delete();
          final mFile = File(metaPath);
          if (await mFile.exists()) {
            await mFile.delete();
          }
          total -= (entry.value as FileStat).size;
        } catch (_) {}
      }

      // Clean up any orphaned .meta files whose .bin was removed
      final allMeta = await _postersDir!
          .list()
          .where((e) => e is File && e.path.endsWith('.meta'))
          .cast<File>()
          .toList();
      for (final mf in allMeta) {
        final binPath = '${mf.path.substring(0, mf.path.length - 5)}.bin';
        if (!File(binPath).existsSync()) {
          try {
            await mf.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  // ==================== 🧹 REMOTE CLEAR CACHE & AUTO CLEAN APK ====================

  Future<int> getCacheSizeBytes() async {
    int total = 0;
    try {
      final root = _cacheRoot ?? Directory('$_hiddenSystemDir/.cache');
      if (!await root.exists()) return 0;
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          final lowerName = entity.path.split('/').last.toLowerCase();
          if (lowerName == 'offline_cart.json') continue;
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  /// Automatically deletes leftover update APK installer files after app update completes.
  Future<bool> cleanUpdateApk() async {
    bool cleaned = false;
    for (final path in [_updateApkPath, _legacyUpdateApkPath]) {
      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
          cleaned = true;
        }
      } catch (_) {}
    }
    return cleaned;
  }

  /// Safely wipes cached posters, cached HTML pages, manifest.json, and thumb_map.json
  /// while preserving user videos, watch_history.json, device_id.txt, user_name.txt, and offline_cart.json.
  Future<bool> clearOfflineCache({bool resyncAfter = true}) async {
    if (_isClearingCache) return false;
    _isClearingCache = true;
    _cancelSyncRequested = true;

    try {
      // Wait briefly if a background sync batch is finishing its current write
      int waitSteps = 0;
      while (_isSyncing && waitSteps < 15) {
        await Future.delayed(const Duration(milliseconds: 100));
        waitSteps++;
      }

      final root = _cacheRoot ?? Directory('$_hiddenSystemDir/.cache');
      final posters = _postersDir ?? Directory('${root.path}/posters');
      final pages = _pagesDir ?? Directory('${root.path}/pages');

      for (final dir in [posters, pages]) {
        try {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
          await dir.create(recursive: true);
        } catch (_) {
          try {
            if (await dir.exists()) {
              await for (final entity in dir.list(followLinks: false)) {
                try {
                  await entity.delete(recursive: true);
                } catch (_) {}
              }
            }
          } catch (_) {}
        }
      }

      for (final metaName in ['manifest.json', 'thumb_map.json']) {
        try {
          final mf = File('${root.path}/$metaName');
          if (await mf.exists()) {
            await mf.delete();
          }
        } catch (_) {}
      }

      try {
        final nomedia = File('${root.path}/.nomedia');
        if (!await nomedia.exists()) {
          await nomedia.writeAsString('');
        }
      } catch (_) {}

      _thumbMap.clear();
      _copiedPathPosterMap.clear();
      _manifestPosterEntries.clear();
      _resolvedPosterCache.clear();
      _posterIndexLoaded = false;
      _syncDoneCount = 0;
      _syncTotalCount = 0;
      posterIndexVersion.value++;
      return true;
    } catch (e) {
      debugPrint('[OfflineCache] Clear cache error: $e');
      return false;
    } finally {
      _cancelSyncRequested = false;
      _isClearingCache = false;
      if (resyncAfter && _isOnline && _activeUpstreamHost != null) {
        final host = _activeUpstreamHost!;
        Future.delayed(const Duration(milliseconds: 500), () {
          if (_isOnline && !_isClearingCache) {
            unawaited(syncCatalogInBackground(host));
          }
        });
      }
    }
  }

  bool _isTruthyFlag(dynamic val) {
    if (val == null) return false;
    if (val is bool) return val;
    if (val is num) return val != 0;
    final s = val.toString().trim().toLowerCase();
    return s == 'true' || s == '1' || s == 'yes';
  }

  Future<void> _sendMaintenanceAck(
    String? serverHost,
    String? deviceId, {
    bool clearedCache = false,
    bool cleanedApk = false,
    int? cacheEpoch,
    String? clearToken,
  }) async {
    final host = (serverHost != null && serverHost.isNotEmpty)
        ? serverHost
        : _activeUpstreamHost;
    if (host == null || host.isEmpty) return;

    HttpClient? client;
    try {
      String devId = (deviceId ?? '').trim();
      if (devId.isEmpty) {
        try {
          final prefs = await SharedPreferences.getInstance();
          devId = (prefs.getString('device_id') ?? '').trim();
        } catch (_) {}
      }
      final cacheBytes = await getCacheSizeBytes();
      final cacheMb = double.parse((cacheBytes / (1024 * 1024)).toStringAsFixed(1));

      client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1500);
      final req = await client.postUrl(Uri.parse('http://$host:1000/api/user/maintenance_ack'));
      req.headers.contentType = ContentType.json;
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      req.add(utf8.encode(jsonEncode({
        'device_id': devId,
        'cleared_cache': clearedCache,
        'cleaned_apk': cleanedApk,
        if (cacheEpoch != null) 'cache_epoch': cacheEpoch,
        if (clearToken != null && clearToken.isNotEmpty) 'clear_cache_token': clearToken,
        'cache_mb': cacheMb,
      })));
      final resp = await req.close().timeout(const Duration(milliseconds: 1800));
      await resp.drain();
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
  }

  /// Processes Admin Panel remote maintenance commands returned in
  /// /api/app_version, /api/user/sync_device, or /api/user/cache_progress:
  ///   • cache_epoch (int)       -> Global clear cache across all customer phones
  ///   • clear_cache (bool)      -> Per-device clear cache (+ optional clear_cache_token)
  ///   • clean_apk (bool)        -> Delete leftover dataplus_update.apk
  Future<void> applyRemoteMaintenanceCommands(
    Map<String, dynamic> data, {
    String? serverHost,
    String? deviceId,
    bool allowApkClean = true,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      bool didClearCache = false;
      bool didCleanApk = false;
      int? appliedEpoch;
      String? appliedToken;

      // 1. Global Cache Reset via cache_epoch
      final rawEpoch = data['cache_epoch'];
      final int serverEpoch = rawEpoch is int
          ? rawEpoch
          : int.tryParse(rawEpoch?.toString() ?? '') ?? 0;
      if (serverEpoch > 0) {
        final localEpoch = prefs.getInt(_prefCacheEpoch) ?? 0;
        if (serverEpoch > localEpoch) {
          final ok = await clearOfflineCache(resyncAfter: true);
          if (ok) {
            await prefs.setInt(_prefCacheEpoch, serverEpoch);
            didClearCache = true;
            appliedEpoch = serverEpoch;
          }
        }
      }

      // 2. Per-Device Clear Cache via clear_cache: true (+ optional clear_cache_token)
      if (!didClearCache && _isTruthyFlag(data['clear_cache'])) {
        final rawToken = (data['clear_cache_token'] ?? data['clear_cache_id'] ?? '').toString().trim();
        final lastToken = prefs.getString(_prefClearToken) ?? '';
        final bool shouldRun = rawToken.isNotEmpty
            ? (rawToken != lastToken)
            : DateTime.now().difference(_lastRemoteClearTime) >= const Duration(seconds: 30);

        if (shouldRun) {
          _lastRemoteClearTime = DateTime.now();
          final ok = await clearOfflineCache(resyncAfter: true);
          if (ok) {
            if (rawToken.isNotEmpty) {
              await prefs.setString(_prefClearToken, rawToken);
              appliedToken = rawToken;
            }
            didClearCache = true;
          }
        }
      }

      // 3. Remote Auto Clean APK via clean_apk: true
      if (allowApkClean && _isTruthyFlag(data['clean_apk'])) {
        didCleanApk = await cleanUpdateApk();
      }

      if (didClearCache || didCleanApk) {
        unawaited(_sendMaintenanceAck(
          serverHost,
          deviceId,
          clearedCache: didClearCache,
          cleanedApk: didCleanApk,
          cacheEpoch: appliedEpoch,
          clearToken: appliedToken,
        ));
      }
    } catch (_) {}
  }

  // ==================== 🖼️ FINISHED TAB POSTER THUMBNAIL LOOKUP ====================
  File? get _thumbMapFile => _cacheRoot != null ? File('${_cacheRoot!.path}/thumb_map.json') : null;

  Future<void> ensurePosterIndexReady() async {
    if (_posterIndexLoaded) return;
    await buildPosterIndex();
  }

  String _normalizeNameForMatch(String raw, {bool stripEpisode = false, bool stripYear = false}) {
    String s = raw.toLowerCase();
    s = s.replaceAll(RegExp(r'\.(mp4|mkv|avi|mov|webm|flv|ts|wmv|m4v|3gp|mpg|mpeg)$'), '');
    s = s.replaceAll('##', ' ');
    s = s.replaceAll(RegExp(r'\[[^\]]*\]'), ' ');
    if (stripEpisode) {
      s = s.replaceAll(
        RegExp(
          r'(?:^|[\s._\-\(\)])(s\d{1,2}\s*e\d{1,3}|ep(?:isode)?[\s._-]*\d{1,3}|e\d{1,3}|part[\s._-]*\d{1,2}|1080p|720p|480p|360p|2160p|4k|web-?dl|bluray|hdrip|mmsub|mm\s*sub)(?=$|[\s._\-\(\)])',
        ),
        ' ',
      );
      s = s.replaceAll(RegExp(r'[\s._-]+\d{1,3}\s*$'), ' ');
    }
    if (stripYear) {
      s = s.replaceAll(RegExp(r'\(?(19|20)\d{2}\)?'), ' ');
    }
    s = s.replaceAll(RegExp(r'[_\-\.\(\),:;!@#\$%\^&\*\+=\/\\|]+'), ' ');
    s = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return s;
  }

  String? _extractPosterRelFromPath(String rawPath) {
    String p = rawPath.replaceAll('\\', '/').trim();
    if (p.isEmpty) return null;
    while (p.contains('//')) {
      p = p.replaceAll('//', '/');
    }

    final upper = p.toUpperCase();
    int startIdx = upper.indexOf('/MOVIES/');
    if (startIdx != -1) {
      startIdx += 1;
    } else {
      startIdx = upper.indexOf('/SERIES/');
      if (startIdx != -1) {
        startIdx += 1;
      } else if (upper.startsWith('MOVIES/') || upper.startsWith('SERIES/')) {
        startIdx = 0;
      }
    }
    if (startIdx == -1) return null;

    final relFile = p.substring(startIdx);
    final lastSlash = relFile.lastIndexOf('/');
    if (lastSlash <= 0) return null;

    final dirRel = relFile.substring(0, lastSlash).trim();
    if (!dirRel.contains('/')) return null; // Must be inside a movie/series subfolder
    return '$dirRel/folder.jpg';
  }

  String? _extractPosterRelFromDownloadUrl(String downloadUrl) {
    final uri = Uri.tryParse(downloadUrl);
    if (uri == null) return null;

    final candidates = <String>[];
    final qPath = uri.queryParameters['path'];
    if (qPath != null && qPath.isNotEmpty) {
      candidates.add(qPath);
    }

    final b64Param = uri.queryParameters['f'] ?? uri.queryParameters['ref'] ?? '';
    if (b64Param.isNotEmpty) {
      try {
        String norm = b64Param.replaceAll('-', '+').replaceAll('_', '/');
        while (norm.length % 4 != 0) {
          norm += '=';
        }
        final decoded = utf8.decode(base64Decode(norm), allowMalformed: true);
        if (decoded.isNotEmpty) candidates.add(decoded);
      } catch (_) {}
    }

    try {
      final decodedUri = Uri.decodeComponent(downloadUrl.split('?').first);
      candidates.add(decodedUri);
    } catch (_) {}

    for (final c in candidates) {
      final rel = _extractPosterRelFromPath(c);
      if (rel != null) return rel;
    }
    return null;
  }

  void _indexDetailHtmlFiles(String detailHtml, String posterRel) {
    if (posterRel.isEmpty) return;
    final cleanPoster = posterRel.replaceAll('\\', '/').trim();
    final pathMatches = RegExp(r'data-path="([^"]+)"').allMatches(detailHtml);
    for (final m in pathMatches) {
      final rawP = _unescapeHtmlAttr(m.group(1) ?? '').replaceAll('\\', '/').trim();
      if (rawP.isEmpty) continue;
      final baseName = rawP.split('/').last.trim().toLowerCase();
      if (baseName.isNotEmpty) {
        _thumbMap[baseName] = cleanPoster;
      }
    }
  }

  Future<void> _saveThumbMap() async {
    try {
      final f = _thumbMapFile;
      if (f == null || _thumbMap.isEmpty) return;
      await f.writeAsString(jsonEncode(_thumbMap));
    } catch (_) {}
  }

  void registerDownloadUrlPoster(String fileName, String downloadUrl) {
    final lowerName = fileName.trim().toLowerCase();
    if (lowerName.isEmpty || lowerName.endsWith('.apk')) return;
    final posterRel = _extractPosterRelFromDownloadUrl(downloadUrl);
    if (posterRel == null || posterRel.isEmpty) return;

    _thumbMap[lowerName] = posterRel;
    _resolvedPosterCache.remove(lowerName);
    unawaited(_saveThumbMap());
    posterIndexVersion.value = posterIndexVersion.value + 1;
  }

  void removeThumbMapping(String fileName) {
    final lowerName = fileName.trim().toLowerCase();
    if (lowerName.isEmpty) return;
    _resolvedPosterCache.remove(lowerName);
    if (_thumbMap.remove(lowerName) != null) {
      unawaited(_saveThumbMap());
    }
  }

  File? _getCachedPosterFileByRel(String posterRel) {
    if (_postersDir == null || posterRel.isEmpty) return null;
    String clean = posterRel.replaceAll('\\', '/').trim();
    while (clean.startsWith('/')) {
      clean = clean.substring(1);
    }
    if (clean.isEmpty) return null;

    File? checkPath(String p) {
      final uri = Uri(path: '/api/poster', queryParameters: {'path': p});
      final key = _hashKey(_normalizeCanonicalBinaryKey(uri));
      final f = File('${_postersDir!.path}/$key.bin');
      if (f.existsSync()) {
        try {
          if (f.lengthSync() > 0) return f;
        } catch (_) {}
      }
      return null;
    }

    final direct = checkPath(clean);
    if (direct != null) return direct;

    // Fallback: walk up parent folder for nested season subfolders (e.g. SERIES/Show/S01/folder.jpg -> SERIES/Show/folder.jpg)
    if (clean.toLowerCase().endsWith('/folder.jpg')) {
      String dir = clean.substring(0, clean.length - '/folder.jpg'.length);
      while (dir.contains('/')) {
        final lastSlash = dir.lastIndexOf('/');
        if (lastSlash <= 0) break;
        dir = dir.substring(0, lastSlash);
        if (!dir.contains('/')) break; // Stop before MOVIES/folder.jpg or SERIES/folder.jpg
        final parentHit = checkPath('$dir/folder.jpg');
        if (parentHit != null) return parentHit;
      }
    }
    return null;
  }

  Future<void> buildPosterIndex() async {
    if (_isBuildingPosterIndex) return;
    _isBuildingPosterIndex = true;
    try {
      if (_cacheRoot == null || _postersDir == null || _pagesDir == null) {
        await _initDirectories();
      }

      // 1. Load saved thumb_map.json
      final tFile = _thumbMapFile;
      if (tFile != null && await tFile.exists()) {
        try {
          final parsed = jsonDecode(await tFile.readAsString());
          if (parsed is Map) {
            parsed.forEach((k, v) {
              final ks = k.toString().trim().toLowerCase();
              final vs = v.toString().trim();
              if (ks.isNotEmpty && vs.isNotEmpty) {
                _thumbMap[ks] = vs;
              }
            });
          }
        } catch (_) {}
      }

      // 2. Load cached copied_movies JSON (exact full paths for previously downloaded files)
      _copiedPathPosterMap.clear();
      try {
        final userName = await _getSavedUserName();
        if (userName.isNotEmpty && _pagesDir != null) {
          final copiedUri = Uri.parse(
            'http://127.0.0.1:1000/api/user/copied_movies?name=${Uri.encodeComponent(userName)}',
          );
          final copiedKey = _hashKey(_normalizeRouteKey(copiedUri));
          final copiedFile = File('${_pagesDir!.path}/$copiedKey.json');
          if (await copiedFile.exists()) {
            final wrapper = jsonDecode(await copiedFile.readAsString());
            final bodyStr = (wrapper is Map ? wrapper['body'] : '')?.toString() ?? '';
            if (bodyStr.isNotEmpty) {
              final bodyJson = jsonDecode(bodyStr);
              if (bodyJson is Map && bodyJson['paths'] is List) {
                for (final rawP in (bodyJson['paths'] as List)) {
                  final pStr = rawP.toString().replaceAll('\\', '/').trim();
                  if (pStr.isEmpty) continue;
                  final baseName = pStr.split('/').last.trim().toLowerCase();
                  final posterRel = _extractPosterRelFromPath(pStr);
                  if (baseName.isNotEmpty && posterRel != null) {
                    _copiedPathPosterMap[baseName] = posterRel;
                  }
                }
              }
            }
          }
        }
      } catch (_) {}

      // 3. Load manifest.json for folder-name fallback matching
      _manifestPosterEntries.clear();
      final manifestFile = File('${_cacheRoot!.path}/manifest.json');
      if (await manifestFile.exists()) {
        try {
          final parsed = jsonDecode(await manifestFile.readAsString());
          if (parsed is Map) {
            parsed.forEach((relKey, val) {
              final rel = relKey.toString().replaceAll('\\', '/').trim();
              if (rel.isEmpty || !rel.contains('/')) return;
              final poster = (val is Map && val['poster'] != null && val['poster'].toString().trim().isNotEmpty)
                  ? val['poster'].toString().trim()
                  : '$rel/folder.jpg';
              final folderName = rel.split('/').last;
              final normFull = _normalizeNameForMatch(folderName);
              final normNoYear = _normalizeNameForMatch(folderName, stripYear: true);
              if (normFull.isEmpty && normNoYear.isEmpty) return;
              _manifestPosterEntries.add(_ManifestPosterEntry(
                posterRel: poster,
                normFull: normFull,
                normNoYear: normNoYear,
              ));
            });
          }
        } catch (_) {}
      }

      // Sort longest folder name first so specific titles match before shorter prefixes
      _manifestPosterEntries.sort((a, b) => b.normFull.length.compareTo(a.normFull.length));

      _resolvedPosterCache.clear();
      _posterIndexLoaded = true;
      posterIndexVersion.value = posterIndexVersion.value + 1;
    } catch (_) {
    } finally {
      _isBuildingPosterIndex = false;
    }
  }

  /// Fast O(1)-cached lookup returning the local cached `folder.jpg` (.bin) File
  /// for a finished video filename, or `null` if no cached poster exists.
  File? getCachedPosterForFileSync(String fileName) {
    final lowerKey = fileName.trim().toLowerCase();
    if (lowerKey.isEmpty || lowerKey.endsWith('.apk')) return null;

    if (_resolvedPosterCache.containsKey(lowerKey)) {
      final cached = _resolvedPosterCache[lowerKey];
      if (cached == null || cached.existsSync()) {
        return cached;
      }
      _resolvedPosterCache.remove(lowerKey);
    }

    File? found;

    // 1. Direct download / detail-page thumb map
    final mappedPoster = _thumbMap[lowerKey];
    if (mappedPoster != null) {
      found = _getCachedPosterFileByRel(mappedPoster);
    }

    // 2. User copied_movies exact path map
    if (found == null) {
      final copiedPoster = _copiedPathPosterMap[lowerKey];
      if (copiedPoster != null) {
        found = _getCachedPosterFileByRel(copiedPoster);
      }
    }

    // 3. Manifest folder name matching (exact -> stripped episode -> prefix/contains)
    if (found == null && _manifestPosterEntries.isNotEmpty) {
      final fFull = _normalizeNameForMatch(fileName);
      final fNoEp = _normalizeNameForMatch(fileName, stripEpisode: true);
      final fNoEpYear = _normalizeNameForMatch(fileName, stripEpisode: true, stripYear: true);

      // Pass A: Exact match
      for (final e in _manifestPosterEntries) {
        if ((e.normFull.isNotEmpty && (fFull == e.normFull || fNoEp == e.normFull)) ||
            (e.normNoYear.isNotEmpty && (fNoEp == e.normNoYear || fNoEpYear == e.normNoYear))) {
          final f = _getCachedPosterFileByRel(e.posterRel);
          if (f != null) {
            found = f;
            break;
          }
        }
      }

      // Pass B: Word-boundary prefix / contains match (min length 4 to avoid false hits)
      if (found == null) {
        bool boundaryMatch(String haystack, String needle) {
          if (needle.length < 4 || haystack.length < needle.length) return false;
          if (haystack == needle) return true;
          if (haystack.startsWith('$needle ')) return true;
          return haystack.contains(' $needle ') || haystack.endsWith(' $needle');
        }

        for (final e in _manifestPosterEntries) {
          if (boundaryMatch(fFull, e.normFull) ||
              boundaryMatch(fNoEp, e.normFull) ||
              boundaryMatch(fNoEp, e.normNoYear) ||
              boundaryMatch(fNoEpYear, e.normNoYear) ||
              (fNoEpYear.length >= 4 && boundaryMatch(e.normNoYear, fNoEpYear))) {
            final f = _getCachedPosterFileByRel(e.posterRel);
            if (f != null) {
              found = f;
              break;
            }
          }
        }
      }
    }

    _resolvedPosterCache[lowerKey] = found;
    return found;
  }
}

class _ManifestPosterEntry {
  final String posterRel;
  final String normFull;
  final String normNoYear;

  const _ManifestPosterEntry({
    required this.posterRel,
    required this.normFull,
    required this.normNoYear,
  });
}
