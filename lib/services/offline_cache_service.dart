import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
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

  HttpServer? _server;
  Directory? _cacheRoot;
  Directory? _pagesDir;
  Directory? _postersDir;

  String? _activeUpstreamHost;
  bool _isOnline = false;
  bool _isSyncing = false;
  int _syncDoneCount = 0;
  int _syncTotalCount = 0;
  Timer? _monitorTimer;

  bool get isOnline => _isOnline;
  bool get isSyncing => _isSyncing;
  String? get activeUpstreamHost => _activeUpstreamHost;
  String get localBaseUrl => 'http://127.0.0.1:$localProxyPort';

  Future<void> init() async {
    if (_server != null) return;

    await _initDirectories();
    await _startLocalProxyServer();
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
      final cleanP = pVal.startsWith('/') ? pVal.substring(1) : pVal;
      return '$decodedPath?path=${cleanP.toLowerCase()}';
    }
    return decodedPath;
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
    final int sPrice = (sc >= 40) ? (sc * 100) : ((sc ~/ 10) * 1200 + (sc % 10) * 150);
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

  // ==================== CONNECTIVITY & UPSTREAM ====================
  Future<String?> _detectLiveUpstream() async {
    if (_activeUpstreamHost != null) {
      if (await _pingHost(_activeUpstreamHost!)) {
        return _activeUpstreamHost;
      }
    }
    for (final host in _candidateHosts) {
      if (await _pingHost(host)) {
        return host;
      }
    }
    return null;
  }

  Future<bool> _pingHost(String host) async {
    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(milliseconds: 750);
      final req = await client.getUrl(Uri.parse('http://$host:1000/health'));
      final resp = await req.close().timeout(const Duration(milliseconds: 1000));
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
        lower.startsWith('/static/');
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
    final key = _hashKey(_normalizeBinaryKey(uri));
    final cachedFile = File('${_postersDir!.path}/$key.bin');
    final metaFile = File('${_postersDir!.path}/$key.meta');
    final defaultMime = uri.path.toLowerCase().endsWith('.png') ? 'image/png' : 'image/jpeg';

    final bool hasLocalCache = await cachedFile.exists() && await cachedFile.length() > 0;
    Map<String, String> meta = {'mime': defaultMime, 'v': '', 'last_modified': '', 'etag': ''};
    if (await metaFile.exists()) {
      try {
        meta = _parseBinaryMeta(await metaFile.readAsString(), defaultMime);
      } catch (_) {}
    }

    final host = _isOnline ? _activeUpstreamHost : null;

    // 1. Offline ဖြစ်နေပါက Disk Cache ထဲမှ ချက်ချင်း ထုတ်ပေးမည်
    if (host == null) {
      if (hasLocalCache) {
        request.response.headers.set('Content-Type', meta['mime'] ?? defaultMime);
        request.response.headers.set('Cache-Control', 'public, max-age=604800');
        await cachedFile.openRead().pipe(request.response);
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
      ifModifiedSince: (hasLocalCache && !versionChanged) ? meta['last_modified'] : null,
      ifNoneMatch: (hasLocalCache && !versionChanged) ? meta['etag'] : null,
      existingFile: hasLocalCache ? cachedFile : null,
      existingMeta: meta,
      timeoutMs: hasLocalCache ? 1800 : 5000,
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

    if (hasLocalCache) {
      request.response.headers.set('Content-Type', meta['mime'] ?? defaultMime);
      await cachedFile.openRead().pipe(request.response);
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
    final key = _hashKey(_normalizeBinaryKey(assetUri));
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
    if (_isSyncing) return;
    _isSyncing = true;
    _syncDoneCount = 0;
    _syncTotalCount = 0;

    try {
      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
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
        if (!_isOnline) break;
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
        if (!_isOnline) break;
        final sUri = Uri.parse('http://$host:1000$staticPath');
        await _syncSingleBinaryAsset(host, sUri, forceRefresh: false);
      }

      final homeHtml = (cachedHtmlMap['/'] ?? '').toString();
      if (homeHtml.isNotEmpty) {
        final homePosterMatches = RegExp(r'/api/poster\?path=([^"\s]+)').allMatches(homeHtml);
        for (final m in homePosterMatches) {
          if (!_isOnline) break;
          final rawQ = _unescapeHtmlAttr(m.group(1) ?? '');
          if (rawQ.isEmpty) continue;
          final pUri = Uri.parse('http://$host:1000/api/poster?path=$rawQ');
          await _syncSingleBinaryAsset(host, pUri, forceRefresh: false);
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
              final poster = (rawItem['poster'] ?? '$rel/folder.jpg').toString();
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

      // 1. အသစ်တိုးလာသော / ပြောင်းလဲထားသော ဇာတ်ကားများ၏ Poster နှင့် စာမျက်နှာများကို ဆွဲသိမ်းခြင်း
      const int batchSize = 5;
      for (int i = 0; i < itemsToSync.length; i += batchSize) {
        if (!_isOnline) break;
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
          final detailHtml = await _prefetchTextPath(host, '/folder/$encodedRel', devId);

          if (detailHtml != null && detailHtml.isNotEmpty) {
            manifest[rel] = {'modified_time': mod.toString(), 'poster': poster};

            final thumbMatches = RegExp(r'/api/thumbnail\?path=([^"&\s]+)').allMatches(detailHtml);
            for (final m in thumbMatches) {
              final rawThumbParam = _unescapeHtmlAttr(m.group(1) ?? '');
              if (rawThumbParam.isEmpty) continue;
              final thumbUri = Uri.parse('http://$host:1000/api/thumbnail?path=$rawThumbParam');
              await _syncSingleBinaryAsset(host, thumbUri, forceRefresh: false);
            }
          }
          _syncDoneCount++;
        }));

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
        if (!_isOnline) break;
        final end = (i + checkBatchSize < existingItemsForPosterCheck.length)
            ? i + checkBatchSize
            : existingItemsForPosterCheck.length;
        final batch = existingItemsForPosterCheck.sublist(i, end);

        await Future.wait(batch.map((item) async {
          final mod = item['modified_time'];
          final poster = (item['poster'] ?? '').toString();
          if (poster.isNotEmpty) {
            final posterQuery = 'path=${Uri.encodeComponent(poster)}${mod != null ? '&v=$mod' : ''}';
            final posterUri = Uri.parse('http://$host:1000/api/poster?$posterQuery');
            await _syncSingleBinaryAsset(host, posterUri, forceRefresh: false);
          }
        }));

        await Future.delayed(const Duration(milliseconds: 25));
      }

      await manifestFile.writeAsString(jsonEncode(manifest));
      await _enforceCacheSizeLimit();
    } catch (e) {
      debugPrint('[OfflineCache] Sync error: $e');
    } finally {
      _isSyncing = false;
    }
  }

  Future<String?> _prefetchTextPath(String host, String pathWithQuery, String devId) async {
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
        final bytes = await _readAllBytes(resp);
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
        client.close();
        return bytes;
      }
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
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
    } catch (_) {}
  }
}
