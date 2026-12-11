import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class OfflineCacheService {
  OfflineCacheService._();
  static final OfflineCacheService instance = OfflineCacheService._();

  static const int localProxyPort = 18888;
  static const int maxCacheBytes = 1024 * 1024 * 1024; // 1 GB Max Limit
  static const List<String> _candidateHosts = [
    '127.0.0.1',
    '10.10.10.10',
    '192.168.1.50',
  ];

  static const String _hiddenSystemDir = '/storage/emulated/0/Download/.Dataplus';
  static const String _userNameFilePath = '/storage/emulated/0/Download/.Dataplus/user_name.txt';
  static const String _oldUserNameFilePath = '/storage/emulated/0/Download/DataPlus/user_name.txt';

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
  int _syncGeneration = 0;
  int _syncDoneCount = 0;
  int _syncTotalCount = 0;
  HttpClient? _sharedSyncClient;
  static const MethodChannel _networkChannel = MethodChannel('com.dataplus/storage');
  Timer? _monitorTimer;
  Timer? _wifiChangeDebounce;
  bool _isCheckingConnectivity = false;

  HttpClient _getSyncHttpClient() {
    if (_sharedSyncClient == null) {
      _sharedSyncClient = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 1800)
        ..idleTimeout = const Duration(seconds: 20)
        ..maxConnectionsPerHost = 32;
    }
    return _sharedSyncClient!;
  }

  void _resetSyncHttpClient() {
    try {
      _sharedSyncClient?.close(force: true);
    } catch (_) {}
    _sharedSyncClient = null;
  }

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
    _resetSyncHttpClient();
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

    // 2. Legacy exact key fallback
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
        if (!wasOnline) {
          unawaited(() async {
            try {
              final prefs = await SharedPreferences.getInstance();
              final devId = prefs.getString('device_id') ?? '';
              await _reportCacheProgress(liveHost, devId, done: 0, total: 0, syncing: false);
            } catch (_) {}
          }());
        }
        if (!wasOnline || forceSync) {
          unawaited(syncCatalogInBackground(liveHost, forceRestart: forceSync));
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
        if (!_isSyncing) _markOfflineNow();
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
        if (!_isSyncing) _markOfflineNow();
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
        if (!_isSyncing) _markOfflineNow();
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

  Future<void> _syncSingleBinaryAsset(
    String host,
    Uri assetUri, {
    bool forceRefresh = false,
    int timeoutMs = 3500,
  }) async {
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
      timeoutMs: timeoutMs,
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

  // ==================== 🚀 TURBO PRIORITY FULL-CATALOG SYNC ENGINE ====================
  Future<void> syncCatalogInBackground(String host, {bool forceRestart = false}) async {
    if (_isSyncing && !forceRestart) return;

    if (forceRestart && _isSyncing) {
      // Immediately cancel any previous sync generation & abort stale sockets
      _syncGeneration++;
      _resetSyncHttpClient();
    }

    _isSyncing = true;
    final int myGen = ++_syncGeneration;
    _syncDoneCount = 0;
    _syncTotalCount = 0;
    bool reportedCacheSync = false;
    String activeDevId = '';
    DateTime lastProgressReport = DateTime.fromMillisecondsSinceEpoch(0);

    bool isAborted() => !_isOnline || _syncGeneration != myGen;

    void maybeReportProgress(String devId, {bool force = false}) {
      if (_syncTotalCount <= 0 || isAborted()) return;
      final now = DateTime.now();
      if (!force && now.difference(lastProgressReport) < const Duration(milliseconds: 350)) {
        return;
      }
      lastProgressReport = now;
      unawaited(_reportCacheProgress(
        host,
        devId,
        done: _syncDoneCount,
        total: _syncTotalCount,
        syncing: true,
      ));
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      activeDevId = devId;
      final userName = await _getSavedUserName();

      // 1. Fetch core HTML/JSON pages + static assets in parallel (fast startup < 0.5s)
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

      final staticAssets = [
        '/static/logo.png',
        '/static/welcome.jpg',
        '/static/animation/folder.jpg',
        '/static/folder.jpg',
      ];

      final Map<String, String> cachedHtmlMap = {};
      await Future.wait([
        ...corePaths.map((p) async {
          if (isAborted()) return;
          final html = await _prefetchTextPath(host, p, devId, timeoutMs: 4500);
          if (html != null && html.isNotEmpty) {
            cachedHtmlMap[p] = html;
          }
        }),
        ...staticAssets.map((staticPath) async {
          if (isAborted()) return;
          final sUri = Uri.parse('http://$host:1000$staticPath');
          await _syncSingleBinaryAsset(host, sUri, forceRefresh: false, timeoutMs: 3000);
        }),
      ]);
      if (isAborted()) return;

      // Also sync only home page ('/') featured images in parallel (do NOT sequentially loop /folder/MOVIES or /folder/SERIES here)
      final homeHtml = cachedHtmlMap['/'] ?? '';
      if (homeHtml.isNotEmpty) {
        final homeImgs = _extractImageUrisFromHtml(host, homeHtml);
        if (homeImgs.isNotEmpty) {
          int hIdx = 0;
          final int hWorkers = homeImgs.length < 16 ? homeImgs.length : 16;
          await Future.wait(List.generate(hWorkers, (_) async {
            while (!isAborted()) {
              final cur = hIdx++;
              if (cur >= homeImgs.length) break;
              await _syncSingleBinaryAsset(host, homeImgs[cur], forceRefresh: false, timeoutMs: 3000);
            }
          }));
        }
      }
      if (isAborted()) return;

      // 2. Build full folder catalog from already-fetched /folder/MOVIES, /folder/SERIES & /api/folders/all
      final Map<String, Map<String, dynamic>> uniqueFolders = {};

      for (final catPath in ['/folder/MOVIES', '/folder/SERIES']) {
        final html = cachedHtmlMap[catPath] ?? '';
        if (html.isEmpty) continue;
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

      String? foldersJsonStr = cachedHtmlMap['/api/folders/all'];
      if (foldersJsonStr == null || foldersJsonStr.isEmpty) {
        foldersJsonStr = await _prefetchTextPath(host, '/api/folders/all', devId, timeoutMs: 5000);
      }
      if (foldersJsonStr != null && foldersJsonStr.isNotEmpty) {
        try {
          final folders = jsonDecode(foldersJsonStr);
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
        } catch (_) {}
      }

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

      final List<Map<String, dynamic>> itemsToSync = [];
      final List<Map<String, dynamic>> existingItemsForPosterCheck = [];

      for (final entry in uniqueFolders.entries) {
        final rel = entry.key;
        final item = entry.value;
        final modTime = item['modified_time'].toString();

        final cleanRel = rel.replaceAll('\\', '/');
        final encodedRel = cleanRel.split('/').map(Uri.encodeComponent).join('/');
        final pageKey =
            _hashKey(_normalizeRouteKey(Uri.parse('http://$host:1000/folder/$encodedRel')));
        final pageExists = File('${_pagesDir!.path}/$pageKey.json').existsSync();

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
        maybeReportProgress(devId, force: true);
      }

      // 3. MAX-SPEED CONTINUOUS WORKER POOL (28 concurrent workers, ZERO yield/sleep)
      //    Each worker downloads Poster + Detail HTML in parallel for its item and immediately
      //    moves to the next item without waiting for slower items in a fixed batch.
      final List<Map<String, dynamic>> failedItems = [];
      int consecutiveErrors = 0;

      Future<bool> syncOneItem(Map<String, dynamic> item) async {
        final rel = item['relative_path'].toString();
        final mod = item['modified_time'];
        final poster = (item['poster'] ?? '').toString();
        final cleanRel = rel.replaceAll('\\', '/');
        final encodedRel = cleanRel.split('/').map(Uri.encodeComponent).join('/');

        Future<void>? posterFuture;
        if (poster.isNotEmpty) {
          final posterQuery = 'path=${Uri.encodeComponent(poster)}${mod != null ? '&v=$mod' : ''}';
          final posterUri = Uri.parse('http://$host:1000/api/poster?$posterQuery');
          posterFuture = _syncSingleBinaryAsset(host, posterUri, forceRefresh: true, timeoutMs: 3500);
        }

        final detailFuture = _prefetchTextPath(
          host,
          '/folder/$encodedRel',
          devId,
          cacheDone: _syncDoneCount,
          cacheTotal: _syncTotalCount,
          timeoutMs: 4500,
        );

        String? detailHtml;
        if (posterFuture != null) {
          final results = await Future.wait<dynamic>([posterFuture, detailFuture]);
          detailHtml = results[1] as String?;
        } else {
          detailHtml = await detailFuture;
        }

        if (detailHtml != null && detailHtml.isNotEmpty) {
          manifest[rel] = {'modified_time': mod.toString(), 'poster': poster};
          if (poster.isNotEmpty) {
            _indexDetailHtmlFiles(detailHtml, poster);
          }

          final detailImages = _extractImageUrisFromHtml(host, detailHtml);
          final missingImgs = <Uri>[];
          for (final imgUri in detailImages) {
            final k = _hashKey(_normalizeCanonicalBinaryKey(imgUri));
            final bin = File('${_postersDir!.path}/$k.bin');
            if (!bin.existsSync() || bin.lengthSync() <= 0) {
              missingImgs.add(imgUri);
            }
          }
          if (missingImgs.isNotEmpty && !isAborted()) {
            await Future.wait(missingImgs.map(
              (u) => _syncSingleBinaryAsset(host, u, forceRefresh: false, timeoutMs: 3000),
            ));
          }
          return true;
        }
        return false;
      }

      if (itemsToSync.isNotEmpty && !isAborted()) {
        int cursor = 0;
        const int maxWorkers = 28;
        final int workerCount = itemsToSync.length < maxWorkers ? itemsToSync.length : maxWorkers;

        await Future.wait(List.generate(workerCount, (_) async {
          while (!isAborted()) {
            final idx = cursor++;
            if (idx >= itemsToSync.length) break;

            final item = itemsToSync[idx];
            bool ok = false;
            try {
              ok = await syncOneItem(item).timeout(const Duration(seconds: 7), onTimeout: () => false);
            } catch (_) {
              ok = false;
            }

            if (ok) {
              consecutiveErrors = 0;
              _syncDoneCount++;
              maybeReportProgress(devId);
            } else {
              failedItems.add(item);
              consecutiveErrors++;
              if (consecutiveErrors >= 35) {
                // Genuine network drop: reset socket pool and check health once
                _resetSyncHttpClient();
                final stillUp = await _pingHost(host, connectTimeoutMs: 1200, totalTimeoutMs: 1600);
                if (!stillUp) {
                  _markOfflineNow();
                  break;
                }
                consecutiveErrors = 0;
              }
            }
          }
        }));
      }

      // 4. Quick automatic retry pass for any items that failed transiently
      if (failedItems.isNotEmpty && !isAborted()) {
        _resetSyncHttpClient();
        int rCursor = 0;
        final int rWorkers = failedItems.length < 16 ? failedItems.length : 16;
        await Future.wait(List.generate(rWorkers, (_) async {
          while (!isAborted()) {
            final idx = rCursor++;
            if (idx >= failedItems.length) break;
            try {
              final ok = await syncOneItem(failedItems[idx])
                  .timeout(const Duration(seconds: 7), onTimeout: () => false);
              if (ok) {
                _syncDoneCount++;
                maybeReportProgress(devId);
              }
            } catch (_) {}
          }
        }));
      }

      // 5. Fast check for missing/updated posters on existing cached items (24-worker pool)
      if (existingItemsForPosterCheck.isNotEmpty && !isAborted()) {
        int eCursor = 0;
        final int eWorkers =
            existingItemsForPosterCheck.length < 24 ? existingItemsForPosterCheck.length : 24;
        await Future.wait(List.generate(eWorkers, (_) async {
          while (!isAborted()) {
            final idx = eCursor++;
            if (idx >= existingItemsForPosterCheck.length) break;
            final item = existingItemsForPosterCheck[idx];
            final rel = item['relative_path'].toString();
            final mod = item['modified_time'];
            final rawPoster = (item['poster'] ?? '').toString().trim();
            final poster = rawPoster.isNotEmpty ? rawPoster : '$rel/folder.jpg';
            if (poster.isNotEmpty) {
              final posterQuery = 'path=${Uri.encodeComponent(poster)}${mod != null ? '&v=$mod' : ''}';
              final posterUri = Uri.parse('http://$host:1000/api/poster?$posterQuery');
              await _syncSingleBinaryAsset(host, posterUri, forceRefresh: false, timeoutMs: 2500);
            }
          }
        }));
      }

      if (_syncGeneration == myGen) {
        await manifestFile.writeAsString(jsonEncode(manifest));
        await _saveThumbMap();
        await buildPosterIndex();
        await _enforceCacheSizeLimit();
      }
    } catch (e) {
      debugPrint('[OfflineCache] Sync error: $e');
    } finally {
      if (_syncGeneration == myGen) {
        _isSyncing = false;
        if (reportedCacheSync) {
          unawaited(_reportCacheProgress(
            host,
            activeDevId,
            done: _syncDoneCount,
            total: _syncTotalCount,
            syncing: false,
          ));
        }
      }
    }
  }

  Future<void> _reportCacheProgress(
    String host,
    String devId, {
    required int done,
    required int total,
    required bool syncing,
  }) async {
    try {
      final int cacheBytes = syncing ? 0 : await getCacheSizeBytes();
      final double cacheMb = double.parse((cacheBytes / (1024 * 1024)).toStringAsFixed(1));
      final client = _getSyncHttpClient();
      final req = await client
          .postUrl(Uri.parse('http://$host:1000/api/user/cache_progress'))
          .timeout(const Duration(milliseconds: 1200));
      req.headers.set('Connection', 'keep-alive');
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
      await resp.drain().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
  }

  Future<String?> _prefetchTextPath(
    String host,
    String pathWithQuery,
    String devId, {
    int cacheDone = 0,
    int cacheTotal = 0,
    int timeoutMs = 4500,
  }) async {
    try {
      final parsed = Uri.parse('http://$host:1000$pathWithQuery');
      final cacheKey = _hashKey(_normalizeRouteKey(parsed));
      final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');

      final fetchQuery = Map<String, String>.from(parsed.queryParameters);
      if (devId.isNotEmpty) fetchQuery['device_id'] = devId;
      final fetchUri = parsed.replace(queryParameters: fetchQuery.isEmpty ? null : fetchQuery);

      final client = _getSyncHttpClient();
      final req = await client.getUrl(fetchUri).timeout(Duration(milliseconds: timeoutMs));
      req.headers.set('Connection', 'keep-alive');
      req.headers.set('X-DP-Cache-Sync', '1');
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      if (cacheTotal > 0) {
        req.headers.set('X-DP-Cache-Done', '$cacheDone');
        req.headers.set('X-DP-Cache-Total', '$cacheTotal');
      }
      final resp = await req.close().timeout(Duration(milliseconds: timeoutMs));
      if (resp.statusCode == 200) {
        final bytes = await _readAllBytes(resp).timeout(Duration(milliseconds: timeoutMs));
        final bodyStr = utf8.decode(bytes, allowMalformed: true);
        final ct = resp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';
        await _savePageCache(cacheFile, ct, bodyStr);
        return bodyStr;
      }
      await resp.drain().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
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
    int timeoutMs = 3000,
  }) async {
    try {
      final client = _getSyncHttpClient();
      final targetUri =
          Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
      final req = await client.getUrl(targetUri).timeout(Duration(milliseconds: timeoutMs));
      req.headers.set('Connection', 'keep-alive');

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
        await resp.drain().timeout(const Duration(milliseconds: 800));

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
        final bytes = await _readAllBytes(resp).timeout(Duration(milliseconds: timeoutMs));
        if (bytes.isNotEmpty) {
          final mime = resp.headers.contentType?.toString() ?? 'image/jpeg';
          final metaObj = {
            'mime': mime,
            'v': uri.queryParameters['v'] ?? '',
            'last_modified': resp.headers.value('last-modified') ?? '',
            'etag': resp.headers.value('etag') ?? '',
          };
          await saveToFile.writeAsBytes(bytes);
          await metaFile.writeAsString(jsonEncode(metaObj));
        }
        return bytes;
      }
      await resp.drain().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
    return null;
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

  // ==================== 🧹 FAST OFFLINE CACHE SIZE & INSTANT CLEAR ====================

  Future<int> getCacheSizeBytes() async {
    int total = 0;
    try {
      final root = _cacheRoot ?? Directory('$_hiddenSystemDir/.cache');
      if (!await root.exists()) return 0;
      await for (final entity in root.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          if (entity.path.contains('_trash_')) continue;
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

  Future<void> _deleteDirectoryFast(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      final List<Future<void>> ops = [];
      await for (final entity in dir.list(followLinks: false)) {
        ops.add(entity.delete(recursive: true).catchError((_) => entity));
        if (ops.length >= 64) {
          await Future.wait(ops);
          ops.clear();
        }
      }
      if (ops.isNotEmpty) {
        await Future.wait(ops);
      }
      await dir.delete(recursive: true).catchError((_) => dir);
    } catch (_) {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Clears offline cache instantaneously (~10ms) by aborting any running sync,
  /// renaming posters/pages folders aside, recreating empty directories, and
  /// IMMEDIATELY launching full-speed priority sync with zero delay.
  Future<bool> clearOfflineCache({bool resyncAfter = true}) async {
    _syncGeneration++;
    _isSyncing = false;
    _resetSyncHttpClient();
    _thumbMap.clear();
    _copiedPathPosterMap.clear();
    _manifestPosterEntries.clear();
    _resolvedPosterCache.clear();
    _posterIndexLoaded = false;
    _syncDoneCount = 0;
    _syncTotalCount = 0;
    posterIndexVersion.value++;

    try {
      final root = _cacheRoot ?? Directory('$_hiddenSystemDir/.cache');
      final posters = _postersDir ?? Directory('${root.path}/posters');
      final pages = _pagesDir ?? Directory('${root.path}/pages');
      final stamp = DateTime.now().microsecondsSinceEpoch;

      final List<Directory> trashDirs = [];
      for (final dir in [posters, pages]) {
        try {
          if (await dir.exists()) {
            final trash = Directory('${dir.path}_trash_$stamp');
            await dir.rename(trash.path);
            trashDirs.add(trash);
          }
          await dir.create(recursive: true);
        } catch (_) {
          await _deleteDirectoryFast(dir);
          await dir.create(recursive: true);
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

      // Start turbo re-sync IMMEDIATELY (0ms delay) before background trash cleanup
      if (resyncAfter) {
        if (_isOnline && _activeUpstreamHost != null) {
          unawaited(syncCatalogInBackground(_activeUpstreamHost!, forceRestart: true));
        } else {
          unawaited(checkConnectivityAndSync(forceSync: true));
        }
      } else if (_isOnline && _activeUpstreamHost != null) {
        final host = _activeUpstreamHost!;
        unawaited(() async {
          try {
            final prefs = await SharedPreferences.getInstance();
            final devId = prefs.getString('device_id') ?? '';
            await _reportCacheProgress(host, devId, done: 0, total: 0, syncing: false);
          } catch (_) {}
        }());
      }

      // Clean up renamed trash directories in background without starving initial sync I/O
      if (trashDirs.isNotEmpty) {
        unawaited(Future.delayed(const Duration(seconds: 2), () async {
          await Future.wait(trashDirs.map(_deleteDirectoryFast));
        }));
      }

      return true;
    } catch (e) {
      debugPrint('[OfflineCache] Clear cache error: $e');
      return false;
    }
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
