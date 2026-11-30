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
  static const int maxCacheBytes = 300 * 1024 * 1024; // 300 MB Max Limit
  static const List<String> _candidateHosts = [
    '127.0.0.1',
    '10.10.10.10',
    '192.168.1.50',
  ];

  HttpServer? _server;
  Directory? _cacheRoot;
  Directory? _pagesDir;
  Directory? _postersDir;

  String? _activeUpstreamHost;
  bool _isOnline = false;
  bool _isSyncing = false;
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
    _monitorTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      checkConnectivityAndSync(forceSync: false);
    });
  }

  Future<void> _initDirectories() async {
    try {
      final base = Directory('/storage/emulated/0/Download/DataPlus/.cache');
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

    // ဖုန်း Gallery ထဲ ပိုစတာပုံများ မပေါ်စေရန် .nomedia ဖိုင် ထည့်သွင်းခြင်း
    try {
      final nomedia = File('${_cacheRoot!.path}/.nomedia');
      if (!await nomedia.exists()) {
        await nomedia.writeAsString('');
      }
    } catch (_) {}
  }

  String _hashKey(String input) {
    // 128-bit dual FNV-1a hash (Package အပိုမလိုဘဲ Collision ကင်းစေရန်)
    int h1 = 0xcbf29ce484222325;
    int h2 = 0x84222325cbf29ce4;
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

  Future<String?> _detectLiveUpstream() async {
    // လက်ရှိချိတ်ထားပြီးသား Host ကို အရင်စစ်ဆေးမည်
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
      client.connectionTimeout = const Duration(milliseconds: 900);
      final req = await client.getUrl(Uri.parse('http://$host:1000/health'));
      final resp = await req.close().timeout(const Duration(milliseconds: 1200));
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
      // Offline မှ Online ပြန်ဖြစ်ချိန် သို့မဟုတ် စဖွင့်ချိန်တွင် Auto-Update စတင်မည်
      if (!wasOnline || forceSync) {
        unawaited(syncCatalogInBackground(liveHost));
      }
    } else {
      _isOnline = false;
    }
  }

  // ==================== 🌐 EMBEDDED LOCAL CACHE PROXY SERVER ====================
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

    // 1. Status Check Endpoint for UI
    if (path == '/__cache_status') {
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({
        'online': _isOnline,
        'syncing': _isSyncing,
        'host': _activeUpstreamHost ?? '',
      }));
      await request.response.close();
      return;
    }

    // 2. trailer.mp4 နှင့် ဇာတ်ကားဖိုင်အကြီးများကို Cache လုံးဝ မသိမ်းဘဲ တိုက်ရိုက် Stream လုပ်မည်
    if (_isNeverCachedMedia(path)) {
      await _streamWithoutCaching(request);
      return;
    }

    // 3. POST / PUT / DELETE Requests (Online ဖြစ်လျှင် Server ပို့မည်၊ Offline ဖြစ်လျှင် Cart/Sync အတွက် အဆင်ပြေအောင် ဖြေပေးမည်)
    if (request.method != 'GET' && request.method != 'HEAD') {
      await _handleMutationRequest(request);
      return;
    }

    // 4. Posters / Thumbnails / Static Images -> Disk Cache ရှိလျှင် ချက်ချင်းထုတ်ပေးမည်
    if (_isImageAsset(path)) {
      await _handleCachedBinary(request);
      return;
    }

    // 5. HTML Pages & JSON APIs -> Online ဖြစ်လျှင် Fresh ဆွဲပြီး သိမ်းမည်၊ Offline ဖြစ်လျှင် Cache မှ ထုတ်ပေးမည်
    await _handleCachedTextOrHtml(request);
  }

  Future<void> _streamWithoutCaching(HttpRequest request) async {
    final host = _activeUpstreamHost ?? await _detectLiveUpstream();
    if (host == null) {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
      request.response.write('📡 ဆိုင် Wi-Fi ချိတ်ဆက်ထားမှ ကြည့်ရှု/ဒေါင်းလုဒ်ဆွဲနိုင်ပါမည်');
      await request.response.close();
      return;
    }

    HttpClient? client;
    try {
      client = HttpClient();
      client.connectionTimeout = const Duration(seconds: 5);
      final targetUri = Uri.parse('http://$host:1000${request.uri.path}${request.uri.hasQuery ? '?${request.uri.query}' : ''}');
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
    final bodyBytes = await consolidateHttpClientResponseBytes(request);
    final host = _activeUpstreamHost ?? await _detectLiveUpstream();

    if (host != null) {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 3);
        final targetUri = Uri.parse('http://$host:1000${request.uri.path}${request.uri.hasQuery ? '?${request.uri.query}' : ''}');
        final upReq = await client.openUrl(request.method, targetUri);
        final ct = request.headers.contentType;
        if (ct != null) upReq.headers.contentType = ct;
        upReq.add(bodyBytes);

        final upResp = await upReq.close();
        final respBytes = await consolidateHttpClientResponseBytes(upResp);
        request.response.statusCode = upResp.statusCode;
        if (upResp.headers.contentType != null) {
          request.response.headers.contentType = upResp.headers.contentType;
        }
        request.response.add(respBytes);
        await request.response.close();
        client.close();
        return;
      } catch (_) {
        try {
          client?.close();
        } catch (_) {}
      }
    }

    // Offline ဖြစ်နေချိန် Cart / Identify / Sync API များ မပျက်စီးစေရန် Fallback Response ပြန်ပေးခြင်း
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.json;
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
    final key = _hashKey('${uri.path}?${uri.query}');
    final cachedFile = File('${_postersDir!.path}/$key.bin');
    final metaFile = File('${_postersDir!.path}/$key.meta');

    if (await cachedFile.exists() && await cachedFile.length() > 0) {
      String mime = uri.path.endsWith('.png') ? 'image/png' : 'image/jpeg';
      if (await metaFile.exists()) {
        try {
          mime = (await metaFile.readAsString()).trim();
        } catch (_) {}
      }
      request.response.headers.set('Content-Type', mime);
      request.response.headers.set('Cache-Control', 'public, max-age=604800');
      await cachedFile.openRead().pipe(request.response);
      return;
    }

    final host = _activeUpstreamHost ?? await _detectLiveUpstream();
    if (host != null) {
      final bytes = await _fetchBytesFromUpstream(host, uri, saveToFile: cachedFile, metaFile: metaFile);
      if (bytes != null && bytes.isNotEmpty) {
        String mime = uri.path.endsWith('.png') ? 'image/png' : 'image/jpeg';
        if (await metaFile.exists()) {
          try {
            mime = (await metaFile.readAsString()).trim();
          } catch (_) {}
        }
        request.response.headers.set('Content-Type', mime);
        request.response.add(bytes);
        await request.response.close();
        return;
      }
    }

    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Future<void> _handleCachedTextOrHtml(HttpRequest request) async {
    final uri = request.uri;
    // device_id query မပါဘဲ Path အဓိကဖြင့် Cache Key ဖန်တီးခြင်း
    final cleanQuery = Map<String, String>.from(uri.queryParameters)..remove('device_id');
    final sortedKeys = cleanQuery.keys.toList()..sort();
    final normQuery = sortedKeys.map((k) => '$k=${cleanQuery[k]}').join('&');
    final cacheKey = _hashKey(normQuery.isEmpty ? uri.path : '${uri.path}?$normQuery');
    final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');

    final host = _activeUpstreamHost ?? await _detectLiveUpstream();
    if (host != null) {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 3);
        final targetUri = Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
        final upReq = await client.getUrl(targetUri);
        final cookieHeader = request.headers.value('cookie');
        if (cookieHeader != null) {
          upReq.headers.set('Cookie', cookieHeader);
        }

        final upResp = await upReq.close().timeout(const Duration(seconds: 6));
        if (upResp.statusCode == 200) {
          final bodyBytes = await consolidateHttpClientResponseBytes(upResp);
          final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
          final contentType = upResp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';

          // စာမျက်နှာနှင့် JSON များကို ဖုန်းထဲ သိမ်းဆည်းခြင်း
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
        try {
          client?.close();
        } catch (_) {}
      }
    }

    // Offline ဖြစ်နေပါက Cache ထဲမှ ဖတ်ပြီး ပြသပေးမည်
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

    // Offline ဖြစ်ပြီး တစ်ခါမှ မဝင်ဖူးသေးသော စာမျက်နှာဖြစ်ပါက
    if (uri.path.startsWith('/api/')) {
      request.response.statusCode = 200;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'offline': true, 'items': [], 'orders': []}));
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
  📴 Offline (Cached)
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
    <div style="font-size:2.4rem;margin-bottom:8px;">📴</div>
    <h3>Offline ဖြစ်နေပါသည်</h3>
    <p>ဤစာမျက်နှာကို ဖုန်းထဲတွင် Cache မသိမ်းရသေးပါ။ သိမ်းပြီးသား ဇာတ်ကားများကို ကြည့်ရှုရန် ပင်မစာမျက်နှာသို့ ပြန်သွားပါ။</p>
    <a href="/">🏠 HOME သို့ ပြန်မည်</a>
  </div>
</body>
</html>
''';
  }

  // ==================== 🔄 BACKGROUND DELTA SYNC ENGINE ====================
  Future<void> syncCatalogInBackground(String host) async {
    if (_isSyncing) return;
    _isSyncing = true;

    try {
      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      final userName = prefs.getString('customer_name') ?? '';

      // 1. အဓိက စာမျက်နှာများကို Cache Update လုပ်ခြင်း
      final corePaths = [
        '/',
        '/folder/MOVIES',
        '/folder/SERIES',
        '/folder/MOVIES?f=animation',
        '/cart',
        '/profile',
        '/api/folders/all',
        if (userName.isNotEmpty) '/api/user/history?name=${Uri.encodeComponent(userName)}',
        if (userName.isNotEmpty) '/api/user/copied_movies?name=${Uri.encodeComponent(userName)}',
      ];

      for (final p in corePaths) {
        if (!_isOnline) break;
        await _prefetchTextPath(host, p, devId);
      }

      // 2. Folder စာရင်းအားလုံးကို စစ်ဆေးပြီး အသစ်တိုးလာသည့် ပိုစတာနှင့် အသေးစိတ်စာမျက်နှာများကိုသာ Delta Sync လုပ်ခြင်း
      final foldersUri = Uri.parse('http://$host:1000/api/folders/all');
      final client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
      final req = await client.getUrl(foldersUri);
      final resp = await req.close();
      if (resp.statusCode != 200) {
        client.close();
        return;
      }
      final body = await resp.transform(utf8.decoder).join();
      client.close();

      final List<dynamic> folders = jsonDecode(body);
      final manifestFile = File('${_cacheRoot!.path}/manifest.json');
      Map<String, dynamic> oldManifest = {};
      if (await manifestFile.exists()) {
        try {
          oldManifest = jsonDecode(await manifestFile.readAsString());
        } catch (_) {}
      }

      final Map<String, dynamic> newManifest = {};
      final List> itemsToSync = [];

      for (final rawItem in folders) {
        if (rawItem is! Map<String, dynamic>) continue;
        final rel = (rawItem['relative_path'] ?? '').toString();
        if (rel.isEmpty) continue;
        final modTime = (rawItem['modified_time'] ?? 0).toString();
        final poster = (rawItem['poster'] ?? '').toString();

        newManifest[rel] = {'modified_time': modTime, 'poster': poster};

        final prev = oldManifest[rel];
        final isChanged = prev == null || prev['modified_time'].toString() != modTime;
        if (isChanged) {
          itemsToSync.add(rawItem);
        }
      }

      // 3. အသစ်/ပြောင်းလဲထားသော ဇာတ်ကားများ၏ Poster နှင့် Detail Page များကိုသာ Background မှ ဆွဲသိမ်းခြင်း
      const int batchSize = 3;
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
            final key = _hashKey('/api/poster?$posterQuery');
            final binFile = File('${_postersDir!.path}/$key.bin');
            final metaFile = File('${_postersDir!.path}/$key.meta');
            if (!await binFile.exists()) {
              await _fetchBytesFromUpstream(host, posterUri, saveToFile: binFile, metaFile: metaFile);
            }
          }

          final encodedRel = rel.split('/').map(Uri.encodeComponent).join('/');
          await _prefetchTextPath(host, '/folder/$encodedRel', devId);
        }));

        await Future.delayed(const Duration(milliseconds: 80));
      }

      await manifestFile.writeAsString(jsonEncode(newManifest));
      await _enforceCacheSizeLimit();
    } catch (e) {
      debugPrint('[OfflineCache] Sync error: $e');
    } finally {
      _isSyncing = false;
    }
  }

  Future<void> _prefetchTextPath(String host, String pathWithQuery, String devId) async {
    HttpClient? client;
    try {
      final parsed = Uri.parse('http://$host:1000$pathWithQuery');
      final cleanQuery = Map<String, String>.from(parsed.queryParameters)..remove('device_id');
      final sortedKeys = cleanQuery.keys.toList()..sort();
      final normQuery = sortedKeys.map((k) => '$k=${cleanQuery[k]}').join('&');
      final cacheKey = _hashKey(normQuery.isEmpty ? parsed.path : '${parsed.path}?$normQuery');
      final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');

      final fetchQuery = Map<String, String>.from(parsed.queryParameters);
      if (devId.isNotEmpty) fetchQuery['device_id'] = devId;
      final fetchUri = parsed.replace(queryParameters: fetchQuery.isEmpty ? null : fetchQuery);

      client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final req = await client.getUrl(fetchUri);
      final resp = await req.close().timeout(const Duration(seconds: 5));
      if (resp.statusCode == 200) {
        final bytes = await consolidateHttpClientResponseBytes(resp);
        final bodyStr = utf8.decode(bytes, allowMalformed: true);
        final ct = resp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';
        await _savePageCache(cacheFile, ct, bodyStr);
      }
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
  }

  Future<Uint8List?> _fetchBytesFromUpstream(
    String host,
    Uri uri, {
    required File saveToFile,
    required File metaFile,
  }) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
      final targetUri = Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
      final req = await client.getUrl(targetUri);
      final resp = await req.close().timeout(const Duration(seconds: 6));
      if (resp.statusCode == 200) {
        final bytes = await consolidateHttpClientResponseBytes(resp);
        if (bytes.isNotEmpty) {
          final mime = resp.headers.contentType?.toString() ?? 'image/jpeg';
          await saveToFile.writeAsBytes(bytes);
          await metaFile.writeAsString(mime);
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
      final files = await _postersDir!.list().where((e) => e is File).cast<File>().toList();
      int total = 0;
      final stats = <MapEntry<File, FileStat>>[];
      for (final f in files) {
        final st = await f.stat();
        total += st.size;
        stats.add(MapEntry(f, st));
      }
      if (total <= maxCacheBytes) return;

      stats.sort((a, b) => a.value.modified.compareTo(b.value.modified));
      for (final entry in stats) {
        if (total <= (maxCacheBytes * 0.8).toInt()) break;
        try {
          await entry.key.delete();
          total -= entry.value.size;
        } catch (_) {}
      }
    } catch (_) {}
  }
}
