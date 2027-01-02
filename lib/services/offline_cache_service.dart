import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show FileImage, PaintingBinding;
import 'package:flutter/services.dart';
import 'package:crypto/crypto.dart' as crypto;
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
  final ValueNotifier<int> catalogSyncCompletedVersion = ValueNotifier<int>(0);
  final ValueNotifier<CacheSyncUiState> syncUiNotifier =
      ValueNotifier<CacheSyncUiState>(const CacheSyncUiState.idle());
  final ValueNotifier<VpsCacheUpdateState> vpsUpdateNotifier =
      ValueNotifier<VpsCacheUpdateState>(const VpsCacheUpdateState.idle());
  final ValueNotifier<VpsApkUpdateInfo?> vpsApkUpdateNotifier =
      ValueNotifier<VpsApkUpdateInfo?>(null);
  final ValueNotifier<int> directApkDownloadTrigger = ValueNotifier<int>(0);

  // ☁️ VPS FileBrowser Catalog Update defaults (dynamically synced from Shop PC /api/cache/pack/info)
  static const String _defaultVpsPackUrl = 'https://files.data-plus.win/api/public/dl/0lQqkRqk';
  static const String _defaultVpsMetaUrl = 'https://files.data-plus.win/api/public/dl/IO2-u9yN';
  static const String _defaultVpsApkUrl = 'https://files.data-plus.win/api/public/dl/bNCe-eNT';
  static const String _prefVpsPackUrl = 'dp_vps_pack_url';
  static const String _prefVpsMetaUrl = 'dp_vps_meta_url';
  static const String _prefVpsApkUrl = 'dp_vps_apk_url';
  static const String _prefInstalledPackVersion = 'dp_installed_pack_version';
  static const String _prefInstalledPackSize = 'dp_installed_pack_size';
  static const String _prefInstalledPackSha256 = 'dp_installed_pack_sha256';
  static const String _prefInstalledPackItems = 'dp_installed_pack_item_count';
  static const String _prefDismissedVpsVersion = 'dp_dismissed_vps_version';
  static const String _prefVpsAutoResumeVersion = 'dp_vps_auto_resume_version';
  static const String _prefVpsUserPausedVersion = 'dp_vps_user_paused_version';
  static const Duration _vpsCheckInterval = Duration(minutes: 5);

  HttpServer? _server;
  bool _posterIndexLoaded = false;
  bool _isBuildingPosterIndex = false;
  final Map<String, String> _thumbMap = {};
  final Map<String, String> _copiedPathPosterMap = {};
  final List<_ManifestPosterEntry> _manifestPosterEntries = [];
  final Map<String, File?> _resolvedPosterCache = {};
  final Map<String, CachedFolderInfo> _resolvedFolderCache = {};
  final Map<String, String?> _resolvedReviewCache = {};
  Directory? _cacheRoot;
  Directory? _pagesDir;
  Directory? _postersDir;

  // 📦 DPK1 Single-Pack Index, Persistent RandomAccessFile & RAM Slice Cache
  RandomAccessFile? _dpkRaf;
  bool _isSwappingDpk = false;
  Future<void> _dpkReadQueue = Future<void>.value();
  final Map<String, _DpkEntry> _dpkBinaryIndex = {};
  final Map<String, _DpkEntry> _dpkPageIndex = {};
  final Map<String, String> _dpkPosterVersions = {};
  final Map<String, Map<String, String>> _dpkManifestFolders = {};
  final Map<String, String> _dpkBaseThumbMap = {};
  final Set<String> _dpkExtractingKeys = {};
  final Map<String, Uint8List> _dpkRamSliceCache = {};
  final Map<String, DateTime> _lastRouteRefreshAt = {};
  static const int _maxDpkRamSliceBytes = 48 * 1024 * 1024;
  int _dpkRamSliceBytesUsed = 0;
  int _dpkBuiltAt = 0;
  int _packSwapEpoch = 0;
  int _onlineEpoch = 0;
  String _dpkManifestVersion = '';
  String _dpkPackProfile = '';
  String _dpkTemplateSig = '';
  String _dpkDetailShellPre = '';
  String _dpkDetailShellSuf = '';

  // ☁️ VPS Update State & Resume Download Control
  String _vpsPackUrl = _defaultVpsPackUrl;
  String _vpsMetaUrl = _defaultVpsMetaUrl;
  String _vpsApkUrl = _defaultVpsApkUrl;
  DateTime _preferVpsApkUntil = DateTime.fromMillisecondsSinceEpoch(0);
  String _installedPackVersion = '';
  int _installedPackSize = 0;
  String _installedPackSha256 = '';
  int _installedPackItems = 0;
  String _dismissedVpsVersion = '';
  String _vpsAutoResumeVersion = '';
  String _vpsUserPausedVersion = '';
  bool _vpsPrefsLoaded = false;
  bool _isCheckingVps = false;
  bool _isProbingVps = false;
  bool _isDownloadingVpsPack = false;
  bool _vpsDownloadPaused = false;
  bool _vpsDownloadUserPaused = false;
  bool _vpsAutoResumePending = false;
  int _vpsDownloadGen = 0;
  final Set<HttpClient> _activeVpsClients = <HttpClient>{};
  Future<void>? _activeVpsTask;
  DateTime _lastVpsCheckAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastVpsAutoRetryAt = DateTime.fromMillisecondsSinceEpoch(0);

  String? _activeUpstreamHost;
  bool _isOnline = false;
  bool _isSyncing = false;
  bool _isDownloadingPack = false;
  int _activePackGen = 0;
  bool _needsPackRetry = false;
  DateTime _lastPackChunkAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _syncGeneration = 0;
  int _syncDoneCount = 0;
  int _syncTotalCount = 0;
  DateTime _lastCatalogSyncAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _lastKnownCacheBytes = -1;
  double _lastReportedCacheMb = -1.0;
  bool _needsFinalCacheReport = false;
  DateTime _lastCacheCheckReportAt = DateTime.fromMillisecondsSinceEpoch(0);
  Future<void>? _activeProgressPost;
  DateTime _lastUserActivity = DateTime.fromMillisecondsSinceEpoch(0);
  String _lastReportedActivitySig = '';
  DateTime _lastReportedActivityAt = DateTime.fromMillisecondsSinceEpoch(0);
  HttpClient? _sharedSyncClient;
  static const MethodChannel _networkChannel = MethodChannel('com.dataplus/storage');
  Timer? _monitorTimer;
  Timer? _wifiChangeDebounce;
  bool _isCheckingConnectivity = false;
  String _cachedDeviceId = '';
  String _handlingRemoteClearCmd = '';
  String _pendingClearAckCmd = '';

  int get cachedSizeBytes => _lastKnownCacheBytes;
  int get installedPackSizeBytes => _installedPackSize;
  int get installedPackItemCount => _installedPackItems;
  String get vpsApkUrl => _vpsApkUrl;

  void dismissBlockingOverlay() {
    final cur = syncUiNotifier.value;
    if (cur.isBlockingOverlay) {
      syncUiNotifier.value = cur.copyWith(isBlockingOverlay: false);
    }
  }

  File get _dpkFile => File('${(_cacheRoot ?? Directory('$_hiddenSystemDir/.cache')).path}/cache.dpk');

  Future<void> _closeDpkReader() async {
    try {
      await _dpkReadQueue;
    } catch (_) {}
    try {
      await _dpkRaf?.close();
    } catch (_) {}
    _dpkRaf = null;
  }

  void _putDpkRamSlice(String cacheKey, Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > 2 * 1024 * 1024) return;
    if (_dpkRamSliceCache.containsKey(cacheKey)) return;
    while (_dpkRamSliceBytesUsed + bytes.length > _maxDpkRamSliceBytes &&
        _dpkRamSliceCache.isNotEmpty) {
      final oldestKey = _dpkRamSliceCache.keys.first;
      final removed = _dpkRamSliceCache.remove(oldestKey);
      if (removed != null) {
        _dpkRamSliceBytesUsed -= removed.length;
      }
    }
    _dpkRamSliceCache[cacheKey] = bytes;
    _dpkRamSliceBytesUsed += bytes.length;
  }

  Future<Uint8List?> _readDpkSlice(_DpkEntry entry) {
    final ramKey = '${entry.kind}:${entry.key}';
    final cached = _dpkRamSliceCache[ramKey];
    if (cached != null && cached.isNotEmpty) {
      return Future<Uint8List?>.value(cached);
    }

    final completer = Completer<Uint8List?>();
    _dpkReadQueue = _dpkReadQueue.then((_) async {
      try {
        final again = _dpkRamSliceCache[ramKey];
        if (again != null && again.isNotEmpty) {
          completer.complete(again);
          return;
        }
        if (_isSwappingDpk) {
          completer.complete(null);
          return;
        }
        if (_dpkRaf == null) {
          final f = _dpkFile;
          if (!f.existsSync()) {
            completer.complete(null);
            return;
          }
          _dpkRaf = await f.open(mode: FileMode.read);
        }
        await _dpkRaf!.setPosition(entry.offset);
        final bytes = await _dpkRaf!.read(entry.length);
        if (bytes.length == entry.length) {
          Uint8List finalBytes = bytes;
          final lowMime = entry.mime.toLowerCase();
          final shouldGunzip = entry.kind == 2 ||
              entry.kind == 3 ||
              entry.kind == 4 ||
              (entry.kind == 1 &&
                  (lowMime.startsWith('text/') ||
                      lowMime.contains('javascript') ||
                      lowMime.contains('json')));
          if (shouldGunzip &&
              bytes.length >= 2 &&
              bytes[0] == 0x1F &&
              bytes[1] == 0x8B) {
            try {
              finalBytes = Uint8List.fromList(gzip.decode(bytes));
            } catch (_) {
              completer.complete(null);
              return;
            }
          }
          if (entry.kind == 4) {
            if (_dpkDetailShellPre.isEmpty || _dpkDetailShellSuf.isEmpty) {
              completer.complete(null);
              return;
            }
            try {
              final nlIdx = finalBytes.indexOf(0x0A);
              if (nlIdx <= 0) {
                completer.complete(null);
                return;
              }
              final hdrJson = jsonDecode(
                utf8.decode(Uint8List.sublistView(finalBytes, 0, nlIdx), allowMalformed: true),
              );
              if (hdrJson is! Map) {
                completer.complete(null);
                return;
              }
              final title = (hdrJson['t'] ?? '').toString();
              final mAct = hdrJson['m'] == 1 || hdrJson['m'] == true;
              final sAct = hdrJson['s'] == 1 || hdrJson['s'] == true;
              final varsScript = (hdrJson['v'] ?? '').toString();
              final bodyHtml = utf8.decode(
                Uint8List.sublistView(finalBytes, nlIdx + 1),
                allowMalformed: true,
              );
              final pre = _dpkDetailShellPre.replaceFirst('{{DP_TITLE}}', title);
              final suf = _dpkDetailShellSuf
                  .replaceFirst('{{DP_M_ACT}}', mAct ? ' active' : '')
                  .replaceFirst('{{DP_S_ACT}}', sAct ? ' active' : '')
                  .replaceFirst('{{DP_VARS}}', varsScript);
              finalBytes = Uint8List.fromList(utf8.encode('$pre$bodyHtml$suf'));
            } catch (_) {
              completer.complete(null);
              return;
            }
          }
          _putDpkRamSlice(ramKey, finalBytes);
          completer.complete(finalBytes);
        } else {
          completer.complete(null);
        }
      } catch (_) {
        try {
          await _dpkRaf?.close();
        } catch (_) {}
        _dpkRaf = null;
        completer.complete(null);
      }
    });
    return completer.future;
  }

  Future<bool> _loadDpkIndex() async {
    await _closeDpkReader();
    _dpkBinaryIndex.clear();
    _dpkPageIndex.clear();
    _dpkPosterVersions.clear();
    _dpkManifestFolders.clear();
    _dpkBaseThumbMap.clear();
    _dpkRamSliceCache.clear();
    _dpkRamSliceBytesUsed = 0;
    _dpkBuiltAt = 0;
    _packSwapEpoch++;
    _dpkManifestVersion = '';
    _dpkPackProfile = '';
    _dpkTemplateSig = '';
    _dpkDetailShellPre = '';
    _dpkDetailShellSuf = '';

    try {
      final f = _dpkFile;
      if (!await f.exists()) return false;
      final fileLen = await f.length();
      if (fileLen < 16) return false;

      final raf = await f.open(mode: FileMode.read);
      final hdr = await raf.read(16);
      if (hdr.length < 16 ||
          hdr[0] != 0x44 || // D
          hdr[1] != 0x50 || // P
          hdr[2] != 0x4B || // K
          hdr[3] != 0x31) {
        // 1
        await raf.close();
        return false;
      }

      final hdrBd = ByteData.sublistView(hdr);
      final int entryCount = hdrBd.getUint32(4, Endian.little);
      _dpkBuiltAt = hdrBd.getUint64(8, Endian.little);
      if (entryCount == 0 || entryCount > 200000) {
        await raf.close();
        return false;
      }

      final int maxIndexRead = (fileLen - 16) < (16 * 1024 * 1024)
          ? (fileLen - 16)
          : (16 * 1024 * 1024);
      final idxBytes = await raf.read(maxIndexRead);
      final idxBd = ByteData.sublistView(idxBytes);

      int pos = 0;
      _DpkEntry? manifestEntry;
      _DpkEntry? shellEntry;
      bool hasKind4Pages = false;

      for (int i = 0; i < entryCount; i++) {
        if (pos + 3 > idxBytes.length) break;
        final int kind = idxBytes[pos];
        final int keyLen = idxBd.getUint16(pos + 1, Endian.little);
        pos += 3;
        if (pos + keyLen + 2 > idxBytes.length) break;
        final String key = utf8.decode(idxBytes.sublist(pos, pos + keyLen), allowMalformed: true);
        pos += keyLen;

        final int mimeLen = idxBd.getUint16(pos, Endian.little);
        pos += 2;
        if (pos + mimeLen + 12 > idxBytes.length) break;
        final String mime = utf8.decode(idxBytes.sublist(pos, pos + mimeLen), allowMalformed: true);
        pos += mimeLen;

        final int dataOffset = idxBd.getUint64(pos, Endian.little);
        final int dataLength = idxBd.getUint32(pos + 8, Endian.little);
        pos += 12;

        if (dataOffset + dataLength > fileLen) continue;

        final entry = _DpkEntry(
          kind: kind,
          key: key,
          mime: mime,
          offset: dataOffset,
          length: dataLength,
        );

        if (kind == 1) {
          _dpkBinaryIndex[key] = entry;
        } else if (kind == 2 || kind == 4) {
          _dpkPageIndex[key] = entry;
          if (kind == 4) hasKind4Pages = true;
        } else if (kind == 3 && key == '__manifest__') {
          manifestEntry = entry;
        } else if (kind == 3 && key == '__detail_shell__') {
          shellEntry = entry;
        }
      }

      _dpkRaf = raf;

      if (shellEntry != null) {
        final sBytes = await _readDpkSlice(shellEntry);
        if (sBytes != null && sBytes.isNotEmpty) {
          try {
            final parsedShell = jsonDecode(utf8.decode(sBytes, allowMalformed: true));
            if (parsedShell is Map) {
              _dpkDetailShellPre = (parsedShell['pre'] ?? '').toString();
              _dpkDetailShellSuf = (parsedShell['suf'] ?? '').toString();
            }
          } catch (_) {}
        }
      }
      if (hasKind4Pages && (_dpkDetailShellPre.isEmpty || _dpkDetailShellSuf.isEmpty)) {
        _dpkPageIndex.removeWhere((_, e) => e.kind == 4);
      }

      if (manifestEntry != null) {
        final mBytes = await _readDpkSlice(manifestEntry);
        if (mBytes != null && mBytes.isNotEmpty) {
          try {
            final parsed = jsonDecode(utf8.decode(mBytes, allowMalformed: true));
            if (parsed is Map) {
              final mVer = (parsed['version'] ?? '').toString().trim();
              if (mVer.isNotEmpty) {
                _dpkManifestVersion = mVer;
              }
              final mProf = (parsed['pack_profile'] ?? '').toString().trim();
              if (mProf.isNotEmpty) {
                _dpkPackProfile = mProf;
              }
              final mTpl = (parsed['template_sig'] ?? '').toString().trim();
              if (mTpl.isNotEmpty) {
                _dpkTemplateSig = mTpl;
              }
              final foldersRaw = parsed['folders'];
              if (foldersRaw is Map) {
                foldersRaw.forEach((relKey, val) {
                  if (val is Map) {
                    final relStr = relKey.toString();
                    final posterPath = (val['poster'] ?? '$relStr/folder.jpg').toString();
                    final modStr = _normTs((val['modified_time'] ?? val['poster_v'] ?? '').toString());
                    final posterV = _normTs((val['poster_v'] ?? modStr).toString());
                    final cKey = _normalizeCanonicalBinaryKey(
                      Uri(path: '/api/poster', queryParameters: {'path': posterPath}),
                    );
                    if (posterV.isNotEmpty) {
                      _dpkPosterVersions[cKey] = posterV;
                    }
                    _dpkManifestFolders[relStr] = {
                      'modified_time': modStr,
                      'poster': posterPath,
                    };
                  }
                });
              }
              if (_dpkManifestFolders.isNotEmpty && _cacheRoot != null) {
                await _compactDiskManifestFile();
              }
              final thumbsRaw = parsed['thumb_map'];
              if (thumbsRaw is Map) {
                thumbsRaw.forEach((k, v) {
                  final ks = k.toString().trim().toLowerCase();
                  final vs = v.toString().trim();
                  if (ks.isNotEmpty && vs.isNotEmpty) {
                    _dpkBaseThumbMap[ks] = vs;
                    _thumbMap[ks] = vs;
                  }
                });
                await _compactDiskThumbMapFile();
              }
            }
          } catch (_) {}
        }
      }

      // Eagerly materialize dedicated Watch-tab banners so "ကြည့်မည်" shows them at 0ms offline
      if (_postersDir != null) {
        for (final wp in const ['/static/watch_movies.jpg', '/static/watch_series.jpg']) {
          final entry = _dpkBinaryIndex[wp];
          if (entry != null) {
            final key = _hashKey(wp);
            final outFile = File('${_postersDir!.path}/$key.bin');
            bool needExtract = true;
            if (await outFile.exists()) {
              try {
                if (await outFile.length() > 0) needExtract = false;
              } catch (_) {}
            }
            if (needExtract) {
              try {
                final b = await _readDpkSlice(entry);
                if (b != null && b.isNotEmpty) {
                  await outFile.writeAsBytes(b);
                }
              } catch (_) {}
            }
          }
        }
      }

      return _dpkBinaryIndex.isNotEmpty || _dpkPageIndex.isNotEmpty;
    } catch (e) {
      debugPrint('[OfflineCache] _loadDpkIndex error: $e');
      return false;
    }
  }

  _DpkEntry? _findDpkBinaryEntry(Uri uri, {String? referer}) {
    if (_dpkBinaryIndex.isEmpty) return null;

    final canonKey = _normalizeCanonicalBinaryKey(uri);
    final direct = _dpkBinaryIndex[canonKey];
    if (direct != null) return direct;

    final exactKey = _normalizeBinaryKey(uri);
    if (exactKey != canonKey && _dpkBinaryIndex.containsKey(exactKey)) {
      return _dpkBinaryIndex[exactKey];
    }

    final rawP = uri.queryParameters['path'] ?? '';
    if (rawP.isNotEmpty) {
      final canonP = _normalizeMediaRelPath(rawP);
      if (canonP.isNotEmpty) {
        final lowerEp = uri.path.toLowerCase();
        if (lowerEp.startsWith('/api/thumbnail')) {
          final hit = _dpkBinaryIndex['/api/poster?path=$canonP'];
          if (hit != null) return hit;
        } else if (lowerEp.startsWith('/api/poster')) {
          final hit = _dpkBinaryIndex['/api/thumbnail?path=$canonP'];
          if (hit != null) return hit;
        }

        String dir = canonP;
        if (!dir.endsWith('/folder.jpg')) {
          final lastSlash = dir.lastIndexOf('/');
          if (lastSlash > 0) {
            dir = dir.substring(0, lastSlash);
            if (dir.contains('/')) {
              final hit = _dpkBinaryIndex['/api/poster?path=$dir/folder.jpg'];
              if (hit != null) return hit;
            }
          }
        } else {
          dir = dir.substring(0, dir.length - '/folder.jpg'.length);
        }

        while (dir.contains('/')) {
          final idx = dir.lastIndexOf('/');
          if (idx <= 0) break;
          dir = dir.substring(0, idx);
          if (!dir.contains('/')) break;
          final hit = _dpkBinaryIndex['/api/poster?path=$dir/folder.jpg'];
          if (hit != null) return hit;
        }
      }
    }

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
            final hit = _dpkBinaryIndex['/api/poster?path=$canonDir/folder.jpg'];
            if (hit != null) return hit;
          }
        }
      }
    }

    return null;
  }

  HttpClient _getSyncHttpClient() {
    if (_sharedSyncClient == null) {
      _sharedSyncClient = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 1500)
        ..idleTimeout = const Duration(seconds: 15)
        ..maxConnectionsPerHost = 12;
    }
    return _sharedSyncClient!;
  }

  void _resetSyncHttpClient() {
    try {
      _sharedSyncClient?.close(force: true);
    } catch (_) {}
    _sharedSyncClient = null;
  }

  bool _etagMatchesRequest(HttpRequest request, String currentEtag) {
    final inm = request.headers.value('if-none-match');
    if (inm == null || inm.trim().isEmpty || currentEtag.isEmpty) return false;
    if (inm.trim() == '*') return true;
    final cleanTarget = _normalizeVpsEtag(currentEtag);
    for (final part in inm.split(',')) {
      if (_normalizeVpsEtag(part) == cleanTarget) return true;
    }
    return false;
  }

  Future<void> _sendNotModified(HttpRequest request, String etag) async {
    request.response.statusCode = HttpStatus.notModified;
    request.response.headers.set('Cache-Control', 'no-cache');
    request.response.headers.set('ETag', etag);
    await request.response.close();
  }

  void _clearFlutterImageCache() {
    try {
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
    } catch (_) {}
  }

  /// Yields background cache sync whenever the user is actively tapping/browsing
  /// in the WebView so movie selection and scrolling remain 100% smooth.
  Future<void> _yieldIfUserBrowsing() async {
    if (syncUiNotifier.value.isBlockingOverlay) return;
    while (_isOnline &&
        !syncUiNotifier.value.isBlockingOverlay &&
        DateTime.now().difference(_lastUserActivity) < const Duration(milliseconds: 1100)) {
      await Future.delayed(const Duration(milliseconds: 140));
    }
  }

  bool get isOnline => _isOnline;
  bool get isSyncing => _isSyncing;
  String? get activeUpstreamHost => _activeUpstreamHost;
  String get localBaseUrl => 'http://127.0.0.1:$localProxyPort';

  Future<void> init() async {
    if (_server != null) return;

    await _initDirectories();
    await _sweepStaleTrashDirs();
    await _loadVpsPrefs();
    await _loadDpkIndex();
    await buildPosterIndex();
    if (_dpkBinaryIndex.isNotEmpty || _dpkPageIndex.isNotEmpty) {
      await _pruneDuplicateDiskCacheFiles(keepUpdatedCorePages: false);
    }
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

  String _normTs(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    final asInt = int.tryParse(s);
    if (asInt != null) return asInt.toString();
    final asNum = double.tryParse(s);
    if (asNum != null && asNum.isFinite) return asNum.truncate().toString();
    return s;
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

  bool _isWatchBannerKey(String canonNorm) {
    return canonNorm == '/static/watch_movies.jpg' ||
        canonNorm == '/static/watch_series.jpg';
  }

  String _defaultMimeForPath(String path) {
    final lower = path.toLowerCase();
    if (lower.endsWith('.css')) return 'text/css; charset=utf-8';
    if (lower.endsWith('.js')) return 'application/javascript; charset=utf-8';
    if (lower.endsWith('.svg')) return 'image/svg+xml';
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.webp')) return 'image/webp';
    return 'image/jpeg';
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

    // 70MB cache.dpk ဒေါင်းနေစဉ် Wi-Fi ပြည့်နေလို့ ping တစ်ချက် fail ရုံနဲ့ Offline မချပစ်ရန်
    if (_isDownloadingPack &&
        _activeUpstreamHost != null &&
        DateTime.now().difference(_lastPackChunkAt) < const Duration(seconds: 15)) {
      return _activeUpstreamHost;
    }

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

  Future<String> _getDeviceIdFast() async {
    if (_cachedDeviceId.isNotEmpty) return _cachedDeviceId;
    try {
      final prefs = await SharedPreferences.getInstance();
      final id = (prefs.getString('device_id') ?? '').trim();
      if (id.isNotEmpty) {
        _cachedDeviceId = id;
        return id;
      }
    } catch (_) {}
    for (final path in const [
      '$_hiddenSystemDir/device_id.txt',
      '/storage/emulated/0/Download/DataPlus/device_id.txt',
      '$_hiddenSystemDir/.device_id',
    ]) {
      try {
        final f = File(path);
        if (await f.exists()) {
          final fId = (await f.readAsString()).trim();
          if (fId.isNotEmpty) {
            _cachedDeviceId = fId;
            return fId;
          }
        }
      } catch (_) {}
    }
    return '';
  }

  Future<void> _handleRemoteClearCacheHeader(String? rawCmdId) async {
    final cmdId = (rawCmdId ?? '').trim();
    if (cmdId.isEmpty || _handlingRemoteClearCmd == cmdId) return;
    _handlingRemoteClearCmd = cmdId;
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastDone = (prefs.getString('dp_last_remote_cache_clear_cmd') ?? '').trim();
      if (lastDone == cmdId) {
        _pendingClearAckCmd = cmdId;
        return;
      }
      await prefs.setString('dp_last_remote_cache_clear_cmd', cmdId);
      _pendingClearAckCmd = cmdId;
      // ဖုန်းအသစ် cache.dpk စဒေါင်းနေစဉ် remote clear ကြောင့် ထပ်မပျက်စေရန်
      if (_isDownloadingPack && !await _dpkFile.exists() && _dpkPageIndex.isEmpty) {
        return;
      }
      await clearOfflineCache(resyncAfter: true);
    } catch (_) {
    } finally {
      if (_handlingRemoteClearCmd == cmdId) {
        _handlingRemoteClearCmd = '';
      }
    }
  }

  Future<bool> _pingHost(
    String host, {
    int connectTimeoutMs = 1200,
    int totalTimeoutMs = 1600,
  }) async {
    HttpClient? client;
    try {
      final devId = await _getDeviceIdFast();
      client = HttpClient();
      client.connectionTimeout = Duration(milliseconds: connectTimeoutMs);
      final req = await client.getUrl(Uri.parse('http://$host:1000/health'));
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      if (_pendingClearAckCmd.isNotEmpty) {
        req.headers.set('X-DP-Clear-Cache-Ack', _pendingClearAckCmd);
      }
      final resp = await req.close().timeout(Duration(milliseconds: totalTimeoutMs));
      final remoteCmd = resp.headers.value('x-dp-clear-cache-cmd');
      if (resp.statusCode == 200 && _pendingClearAckCmd.isNotEmpty && (remoteCmd ?? '').isEmpty) {
        _pendingClearAckCmd = '';
      }
      await resp.drain();
      client.close();
      if (resp.statusCode == 200 && remoteCmd != null && remoteCmd.trim().isNotEmpty) {
        unawaited(_handleRemoteClearCacheHeader(remoteCmd));
      }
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
        if (_isDownloadingVpsPack) {
          pauseVpsCacheDownload(silent: true);
        }
        if (!wasOnline) {
          _onlineEpoch++;
        }
        _activeUpstreamHost = liveHost;
        _isOnline = true;
        await _flushOfflineCartToServer(liveHost);
        if (onlineNotifier.value != true) {
          onlineNotifier.value = true;
        }
        if (!wasOnline) {
          _needsFinalCacheReport = true;
          unawaited(() async {
            final devId = await _getDeviceIdFast();
            await _reportCacheProgress(
              liveHost,
              devId,
              done: _syncDoneCount,
              total: _syncTotalCount,
              syncing: false,
            );
          }());
        } else if (!_isSyncing &&
            (_needsFinalCacheReport ||
                DateTime.now().difference(_lastCacheCheckReportAt) >=
                    const Duration(seconds: 24))) {
          _lastCacheCheckReportAt = DateTime.now();
          unawaited(() async {
            final devId = await _getDeviceIdFast();
            if (devId.isEmpty) {
              _needsFinalCacheReport = true;
              return;
            }
            final int bytes = await getCacheSizeBytes();
            final double mb = double.parse((bytes / (1024 * 1024)).toStringAsFixed(1));
            if (_needsFinalCacheReport ||
                _lastReportedCacheMb < 0 ||
                (mb - _lastReportedCacheMb).abs() >= 0.5) {
              await _reportCacheProgress(
                liveHost,
                devId,
                done: _syncDoneCount,
                total: _syncTotalCount,
                syncing: false,
                precomputedBytes: bytes,
              );
            }
          }());
        }
        if (!wasOnline || forceSync || (_needsPackRetry && !_isSyncing)) {
          unawaited(syncCatalogInBackground(liveHost, forceRestart: forceSync));
        }
      } else {
        _markOfflineNow();
        if (_vpsDownloadPaused && !_vpsDownloadUserPaused) {
          // Was paused silently (e.g., temporarily on Shop LAN) — allow auto-resume offline
          _vpsDownloadPaused = false;
        }
        if (!_isDownloadingVpsPack && !_vpsDownloadUserPaused) {
          unawaited(_maybeAutoResumeVpsPack());
          unawaited(checkVpsCacheUpdate(manual: false));
        }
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
        lower.startsWith('/api/subtitle') ||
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
        lower.endsWith('.css') ||
        lower.endsWith('.js') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp');
  }

  /// Ultra-lightweight (~100 byte) non-blocking activity ping so Admin Panel
  /// immediately displays which movie/page/trailer the user is viewing even when
  /// the page was served at 0ms from local cache.dpk without hitting the server.
  Future<void> reportUserActivity(
    String path, {
    String query = '',
    String? referer,
    String? trailerMovie,
    bool force = false,
  }) async {
    final host = _isOnline ? _activeUpstreamHost : null;
    if (host == null || host.isEmpty) return;

    final sig = '$path|$query|${trailerMovie ?? ''}|${referer ?? ''}';
    final now = DateTime.now();
    if (!force &&
        sig == _lastReportedActivitySig &&
        now.difference(_lastReportedActivityAt) < const Duration(seconds: 3)) {
      return;
    }
    _lastReportedActivitySig = sig;
    _lastReportedActivityAt = now;

    try {
      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      final userName = await _getSavedUserName();

      final client = _getSyncHttpClient();
      final req = await client
          .postUrl(Uri.parse('http://$host:1000/api/user/activity'))
          .timeout(const Duration(milliseconds: 1200));
      req.headers.set('Connection', 'keep-alive');
      req.headers.contentType = ContentType.json;
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      req.add(utf8.encode(jsonEncode({
        'device_id': devId,
        'name': userName,
        'path': path,
        'query': query,
        if (referer != null && referer.isNotEmpty) 'referer': referer,
        if (trailerMovie != null && trailerMovie.isNotEmpty) 'trailer_movie': trailerMovie,
      })));
      final resp = await req.close().timeout(const Duration(milliseconds: 1200));
      await resp.drain().timeout(const Duration(milliseconds: 500));
    } catch (_) {}
  }

  Future<void> reportPageUrl(String fullUrl, {String? trailerSrc}) async {
    final uri = Uri.tryParse(fullUrl);
    if (uri == null) return;
    if (trailerSrc != null && trailerSrc.isNotEmpty) {
      final tUri = Uri.tryParse(trailerSrc);
      if (tUri != null) {
        await reportUserActivity(
          tUri.path,
          query: tUri.query,
          referer: fullUrl,
          force: true,
        );
        return;
      }
    }
    if (uri.path == '/' ||
        uri.path.startsWith('/folder/') ||
        uri.path == '/cart' ||
        uri.path == '/profile') {
      await reportUserActivity(uri.path, query: uri.query);
    }
  }

  Future<void> _handleIncomingRequest(HttpRequest request) async {
    final uri = request.uri;
    final path = uri.path;

    if (path == '/__cache_status') {
      request.response.headers.contentType = ContentType.json;
      request.response.headers.set('Cache-Control', 'no-store');
      request.response.write(jsonEncode({
        'online': _isOnline,
        'syncing': _isSyncing,
        'done': _syncDoneCount,
        'total': _syncTotalCount,
        'host': _activeUpstreamHost ?? '',
        'vps_apk_url': _vpsApkUrl,
      }));
      await request.response.close();
      return;
    }

    if (path == '/__apk_direct_download') {
      await _loadVpsPrefs();
      directApkDownloadTrigger.value++;
      request.response.headers.contentType = ContentType.json;
      request.response.headers.set('Cache-Control', 'no-store');
      request.response.write(jsonEncode({
        'ok': true,
        'native_apk_download': true,
        'vps_url': _vpsApkUrl,
      }));
      await request.response.close();
      return;
    }

    if (path == '/__apk_source') {
      await _handleApkSourceCheck(request);
      return;
    }

    if (path == '/__apk_prefer_vps') {
      await _loadVpsPrefs();
      _preferVpsApkUntil = DateTime.now().add(const Duration(seconds: 25));
      request.response.headers.contentType = ContentType.json;
      request.response.headers.set('Cache-Control', 'no-store');
      request.response.write(jsonEncode({
        'ok': true,
        'vps_proxy': true,
        'url': '/dataplus.apk',
        'vps_url': _vpsApkUrl,
      }));
      await request.response.close();
      return;
    }

    if (path == '/__vps_update_status') {
      request.response.headers.contentType = ContentType.json;
      request.response.headers.set('Cache-Control', 'no-store');
      request.response.write(jsonEncode(vpsUpdateNotifier.value.toJson()));
      await request.response.close();
      return;
    }
    if (path == '/__vps_update_start' && request.method == 'POST') {
      request.response.headers.contentType = ContentType.json;
      final started = await startVpsCacheDownload();
      request.response.write(jsonEncode({'ok': started, 'state': vpsUpdateNotifier.value.toJson()}));
      await request.response.close();
      return;
    }
    if (path == '/__vps_update_pause' && request.method == 'POST') {
      request.response.headers.contentType = ContentType.json;
      pauseVpsCacheDownload(byUser: true);
      request.response.write(jsonEncode({'ok': true, 'state': vpsUpdateNotifier.value.toJson()}));
      await request.response.close();
      return;
    }
    if (path == '/__vps_update_dismiss' && request.method == 'POST') {
      request.response.headers.contentType = ContentType.json;
      await dismissVpsCacheBanner();
      request.response.write(jsonEncode({'ok': true}));
      await request.response.close();
      return;
    }
    if (path == '/__vps_update_ack_done' && request.method == 'POST') {
      request.response.headers.contentType = ContentType.json;
      acknowledgeVpsUpdateDone();
      request.response.write(jsonEncode({'ok': true}));
      await request.response.close();
      return;
    }
    if (path == '/__vps_update_check' && request.method == 'POST') {
      request.response.headers.contentType = ContentType.json;
      await checkVpsCacheUpdate(manual: true);
      request.response.write(jsonEncode({'ok': true, 'state': vpsUpdateNotifier.value.toJson()}));
      await request.response.close();
      return;
    }

    // Mark active user interaction so background sync yields bandwidth & CPU immediately
    _lastUserActivity = DateTime.now();

    if (_isApkDownloadRequest(path)) {
      await _handleApkDownloadWithFallback(request);
      return;
    }

    if (_isNeverCachedMedia(path)) {
      await _streamWithoutCaching(request);
      return;
    }

    if (path == '/login' && request.method == 'POST') {
      await _handleOfflineLoginPost(request);
      return;
    }

    if (request.method != 'GET' && request.method != 'HEAD') {
      await _handleMutationRequest(request);
      return;
    }

    if (path == '/login') {
      await _handleLoginPage(request);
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

  bool _isApkDownloadRequest(String path) {
    final lower = path.toLowerCase();
    return lower == '/dataplus.apk' ||
        lower.endsWith('/dataplus.apk') ||
        lower.startsWith('/api/download/apk');
  }

  Future<bool> _probeRangeZeroOk(Uri uri, {int connectMs = 1500, int respMs = 2500}) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = Duration(milliseconds: connectMs);
      final req = await client.getUrl(uri);
      req.headers.set('Range', 'bytes=0-0');
      req.headers.set('Cache-Control', 'no-cache');
      final resp = await req.close().timeout(Duration(milliseconds: respMs));
      final int code = resp.statusCode;
      try {
        await resp.drain().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      client.close(force: true);
      return code == HttpStatus.ok || code == HttpStatus.partialContent;
    } catch (_) {
      try {
        client?.close(force: true);
      } catch (_) {}
      return false;
    }
  }

  Future<void> _handleApkSourceCheck(HttpRequest request) async {
    await _loadVpsPrefs();
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set('Cache-Control', 'no-store');

    final host = _isOnline ? _activeUpstreamHost : await _detectLiveUpstream();
    if (host != null && host.isNotEmpty) {
      final lanOk = await _probeRangeZeroOk(
        Uri.parse('http://$host:1000/dataplus.apk'),
        connectMs: 1200,
        respMs: 2000,
      );
      if (lanOk) {
        _preferVpsApkUntil = DateTime.fromMillisecondsSinceEpoch(0);
        request.response.write(jsonEncode({
          'source': 'lan',
          'url': '/dataplus.apk',
          'proxy_url': '/dataplus.apk',
          'vps_url': _vpsApkUrl,
        }));
        await request.response.close();
        return;
      }
    }

    if (_vpsApkUrl.isNotEmpty) {
      final vpsOk = await _probeRangeZeroOk(
        Uri.parse(_vpsApkUrl),
        connectMs: 4000,
        respMs: 6000,
      );
      if (vpsOk) {
        _preferVpsApkUntil = DateTime.now().add(const Duration(seconds: 25));
        request.response.write(jsonEncode({
          'source': 'vps',
          'url': '/dataplus.apk',
          'proxy_url': '/dataplus.apk',
          'vps_url': _vpsApkUrl,
        }));
        await request.response.close();
        return;
      }
    }

    request.response.write(jsonEncode({
      'source': 'none',
      'vps_url': _vpsApkUrl,
      'error': 'ဆိုင် Server ပိတ်ထားပြီး အင်တာနက်လိုင်းလည်း ချိတ်ဆက်မရပါ',
    }));
    await request.response.close();
  }

  Future<void> _handleApkDownloadWithFallback(HttpRequest request) async {
    await _loadVpsPrefs();
    final bool skipLan = request.uri.queryParameters['src'] == 'vps' ||
        DateTime.now().isBefore(_preferVpsApkUntil);
    final bool isHeadReq = request.method == 'HEAD';
    const String apkDisposition = "attachment; filename=\"dataplus.apk\"; filename*=UTF-8''dataplus.apk";

    // Build clean upstream query without local helper param `src`
    final cleanQ = Map<String, String>.from(request.uri.queryParameters)..remove('src');
    final cleanQueryStr = cleanQ.isEmpty
        ? ''
        : '?${cleanQ.entries.map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}').join('&')}';

    // 1. Try Shop LAN server first unless caller already verified LAN is down
    if (!skipLan) {
      final host = _isOnline ? _activeUpstreamHost : await _detectLiveUpstream();
      if (host != null && host.isNotEmpty) {
        HttpClient? client;
        bool responseCommitted = false;
        try {
          client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
          final targetUri = Uri.parse('http://$host:1000${request.uri.path}$cleanQueryStr');
          final upReq = await client.openUrl(request.method, targetUri);

          final rangeHeader = request.headers.value('range');
          if (rangeHeader != null) {
            upReq.headers.set('Range', rangeHeader);
          }
          final cookieHeader = request.headers.value('cookie');
          if (cookieHeader != null) {
            upReq.headers.set('Cookie', cookieHeader);
          }
          final devId = await _getDeviceIdFast();
          if (devId.isNotEmpty) {
            upReq.headers.set('X-DP-Device-ID', devId);
          }

          final upResp = await upReq.close().timeout(const Duration(seconds: 5));
          final int st = upResp.statusCode;
          if (st == HttpStatus.ok ||
              st == HttpStatus.partialContent ||
              st == HttpStatus.notModified ||
              st == HttpStatus.requestedRangeNotSatisfiable) {
            responseCommitted = true;
            request.response.statusCode = st;
            bool hasDisp = false;
            upResp.headers.forEach((name, values) {
              final lower = name.toLowerCase();
              if (lower != 'transfer-encoding' && lower != 'connection') {
                if (lower == 'content-disposition') hasDisp = true;
                for (final v in values) {
                  request.response.headers.add(name, v);
                }
              }
            });
            if (!hasDisp) {
              request.response.headers.set('Content-Disposition', apkDisposition);
            }
            if (isHeadReq) {
              await upResp.drain();
              await request.response.close();
            } else {
              await upResp.pipe(request.response);
            }
            client.close();
            return;
          }
          await upResp.drain().timeout(const Duration(milliseconds: 500));
          client.close();
        } catch (_) {
          try {
            client?.close(force: true);
          } catch (_) {}
          if (responseCommitted) {
            try {
              await request.response.close();
            } catch (_) {}
            return;
          }
        }
      }
    }

    // 2. Fallback to VPS share link (always GET — FileBrowser returns 404 on HEAD)
    if (_vpsApkUrl.isNotEmpty) {
      HttpClient? vClient;
      bool responseCommitted = false;
      try {
        vClient = HttpClient()
          ..connectionTimeout = const Duration(seconds: 20)
          ..idleTimeout = const Duration(seconds: 45)
          ..autoUncompress = false;
        final vReq = await vClient.getUrl(Uri.parse(_vpsApkUrl));
        vReq.headers.set('Cache-Control', 'no-cache');
        vReq.headers.set('Accept-Encoding', 'identity');
        final incomingRange = request.headers.value('range');
        if (isHeadReq) {
          vReq.headers.set('Range', 'bytes=0-0');
        } else if (incomingRange != null && incomingRange.isNotEmpty) {
          vReq.headers.set('Range', incomingRange);
        }

        final vResp = await vReq.close().timeout(const Duration(seconds: 35));
        final int vStatus = vResp.statusCode;
        if (vStatus == HttpStatus.ok ||
            vStatus == HttpStatus.partialContent ||
            vStatus == HttpStatus.requestedRangeNotSatisfiable) {
          responseCommitted = true;
          request.response.statusCode = isHeadReq ? HttpStatus.ok : vStatus;
          request.response.headers.set('Content-Type', 'application/vnd.android.package-archive');
          request.response.headers.set('Content-Disposition', apkDisposition);
          request.response.headers.set('Accept-Ranges', 'bytes');

          if (isHeadReq) {
            final crTotal = _parseContentRangeTotal(vResp.headers.value('content-range'));
            if (crTotal != null && crTotal > 0) {
              request.response.headers.set('Content-Length', crTotal.toString());
            } else if (vStatus == HttpStatus.ok && vResp.contentLength > 0) {
              request.response.headers.set('Content-Length', vResp.contentLength.toString());
            }
            await vResp.drain();
            await request.response.close();
          } else {
            final cr = vResp.headers.value('content-range');
            if (cr != null && cr.isNotEmpty) {
              request.response.headers.set('Content-Range', cr);
            }
            if (vResp.contentLength >= 0) {
              request.response.headers.set('Content-Length', vResp.contentLength.toString());
            }
            await vResp.pipe(request.response);
          }
          vClient.close();
          return;
        }
        await vResp.drain().timeout(const Duration(milliseconds: 500));
        vClient.close();
        request.response.statusCode =
            vStatus == HttpStatus.notFound ? HttpStatus.notFound : HttpStatus.serviceUnavailable;
        request.response.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
        request.response.write('VPS မှ dataplus.apk ဒေါင်းလုဒ်မရပါ (HTTP $vStatus)');
        await request.response.close();
        return;
      } catch (_) {
        try {
          vClient?.close(force: true);
        } catch (_) {}
        if (responseCommitted) {
          try {
            await request.response.close();
          } catch (_) {}
          return;
        }
      }
    }

    request.response.statusCode = HttpStatus.serviceUnavailable;
    request.response.headers.contentType = ContentType('text', 'plain', charset: 'utf-8');
    request.response.write('ဆိုင် Server ပိတ်ထားပြီး အင်တာနက်လိုင်းလည်း ချိတ်ဆက်မရပါ — လိုင်းပြန်စစ်ပြီး ထပ်စမ်းပါ');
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
      final cookieHeader = request.headers.value('cookie');
      if (cookieHeader != null) {
        upReq.headers.set('Cookie', cookieHeader);
      }
      final refererHeader = request.headers.value('referer');
      if (refererHeader != null) {
        upReq.headers.set('Referer', refererHeader);
      }
      try {
        final prefs = await SharedPreferences.getInstance();
        final devId = prefs.getString('device_id') ?? '';
        if (devId.isNotEmpty) {
          upReq.headers.set('X-DP-Device-ID', devId);
        }
      } catch (_) {}

      final lowReqPath = request.uri.path.toLowerCase();
      if (lowReqPath.startsWith('/api/video') ||
          (!lowReqPath.startsWith('/api/download') &&
              !lowReqPath.startsWith('/download') &&
              !lowReqPath.endsWith('.apk'))) {
        unawaited(reportUserActivity(
          request.uri.path,
          query: request.uri.query,
          referer: refererHeader,
        ));
      }

      final upResp = await upReq.close();
      if (request.method == 'GET' &&
          upResp.statusCode == 200 &&
          upResp.headers.value('x-dp-cart-cleared') == '1') {
        await _writeOfflineCart(List<String>.empty());
      }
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

  Future<void> _handleOfflineLoginPost(HttpRequest request) async {
    final bodyBytes = await _readAllBytes(request);
    final bodyText = utf8.decode(bodyBytes, allowMalformed: true);
    String name = '';
    String devId = '';

    if (bodyText.trim().startsWith('{')) {
      try {
        final decoded = jsonDecode(bodyText);
        if (decoded is Map) {
          name = (decoded['name'] ?? decoded['username'] ?? '').toString().trim();
          devId = (decoded['device_id'] ?? '').toString().trim();
        }
      } catch (_) {}
    }
    if (name.isEmpty) {
      final qp = Uri.splitQueryString(bodyText);
      name = (qp['name'] ?? qp['username'] ?? '').toString().trim();
      if (devId.isEmpty) devId = (qp['device_id'] ?? '').toString().trim();
    }

    if (!_isInvalidUserName(name)) {
      await _saveUserName(name);
    }
    // Never overwrite the phone's persistent device_id (used for 4KB XOR video key derivation)
    // with a WebView/POST device_id (such as DEV_XXXXXXXX).
    try {
      final prefs = await SharedPreferences.getInstance();
      String existingId = (prefs.getString('device_id') ?? '').trim();
      bool fileBlockedOrExists = false;

      if (existingId.isEmpty) {
        for (final path in const [
          '$_hiddenSystemDir/device_id.txt',
          '/storage/emulated/0/Download/DataPlus/device_id.txt',
          '$_hiddenSystemDir/.device_id',
        ]) {
          try {
            final f = File(path);
            if (await f.exists()) {
              fileBlockedOrExists = true;
              final fId = (await f.readAsString()).trim();
              if (fId.isNotEmpty) {
                existingId = fId;
                break;
              }
            }
          } catch (_) {
            fileBlockedOrExists = true;
          }
        }
      }

      if (existingId.isNotEmpty) {
        if ((prefs.getString('device_id') ?? '').trim().isEmpty) {
          await prefs.setString('device_id', existingId);
        }
        _cachedDeviceId = existingId;
      } else if (!fileBlockedOrExists && devId.isNotEmpty) {
        final lowerDev = devId.toLowerCase();
        final isWebTempId = lowerDev.startsWith('dev_');
        if (!isWebTempId) {
          await prefs.setString('device_id', devId);
          _cachedDeviceId = devId;
        }
      }
    } catch (_) {}

    final host = _isOnline ? _activeUpstreamHost : null;
    if (host != null) {
      HttpClient? client;
      try {
        client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
        final upReq = await client.openUrl('POST', Uri.parse('http://$host:1000/login'));
        final ct = request.headers.contentType;
        if (ct != null) upReq.headers.contentType = ct;
        upReq.add(bodyBytes);
        final upResp = await upReq.close().timeout(const Duration(seconds: 4));
        await upResp.drain();
        client.close();
      } catch (_) {
        try { client?.close(); } catch (_) {}
      }
    }

    request.response.statusCode = HttpStatus.found;
    request.response.headers.set('Location', '/');
    await request.response.close();
  }

  Future<void> _handleLoginPage(HttpRequest request) async {
    final host = _isOnline ? _activeUpstreamHost : null;
    if (host != null) {
      HttpClient? client;
      try {
        client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
        final upReq = await client.getUrl(Uri.parse('http://$host:1000/login'));
        final upResp = await upReq.close().timeout(const Duration(seconds: 3));
        if (upResp.statusCode == 200) {
          final bytes = await _readAllBytes(upResp);
          request.response.statusCode = 200;
          request.response.headers.set('Content-Type', 'text/html; charset=utf-8');
          request.response.add(bytes);
          await request.response.close();
          client.close();
          return;
        }
        await upResp.drain();
        client.close();
      } catch (_) {
        try { client?.close(); } catch (_) {}
      }
    }

    const html = '''<!DOCTYPE html>
<html lang="my">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1.0">
<title>DATA PLUS</title>
<style>
*{margin:0;padding:0;box-sizing:border-box}
body{background:#09090b;color:#f4f4f5;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;min-height:100vh;display:flex;align-items:center;justify-content:center;padding:16px}
.card{width:100%;max-width:380px;background:#141419;border:1px solid #27272a;border-top:2px solid #f59e0b;border-radius:3px;padding:18px}
h1{font-size:1.05rem;font-weight:800;color:#fafafa;margin-bottom:4px}
p{font-size:0.78rem;color:#a1a1aa;margin-bottom:14px;line-height:1.45}
label{display:block;font-size:0.74rem;font-weight:700;color:#d4d4d8;margin-bottom:5px}
input{width:100%;padding:10px;background:#09090b;border:1px solid #3f3f46;border-radius:2px;color:#fafafa;font-size:0.9rem;outline:none;margin-bottom:12px}
input:focus{border-color:#f59e0b}
button{width:100%;padding:10px;background:#10b981;color:#052e16;border:none;border-radius:2px;font-size:0.9rem;font-weight:800;cursor:pointer}
.err{display:none;margin-bottom:10px;padding:7px 9px;background:#3b1111;border:1px solid #ef4444;color:#fca5a5;border-radius:2px;font-size:0.76rem}
</style>
</head>
<body>
<div class="card">
  <h1>DATA PLUS</h1>
  <p>အိမ်မှ Offline Catalog ကြည့်ရှုရန် သင့်အမည်ကို ထည့်သွင်းပါ</p>
  <div id="errBox" class="err"></div>
  <label for="nameInp">အမည်</label>
  <input id="nameInp" type="text" placeholder="ဥပမာ - Mg Mg" autocomplete="name">
  <button type="button" id="goBtn">ဆက်သွားမည်</button>
</div>
<script>
(function(){
  var inp = document.getElementById('nameInp');
  var btn = document.getElementById('goBtn');
  var err = document.getElementById('errBox');
  function getDevId(){
    if (window.DP_DEVICE_ID && String(window.DP_DEVICE_ID).trim()) {
      var appId = String(window.DP_DEVICE_ID).trim();
      try { localStorage.setItem('dp_device_id', appId); } catch(e) {}
      return appId;
    }
    var d = localStorage.getItem('dp_device_id');
    if (!d || d.indexOf('dev_') === 0) {
      d = 'DEV_' + Math.random().toString(36).substring(2, 10).toUpperCase();
      localStorage.setItem('dp_device_id', d);
    }
    return d;
  }
  function submitName(){
    var n = (inp.value || '').trim();
    var u = n.toUpperCase();
    if (!n || u === 'GUEST' || u === 'CUSTOMER' || u === 'UNKNOWN' || u === 'NULL' || u === 'UNDEFINED') {
      err.style.display = 'block';
      err.textContent = 'သင့်အမည်အမှန်ကို ထည့်သွင်းပါ';
      return;
    }
    err.style.display = 'none';
    btn.disabled = true;
    localStorage.setItem('dp_user_name', n);
    var devId = getDevId();
    fetch('/api/user/sync_device', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ device_id: devId, name: n })
    }).catch(function(){}).finally(function(){
      window.location.href = '/';
    });
  }
  btn.addEventListener('click', submitName);
  inp.addEventListener('keypress', function(e){ if (e.key === 'Enter') submitName(); });
  try {
    var saved = (localStorage.getItem('dp_user_name') || '').trim();
    if (saved && saved.toUpperCase() !== 'GUEST' && saved.toUpperCase() !== 'CUSTOMER') {
      inp.value = saved;
    }
  } catch(e){}
})();
</script>
</body>
</html>''';
    final appDevId = await _getDeviceIdFast();
    String finalHtml = html;
    if (appDevId.isNotEmpty) {
      final devScript = '<script>window.DP_DEVICE_ID = ${jsonEncode(appDevId)};</script>';
      finalHtml = finalHtml.replaceFirst('<script>', '$devScript<script>');
    }
    request.response.statusCode = 200;
    request.response.headers.set('Content-Type', 'text/html; charset=utf-8');
    request.response.write(_injectOfflineBanner(finalHtml, includeVpsBanner: true));
    await request.response.close();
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

    // Save user name both online and offline so new home users can enter & proceed
    if (path == '/api/user/sync_device' ||
        path == '/api/user/identify' ||
        path == '/api/user/update_name') {
      final incomingName = (payload['name'] ?? '').toString().trim();
      if (!_isInvalidUserName(incomingName)) {
        await _saveUserName(incomingName);
      }
    }

    final host = _isOnline ? _activeUpstreamHost : null;
    if (host != null) {

      if (path.startsWith('/api/cart/') && path != '/api/cart/clear') {
        await _flushOfflineCartToServer(host);
      }
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(seconds: 2);
        final targetUri = Uri.parse(
            'http://$host:1000${request.uri.path}${request.uri.hasQuery ? '?${request.uri.query}' : ''}');
        final bool isRequestUpload = path == '/api/request/submit';
        if (isRequestUpload) {
          client.connectionTimeout = const Duration(seconds: 8);
        }
        final upReq = await client.openUrl(request.method, targetUri);
        final ct = request.headers.contentType;
        if (ct != null) upReq.headers.contentType = ct;
        if (isRequestUpload) {
          final cookieHeader = request.headers.value('cookie');
          if (cookieHeader != null) {
            upReq.headers.set('Cookie', cookieHeader);
          }
          final devId = await _getDeviceIdFast();
          if (devId.isNotEmpty) {
            upReq.headers.set('X-DP-Device-ID', devId);
          }
        }
        if (bodyBytes.isNotEmpty) {
          upReq.contentLength = bodyBytes.length;
        }
        upReq.add(bodyBytes);

        final upResp = await upReq.close().timeout(
          isRequestUpload ? const Duration(seconds: 60) : const Duration(seconds: 4),
        );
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

        bool shouldClearOfflineCart =
            path == '/api/cart/clear' || upResp.headers.value('x-dp-cart-cleared') == '1';
        if (!shouldClearOfflineCart && path == '/api/download/verify' && upResp.statusCode == 200) {
          try {
            final d = jsonDecode(respText);
            if (d is Map && d['valid'] == true) {
              shouldClearOfflineCart = true;
            }
          } catch (_) {}
        }
        if (shouldClearOfflineCart) {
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
        if (!_isSyncing && path != '/api/request/submit') _markOfflineNow();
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

    if (path == '/api/request/submit') {
      request.response.statusCode = HttpStatus.serviceUnavailable;
      request.response.write(jsonEncode({
        'success': false,
        'offline': true,
        'error': 'ဆိုင် Server ချိတ်ဆက်ထားမှ ဇာတ်ကားတောင်းဆိုနိုင်ပါမည်',
      }));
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
    final defaultMime = _defaultMimeForPath(uri.path);

    final localHit = _findCachedBinaryOnDisk(uri, defaultMime, referer: referer);
    final File? localFile = localHit != null ? localHit['file'] as File : null;
    final Map<String, String> localMeta = localHit != null
        ? Map<String, String>.from(localHit['meta'] as Map)
        : {'mime': defaultMime, 'v': '', 'last_modified': '', 'etag': ''};

    final _DpkEntry? dpkEntry = _findDpkBinaryEntry(uri, referer: referer);
    final String packedV = (_dpkPosterVersions[canonNorm] ?? '').trim();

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

    String buildLocalEtag(String kindTag, {int fileLen = 0, String extra = ''}) {
      return '"off-${_hashKey('$kindTag:$_dpkBuiltAt:$_packSwapEpoch:$_dpkPackProfile:$canonNorm:$fileLen:$extra')}"';
    }

    Future<bool> serveOfflineFallback({String modePrefix = 'off'}) async {
      if (localFile != null) {
        int fLen = 0;
        try {
          fLen = localFile.lengthSync();
        } catch (_) {}
        final etag = buildLocalEtag('${modePrefix}_disk', fileLen: fLen, extra: '${localMeta['v']}:${localMeta['etag']}');
        if (_etagMatchesRequest(request, etag)) {
          await _sendNotModified(request, etag);
          return true;
        }
        request.response.headers.set('Content-Type', localMeta['mime'] ?? defaultMime);
        request.response.headers.set('Cache-Control', 'no-cache');
        request.response.headers.set('ETag', etag);
        if (request.method != 'HEAD') {
          await localFile.openRead().pipe(request.response);
        } else {
          await request.response.close();
        }
        return true;
      }
      if (dpkEntry != null) {
        final etag = buildLocalEtag('${modePrefix}_dpk', fileLen: dpkEntry.length, extra: '${dpkEntry.offset}');
        if (_etagMatchesRequest(request, etag)) {
          await _sendNotModified(request, etag);
          return true;
        }
        final packBytes = await _readDpkSlice(dpkEntry);
        if (packBytes != null && packBytes.isNotEmpty) {
          request.response.headers.set('Content-Type', dpkEntry.mime.isNotEmpty ? dpkEntry.mime : defaultMime);
          request.response.headers.set('Cache-Control', 'no-cache');
          request.response.headers.set('ETag', etag);
          if (request.method != 'HEAD') {
            request.response.add(packBytes);
          }
          await request.response.close();
          return true;
        }
      }
      return false;
    }

    // 1. Offline ဖြစ်နေပါက no-cache + mode-aware ETag ဖြင့် Disk/cache.dpk မှ ထုတ်ပေးမည်
    //    (Online ပြန်ချိတ်ချိန် WebView က ETag ပြောင်းတာကို ချက်ချင်းသိပြီး ?full=1 အလိုအလျောက် ပြန်ဆွဲမည်)
    if (host == null) {
      if (await serveOfflineFallback()) return;
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    // 2. Online နှစ်ပိုင်းခွဲ စနစ် (Clear Cache လုပ်စရာမလိုဘဲ Online <-> Offline ချက်ချင်းပြောင်း):
    //    (A) /api/poster -> မူရင်း folder.jpg (?full=1) ကို no-cache + online ETag ဖြင့် တိုက်ရိုက်ပို့ပြီး
    //        တူညီတဲ့ online session အတွင်း ပြန် scroll ဆွဲရင် 304 (0 bytes Wi-Fi) ပြန်ပေးမည်။
    //    (B) /static/*.css|js -> ?v= cache-busting အမြဲမှန်စေရန် Network-First + no-cache သုံးမည်။
    final String lowerPath = uri.path.toLowerCase();
    final bool isPosterRoute = lowerPath.startsWith('/api/poster');
    final bool isStaticCssOrJs = lowerPath.startsWith('/static/') &&
        (lowerPath.endsWith('.css') || lowerPath.endsWith('.js'));
    final bool hasAnyFallback = localFile != null || dpkEntry != null;
    final String reqVParam = (uri.queryParameters['v'] ?? '').trim();

    if (isPosterRoute || isStaticCssOrJs) {
      final String onlineEtag = '"on-${_hashKey('$_onlineEpoch:$canonNorm:$reqVParam')}"';
      final bool allowOnline304 = isPosterRoute || reqVParam.isNotEmpty;
      if (allowOnline304 && _etagMatchesRequest(request, onlineEtag)) {
        await _sendNotModified(request, onlineEtag);
        return;
      }

      String upstreamPathAndQuery = uri.path;
      if (isPosterRoute) {
        final String upstreamQuery = uri.hasQuery
            ? (uri.queryParameters.containsKey('full') ? uri.query : '${uri.query}&full=1')
            : 'full=1';
        upstreamPathAndQuery = '${uri.path}?$upstreamQuery';
      } else if (uri.hasQuery) {
        upstreamPathAndQuery = '${uri.path}?${uri.query}';
      }

      final fetched = await _fetchBytesInMemory(
        host,
        upstreamPathAndQuery,
        timeoutMs: hasAnyFallback ? 1200 : 4000,
      );
      if (fetched != null && fetched.bytes.isNotEmpty) {
        final String respMime = fetched.mime.isNotEmpty ? fetched.mime : defaultMime;
        request.response.headers.set('Content-Type', respMime);
        request.response.headers.set('Cache-Control', 'no-cache');
        if (allowOnline304) {
          request.response.headers.set('ETag', onlineEtag);
        }
        if (request.method != 'HEAD') {
          request.response.add(fetched.bytes);
        }
        await request.response.close();
        return;
      }

      // Timeout/fail ဖြစ်ပါက 'fb' ETag ဖြင့် cache.dpk fallback ဆင်းမည် (နောက်တစ်ကြိမ် ?full=1 ပြန်စမ်းမည်)
      if (await serveOfflineFallback(modePrefix: 'fb')) return;
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }

    // 3. အခြား static images / thumbnails -> Delta Disk Cache သို့မဟုတ် cache.dpk ထဲရှိပြီးသားဆို no-cache + ETag ဖြင့် ထုတ်ပေးမည်
    final incomingV = _normTs(uri.queryParameters['v'] ?? '');
    final int incomingTs = int.tryParse(incomingV) ?? 0;
    final storedV = _normTs(meta['v'] ?? '');
    final cleanPackedV = _normTs(packedV);

    final bool localDiskFresh = hasPrimaryCache &&
        (incomingV.isEmpty ||
            incomingV == storedV ||
            (incomingTs > 0 && _dpkBuiltAt > 0 && incomingTs <= _dpkBuiltAt + 60));

    if (localDiskFresh) {
      int fLen = 0;
      try {
        fLen = cachedFile.lengthSync();
      } catch (_) {}
      final etag = buildLocalEtag('on_disk', fileLen: fLen, extra: '${meta['v']}:${meta['etag']}');
      if (_etagMatchesRequest(request, etag)) {
        await _sendNotModified(request, etag);
        return;
      }
      request.response.headers.set('Content-Type', meta['mime'] ?? defaultMime);
      request.response.headers.set('Cache-Control', 'no-cache');
      request.response.headers.set('ETag', etag);
      if (request.method != 'HEAD') {
        await cachedFile.openRead().pipe(request.response);
      } else {
        await request.response.close();
      }
      return;
    }

    final bool dpkFresh = dpkEntry != null &&
        (incomingV.isEmpty ||
            (cleanPackedV.isNotEmpty && incomingV == cleanPackedV) ||
            incomingTs == 0 ||
            (_dpkBuiltAt > 0 && incomingTs <= _dpkBuiltAt + 60));

    if (dpkFresh) {
      final etag = buildLocalEtag('on_dpk', fileLen: dpkEntry.length, extra: '${dpkEntry.offset}');
      if (_etagMatchesRequest(request, etag)) {
        await _sendNotModified(request, etag);
        return;
      }
      final packBytes = await _readDpkSlice(dpkEntry);
      if (packBytes != null && packBytes.isNotEmpty) {
        request.response.headers.set('Content-Type', dpkEntry.mime.isNotEmpty ? dpkEntry.mime : defaultMime);
        request.response.headers.set('Cache-Control', 'no-cache');
        request.response.headers.set('ETag', etag);
        if (request.method != 'HEAD') {
          request.response.add(packBytes);
        }
        await request.response.close();
        return;
      }
    }

    // 4. Delta Update / cache.dpk ထုပ်ပြီးမှ အသစ်ပြောင်းထားသော အခြား asset ဖြစ်မှသာ Server ထံမှ ယူ၍ သိမ်းမည်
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
      timeoutMs: (hasPrimaryCache || localFile != null || dpkEntry != null) ? 1800 : 5000,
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

    if (await serveOfflineFallback(modePrefix: 'fb')) return;
    request.response.statusCode = HttpStatus.notFound;
    await request.response.close();
  }

  Future<void> _refreshPageCacheInBackground(
    String host,
    Uri uri,
    File cacheFile,
    String? cookieHeader,
  ) async {
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1200);
      final targetUri =
          Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
      final upReq = await client.getUrl(targetUri);
      if (cookieHeader != null) {
        upReq.headers.set('Cookie', cookieHeader);
      }
      final upResp = await upReq.close().timeout(const Duration(milliseconds: 2200));
      if (upResp.statusCode == 200) {
        final bodyBytes = await _readAllBytes(upResp).timeout(const Duration(milliseconds: 2200));
        final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
        final contentType = upResp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';
        final normKey = _normalizeRouteKey(uri);
        final dpkEntry = _dpkPageIndex[normKey];
        bool sameAsPack = false;
        if (dpkEntry != null) {
          final dpkBytes = await _readDpkSlice(dpkEntry);
          if (dpkBytes != null && dpkBytes.isNotEmpty) {
            final dpkStr = utf8.decode(dpkBytes, allowMalformed: true);
            sameAsPack = (dpkStr == bodyStr);
          }
        }
        if (sameAsPack) {
          try {
            if (await cacheFile.exists()) await cacheFile.delete();
          } catch (_) {}
        } else {
          await _savePageCache(cacheFile, contentType, bodyStr);
        }
      } else {
        await upResp.drain().timeout(const Duration(milliseconds: 600));
      }
      client.close();
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
    }
  }

  Future<void> _handleCachedTextOrHtml(HttpRequest request) async {
    final uri = request.uri;
    final normRoute = _normalizeRouteKey(uri);
    final cacheKey = _hashKey(normRoute);
    final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');
    final host = _isOnline ? _activeUpstreamHost : null;
    final cookieHeader = request.headers.value('cookie');
    final bool isCatalogPage = uri.path == '/' || uri.path.startsWith('/folder/');

    Future<bool> serveFromLocalCache({required bool injectOfflinePill}) async {
      if (cacheFile.existsSync()) {
        try {
          final raw = jsonDecode(await cacheFile.readAsString());
          final String contentType = raw['content_type'] ?? 'text/html; charset=utf-8';
          String bodyStr = raw['body'] ?? '';
          if (injectOfflinePill && contentType.contains('text/html')) {
            bodyStr = _injectOfflineBanner(bodyStr, includeVpsBanner: isCatalogPage || uri.path == '/profile');
          }
          request.response.statusCode = 200;
          request.response.headers.set('Content-Type', contentType);
          request.response.headers.set('Cache-Control', 'no-store');
          request.response.write(bodyStr);
          await request.response.close();
          return true;
        } catch (_) {}
      }

      final dpkPage = _dpkPageIndex[normRoute];
      if (dpkPage != null) {
        final pageBytes = await _readDpkSlice(dpkPage);
        if (pageBytes != null && pageBytes.isNotEmpty) {
          final String contentType =
              dpkPage.mime.isNotEmpty ? dpkPage.mime : 'text/html; charset=utf-8';
          String bodyStr = utf8.decode(pageBytes, allowMalformed: true);
          if (injectOfflinePill && contentType.contains('text/html')) {
            bodyStr = _injectOfflineBanner(bodyStr, includeVpsBanner: isCatalogPage || uri.path == '/profile');
          }
          request.response.statusCode = 200;
          request.response.headers.set('Content-Type', contentType);
          request.response.headers.set('Cache-Control', 'no-store');
          request.response.write(bodyStr);
          await request.response.close();
          return true;
        }
      }
      return false;
    }

    // Fast 0ms path for catalog & detail pages (/, /folder/*): serve from RAM/DPK/disk immediately with ZERO network lag
    if (isCatalogPage) {
      if (await serveFromLocalCache(injectOfflinePill: host == null)) {
        if (host != null) {
          unawaited(reportUserActivity(uri.path, query: uri.query));
          final bool isTopListing = normRoute == '/' ||
              normRoute == '/folder/movies' ||
              normRoute == '/folder/series';
          if (isTopListing) {
            final lastRef = _lastRouteRefreshAt[normRoute];
            if (lastRef == null || DateTime.now().difference(lastRef) > const Duration(seconds: 60)) {
              _lastRouteRefreshAt[normRoute] = DateTime.now();
              unawaited(_refreshPageCacheInBackground(host, uri, cacheFile, cookieHeader));
            }
          }
        }
        return;
      }
    }

    // Live server path for dynamic routes (/cart, /profile, /api/*) or uncached pages
    if (host != null) {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(milliseconds: 1500);
        final targetUri =
            Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
        final upReq = await client.getUrl(targetUri);
        if (cookieHeader != null) {
          upReq.headers.set('Cookie', cookieHeader);
        }

        final upResp = await upReq.close().timeout(const Duration(seconds: 3));
        if (upResp.statusCode == 200) {
          final bodyBytes = await _readAllBytes(upResp).timeout(const Duration(seconds: 3));
          final bodyStr = utf8.decode(bodyBytes, allowMalformed: true);
          final contentType = upResp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';

          unawaited(_savePageCache(cacheFile, contentType, bodyStr));

          request.response.statusCode = 200;
          request.response.headers.set('Content-Type', contentType);
          request.response.headers.set('Cache-Control', 'no-store');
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

    // Offline / fallback cache lookup
    if (await serveFromLocalCache(injectOfflinePill: true)) {
      return;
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
    request.response.write(_injectOfflineBanner(_buildOfflineFallbackHtml(), includeVpsBanner: true));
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

  String _injectOfflineBanner(String html, {bool includeVpsBanner = true}) {
    const pill = r'''
<style id="dpOfflineUiStyle">
html.dp-is-offline .request-btn,
html.dp-is-offline .submit-request,
html.dp-is-offline [onclick*="openRequestModal"],
html.dp-is-offline [onclick*="submitRequest"] {
  opacity: 0.45 !important;
  filter: grayscale(0.85) !important;
  cursor: not-allowed !important;
  pointer-events: none !important;
}
html.dp-is-offline .dp-offline-hide-trailer,
html.dp-is-offline .trailer-btn,
html.dp-is-offline .watch-trailer-btn,
html.dp-is-offline .play-trailer-btn,
html.dp-is-offline .trailer-play-btn {
  display: none !important;
}
html.dp-is-offline #trailerVideoPlayer,
html.dp-is-offline .trailer-box video {
  pointer-events: none !important;
}
</style>
<div id="dpOfflinePill" style="position:fixed;top:6px;right:8px;z-index:999999;background:rgba(180,83,9,0.92);color:#fff;border:1px solid #fbbf24;padding:3px 10px;border-radius:14px;font-size:11px;font-weight:bold;box-shadow:0 2px 10px rgba(0,0,0,0.6);pointer-events:none;">
  Offline (Cached)
</div>
<script>
(function(){
  try {
    document.documentElement.classList.add('dp-is-offline');
    var dpTrailerFnRe = /(?:open|play|watch|show|toggle|load|start|view)Trailer|trailer(?:Open|Play|Watch|Show|Modal)/i;
    var dpTrailerTxtRe = /နမူနာ\s*ဗီဒီယို|watch\s*trailer|play\s*trailer/i;
    var dpSkipSel = '.trailer-box, .trailer-video, .review-box, .review-text, .subfolder-card, .subfolder-name, .subfolder-info, .file-item, .file-name, .crawler-overlay, .crawler-card, .crawler-text-static, .modal';

    function dpIsTrailerActionEl(el) {
      if (!el || el.nodeType !== 1) return false;
      var tag = (el.tagName || '').toLowerCase();
      if (tag === 'html' || tag === 'body' || tag === 'head' || tag === 'main' || tag === 'header' || tag === 'img' || tag === 'video' || tag === 'source' || tag === 'track') return false;
      if (el.matches && el.matches(dpSkipSel)) return false;
      if (el.querySelector && el.querySelector('img, video')) return false;
      if (el.classList && (
        el.classList.contains('trailer-btn') ||
        el.classList.contains('watch-trailer-btn') ||
        el.classList.contains('play-trailer-btn') ||
        el.classList.contains('trailer-play-btn')
      )) return true;
      var href = (el.getAttribute && el.getAttribute('href')) || '';
      if (tag === 'a' && href.indexOf('/api/video') !== -1) return true;
      var oc = (el.getAttribute && el.getAttribute('onclick')) || '';
      if (oc && oc.indexOf('openFolder') === -1 && dpTrailerFnRe.test(oc)) return true;
      var isBtnLike = (tag === 'button' || tag === 'a' || el.getAttribute('role') === 'button' || (el.classList && el.classList.contains('btn')));
      var inTrailerBox = Boolean(el.closest && el.closest('.trailer-box, .trailer-video'));
      if (isBtnLike || inTrailerBox) {
        var txt = (el.textContent || '').replace(/\s+/g, ' ').trim();
        if (txt && txt.length <= 45 && dpTrailerTxtRe.test(txt)) return true;
      }
      return false;
    }

    function dpApplyOfflineLocks(){
      var reqBtns = document.querySelectorAll('.request-btn, .submit-request, [onclick*="openRequestModal"], [onclick*="submitRequest"]');
      for (var i = 0; i < reqBtns.length; i++) {
        reqBtns[i].setAttribute('disabled', 'disabled');
        reqBtns[i].setAttribute('aria-disabled', 'true');
        reqBtns[i].title = 'ဆိုင် Server ချိတ်ဆက်ထားမှ ဇာတ်ကားတောင်းဆိုနိုင်ပါမည်';
      }
      // Keep .trailer-box & folder.jpg visible; only pause video and hide playback controls
      var vids = document.querySelectorAll('#trailerVideoPlayer, .trailer-box video');
      for (var j = 0; j < vids.length; j++) {
        try { vids[j].pause(); } catch(e){}
        if (vids[j].hasAttribute('controls')) {
          vids[j].setAttribute('data-dp-had-controls', '1');
          vids[j].removeAttribute('controls');
        }
      }
      // Hide ONLY the watch-trailer button / label (never .trailer-box or any element containing img/video)
      var cands = document.querySelectorAll('button, a, [role="button"], .btn, [onclick], .trailer-btn, .watch-trailer-btn, .play-trailer-btn, .trailer-play-btn, .trailer-box *, .trailer-video *');
      for (var k = 0; k < cands.length; k++) {
        if (dpIsTrailerActionEl(cands[k])) {
          cands[k].classList.add('dp-offline-hide-trailer');
        }
      }
    }
    if (document.readyState === 'loading') {
      document.addEventListener('DOMContentLoaded', dpApplyOfflineLocks);
    } else {
      dpApplyOfflineLocks();
    }
    document.addEventListener('click', function(e){
      if (!document.documentElement.classList.contains('dp-is-offline')) return;
      var target = e.target && e.target.closest ? e.target.closest('.request-btn, .submit-request, [onclick*="openRequestModal"], [onclick*="submitRequest"]') : null;
      if (target) {
        e.preventDefault();
        e.stopPropagation();
        if (typeof showToast === 'function') showToast('ဆိုင် Server ချိတ်ဆက်ထားမှ ဇာတ်ကားတောင်းဆိုနိုင်ပါမည်');
        return;
      }
      var tEl = e.target && e.target.closest ? e.target.closest('a[href*="/api/video"], [onclick]') : null;
      if (tEl) {
        var href = tEl.getAttribute('href') || '';
        var oc = tEl.getAttribute('onclick') || '';
        if ((href.indexOf('/api/video') !== -1) || (oc && oc.indexOf('openFolder') === -1 && dpTrailerFnRe.test(oc))) {
          e.preventDefault();
          e.stopPropagation();
          if (typeof showToast === 'function') showToast('ဆိုင် Server ချိတ်ဆက်ထားမှ နမူနာဗီဒီယို ကြည့်နိုင်ပါမည်');
        }
      }
    }, true);
  } catch(e){}
})();
</script>
''';
    const vpsBar = '''
<style>
#dpVpsUpdateBar{display:none;position:fixed;left:8px;right:8px;bottom:60px;z-index:999990;background:#141419;color:#f4f4f5;border:1px solid #27272a;border-left:3px solid #f59e0b;border-radius:3px;padding:8px 10px;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;box-shadow:0 6px 20px rgba(0,0,0,0.75);}
#dpVpsUpdateBar.is-dl,#dpVpsUpdateBar.is-done{border-left-color:#10b981;}
#dpVpsUpdateBar.is-err{border-left-color:#ef4444;}
#dpVpsRow{display:flex;align-items:center;justify-content:space-between;gap:8px;}
#dpVpsInfo{min-width:0;flex:1;}
#dpVpsTitle{font-size:12px;font-weight:800;color:#fafafa;line-height:1.25;}
#dpVpsSub{font-size:10.5px;color:#a1a1aa;margin-top:2px;line-height:1.25;word-break:break-word;}
#dpVpsBtns{display:flex;align-items:center;gap:5px;flex-shrink:0;}
.dp-vps-btn{border:none;border-radius:2px;padding:6px 10px;font-size:11px;font-weight:800;cursor:pointer;white-space:nowrap;}
.dp-vps-go{background:#10b981;color:#052e16;}
.dp-vps-pause{background:#27272a;color:#fde68a;border:1px solid #3f3f46;}
.dp-vps-x{background:transparent;color:#a1a1aa;padding:4px 6px;font-size:13px;}
#dpVpsTrack{display:none;width:100%;height:4px;background:#27272a;border-radius:2px;overflow:hidden;margin-top:6px;}
#dpVpsFill{height:100%;width:0%;background:#10b981;transition:width .25s ease;}
#dpVpsUpdateBar.is-paused #dpVpsFill,#dpVpsUpdateBar.is-waiting #dpVpsFill{background:#f59e0b;}
#dpVpsUpdateBar.is-waiting{border-left-color:#f59e0b;}
#dpVpsUpdateBar.is-err #dpVpsFill{background:#ef4444;}
</style>
<div id="dpVpsUpdateBar" role="region" aria-label="Catalog Update">
  <div id="dpVpsRow">
    <div id="dpVpsInfo">
      <div id="dpVpsTitle"></div>
      <div id="dpVpsSub"></div>
    </div>
    <div id="dpVpsBtns">
      <button type="button" id="dpVpsActBtn" class="dp-vps-btn dp-vps-go">Update</button>
      <button type="button" id="dpVpsDismissBtn" class="dp-vps-btn dp-vps-x" aria-label="Close">&times;</button>
    </div>
  </div>
  <div id="dpVpsTrack"><div id="dpVpsFill"></div></div>
</div>
<script>
(function(){
  if (window.__dpVpsInit) return;
  window.__dpVpsInit = true;
  var bar = document.getElementById('dpVpsUpdateBar');
  var titleEl = document.getElementById('dpVpsTitle');
  var subEl = document.getElementById('dpVpsSub');
  var actBtn = document.getElementById('dpVpsActBtn');
  var disBtn = document.getElementById('dpVpsDismissBtn');
  var track = document.getElementById('dpVpsTrack');
  var fill = document.getElementById('dpVpsFill');
  var pollTimer = null;
  var idleChecks = 0;
  var curStage = 'idle';
  var reloadedFor = '';

  function fmtMB(b){
    if (!b || b <= 0) return '0.0 MB';
    return (b / (1024 * 1024)).toFixed(1) + ' MB';
  }
  function scheduleNext(ms){
    if (pollTimer) clearTimeout(pollTimer);
    pollTimer = setTimeout(poll, ms);
  }
  function render(st){
    if (!bar || !st) return;
    curStage = st.stage || 'idle';
    if (curStage === 'idle' || st.dismissed) {
      bar.style.display = 'none';
      if (curStage === 'idle') {
        idleChecks++;
        scheduleNext(idleChecks === 1 ? 1800 : (idleChecks === 2 ? 4000 : (idleChecks <= 4 ? 8000 : 12000)));
      }
      return;
    }
    idleChecks = 4;
    bar.style.display = 'block';
    bar.className = '';
    var total = st.size_bytes || 0;
    var dl = st.downloaded_bytes || 0;
    var pct = Math.max(0, Math.min(100, Math.round((st.progress || 0) * 100)));
    var spd = (st.speed_mbps && st.speed_mbps >= 0.05) ? (' • ' + Number(st.speed_mbps).toFixed(2) + ' MB/s') : '';

    if (curStage === 'available') {
      var cnt = st.item_count ? (st.item_count + ' ကား/စီးရီး • ') : '';
      titleEl.textContent = dl > 0
        ? ('Catalog Update ဆက်ဒေါင်းရန် (' + fmtMB(dl) + ' / ' + fmtMB(total) + ')')
        : ('ဇာတ်ကားစာရင်း အသစ်ရှိပါသည် (' + fmtMB(total) + ')');
      subEl.textContent = cnt + (st.updated_at ? ('Updated: ' + st.updated_at) : 'အင်တာနက်ဒေတာ အသုံးပြုပါမည်');
      actBtn.style.display = 'inline-block';
      actBtn.className = 'dp-vps-btn dp-vps-go';
      actBtn.textContent = dl > 0 ? 'ဆက်ဒေါင်းမည်' : 'Update လုပ်မည်';
      disBtn.style.display = 'inline-block';
      if (dl > 0) {
        track.style.display = 'block';
        fill.style.width = pct + '%';
      } else {
        track.style.display = 'none';
      }
      scheduleNext(4000);
    } else if (curStage === 'downloading' || curStage === 'verifying') {
      bar.className = 'is-dl';
      if (curStage === 'verifying') {
        titleEl.textContent = 'ဖိုင်စစ်ဆေးပြီး သွင်းနေပါသည်...';
        subEl.textContent = 'DPK1 / SHA-256 စစ်ဆေးနေသည်';
        actBtn.style.display = 'none';
        disBtn.style.display = 'none';
        fill.style.width = '100%';
      } else {
        titleEl.textContent = st.message
          ? ('ပြန်ဆက်နေသည်... ' + pct + '%')
          : ('Catalog Update ဒေါင်းနေသည်... ' + pct + '%');
        subEl.textContent = st.message
          ? (fmtMB(dl) + ' / ' + fmtMB(total) + ' • ' + st.message)
          : (fmtMB(dl) + ' / ' + fmtMB(total) + spd);
        actBtn.style.display = 'inline-block';
        actBtn.className = 'dp-vps-btn dp-vps-pause';
        actBtn.textContent = 'ခဏရပ်';
        disBtn.style.display = 'none';
        fill.style.width = pct + '%';
      }
      track.style.display = 'block';
      scheduleNext(500);
    } else if (curStage === 'waiting') {
      bar.className = 'is-waiting';
      titleEl.textContent = 'လိုင်းပြန်စောင့်နေသည် (' + pct + '%)';
      subEl.textContent = st.message || (fmtMB(dl) + ' / ' + fmtMB(total) + ' — လိုင်းရသည်နှင့် အလိုအလျောက် ဆက်ဒေါင်းပါမည်');
      actBtn.style.display = 'inline-block';
      actBtn.className = 'dp-vps-btn dp-vps-go';
      actBtn.textContent = 'အခုပြန်စမ်း';
      disBtn.style.display = 'inline-block';
      track.style.display = 'block';
      fill.style.width = pct + '%';
      scheduleNext(1500);
    } else if (curStage === 'paused') {
      bar.className = 'is-paused';
      titleEl.textContent = 'Update ခဏရပ်ထားပါသည် (' + pct + '%)';
      subEl.textContent = fmtMB(dl) + ' / ' + fmtMB(total) + ' — ဆက်ဒေါင်းနိုင်ပါသည်';
      actBtn.style.display = 'inline-block';
      actBtn.className = 'dp-vps-btn dp-vps-go';
      actBtn.textContent = 'ဆက်ဒေါင်းမည်';
      disBtn.style.display = 'inline-block';
      track.style.display = 'block';
      fill.style.width = pct + '%';
    } else if (curStage === 'error') {
      bar.className = 'is-err';
      titleEl.textContent = 'Update မအောင်မြင်ပါ';
      subEl.textContent = st.message || 'လိုင်းပြန်စစ်ပြီး ထပ်စမ်းပါ';
      actBtn.style.display = 'inline-block';
      actBtn.className = 'dp-vps-btn dp-vps-go';
      actBtn.textContent = dl > 0 ? 'ဆက်ဒေါင်းမည်' : 'ပြန်စမ်းမည်';
      disBtn.style.display = 'inline-block';
      track.style.display = dl > 0 ? 'block' : 'none';
      fill.style.width = pct + '%';
    } else if (curStage === 'done') {
      bar.className = 'is-done';
      titleEl.textContent = 'Catalog Update ပြီးစီးပါပြီ!';
      subEl.textContent = 'စာမျက်နှာ အသစ်ပြန်ဖွင့်နေပါသည်...';
      actBtn.style.display = 'none';
      disBtn.style.display = 'none';
      track.style.display = 'block';
      fill.style.width = '100%';
      var ver = st.remote_version || '1';
      if (reloadedFor !== ver) {
        reloadedFor = ver;
        try {
          fetch('/__vps_update_ack_done', { method: 'POST' }).catch(function(){});
          if (sessionStorage.getItem('dp_vps_reloaded_' + ver) !== '1') {
            sessionStorage.setItem('dp_vps_reloaded_' + ver, '1');
            setTimeout(function(){ window.location.reload(); }, 950);
          }
        } catch(e) {
          setTimeout(function(){ window.location.reload(); }, 950);
        }
      }
    }
  }
  function poll(){
    fetch('/__vps_update_status', { cache: 'no-store' })
      .then(function(r){ return r.ok ? r.json() : null; })
      .then(function(d){ if (d) render(d); else scheduleNext(1200); })
      .catch(function(){
        if (curStage === 'downloading' || curStage === 'verifying' || curStage === 'waiting') {
          scheduleNext(1200);
        }
      });
  }
  if (actBtn) {
    actBtn.addEventListener('click', function(){
      var ep = (curStage === 'downloading') ? '/__vps_update_pause' : '/__vps_update_start';
      actBtn.disabled = true;
      fetch(ep, { method: 'POST' })
        .then(function(r){ return r.ok ? r.json() : null; })
        .then(function(d){
          if (d && d.state) render(d.state);
          else scheduleNext(400);
        })
        .catch(function(){ scheduleNext(500); })
        .finally(function(){ actBtn.disabled = false; });
    });
  }
  if (disBtn) {
    disBtn.addEventListener('click', function(){
      bar.style.display = 'none';
      fetch('/__vps_update_dismiss', { method: 'POST' }).catch(function(){});
    });
  }
  poll();
})();
</script>
''';
    final injection = includeVpsBanner ? '$pill$vpsBar' : pill;
    if (html.contains('</body>')) {
      return html.replaceFirst('</body>', '$injection</body>');
    }
    return html + injection;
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
    final defaultMime = _defaultMimeForPath(assetUri.path);

    final bool exists = await binFile.exists() && await binFile.length() > 0;
    DateTime? prevMod;
    int prevLen = 0;
    if (exists) {
      try {
        prevMod = await binFile.lastModified();
        prevLen = await binFile.length();
      } catch (_) {}
    }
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

    if (_isWatchBannerKey(_normalizeCanonicalBinaryKey(assetUri)) && await binFile.exists()) {
      try {
        final newMod = await binFile.lastModified();
        final newLen = await binFile.length();
        if (!exists || newLen != prevLen || (prevMod != null && newMod.isAfter(prevMod))) {
          try {
            PaintingBinding.instance.imageCache.evict(FileImage(binFile));
          } catch (_) {}
          posterIndexVersion.value = posterIndexVersion.value + 1;
        }
      } catch (_) {}
    }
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

  // ==================== ☁️ VPS REMOTE CATALOG UPDATE ENGINE (HOME ONLINE) ====================
  File get _vpsTempFile =>
      File('${(_cacheRoot ?? Directory('$_hiddenSystemDir/.cache')).path}/cache.dpk.vps.download');
  File get _vpsTempMetaFile =>
      File('${(_cacheRoot ?? Directory('$_hiddenSystemDir/.cache')).path}/cache.dpk.vps.meta.json');
  Directory get _vpsPartsDir =>
      Directory('${(_cacheRoot ?? Directory('$_hiddenSystemDir/.cache')).path}/cache.dpk.vps.parts');

  String _normalizePublicVpsUrl(String raw) {
    final s = raw.trim();
    if (s.isEmpty) return '';
    final uri = Uri.tryParse(s);
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https') || uri.host.isEmpty) {
      return '';
    }
    final q = Map<String, String>.from(uri.queryParameters);
    q.remove('inline');
    return uri.replace(
      queryParameters: q.isEmpty ? null : q,
      fragment: null,
    ).toString();
  }

  Future<void> _loadVpsPrefs() async {
    if (_vpsPrefsLoaded) return;
    _vpsPrefsLoaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final pUrl = _normalizePublicVpsUrl(prefs.getString(_prefVpsPackUrl) ?? '');
      final mUrl = _normalizePublicVpsUrl(prefs.getString(_prefVpsMetaUrl) ?? '');
      final aUrl = _normalizePublicVpsUrl(prefs.getString(_prefVpsApkUrl) ?? '');
      if (pUrl.isNotEmpty) _vpsPackUrl = pUrl;
      if (mUrl.isNotEmpty) _vpsMetaUrl = mUrl;
      if (aUrl.isNotEmpty) _vpsApkUrl = aUrl;
      _installedPackVersion = (prefs.getString(_prefInstalledPackVersion) ?? '').trim();
      _installedPackSize = prefs.getInt(_prefInstalledPackSize) ?? 0;
      _installedPackSha256 = (prefs.getString(_prefInstalledPackSha256) ?? '').trim();
      _installedPackItems = prefs.getInt(_prefInstalledPackItems) ?? 0;
      _dismissedVpsVersion = (prefs.getString(_prefDismissedVpsVersion) ?? '').trim();
      _vpsAutoResumeVersion = (prefs.getString(_prefVpsAutoResumeVersion) ?? '').trim();
      _vpsUserPausedVersion = (prefs.getString(_prefVpsUserPausedVersion) ?? '').trim();
    } catch (_) {}
  }

  Future<void> _setVpsAutoResumePrefs({
    String? autoResumeVersion,
    String? userPausedVersion,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (autoResumeVersion != null) {
        _vpsAutoResumeVersion = autoResumeVersion.trim();
        if (_vpsAutoResumeVersion.isEmpty) {
          await prefs.remove(_prefVpsAutoResumeVersion);
        } else {
          await prefs.setString(_prefVpsAutoResumeVersion, _vpsAutoResumeVersion);
        }
      }
      if (userPausedVersion != null) {
        _vpsUserPausedVersion = userPausedVersion.trim();
        if (_vpsUserPausedVersion.isEmpty) {
          await prefs.remove(_prefVpsUserPausedVersion);
        } else {
          await prefs.setString(_prefVpsUserPausedVersion, _vpsUserPausedVersion);
        }
      }
    } catch (_) {}
  }

  Future<void> _syncVpsUrlsFromServerInfo(Map<String, dynamic> info) async {
    try {
      final newPack = _normalizePublicVpsUrl((info['vps_pack_url'] ?? '').toString());
      final newMeta = _normalizePublicVpsUrl((info['vps_meta_url'] ?? '').toString());
      final newApk = _normalizePublicVpsUrl((info['vps_apk_url'] ?? '').toString());
      bool changed = false;
      final prefs = await SharedPreferences.getInstance();
      if (newPack.isNotEmpty && newPack != _vpsPackUrl) {
        _vpsPackUrl = newPack;
        await prefs.setString(_prefVpsPackUrl, newPack);
        changed = true;
      }
      if (newMeta.isNotEmpty && newMeta != _vpsMetaUrl) {
        _vpsMetaUrl = newMeta;
        await prefs.setString(_prefVpsMetaUrl, newMeta);
        changed = true;
      }
      if (newApk.isNotEmpty && newApk != _vpsApkUrl) {
        _vpsApkUrl = newApk;
        await prefs.setString(_prefVpsApkUrl, newApk);
        changed = true;
      }
      if (changed) {
        debugPrint('[OfflineCache] Synced VPS URLs from Shop LAN');
      }
    } catch (_) {}
  }

  Future<void> _saveInstalledPackMeta({
    required String version,
    required int sizeBytes,
    required String sha256,
    required int itemCount,
  }) async {
    _installedPackVersion = version.trim();
    _installedPackSize = sizeBytes;
    _installedPackSha256 = sha256.trim().toLowerCase();
    _installedPackItems = itemCount;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefInstalledPackVersion, _installedPackVersion);
      await prefs.setInt(_prefInstalledPackSize, _installedPackSize);
      await prefs.setString(_prefInstalledPackSha256, _installedPackSha256);
      await prefs.setInt(_prefInstalledPackItems, _installedPackItems);
      await prefs.remove(_prefDismissedVpsVersion);
      await prefs.remove(_prefVpsAutoResumeVersion);
      await prefs.remove(_prefVpsUserPausedVersion);
      _dismissedVpsVersion = '';
      _vpsAutoResumeVersion = '';
      _vpsUserPausedVersion = '';
      _vpsAutoResumePending = false;
      _vpsDownloadUserPaused = false;
    } catch (_) {}
  }

  Future<void> _clearInstalledPackPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefInstalledPackVersion);
      await prefs.remove(_prefInstalledPackSize);
      await prefs.remove(_prefInstalledPackSha256);
      await prefs.remove(_prefInstalledPackItems);
      await prefs.remove(_prefDismissedVpsVersion);
      await prefs.remove(_prefVpsAutoResumeVersion);
      await prefs.remove(_prefVpsUserPausedVersion);
      _vpsAutoResumeVersion = '';
      _vpsUserPausedVersion = '';
      _vpsAutoResumePending = false;
      _vpsDownloadUserPaused = false;
    } catch (_) {}
  }

  String _normalizeVpsEtag(String raw) {
    var s = raw.trim();
    if (s.startsWith('W/') || s.startsWith('w/')) {
      s = s.substring(2).trim();
    }
    return s;
  }

  Future<void> _deleteVpsPartsDir() async {
    try {
      final d = _vpsPartsDir;
      if (await d.exists()) {
        await d.delete(recursive: true);
      }
    } catch (_) {}
  }

  Future<void> _deleteVpsPartialFiles() async {
    for (final f in [_vpsTempFile, _vpsTempMetaFile]) {
      try {
        if (await f.exists()) await f.delete();
      } catch (_) {}
    }
    await _deleteVpsPartsDir();
  }

  Future<void> _saveVpsPartialMeta({
    required String url,
    required String version,
    required int sizeBytes,
    required String sha256,
    required int downloadedBytes,
    String etag = '',
    String lastModified = '',
    int chunkSize = 0,
  }) async {
    try {
      await _vpsTempMetaFile.writeAsString(jsonEncode({
        'url': url,
        'version': version,
        'size_bytes': sizeBytes,
        'sha256': sha256.toLowerCase(),
        'downloaded_bytes': downloadedBytes,
        'etag': _normalizeVpsEtag(etag),
        'last_modified': lastModified.trim(),
        if (chunkSize > 0) 'chunk_size': chunkSize,
      }));
    } catch (_) {}
  }

  Future<_VpsPartialMeta> _readVpsPartialMeta({
    required String url,
    required String version,
    required int sizeBytes,
    required String sha256,
  }) async {
    try {
      if (!await _vpsTempMetaFile.exists()) {
        return const _VpsPartialMeta.empty();
      }
      final meta = jsonDecode(await _vpsTempMetaFile.readAsString());
      if (meta is! Map) return const _VpsPartialMeta.empty();
      if ((meta['url'] ?? '').toString() != url) return const _VpsPartialMeta.empty();
      if ((meta['version'] ?? '').toString() != version) return const _VpsPartialMeta.empty();
      final int savedSize = (meta['size_bytes'] is num) ? (meta['size_bytes'] as num).toInt() : 0;
      if (sizeBytes > 0 && savedSize != sizeBytes) return const _VpsPartialMeta.empty();
      final String savedSha = (meta['sha256'] ?? '').toString().trim().toLowerCase();
      if (sha256.isNotEmpty && savedSha != sha256.toLowerCase()) return const _VpsPartialMeta.empty();
      final int savedDl = (meta['downloaded_bytes'] is num) ? (meta['downloaded_bytes'] as num).toInt() : 0;
      int valid = 0;
      if (await _vpsTempFile.exists()) {
        final int fileLen = await _vpsTempFile.length();
        valid = savedDl > 0 && savedDl <= fileLen ? savedDl : (savedDl == 0 ? 0 : fileLen);
        if (sizeBytes > 0 && valid > sizeBytes) valid = 0;
      }
      final int savedChunk = (meta['chunk_size'] is num) ? (meta['chunk_size'] as num).toInt() : 0;
      return _VpsPartialMeta(
        matched: true,
        committedBytes: valid > 0 ? valid : 0,
        etag: _normalizeVpsEtag((meta['etag'] ?? '').toString()),
        lastModified: (meta['last_modified'] ?? '').toString().trim(),
        chunkSize: savedChunk,
      );
    } catch (_) {
      return const _VpsPartialMeta.empty();
    }
  }

  Future<int> _sumVpsPartsBytes(int committedBytes, int sizeBytes) async {
    int extra = 0;
    try {
      final d = _vpsPartsDir;
      if (!await d.exists()) return 0;
      final re = RegExp(r'^seg_(\d+)_(\d+)\.part$');
      await for (final entity in d.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.path.split('/').last;
        final m = re.firstMatch(name);
        if (m == null) continue;
        final s = int.tryParse(m.group(1) ?? '') ?? -1;
        final e = int.tryParse(m.group(2) ?? '') ?? -1;
        if (s < committedBytes || e < s) continue;
        if (sizeBytes > 0 && e >= sizeBytes) continue;
        final maxLen = e - s + 1;
        try {
          final len = await entity.length();
          if (len > 0 && len <= maxLen) {
            extra += len;
          }
        } catch (_) {}
      }
    } catch (_) {}
    return extra;
  }

  Future<int> _readMatchingVpsPartialBytes({
    required String url,
    required String version,
    required int sizeBytes,
    required String sha256,
  }) async {
    final pm = await _readVpsPartialMeta(
      url: url,
      version: version,
      sizeBytes: sizeBytes,
      sha256: sha256,
    );
    if (!pm.matched) return 0;
    final int extra = await _sumVpsPartsBytes(pm.committedBytes, sizeBytes);
    final int total = pm.committedBytes + extra;
    if (sizeBytes > 0 && total > sizeBytes) return sizeBytes;
    return total;
  }

  void _closeAllVpsClients() {
    for (final c in _activeVpsClients.toList()) {
      try {
        c.close(force: true);
      } catch (_) {}
    }
    _activeVpsClients.clear();
  }

  int? _parseContentRangeStart(String? headerVal) {
    if (headerVal == null) return null;
    final s = headerVal.trim();
    if (!s.toLowerCase().startsWith('bytes ')) return null;
    final rest = s.substring(6).trim();
    final dash = rest.indexOf('-');
    if (dash <= 0) return null;
    return int.tryParse(rest.substring(0, dash).trim());
  }

  int? _parseContentRangeTotal(String? headerVal) {
    if (headerVal == null) return null;
    final slash = headerVal.lastIndexOf('/');
    if (slash < 0 || slash + 1 >= headerVal.length) return null;
    final totalStr = headerVal.substring(slash + 1).trim();
    if (totalStr == '*') return null;
    return int.tryParse(totalStr);
  }

  Uri _withCacheBuster(String rawUrl) {
    final uri = Uri.parse(rawUrl);
    final q = Map<String, String>.from(uri.queryParameters);
    q['_t'] = DateTime.now().millisecondsSinceEpoch.toString();
    return uri.replace(queryParameters: q);
  }

  Uri _withVersionParam(String rawUrl, String version) {
    final uri = Uri.parse(rawUrl);
    final v = version.trim();
    if (v.isEmpty) return uri;
    final q = Map<String, String>.from(uri.queryParameters);
    q['_v'] = v;
    return uri.replace(queryParameters: q);
  }

  /// Checks `cache_pack_meta.json` (~250 bytes, GET + cache-buster; never HEAD!)
  /// on the VPS when the phone is away from the Shop LAN.
  /// Never auto-downloads `cache.dpk` so SIM mobile data is respected.
  Future<void> checkVpsCacheUpdate({bool manual = false}) async {
    if (_isOnline || _isDownloadingVpsPack || _isCheckingVps) return;
    await _loadVpsPrefs();
    if (_vpsMetaUrl.isEmpty || _vpsPackUrl.isEmpty) return;
    if (!manual && DateTime.now().difference(_lastVpsCheckAt) < _vpsCheckInterval) {
      return;
    }
    _isCheckingVps = true;

    HttpClient? client;
    bool gotValidResponse = false;
    try {
      final activeClient = HttpClient()
        ..connectionTimeout = const Duration(seconds: 12)
        ..idleTimeout = const Duration(seconds: 25);
      client = activeClient;
      final req = await activeClient.getUrl(_withCacheBuster(_vpsMetaUrl));
      req.headers.set('Cache-Control', 'no-cache');
      req.headers.set('Accept', 'application/json');
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        await resp.drain();
        activeClient.close();
        client = null;
        return;
      }
      final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
      activeClient.close();
      client = null;

      final decoded = jsonDecode(body);
      if (decoded is! Map) return;
      gotValidResponse = true;
      _lastVpsCheckAt = DateTime.now();
      _parseVpsApkMeta(decoded);
      if (decoded['exists'] != true) return;

      final String remoteVersion = (decoded['version'] ?? '').toString().trim();
      final int remoteSize = (decoded['size_bytes'] is num) ? (decoded['size_bytes'] as num).toInt() : 0;
      final String remoteSha = (decoded['sha256'] ?? '').toString().trim().toLowerCase();
      final int remoteItems = (decoded['item_count'] is num) ? (decoded['item_count'] as num).toInt() : 0;
      final String remoteUpdatedAt = (decoded['updated_at'] ?? '').toString().trim();
      if (remoteVersion.isEmpty || remoteSize <= 1024) return;

      final bool hasValidDpk = await _dpkFile.exists() && await _dpkFile.length() > 1024 && _dpkPageIndex.isNotEmpty;
      final int localBytes = hasValidDpk ? await _dpkFile.length() : 0;
      final String localVer = _installedPackVersion.isNotEmpty ? _installedPackVersion : _dpkManifestVersion;

      bool isNewer = false;
      if (!hasValidDpk) {
        isNewer = true;
      } else if (remoteSha.isNotEmpty && _installedPackSha256.isNotEmpty && remoteSha == _installedPackSha256.toLowerCase()) {
        isNewer = false;
      } else if (localVer.isNotEmpty) {
        if (remoteVersion == localVer && (remoteSize <= 0 || remoteSize == localBytes)) {
          isNewer = false;
        } else {
          final int? rInt = int.tryParse(remoteVersion);
          final int? lInt = int.tryParse(localVer);
          if (rInt != null && lInt != null && rInt > 0 && lInt > 0) {
            isNewer = rInt > lInt;
          } else {
            isNewer = remoteVersion != localVer;
          }
        }
      } else {
        final int? rInt = int.tryParse(remoteVersion);
        isNewer = (rInt != null && rInt > 0) ? (rInt > _dpkBuiltAt + 60) : true;
      }

      if (!isNewer) {
        await _deleteVpsPartialFiles();
        if (vpsUpdateNotifier.value.stage != 'idle') {
          vpsUpdateNotifier.value = const VpsCacheUpdateState.idle();
        }
        return;
      }

      final int partialBytes = await _readMatchingVpsPartialBytes(
        url: _vpsPackUrl,
        version: remoteVersion,
        sizeBytes: remoteSize,
        sha256: remoteSha,
      );
      if (_isOnline || _isDownloadingVpsPack) return;

      final bool isDismissed = !manual && _dismissedVpsVersion == remoteVersion;
      final bool isUserPausedForVer = !manual && _vpsUserPausedVersion == remoteVersion;
      final bool shouldAutoResume = !isDismissed &&
          !isUserPausedForVer &&
          (partialBytes > 0 || _vpsAutoResumeVersion == remoteVersion);

      if (isUserPausedForVer) {
        _vpsDownloadUserPaused = true;
        _vpsAutoResumePending = false;
      } else if (shouldAutoResume) {
        _vpsDownloadUserPaused = false;
        _vpsAutoResumePending = true;
      }

      vpsUpdateNotifier.value = VpsCacheUpdateState(
        stage: partialBytes > 0 ? (shouldAutoResume ? 'waiting' : 'paused') : 'available',
        dismissed: isDismissed,
        remoteVersion: remoteVersion,
        remoteSha256: remoteSha,
        sizeBytes: remoteSize,
        downloadedBytes: partialBytes,
        progress: remoteSize > 0 ? (partialBytes / remoteSize).clamp(0.0, 1.0) : 0.0,
        itemCount: remoteItems,
        updatedAt: remoteUpdatedAt,
        speedMbps: 0.0,
        message: shouldAutoResume
            ? 'လိုင်းပြန်ရပြီ — အလိုအလျောက် ဆက်ဒေါင်းနေပါသည်...'
            : '',
      );

      if (shouldAutoResume && !_isOnline && !_isDownloadingVpsPack) {
        unawaited(startVpsCacheDownload(autoTriggered: true));
      }
    } catch (_) {
      try {
        client?.close(force: true);
      } catch (_) {}
    } finally {
      if (!gotValidResponse) {
        // Retry in ~15 seconds if startup/offline network wasn't ready yet
        _lastVpsCheckAt = DateTime.now().subtract(_vpsCheckInterval - const Duration(seconds: 15));
      }
      _isCheckingVps = false;
    }
  }

  VpsApkUpdateInfo? _parseVpsApkMeta(Map decoded) {
    final String apkVerName = (decoded['apk_version_name'] ?? '').toString().trim();
    final dynamic rawCode = decoded['apk_version_code'];
    int apkVerCode = rawCode is int ? rawCode : (int.tryParse((rawCode ?? '').toString()) ?? 0);
    if (apkVerCode <= 0 && apkVerName.isNotEmpty) {
      final parts = apkVerName.split('.');
      if (parts.isNotEmpty) {
        apkVerCode = int.tryParse(parts.last) ?? 0;
      }
    }
    final int apkSize = (decoded['apk_size_bytes'] is num) ? (decoded['apk_size_bytes'] as num).toInt() : 0;
    final String apkSha = (decoded['apk_sha256'] ?? '').toString().trim().toLowerCase();
    final String apkLog = (decoded['apk_changelog'] ?? '').toString().trim();

    if (apkVerCode > 0 && apkVerName.isNotEmpty && _vpsApkUrl.isNotEmpty) {
      final info = VpsApkUpdateInfo(
        versionCode: apkVerCode,
        versionName: apkVerName,
        apkUrl: _vpsApkUrl,
        sizeBytes: apkSize,
        sha256: apkSha,
        changelog: apkLog,
      );
      vpsApkUpdateNotifier.value = info;
      return info;
    }
    return null;
  }

  /// Manual VPS APK version lookup (used by Setting -> Update စစ်မည် when away from Shop LAN).
  /// Never forces an update lock; returns VpsApkUpdateInfo if reachable & present, or null.
  Future<VpsApkUpdateInfo?> checkVpsApkUpdateManual() async {
    await _loadVpsPrefs();
    if (_vpsMetaUrl.isEmpty || _vpsApkUrl.isEmpty) return null;
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 12)
        ..idleTimeout = const Duration(seconds: 25);
      final req = await client.getUrl(_withCacheBuster(_vpsMetaUrl));
      req.headers.set('Cache-Control', 'no-cache');
      req.headers.set('Accept', 'application/json');
      final resp = await req.close().timeout(const Duration(seconds: 20));
      if (resp.statusCode != 200) {
        await resp.drain();
        client.close();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
      client.close();
      final decoded = jsonDecode(body);
      if (decoded is! Map) return null;
      return _parseVpsApkMeta(decoded);
    } catch (_) {
      try {
        client?.close(force: true);
      } catch (_) {}
      return null;
    }
  }

  Future<void> dismissVpsCacheBanner() async {
    final cur = vpsUpdateNotifier.value;
    _vpsDownloadUserPaused = true;
    _vpsAutoResumePending = false;
    if (_isDownloadingVpsPack) {
      pauseVpsCacheDownload(silent: true, byUser: true);
    }
    if (cur.remoteVersion.isNotEmpty) {
      _dismissedVpsVersion = cur.remoteVersion;
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_prefDismissedVpsVersion, cur.remoteVersion);
      } catch (_) {}
      unawaited(_setVpsAutoResumePrefs(userPausedVersion: cur.remoteVersion));
    }
    vpsUpdateNotifier.value = cur.copyWith(dismissed: true);
  }

  void acknowledgeVpsUpdateDone() {
    if (vpsUpdateNotifier.value.stage == 'done') {
      vpsUpdateNotifier.value = const VpsCacheUpdateState.idle();
    }
  }

  void pauseVpsCacheDownload({bool silent = false, bool byUser = false}) {
    if (byUser) {
      _vpsDownloadUserPaused = true;
      _vpsAutoResumePending = false;
      final ver = vpsUpdateNotifier.value.remoteVersion;
      if (ver.isNotEmpty) {
        unawaited(_setVpsAutoResumePrefs(userPausedVersion: ver));
      }
    }
    if (!_isDownloadingVpsPack && !byUser && silent) return;
    _vpsDownloadGen++;
    _vpsDownloadPaused = true;
    _isDownloadingVpsPack = false;
    _closeAllVpsClients();
    final st = vpsUpdateNotifier.value.stage;
    if (!silent && (st == 'downloading' || st == 'waiting' || st == 'error')) {
      vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
        stage: 'paused',
        speedMbps: 0.0,
        message: 'Update ခဏရပ်ထားပါသည်',
      );
    }
  }

  Future<void> _truncateFileTo(File file, int targetLen) async {
    if (!await file.exists()) return;
    final safeLen = targetLen < 0 ? 0 : targetLen;
    final raf = await file.open(mode: FileMode.writeOnlyAppend);
    try {
      await raf.truncate(safeLen);
      await raf.flush();
    } finally {
      await raf.close();
    }
  }

  Future<bool> _sleepVpsBackoff(int seconds, int myGen) async {
    final int steps = seconds * 4;
    for (int i = 0; i < steps; i++) {
      if (_vpsDownloadGen != myGen || _vpsDownloadPaused || _isOnline) {
        return false;
      }
      await Future.delayed(const Duration(milliseconds: 250));
    }
    return _vpsDownloadGen == myGen && !_vpsDownloadPaused && !_isOnline;
  }

  Future<bool> _probeVpsReachable() async {
    final target = _vpsMetaUrl.isNotEmpty ? _vpsMetaUrl : _vpsPackUrl;
    if (target.isEmpty) return false;
    HttpClient? client;
    try {
      client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 4)
        ..idleTimeout = const Duration(seconds: 6)
        ..autoUncompress = false;
      final req = await client.getUrl(_withCacheBuster(target));
      req.headers.set('Cache-Control', 'no-cache');
      req.headers.set('Accept-Encoding', 'identity');
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final resp = await req.close().timeout(const Duration(seconds: 6));
      final code = resp.statusCode;
      try {
        await resp.drain().timeout(const Duration(milliseconds: 500));
      } catch (_) {}
      client.close(force: true);
      return code == HttpStatus.ok ||
          code == HttpStatus.partialContent ||
          code == HttpStatus.requestedRangeNotSatisfiable;
    } catch (_) {
      try {
        client?.close(force: true);
      } catch (_) {}
      return false;
    }
  }

  Future<void> _maybeAutoResumeVpsPack({bool forceNow = false}) async {
    if (_isOnline || _isDownloadingVpsPack || _vpsDownloadUserPaused || _isProbingVps) {
      return;
    }
    await _loadVpsPrefs();
    final st = vpsUpdateNotifier.value;
    final bool hasCandidateState = _vpsAutoResumePending ||
        st.stage == 'waiting' ||
        (st.remoteVersion.isNotEmpty &&
            st.downloadedBytes > 0 &&
            st.stage != 'done' &&
            st.stage != 'verifying' &&
            _vpsUserPausedVersion != st.remoteVersion &&
            _dismissedVpsVersion != st.remoteVersion) ||
        (st.remoteVersion.isNotEmpty &&
            _vpsAutoResumeVersion == st.remoteVersion &&
            _vpsUserPausedVersion != st.remoteVersion &&
            _dismissedVpsVersion != st.remoteVersion &&
            st.stage != 'done' &&
            st.stage != 'verifying');
    if (!hasCandidateState) return;
    if (st.remoteVersion.isNotEmpty && _vpsUserPausedVersion == st.remoteVersion) {
      return;
    }
    if (!forceNow && DateTime.now().difference(_lastVpsAutoRetryAt) < const Duration(seconds: 6)) {
      return;
    }
    _lastVpsAutoRetryAt = DateTime.now();
    _isProbingVps = true;
    bool reachable = false;
    try {
      reachable = await _probeVpsReachable();
    } finally {
      _isProbingVps = false;
    }
    if (!reachable || _isOnline || _isDownloadingVpsPack || _vpsDownloadUserPaused) {
      return;
    }
    await startVpsCacheDownload(autoTriggered: true);
  }

  /// Called by main.dart when app returns to foreground (AppLifecycleState.resumed).
  Future<void> onAppResumed() async {
    if (!_isOnline && !_isDownloadingVpsPack && !_vpsDownloadUserPaused) {
      await _maybeAutoResumeVpsPack(forceNow: true);
    }
  }

  Future<void> _copyFileStreaming(File src, File dst) async {
    final parent = dst.parent;
    if (!await parent.exists()) {
      await parent.create(recursive: true);
    }
    final sink = dst.openWrite(mode: FileMode.write);
    try {
      await sink.addStream(src.openRead());
      await sink.flush();
    } finally {
      await sink.close();
    }
  }

  Future<bool> _verifyAndInstallVpsPack({
    required File tmpFile,
    required String remoteVersion,
    required int expectedBytes,
    required String expectedSha256,
    required int itemCount,
  }) async {
    if (!await tmpFile.exists()) {
      await _deleteVpsPartialFiles();
      throw const FormatException('ဒေါင်းထားသော temp ဖိုင် မတွေ့ပါ — ပြန်စမ်းပါ');
    }
    final int actualLen = await tmpFile.length();
    if (actualLen < 16) {
      await _deleteVpsPartialFiles();
      throw const FormatException('ဒေါင်းလုဒ်ဖိုင် မပြည့်စုံပါ — ပြန်စမ်းပါ');
    }
    if (expectedBytes > 0 && actualLen != expectedBytes) {
      await _deleteVpsPartialFiles();
      final actMb = (actualLen / (1024 * 1024)).toStringAsFixed(2);
      final expMb = (expectedBytes / (1024 * 1024)).toStringAsFixed(2);
      throw FormatException(
        'ဖိုင်အရွယ်အစား မကိုက်ညီပါ ($actMb MB ≠ $expMb MB) — VPS cache နှင့် meta မတူနိုင်ပါ',
      );
    }

    // Check DPK1 magic header
    final hdrRaf = await tmpFile.open(mode: FileMode.read);
    final hdr = await hdrRaf.read(4);
    await hdrRaf.close();
    if (hdr.length < 4 ||
        hdr[0] != 0x44 || // D
        hdr[1] != 0x50 || // P
        hdr[2] != 0x4B || // K
        hdr[3] != 0x31) { // 1
      await _deleteVpsPartialFiles();
      throw const FormatException('DPK1 header မမှန်ပါ — VPS Download Link ပြန်စစ်ပါ');
    }

    // Verify SHA-256 via low-memory streaming compute() isolate (<128 KB RAM)
    if (expectedSha256.isNotEmpty) {
      final actualSha = await compute(_computeFileSha256Isolate, tmpFile.path);
      if (actualSha.isEmpty || actualSha.toLowerCase() != expectedSha256.toLowerCase()) {
        await _deleteVpsPartialFiles();
        throw const FormatException('SHA-256 မကိုက်ညီပါ — ပြန်လည်ဒေါင်းလုဒ်ဆွဲပါ');
      }
    }

    // Preserve cached user copied_movies & history JSON so "ကူးဖူးသည်" badges stay intact at home
    final Map<String, String> preservedUserPages = {};
    try {
      final userName = await _getSavedUserName();
      if (userName.isNotEmpty && _pagesDir != null) {
        for (final rel in [
          '/api/user/copied_movies?name=${Uri.encodeComponent(userName)}',
          '/api/user/history?name=${Uri.encodeComponent(userName)}',
        ]) {
          final k = _hashKey(_normalizeRouteKey(Uri.parse('http://127.0.0.1:1000$rel')));
          final f = File('${_pagesDir!.path}/$k.json');
          if (await f.exists()) {
            preservedUserPages['$k.json'] = await f.readAsString();
          }
        }
      }
    } catch (_) {}

    final bakFile = File('${_dpkFile.path}.bak');
    bool backedUp = false;
    _isSwappingDpk = true;
    try {
      await _closeDpkReader();
      bool swapped = false;
      Object? lastSwapErr;

      // Strategy 1: Atomic backup + rename
      try {
        if (await bakFile.exists()) {
          try { await bakFile.delete(); } catch (_) {}
        }
        if (await _dpkFile.exists()) {
          await _dpkFile.rename(bakFile.path);
          backedUp = true;
        }
        await tmpFile.rename(_dpkFile.path);
        swapped = true;
      } catch (e1) {
        lastSwapErr = e1;
        debugPrint('[OfflineCache] VPS swap strategy 1 (rename) failed: $e1');
      }

      // Strategy 2: Delete existing cache.dpk directly then rename tmpFile
      if (!swapped) {
        try {
          if (await _dpkFile.exists()) {
            await _dpkFile.delete();
          }
          await tmpFile.rename(_dpkFile.path);
          swapped = true;
        } catch (e2) {
          lastSwapErr = e2;
          debugPrint('[OfflineCache] VPS swap strategy 2 (delete+rename) failed: $e2');
        }
      }

      // Strategy 3: Stream-copy tmpFile directly over cache.dpk (works on Android FUSE where rename fails)
      if (!swapped) {
        try {
          await _copyFileStreaming(tmpFile, _dpkFile);
          try {
            if (await tmpFile.exists()) await tmpFile.delete();
          } catch (_) {}
          swapped = true;
        } catch (e3) {
          lastSwapErr = e3;
          debugPrint('[OfflineCache] VPS swap strategy 3 (stream-copy) failed: $e3');
        }
      }

      if (!swapped) {
        if (backedUp && !await _dpkFile.exists() && await bakFile.exists()) {
          try {
            await bakFile.rename(_dpkFile.path);
          } catch (_) {}
        }
        _isSwappingDpk = false;
        await _loadDpkIndex();
        final errStr = (lastSwapErr ?? '').toString();
        if (errStr.toLowerCase().contains('permission') ||
            errStr.toLowerCase().contains('operation not permitted') ||
            errStr.toLowerCase().contains('errno = 13')) {
          throw const FormatException(
            'ဖုန်း Storage ခွင့်ပြုချက် မရှိသေးပါ — SETTING တွင် Offline Cache ရှင်းပြီး ထပ်စမ်းပါ',
          );
        }
        throw FormatException('ဖိုင်အစားထိုးမရပါ ($errStr)');
      }
    } finally {
      _isSwappingDpk = false;
    }

    final bool loaded = await _loadDpkIndex();
    if (!loaded) {
      // Roll back safely to previous good cache.dpk
      if (backedUp && await bakFile.exists()) {
        try {
          if (await _dpkFile.exists()) await _dpkFile.delete();
          await bakFile.rename(_dpkFile.path);
        } catch (_) {}
      }
      await _deleteVpsPartialFiles();
      await _loadDpkIndex();
      throw const FormatException('cache.dpk Index ဖတ်မရပါ (မူလ cache ပြန်ထားပြီးပါပြီ)');
    }

    try {
      if (await bakFile.exists()) await bakFile.delete();
    } catch (_) {}
    try {
      if (await _vpsTempMetaFile.exists()) await _vpsTempMetaFile.delete();
    } catch (_) {}
    await _deleteVpsPartsDir();

    await _resetLooseCacheDirsFast();
    if (preservedUserPages.isNotEmpty && _pagesDir != null) {
      for (final entry in preservedUserPages.entries) {
        try {
          await File('${_pagesDir!.path}/${entry.key}').writeAsString(entry.value);
        } catch (_) {}
      }
    }

    await _saveInstalledPackMeta(
      version: remoteVersion,
      sizeBytes: actualLen,
      sha256: expectedSha256,
      itemCount: itemCount,
    );
    await buildPosterIndex();
    unawaited(getCacheSizeBytes());
    catalogSyncCompletedVersion.value++;
    return true;
  }

  /// Downloads `cache.dpk` from the VPS FileBrowser direct link using:
  /// - 3 parallel workers with 2 MB bounded HTTP Range segments (`GET` only; never `HEAD`)
  /// - Fresh TCP connection per segment (`persistentConnection = false`, `Connection: close`)
  ///   to eliminate ISP / Cloudflare Tunnel long-stream burst throttling
  /// - Adaptive Low-Speed Watchdog (auto-reconnects throttled sockets in ~0.3s, backs off on genuinely slow 3G)
  /// - Automatic HTTP 429/503 concurrency backoff (3 -> 1) and 200 OK single-stream fallback
  /// - Crash-safe in-order segment merge (`cache.dpk.vps.parts/` -> `cache.dpk.vps.download`)
  /// - Auto-retry exponential backoff + waiting-for-network auto-resume + `DPK1` / `SHA-256` verification
  Future<bool> startVpsCacheDownload({bool autoTriggered = false}) async {
    if (_isDownloadingVpsPack) return true;
    if (_isOnline) {
      // Already on Shop LAN — use fast local server sync instead of internet data
      if (_activeUpstreamHost != null) {
        unawaited(syncCatalogInBackground(_activeUpstreamHost!, forceRestart: true));
      }
      return false;
    }

    await _loadVpsPrefs();
    var state = vpsUpdateNotifier.value;
    if (state.remoteVersion.isEmpty || state.sizeBytes <= 0) {
      await checkVpsCacheUpdate(manual: !autoTriggered);
      state = vpsUpdateNotifier.value;
    }
    if (_isDownloadingVpsPack) return true;
    if (_isOnline) return false;
    if (state.remoteVersion.isEmpty || state.sizeBytes <= 0 || _vpsPackUrl.isEmpty) {
      return false;
    }

    if (autoTriggered &&
        (_vpsDownloadUserPaused || _vpsUserPausedVersion == state.remoteVersion)) {
      return false;
    }

    final int myGen = ++_vpsDownloadGen;
    _isDownloadingVpsPack = true;
    _vpsDownloadPaused = false;
    if (!autoTriggered) {
      _vpsDownloadUserPaused = false;
      _vpsAutoResumePending = true;
      unawaited(_setVpsAutoResumePrefs(
        autoResumeVersion: state.remoteVersion,
        userPausedVersion: '',
      ));
    } else {
      _vpsAutoResumePending = true;
    }

    final String remoteVersion = state.remoteVersion;
    final int expectedBytes = state.sizeBytes;
    final String expectedSha = state.remoteSha256;
    final int itemCount = state.itemCount;
    final String updatedAt = state.updatedAt;
    final String dlUrl = _vpsPackUrl;
    final int initialBytes = state.downloadedBytes.clamp(
      0,
      expectedBytes > 0 ? expectedBytes : state.downloadedBytes,
    );
    final tmpFile = _vpsTempFile;
    final partsDir = _vpsPartsDir;
    final Future<void>? prevTask = _activeVpsTask;

    vpsUpdateNotifier.value = VpsCacheUpdateState(
      stage: 'downloading',
      dismissed: false,
      remoteVersion: remoteVersion,
      remoteSha256: expectedSha,
      sizeBytes: expectedBytes,
      downloadedBytes: initialBytes,
      progress: expectedBytes > 0 ? (initialBytes / expectedBytes).clamp(0.0, 0.99) : 0.0,
      itemCount: itemCount,
      updatedAt: updatedAt,
      speedMbps: 0.0,
      message: initialBytes > 0
          ? 'ရောက်သည့်နေရာမှ ဆက်ဒေါင်းနေပါသည်...'
          : 'VPS မှ ဒေါင်းလုဒ် စတင်နေပါသည်...',
    );

    final Completer<void> taskDone = Completer<void>();
    final Future<void> myTask = taskDone.future;
    _activeVpsTask = myTask;

    unawaited(() async {
      const int defaultChunkSize = 2 * 1024 * 1024; // 2 MB bounded fresh-TCP segments
      const int maxWorkersCfg = 3;
      const int workerFlushLimit = 512 * 1024; // 512 KB per worker (max 1.5 MB RAM across 3 workers)
      const int singleFlushLimit = 1024 * 1024; // 1 MB buffer for single-stream fallback
      const List<int> backoffSecs = [2, 4, 6, 10, 15, 20];

      int committed = 0;
      String savedEtag = '';
      String savedLastMod = '';
      int chunkSize = defaultChunkSize;
      bool restartedZero = false;
      bool forceSingleStream = false;

      bool isStopped() => _vpsDownloadGen != myGen || _vpsDownloadPaused || _isOnline;

      try {
        // Wait for any previous paused task to finish flushing/closing sockets & files
        if (prevTask != null) {
          try {
            await prevTask.timeout(const Duration(seconds: 6));
          } catch (_) {}
        }
        if (isStopped()) return;

        final pm = await _readVpsPartialMeta(
          url: dlUrl,
          version: remoteVersion,
          sizeBytes: expectedBytes,
          sha256: expectedSha,
        );
        if (isStopped()) return;

        if (pm.matched) {
          committed = pm.committedBytes;
          savedEtag = pm.etag;
          savedLastMod = pm.lastModified;
          if (pm.chunkSize >= 512 * 1024 && pm.chunkSize <= 8 * 1024 * 1024) {
            chunkSize = pm.chunkSize;
          }
          // Ensure tmpFile has no partial tail beyond saved committed offset
          if (await tmpFile.exists()) {
            final curLen = await tmpFile.length();
            if (curLen > committed) {
              await _truncateFileTo(tmpFile, committed);
            } else if (curLen < committed) {
              committed = curLen;
              await _deleteVpsPartsDir();
            }
          } else if (committed > 0) {
            committed = 0;
            await _deleteVpsPartsDir();
          }
        } else {
          // Meta mismatch or missing (new version uploaded) -> clean slate
          await _deleteVpsPartialFiles();
          committed = 0;
          savedEtag = '';
          savedLastMod = '';
          chunkSize = defaultChunkSize;
        }

        final parentDir = tmpFile.parent;
        if (!await parentDir.exists()) {
          await parentDir.create(recursive: true);
        }

        final int preDisplayBytes =
            (committed + await _sumVpsPartsBytes(committed, expectedBytes))
                .clamp(0, expectedBytes > 0 ? expectedBytes : committed);

        vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
          stage: 'downloading',
          dismissed: false,
          downloadedBytes: preDisplayBytes,
          progress: expectedBytes > 0
              ? (preDisplayBytes / expectedBytes).clamp(0.0, 0.99)
              : 0.0,
          speedMbps: 0.0,
          message: '',
        );

        final Uri reqUri = _withVersionParam(dlUrl, remoteVersion);

        while (!isStopped()) {
          if (expectedBytes > 0 && committed >= expectedBytes) {
            break;
          }

          // ---------------- SINGLE-STREAM FALLBACK (when server ignores Range / returns 200 OK) ----------------
          if (forceSingleStream) {
            bool hitWaiting = false;
            int retryAttempt = 0;
            // Non-Range fallback does not use slow-speed reconnects

            while (!isStopped()) {
              if (expectedBytes > 0 && committed >= expectedBytes) break;

              HttpClient? client;
              RandomAccessFile? raf;
              int attemptBytes = 0;


              try {
                client = HttpClient()
                  ..connectionTimeout = const Duration(seconds: 20)
                  ..idleTimeout = const Duration(seconds: 30)
                  ..autoUncompress = false;
                _activeVpsClients.add(client);

                final req = await client.getUrl(reqUri).timeout(const Duration(seconds: 20));
                req.persistentConnection = false;
                req.headers.set('Connection', 'close');
                req.headers.set('Cache-Control', 'no-cache');
                req.headers.set('Accept-Encoding', 'identity');
                final resp = await req.close().timeout(const Duration(seconds: 30));

                if (resp.statusCode != HttpStatus.ok) {
                  final code = resp.statusCode;
                  try {
                    await resp.drain().timeout(const Duration(milliseconds: 500));
                  } catch (_) {}
                  if (code == 404 || code == 410) {
                    await _deleteVpsPartialFiles();
                    throw FormatException(
                      'Download Link မတွေ့ပါ (HTTP $code) — ဆိုင်သို့ ပြန်ချိတ်ပြီး Link အသစ်ယူပါ',
                    );
                  }
                  throw HttpException('Server Error (HTTP $code)');
                }

                // Non-Range 200 OK always starts cleanly from byte 0
                committed = 0;
                raf = await tmpFile.open(mode: FileMode.write);
                final writeBuf = BytesBuilder(copy: false);
                int downloaded = 0;
                int bytesSinceSpeed = 0;
                double smoothMbps = 0.0;
                final DateTime segStart = DateTime.now();
                DateTime lastUiTick = DateTime.fromMillisecondsSinceEpoch(0);
                DateTime lastSpeedTick = segStart;
                DateTime lastMetaTick = segStart;

                await _saveVpsPartialMeta(
                  url: dlUrl,
                  version: remoteVersion,
                  sizeBytes: expectedBytes,
                  sha256: expectedSha,
                  downloadedBytes: 0,
                  chunkSize: chunkSize,
                );

                try {
                  await for (final chunk in resp.timeout(const Duration(seconds: 25))) {
                    if (isStopped()) break;
                    writeBuf.add(chunk);
                    downloaded += chunk.length;
                    attemptBytes += chunk.length;
                    bytesSinceSpeed += chunk.length;

                    if (writeBuf.length >= singleFlushLimit) {
                      final bytes = writeBuf.takeBytes();
                      await raf.writeFrom(bytes);
                      committed += bytes.length;
                      if (attemptBytes >= 128 * 1024) retryAttempt = 0;
                    }

                    final now = DateTime.now();
                    final dtSec = now.difference(lastSpeedTick).inMilliseconds / 1000.0;
                    if (dtSec >= 0.5) {
                      final instBps = bytesSinceSpeed / dtSec;
                      final instMbps = instBps / (1024 * 1024);
                      smoothMbps = smoothMbps <= 0 ? instMbps : (smoothMbps * 0.45 + instMbps * 0.55);

                      bytesSinceSpeed = 0;
                      lastSpeedTick = now;
                    }

                    // Non-Range 200 OK stream: rely on 25s silence timeout (reconnecting would restart from 0)

                    if (now.difference(lastMetaTick) >= const Duration(seconds: 5)) {
                      lastMetaTick = now;
                      await _saveVpsPartialMeta(
                        url: dlUrl,
                        version: remoteVersion,
                        sizeBytes: expectedBytes,
                        sha256: expectedSha,
                        downloadedBytes: committed,
                        chunkSize: chunkSize,
                      );
                    }

                    if (now.difference(lastUiTick) >= const Duration(milliseconds: 250)) {
                      lastUiTick = now;
                      vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
                        stage: 'downloading',
                        dismissed: false,
                        downloadedBytes: downloaded,
                        progress: expectedBytes > 0
                            ? (downloaded / expectedBytes).clamp(0.0, 0.99)
                            : 0.0,
                        speedMbps: smoothMbps,
                        message: '',
                      );
                    }
                  }
                } finally {
                  if (writeBuf.isNotEmpty) {
                    try {
                      final rem = writeBuf.takeBytes();
                      await raf.writeFrom(rem);
                      committed += rem.length;
                    } catch (_) {}
                  }
                  try {
                    await raf.flush();
                  } catch (_) {}
                  try {
                    await raf.close();
                  } catch (_) {}
                  raf = null;
                  await _saveVpsPartialMeta(
                    url: dlUrl,
                    version: remoteVersion,
                    sizeBytes: expectedBytes,
                    sha256: expectedSha,
                    downloadedBytes: committed,
                    chunkSize: chunkSize,
                  );
                }

                if (isStopped()) return;
                if (expectedBytes > 0 && committed < expectedBytes) {
                  throw const HttpException('Connection closed early');
                }
                break;
              } catch (e) {

                try {
                  await raf?.close();
                } catch (_) {}
                if (client != null) {
                  try {
                    client.close(force: true);
                  } catch (_) {}
                  _activeVpsClients.remove(client);
                }

                if (isStopped()) {
                  if (_vpsDownloadPaused &&
                      _vpsDownloadUserPaused &&
                      _vpsDownloadGen == myGen + 1 &&
                      vpsUpdateNotifier.value.stage == 'paused') {
                    vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
                      stage: 'paused',
                      downloadedBytes: committed,
                      progress: expectedBytes > 0
                          ? (committed / expectedBytes).clamp(0.0, 0.99)
                          : 0.0,
                      speedMbps: 0.0,
                      message: 'Update ခဏရပ်ထားပါသည်',
                    );
                  }
                  return;
                }

                final String errLow = e.toString().toLowerCase();
                if (e is FormatException ||
                    errLow.contains('http 404') ||
                    errLow.contains('http 410') ||
                    errLow.contains('storage')) {
                  rethrow;
                }



                if (attemptBytes >= 128 * 1024) retryAttempt = 0;
                retryAttempt++;
                if (retryAttempt <= backoffSecs.length) {
                  final waitSec = backoffSecs[retryAttempt - 1];
                  vpsUpdateNotifier.value = VpsCacheUpdateState(
                    stage: 'downloading',
                    dismissed: false,
                    remoteVersion: remoteVersion,
                    remoteSha256: expectedSha,
                    sizeBytes: expectedBytes,
                    downloadedBytes: committed,
                    progress: expectedBytes > 0
                        ? (committed / expectedBytes).clamp(0.0, 0.99)
                        : 0.0,
                    itemCount: itemCount,
                    updatedAt: updatedAt,
                    speedMbps: 0.0,
                    message:
                        'လိုင်းခဏပြတ် — ${waitSec}s အကြာ အလိုအလျောက် ပြန်ဆက်မည် ($retryAttempt/${backoffSecs.length})',
                  );
                  if (!await _sleepVpsBackoff(waitSec, myGen)) return;
                  continue;
                }
                hitWaiting = true;
                break;
              } finally {
                if (client != null) {
                  try {
                    client.close(force: true);
                  } catch (_) {}
                  _activeVpsClients.remove(client);
                }
              }
            }

            if (isStopped()) return;
            if (hitWaiting) {
              _vpsAutoResumePending = true;
              vpsUpdateNotifier.value = VpsCacheUpdateState(
                stage: 'waiting',
                dismissed: false,
                remoteVersion: remoteVersion,
                remoteSha256: expectedSha,
                sizeBytes: expectedBytes,
                downloadedBytes: committed,
                progress: expectedBytes > 0
                    ? (committed / expectedBytes).clamp(0.0, 0.99)
                    : 0.0,
                itemCount: itemCount,
                updatedAt: updatedAt,
                speedMbps: 0.0,
                message:
                    'အင်တာနက်လိုင်း ပြန်တက်ရန် စောင့်နေသည် — လိုင်းရသည်နှင့် အလိုအလျောက် ဆက်ဒေါင်းပါမည်',
              );
              return;
            }
            break; // Completed single-stream!
          }

          // ---------------- 3-WORKER 2 MB SEGMENTED RANGE DOWNLOAD (FRESH TCP PER SEGMENT) ----------------
          if (!await partsDir.exists()) {
            await partsDir.create(recursive: true);
          }

          // Build deterministic 2 MB segment plan for [committed, expectedBytes - 1]
          final List<_VpsSegItem> segments = [];
          final Set<String> expectedPartNames = <String>{};
          int cursor = committed;
          int segIdx = 0;
          while (cursor < expectedBytes) {
            final int nextBoundary = ((cursor ~/ chunkSize) + 1) * chunkSize;
            final int endInclusive = math.min(nextBoundary, expectedBytes) - 1;
            final String partName = 'seg_${cursor}_$endInclusive.part';
            expectedPartNames.add(partName);
            final File pFile = File('${partsDir.path}/$partName');
            int existingLen = 0;
            bool isDone = false;
            final int segLen = endInclusive - cursor + 1;
            if (await pFile.exists()) {
              final int fLen = await pFile.length();
              if (fLen == segLen) {
                existingLen = segLen;
                isDone = true;
              } else if (fLen > 0 && fLen < segLen) {
                existingLen = fLen;
              } else {
                try {
                  await pFile.delete();
                } catch (_) {}
              }
            }
            segments.add(_VpsSegItem(
              index: segIdx,
              start: cursor,
              end: endInclusive,
              partFile: pFile,
              bytes: existingLen,
              done: isDone,
            ));
            cursor = endInclusive + 1;
            segIdx++;
          }

          // Remove stale .part files outside the current plan
          try {
            await for (final entity in partsDir.list(followLinks: false)) {
              if (entity is File) {
                final name = entity.path.split('/').last;
                if (!expectedPartNames.contains(name)) {
                  try {
                    await entity.delete();
                  } catch (_) {}
                }
              }
            }
          } catch (_) {}

          int nextPickIdx = 0;
          int nextMergeIdx = 0;
          int activeMaxWorkers = maxWorkersCfg;
          int globalConsecFail = 0;
          int bytesSinceSpeed = 0;
          double smoothMbps = 0.0;
          double peakWorkerBps = 0.0;
          DateTime lastSpeedTick = DateTime.now();
          DateTime lastUiTick = DateTime.fromMillisecondsSinceEpoch(0);
          DateTime lastGlobalProgressAt = DateTime.now();

          bool stopLoop = false;
          bool restartRequested = false;
          bool switchSingleStream = false;
          bool enterWaitingMode = false;
          Object? fatalErr;

          final List<_VpsSegItem> retryQueue = [];
          final Completer<bool> firstHeaderReady = Completer<bool>();
          Future<void> mergeChain = Future<void>.value();

          int calcTotalDisplayedBytes() {
            int unmerged = 0;
            for (int i = nextMergeIdx; i < segments.length; i++) {
              unmerged += segments[i].bytes;
            }
            final int totalNow = committed + unmerged;
            return totalNow > expectedBytes ? expectedBytes : totalNow;
          }

          void pushUiUpdate({bool force = false, String message = ''}) {
            if (isStopped() || stopLoop) return;
            final now = DateTime.now();
            final dtSec = now.difference(lastSpeedTick).inMilliseconds / 1000.0;
            if (dtSec >= 0.45) {
              final double instMbps = (bytesSinceSpeed / (1024 * 1024)) / dtSec;
              smoothMbps = smoothMbps <= 0 ? instMbps : (smoothMbps * 0.45 + instMbps * 0.55);
              bytesSinceSpeed = 0;
              lastSpeedTick = now;
            }
            if (!force && now.difference(lastUiTick) < const Duration(milliseconds: 250)) {
              return;
            }
            lastUiTick = now;
            final int dlNow = calcTotalDisplayedBytes();
            vpsUpdateNotifier.value = VpsCacheUpdateState(
              stage: 'downloading',
              dismissed: false,
              remoteVersion: remoteVersion,
              remoteSha256: expectedSha,
              sizeBytes: expectedBytes,
              downloadedBytes: dlNow,
              progress: expectedBytes > 0 ? (dlNow / expectedBytes).clamp(0.0, 0.99) : 0.0,
              itemCount: itemCount,
              updatedAt: updatedAt,
              speedMbps: smoothMbps,
              message: message,
            );
          }

          Future<void> drainCompletedMerges() async {
            while (nextMergeIdx < segments.length &&
                segments[nextMergeIdx].done &&
                !isStopped() &&
                !stopLoop) {
              final _VpsSegItem seg = segments[nextMergeIdx];
              final int segLen = seg.length;
              RandomAccessFile? srcRaf;
              RandomAccessFile? dstRaf;
              try {
                if (!await seg.partFile.exists() || await seg.partFile.length() != segLen) {
                  seg.done = false;
                  seg.bytes = 0;
                  try {
                    if (await seg.partFile.exists()) await seg.partFile.delete();
                  } catch (_) {}
                  retryQueue.insert(0, seg);
                  return;
                }

                if (await tmpFile.exists()) {
                  final int curLen = await tmpFile.length();
                  if (curLen > committed) {
                    await _truncateFileTo(tmpFile, committed);
                  } else if (curLen < committed) {
                    throw const HttpException('Partial base file shorter than offset');
                  }
                } else if (committed > 0) {
                  throw const HttpException('Partial base file missing');
                }

                srcRaf = await seg.partFile.open(mode: FileMode.read);
                dstRaf = await tmpFile.open(mode: FileMode.append);
                final Uint8List copyBuf = Uint8List(512 * 1024);
                int copied = 0;
                while (true) {
                  final int n = await srcRaf.readInto(copyBuf);
                  if (n == 0) break;
                  await dstRaf.writeFrom(copyBuf, 0, n);
                  copied += n;
                }
                await dstRaf.flush();
                await dstRaf.close();
                dstRaf = null;
                await srcRaf.close();
                srcRaf = null;

                if (copied != segLen) {
                  throw const HttpException('Segment merge size mismatch');
                }

                // Atomically advance contiguous committed offset BEFORE saving meta & deleting part
                committed += segLen;
                nextMergeIdx++;
                await _saveVpsPartialMeta(
                  url: dlUrl,
                  version: remoteVersion,
                  sizeBytes: expectedBytes,
                  sha256: expectedSha,
                  downloadedBytes: committed,
                  etag: savedEtag,
                  lastModified: savedLastMod,
                  chunkSize: chunkSize,
                );
                try {
                  if (await seg.partFile.exists()) await seg.partFile.delete();
                } catch (_) {}
              } catch (e) {
                try {
                  await dstRaf?.close();
                } catch (_) {}
                try {
                  await srcRaf?.close();
                } catch (_) {}
                try {
                  if (await tmpFile.exists() && await tmpFile.length() > committed) {
                    await _truncateFileTo(tmpFile, committed);
                  }
                } catch (_) {}
                final String el = e.toString().toLowerCase();
                if (el.contains('no space') ||
                    el.contains('enospc') ||
                    el.contains('permission') ||
                    el.contains('errno = 13')) {
                  fatalErr = const FormatException(
                    'ဖုန်း Storage နေရာမလောက်ပါ (သို့) ခွင့်ပြုချက် မရှိပါ',
                  );
                } else {
                  fatalErr = e;
                }
                stopLoop = true;
                _closeAllVpsClients();
                return;
              }
            }
          }

          Future<void> scheduleMerge() {
            mergeChain = mergeChain.then((_) => drainCompletedMerges());
            return mergeChain;
          }

          // Merge any already-completed segments left over from a previous pause/crash
          await scheduleMerge();
          if (isStopped()) return;
          if (fatalErr != null) throw fatalErr!;
          if (committed >= expectedBytes) break;

          _VpsSegItem? pickNextSegment() {
            if (retryQueue.isNotEmpty) {
              return retryQueue.removeAt(0);
            }
            while (nextPickIdx < segments.length) {
              final cand = segments[nextPickIdx++];
              if (!cand.done) return cand;
            }
            return null;
          }

          Future<void> workerLoop(int workerId) async {
            try {
              while (!isStopped() && !stopLoop) {
                if (workerId >= activeMaxWorkers && workerId > 0) {
                  return;
                }
                final _VpsSegItem? seg = pickNextSegment();
                if (seg == null) {
                  return;
                }

                HttpClient? client;
                RandomAccessFile? segRaf;
                int attemptBytesWritten = 0;
                int flushedBytes = seg.bytes;
                bool slowTriggered = false;
                bool needRequeue = false;
                int requeueDelayMs = 0;
                bool resetGlobalFail = false;

                try {
                  if (await seg.partFile.exists()) {
                    final int fLen = await seg.partFile.length();
                    if (fLen == seg.length) {
                      seg.bytes = seg.length;
                      seg.done = true;
                      await scheduleMerge();
                      continue;
                    } else if (fLen > seg.length) {
                      try {
                        await seg.partFile.delete();
                      } catch (_) {}
                      seg.bytes = 0;
                      flushedBytes = 0;
                    } else {
                      seg.bytes = fLen;
                      flushedBytes = fLen;
                    }
                  } else {
                    seg.bytes = 0;
                    flushedBytes = 0;
                  }

                  final int reqStart = seg.start + seg.bytes;
                  final int reqEnd = seg.end;
                  if (reqStart > reqEnd) {
                    seg.done = true;
                    await scheduleMerge();
                    continue;
                  }

                  client = HttpClient()
                    ..connectionTimeout = const Duration(seconds: 20)
                    ..idleTimeout = const Duration(seconds: 30)
                    ..autoUncompress = false;
                  _activeVpsClients.add(client);

                  final req = await client.getUrl(reqUri).timeout(const Duration(seconds: 20));
                  req.persistentConnection = false;
                  req.headers.set('Connection', 'close');
                  req.headers.set('Cache-Control', 'no-cache');
                  req.headers.set('Accept-Encoding', 'identity');
                  req.headers.set(HttpHeaders.rangeHeader, 'bytes=$reqStart-$reqEnd');
                  final resp = await req.close().timeout(const Duration(seconds: 30));

                  if (isStopped() || stopLoop) {
                    try {
                      await resp.drain().timeout(const Duration(milliseconds: 300));
                    } catch (_) {}
                    return;
                  }

                  if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
                    final crTotal = _parseContentRangeTotal(resp.headers.value('content-range'));
                    try {
                      await resp.drain().timeout(const Duration(milliseconds: 400));
                    } catch (_) {}
                    if (crTotal != null && crTotal != expectedBytes && !restartedZero) {
                      restartRequested = true;
                      stopLoop = true;
                      _closeAllVpsClients();
                      return;
                    }
                    try {
                      if (await seg.partFile.exists()) await seg.partFile.delete();
                    } catch (_) {}
                    seg.bytes = 0;
                    needRequeue = true;
                    requeueDelayMs = 400;
                    throw const HttpException('HTTP 416 on segment');
                  }

                  if (resp.statusCode == HttpStatus.ok) {
                    try {
                      await resp.drain().timeout(const Duration(milliseconds: 400));
                    } catch (_) {}
                    if (!firstHeaderReady.isCompleted) {
                      switchSingleStream = true;
                      stopLoop = true;
                      firstHeaderReady.complete(false);
                      _closeAllVpsClients();
                      return;
                    }
                    activeMaxWorkers = 1;
                    needRequeue = true;
                    requeueDelayMs = 1500;
                    throw const HttpException('Unexpected HTTP 200 on ranged segment');
                  }

                  if (resp.statusCode != HttpStatus.partialContent) {
                    final code = resp.statusCode;
                    try {
                      await resp.drain().timeout(const Duration(milliseconds: 400));
                    } catch (_) {}
                    if (code == 404 || code == 410) {
                      await _deleteVpsPartialFiles();
                      fatalErr = FormatException(
                        'Download Link မတွေ့ပါ (HTTP $code) — ဆိုင်သို့ ပြန်ချိတ်ပြီး Link အသစ်ယူပါ',
                      );
                      stopLoop = true;
                      _closeAllVpsClients();
                      return;
                    }
                    if (code == 429 || code == 503) {
                      activeMaxWorkers = 1;
                      needRequeue = true;
                      requeueDelayMs = 3000;
                      throw HttpException('Server busy (HTTP $code)');
                    }
                    throw HttpException('Server Error (HTTP $code)');
                  }

                  final int? crStart = _parseContentRangeStart(resp.headers.value('content-range'));
                  final int? crTotal = _parseContentRangeTotal(resp.headers.value('content-range'));
                  final String respEtag = _normalizeVpsEtag(resp.headers.value('etag') ?? '');
                  final String respLastMod = (resp.headers.value('last-modified') ?? '').trim();

                  final bool etagChanged =
                      savedEtag.isNotEmpty && respEtag.isNotEmpty && savedEtag != respEtag;
                  final bool lastModChanged = savedLastMod.isNotEmpty &&
                      respLastMod.isNotEmpty &&
                      savedLastMod != respLastMod;
                  final bool totalChanged =
                      expectedBytes > 0 && crTotal != null && crTotal != expectedBytes;

                  if (etagChanged || lastModChanged || totalChanged) {
                    try {
                      await resp.drain().timeout(const Duration(milliseconds: 400));
                    } catch (_) {}
                    if (!restartedZero) {
                      restartRequested = true;
                      stopLoop = true;
                      _closeAllVpsClients();
                      return;
                    }
                    fatalErr = const FormatException(
                      'VPS ဖိုင်ပြောင်းလဲသွားပါသည် — Update ကို ပြန်စမ်းပေးပါ',
                    );
                    stopLoop = true;
                    _closeAllVpsClients();
                    return;
                  }

                  if (crStart != null && crStart != reqStart) {
                    try {
                      await resp.drain().timeout(const Duration(milliseconds: 400));
                    } catch (_) {}
                    try {
                      if (await seg.partFile.exists()) await seg.partFile.delete();
                    } catch (_) {}
                    seg.bytes = 0;
                    needRequeue = true;
                    requeueDelayMs = 500;
                    throw HttpException('Content-Range mismatch ($crStart != $reqStart)');
                  }

                  if (savedEtag.isEmpty && respEtag.isNotEmpty) savedEtag = respEtag;
                  if (savedLastMod.isEmpty && respLastMod.isNotEmpty) savedLastMod = respLastMod;

                  // Persist meta immediately on first confirmed 206 so unmerged .part bytes survive early pause/kill
                  if (!firstHeaderReady.isCompleted) {
                    await _saveVpsPartialMeta(
                      url: dlUrl,
                      version: remoteVersion,
                      sizeBytes: expectedBytes,
                      sha256: expectedSha,
                      downloadedBytes: committed,
                      etag: savedEtag,
                      lastModified: savedLastMod,
                      chunkSize: chunkSize,
                    );
                    if (!firstHeaderReady.isCompleted) {
                      firstHeaderReady.complete(!isStopped() && !stopLoop);
                    }
                  }
                  if (isStopped() || stopLoop) return;

                  final bool openAppend = seg.bytes > 0;
                  segRaf = await seg.partFile.open(
                    mode: openAppend ? FileMode.append : FileMode.write,
                  );

                  final writeBuf = BytesBuilder(copy: false);
                  final DateTime segStart = DateTime.now();
                  DateTime winStart = segStart;
                  int winBytes = 0;
                  DateTime workerPeakStart = segStart;
                  int workerPeakBytes = 0;
                  final int remainingNeeded = seg.length - seg.bytes;
                  int gotThisResp = 0;

                  try {
                    await for (final chunk in resp.timeout(const Duration(seconds: 25))) {
                      if (isStopped() || stopLoop) break;
                      final int take = math.min(chunk.length, remainingNeeded - gotThisResp);
                      if (take <= 0) break;
                      final List<int> slice = (take == chunk.length)
                          ? chunk
                          : Uint8List.sublistView(
                              chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
                              0,
                              take,
                            );

                      writeBuf.add(slice);
                      gotThisResp += take;
                      seg.bytes += take;
                      attemptBytesWritten += take;
                      bytesSinceSpeed += take;
                      winBytes += take;
                      workerPeakBytes += take;
                      lastGlobalProgressAt = DateTime.now();

                      if (writeBuf.length >= workerFlushLimit) {
                        final outBytes = writeBuf.takeBytes();
                        await segRaf.writeFrom(outBytes);
                        flushedBytes += outBytes.length;
                        if (attemptBytesWritten >= 128 * 1024) {
                          globalConsecFail = 0;
                          resetGlobalFail = true;
                        }
                      }

                      final now = DateTime.now();
                      final double wpSec = now.difference(workerPeakStart).inMilliseconds / 1000.0;
                      if (wpSec >= 0.8) {
                        if (workerPeakBytes >= 128 * 1024) {
                          final double wBps = workerPeakBytes / wpSec;
                          if (wBps > peakWorkerBps) peakWorkerBps = wBps;
                        }
                        workerPeakStart = now;
                        workerPeakBytes = 0;
                      }

                      // Adaptive Low-Speed Watchdog: cut off throttled socket & reconnect fresh TCP!
                      final double winSec = now.difference(winStart).inMilliseconds / 1000.0;
                      if (winSec >= 10.0) {
                        final double winBps = winBytes / winSec;
                        final double totalSec = now.difference(segStart).inMilliseconds / 1000.0;
                        final double threshBps = peakWorkerBps >= 220 * 1024
                            ? math.min(150.0 * 1024, math.max(56.0 * 1024, peakWorkerBps * 0.22))
                            : 48.0 * 1024;
                        final bool allowWatchdog = seg.slowReconnects < 2 ||
                            (seg.slowReconnects < 3 && seg.lastSlowBps >= 85.0 * 1024);
                        if (totalSec >= 8.0 && allowWatchdog && winBps < threshBps) {
                          seg.lastSlowBps = winBps;
                          slowTriggered = true;
                          throw const _SlowVpsStreamException('Segment speed throttled');
                        }
                        winStart = now;
                        winBytes = 0;
                      }

                      pushUiUpdate();
                      if (gotThisResp >= remainingNeeded) break;
                    }
                  } finally {
                    if (writeBuf.isNotEmpty) {
                      try {
                        final rem = writeBuf.takeBytes();
                        await segRaf.writeFrom(rem);
                        flushedBytes += rem.length;
                      } catch (_) {}
                    }
                    try {
                      await segRaf.flush();
                    } catch (_) {}
                    try {
                      await segRaf.close();
                    } catch (_) {}
                    segRaf = null;
                  }

                  if (isStopped() || stopLoop) return;

                  if (flushedBytes >= seg.length) {
                    seg.bytes = seg.length;
                    seg.done = true;
                    globalConsecFail = 0;
                    pushUiUpdate(force: true);
                    await scheduleMerge();
                    continue;
                  }

                  seg.bytes = flushedBytes;
                  needRequeue = true;
                  if (attemptBytesWritten >= 128 * 1024) {
                    globalConsecFail = 0;
                    requeueDelayMs = 150;
                  } else {
                    throw const HttpException('Segment closed early');
                  }
                } catch (e) {
                  try {
                    await segRaf?.close();
                  } catch (_) {}
                  if (client != null) {
                    try {
                      client.close(force: true);
                    } catch (_) {}
                    _activeVpsClients.remove(client);
                  }

                  if (isStopped() || stopLoop) return;

                  try {
                    if (await seg.partFile.exists()) {
                      final int fLen = await seg.partFile.length();
                      if (fLen > flushedBytes) {
                        await _truncateFileTo(seg.partFile, flushedBytes);
                        seg.bytes = flushedBytes;
                      } else {
                        seg.bytes = fLen;
                      }
                    } else {
                      seg.bytes = 0;
                    }
                  } catch (_) {}

                  if (e is FormatException) {
                    fatalErr = e;
                    stopLoop = true;
                    _closeAllVpsClients();
                    return;
                  }

                  retryQueue.insert(0, seg);

                  if (slowTriggered) {
                    seg.slowReconnects++;
                    if (!await _sleepVpsBackoffMs(300, myGen)) return;
                    continue;
                  }

                  if (resetGlobalFail || attemptBytesWritten >= 128 * 1024) {
                    globalConsecFail = 0;
                    if (!await _sleepVpsBackoffMs(requeueDelayMs > 0 ? requeueDelayMs : 350, myGen)) {
                      return;
                    }
                    continue;
                  }

                  globalConsecFail++;
                  if (globalConsecFail > backoffSecs.length &&
                      DateTime.now().difference(lastGlobalProgressAt) >= const Duration(seconds: 12)) {
                    enterWaitingMode = true;
                    stopLoop = true;
                    _closeAllVpsClients();
                    return;
                  }

                  final int waitSec = requeueDelayMs > 0
                      ? math.max(1, (requeueDelayMs / 1000).ceil())
                      : backoffSecs[math.min(globalConsecFail, backoffSecs.length) - 1];
                  if (DateTime.now().difference(lastGlobalProgressAt) >= const Duration(seconds: 3)) {
                    pushUiUpdate(
                      force: true,
                      message:
                          'လိုင်းခဏပြတ် — ${waitSec}s အကြာ အလိုအလျောက် ပြန်ဆက်မည် (${math.min(globalConsecFail, backoffSecs.length)}/${backoffSecs.length})',
                    );
                  }
                  if (!await _sleepVpsBackoff(waitSec, myGen)) return;
                  continue;
                } finally {
                  if (client != null) {
                    try {
                      client.close(force: true);
                    } catch (_) {}
                    _activeVpsClients.remove(client);
                  }
                  if (needRequeue && !seg.done && !retryQueue.contains(seg) && !stopLoop && !isStopped()) {
                    retryQueue.insert(0, seg);
                  }
                }
              }
            } finally {
              if (workerId == 0 && !firstHeaderReady.isCompleted) {
                firstHeaderReady.complete(false);
              }
            }
          }

          final Future<void> w0 = workerLoop(0);
          final bool rangeOk = await firstHeaderReady.future;

          final List<Future<void>> allWorkers = [w0];
          if (rangeOk && !stopLoop && !isStopped() && activeMaxWorkers > 1) {
            for (int wid = 1; wid < activeMaxWorkers; wid++) {
              allWorkers.add(workerLoop(wid));
            }
          }
          await Future.wait(allWorkers);
          await mergeChain;

          if (isStopped()) {
            if (_vpsDownloadPaused &&
                _vpsDownloadUserPaused &&
                _vpsDownloadGen == myGen + 1 &&
                vpsUpdateNotifier.value.stage == 'paused') {
              final int dlNow = calcTotalDisplayedBytes();
              vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
                stage: 'paused',
                downloadedBytes: dlNow,
                progress: expectedBytes > 0 ? (dlNow / expectedBytes).clamp(0.0, 0.99) : 0.0,
                speedMbps: 0.0,
                message: 'Update ခဏရပ်ထားပါသည်',
              );
            }
            return;
          }

          if (fatalErr != null) {
            throw fatalErr!;
          }

          if (restartRequested && !restartedZero) {
            restartedZero = true;
            committed = 0;
            savedEtag = '';
            savedLastMod = '';
            await _deleteVpsPartialFiles();
            continue;
          }

          if (switchSingleStream) {
            forceSingleStream = true;
            await _deleteVpsPartsDir();
            continue;
          }

          if (enterWaitingMode) {
            final int dlNow = calcTotalDisplayedBytes();
            _vpsAutoResumePending = true;
            vpsUpdateNotifier.value = VpsCacheUpdateState(
              stage: 'waiting',
              dismissed: false,
              remoteVersion: remoteVersion,
              remoteSha256: expectedSha,
              sizeBytes: expectedBytes,
              downloadedBytes: dlNow,
              progress: expectedBytes > 0 ? (dlNow / expectedBytes).clamp(0.0, 0.99) : 0.0,
              itemCount: itemCount,
              updatedAt: updatedAt,
              speedMbps: 0.0,
              message:
                  'အင်တာနက်လိုင်း ပြန်တက်ရန် စောင့်နေသည် — လိုင်းရသည်နှင့် အလိုအလျောက် ဆက်ဒေါင်းပါမည်',
            );
            return;
          }

          if (committed < expectedBytes) {
            await Future.delayed(const Duration(milliseconds: 250));
            continue;
          }
          break;
        }

        if (isStopped()) return;

        vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
          stage: 'verifying',
          downloadedBytes: committed,
          progress: 0.99,
          speedMbps: 0.0,
          message: 'DPK1 / SHA-256 စစ်ဆေးနေပါသည်...',
        );

        final installed = await _verifyAndInstallVpsPack(
          tmpFile: tmpFile,
          remoteVersion: remoteVersion,
          expectedBytes: expectedBytes,
          expectedSha256: expectedSha,
          itemCount: itemCount,
        );
        if (!installed) {
          throw const FormatException('Update ဖိုင် သွင်း၍ မရပါ — ပြန်စမ်းပါ');
        }

        _vpsAutoResumePending = false;
        _vpsDownloadUserPaused = false;
        vpsUpdateNotifier.value = VpsCacheUpdateState(
          stage: 'done',
          dismissed: false,
          remoteVersion: remoteVersion,
          remoteSha256: expectedSha,
          sizeBytes: expectedBytes,
          downloadedBytes: expectedBytes,
          progress: 1.0,
          itemCount: itemCount,
          updatedAt: updatedAt,
          speedMbps: 0.0,
          message: 'Update ပြီးစီးပါပြီ',
        );
      } catch (e) {
        if (_vpsDownloadPaused || _vpsDownloadGen != myGen) {
          if (_vpsDownloadPaused &&
              _vpsDownloadUserPaused &&
              _vpsDownloadGen == myGen + 1 &&
              vpsUpdateNotifier.value.stage == 'paused') {
            final int remPartial = await _readMatchingVpsPartialBytes(
              url: dlUrl,
              version: remoteVersion,
              sizeBytes: expectedBytes,
              sha256: expectedSha,
            );
            vpsUpdateNotifier.value = vpsUpdateNotifier.value.copyWith(
              stage: 'paused',
              downloadedBytes: remPartial,
              progress: expectedBytes > 0
                  ? (remPartial / expectedBytes).clamp(0.0, 0.99)
                  : 0.0,
              speedMbps: 0.0,
              message: 'Update ခဏရပ်ထားပါသည်',
            );
          }
          return;
        }
        _vpsAutoResumePending = false;
        unawaited(_setVpsAutoResumePrefs(autoResumeVersion: ''));
        final String errText = e
            .toString()
            .replaceFirst(RegExp(r'^(HttpException|FormatException|SocketException):\s*'), '')
            .split('\n')
            .first
            .trim();
        final int remPartial = await _readMatchingVpsPartialBytes(
          url: dlUrl,
          version: remoteVersion,
          sizeBytes: expectedBytes,
          sha256: expectedSha,
        );
        vpsUpdateNotifier.value = VpsCacheUpdateState(
          stage: 'error',
          dismissed: false,
          remoteVersion: remoteVersion,
          remoteSha256: expectedSha,
          sizeBytes: expectedBytes,
          downloadedBytes: remPartial,
          progress: expectedBytes > 0 ? (remPartial / expectedBytes).clamp(0.0, 0.99) : 0.0,
          itemCount: itemCount,
          updatedAt: updatedAt,
          speedMbps: 0.0,
          message: errText,
        );
      } finally {
        if (_vpsDownloadGen == myGen) {
          _closeAllVpsClients();
          _isDownloadingVpsPack = false;
        }
        if (identical(_activeVpsTask, myTask)) {
          _activeVpsTask = null;
        }
        if (!taskDone.isCompleted) {
          taskDone.complete();
        }
      }
    }());

    return true;
  }

  Future<bool> _sleepVpsBackoffMs(int ms, int myGen) async {
    final int steps = math.max(1, (ms / 50).ceil());
    for (int i = 0; i < steps; i++) {
      if (_vpsDownloadGen != myGen || _vpsDownloadPaused || _isOnline) {
        return false;
      }
      await Future.delayed(const Duration(milliseconds: 50));
    }
    return _vpsDownloadGen == myGen && !_vpsDownloadPaused && !_isOnline;
  }

  Future<Map<String, dynamic>?> _fetchPackInfo(String host) async {
    for (int attempt = 1; attempt <= 3; attempt++) {
      HttpClient? client;
      try {
        client = HttpClient()..connectionTimeout = const Duration(milliseconds: 2500);
        final req = await client.getUrl(Uri.parse('http://$host:1000/api/cache/pack/info'));
        final resp = await req.close().timeout(const Duration(milliseconds: 3500));
        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join().timeout(const Duration(seconds: 3));
          client.close();
          final decoded = jsonDecode(body);
          if (decoded is Map) {
            final info = Map<String, dynamic>.from(decoded);
            unawaited(_syncVpsUrlsFromServerInfo(info));
            return info;
          }
        } else {
          await resp.drain().timeout(const Duration(milliseconds: 800));
          client.close();
        }
      } catch (_) {
        try {
          client?.close(force: true);
        } catch (_) {}
      }
      if (attempt < 3) {
        await Future.delayed(Duration(milliseconds: 500 * attempt));
      }
    }
    return null;
  }

  Future<bool> _downloadAndInstallCachePack(
    String host,
    String devId, {
    required int expectedBytes,
    required int myGen,
    required bool showBlockingOverlay,
  }) async {
    HttpClient? client;
    IOSink? sink;
    final tmpFile = File('${_dpkFile.path}.download');
    final int myPackGen = ++_activePackGen;
    _isDownloadingPack = true;
    _lastPackChunkAt = DateTime.now();
    try {
      if (await tmpFile.exists()) {
        await tmpFile.delete();
      }
      client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
      final req = await client.getUrl(Uri.parse('http://$host:1000/api/cache/pack'));
      req.headers.set('X-DP-Cache-Sync', '1');
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      final resp = await req.close().timeout(const Duration(seconds: 15));
      if (resp.statusCode != 200) {
        await resp.drain();
        client.close();
        return false;
      }

      final int expectedContentLen = resp.contentLength;
      final int totalBytes = expectedContentLen > 0 ? expectedContentLen : expectedBytes;
      sink = tmpFile.openWrite();
      final writeBuf = BytesBuilder(copy: false);
      const int flushThresholdBytes = 512 * 1024; // 512 KB buffered disk writes for smooth UI
      int received = 0;
      DateTime lastUiTick = DateTime.fromMillisecondsSinceEpoch(0);
      DateTime lastSpeedTick = DateTime.now();
      int bytesSinceSpeedTick = 0;
      double smoothedMbps = 0.0;

      await for (final chunk in resp.timeout(const Duration(seconds: 12))) {
        if (!_isOnline || _syncGeneration != myGen) {
          await sink.close();
          client.close();
          try {
            if (await tmpFile.exists()) await tmpFile.delete();
          } catch (_) {}
          return false;
        }
        _lastPackChunkAt = DateTime.now();
        writeBuf.add(chunk);
        if (writeBuf.length >= flushThresholdBytes) {
          sink.add(writeBuf.takeBytes());
        }
        received += chunk.length;
        bytesSinceSpeedTick += chunk.length;

        // If user dismissed overlay to browse movies early, yield gently while touching/scrolling
        if (!syncUiNotifier.value.isBlockingOverlay &&
            DateTime.now().difference(_lastUserActivity) < const Duration(milliseconds: 900)) {
          await Future.delayed(const Duration(milliseconds: 60));
        }

        final now = DateTime.now();
        final dtSec = now.difference(lastSpeedTick).inMilliseconds / 1000.0;
        if (dtSec >= 0.4) {
          final instMbps = (bytesSinceSpeedTick / (1024 * 1024)) / dtSec;
          smoothedMbps = smoothedMbps <= 0 ? instMbps : (smoothedMbps * 0.4 + instMbps * 0.6);
          bytesSinceSpeedTick = 0;
          lastSpeedTick = now;
        }

        if (now.difference(lastUiTick) >= const Duration(milliseconds: 240)) {
          lastUiTick = now;
          final double rawRatio = totalBytes > 0 ? (received / totalBytes).clamp(0.0, 1.0) : 0.5;
          final double overallPct = (rawRatio * 0.85).clamp(0.02, 0.85);
          final double rxMb = received / (1024 * 1024);
          final double totMb = totalBytes > 0 ? totalBytes / (1024 * 1024) : rxMb;
          final String speedPart = smoothedMbps >= 0.1 ? ' • ${smoothedMbps.toStringAsFixed(1)} MB/s' : '';
          final bool keepBlocking = syncUiNotifier.value.isBlockingOverlay;

          syncUiNotifier.value = CacheSyncUiState(
            isBlockingOverlay: keepBlocking,
            isActive: true,
            progress: overallPct,
            stageTitle: 'Offline Cache Pack ဒေါင်းလုဒ်ဆွဲနေသည်...',
            detailText: '${rxMb.toStringAsFixed(1)} MB / ${totMb.toStringAsFixed(1)} MB$speedPart',
          );

          final int fakeDone = (rawRatio * 85).round();
          unawaited(_reportCacheProgress(host, devId, done: fakeDone, total: 100, syncing: true));
        }
      }

      if (writeBuf.isNotEmpty) {
        sink.add(writeBuf.takeBytes());
      }
      await sink.flush();
      await sink.close();
      sink = null;
      client.close();
      client = null;

      if (received < 1024 || (expectedContentLen > 0 && received != expectedContentLen)) {
        try {
          if (await tmpFile.exists()) await tmpFile.delete();
        } catch (_) {}
        return false;
      }

      if (showBlockingOverlay || syncUiNotifier.value.isBlockingOverlay) {
        syncUiNotifier.value = CacheSyncUiState(
          isBlockingOverlay: syncUiNotifier.value.isBlockingOverlay,
          isActive: true,
          progress: 0.90,
          stageTitle: 'Offline Index ပြင်ဆင်နေသည်...',
          detailText: 'ခဏစောင့်ပါ...',
        );
      }

      await _closeDpkReader();
      if (await _dpkFile.exists()) {
        try {
          await _dpkFile.delete();
        } catch (_) {}
      }
      await tmpFile.rename(_dpkFile.path);

      // Remove old loose posters/ & pages/ files superseded by the newly installed cache.dpk
      await _resetLooseCacheDirsFast();

      final loaded = await _loadDpkIndex();
      return loaded;
    } catch (_) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        client?.close(force: true);
      } catch (_) {}
      try {
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      return false;
    } finally {
      if (_activePackGen == myPackGen) {
        _isDownloadingPack = false;
      }
    }
  }

  Future<void> _sweepStaleTrashDirs() async {
    try {
      final root = _cacheRoot;
      if (root == null || !await root.exists()) return;
      final stale = <Directory>[];
      await for (final entity in root.list(followLinks: false)) {
        if (entity is Directory) {
          final name = entity.path.split('/').last;
          if (name.contains('_trash_')) {
            stale.add(entity);
          }
        }
      }
      if (stale.isNotEmpty) {
        await Future.wait(stale.map(_deleteDirectoryFast));
      }
    } catch (_) {}
  }

  Future<void> _writeDeltaManifestFile(Map fullManifest) async {
    try {
      final root = _cacheRoot;
      if (root == null) return;
      final mf = File('${root.path}/manifest.json');
      if (_dpkManifestFolders.isEmpty) {
        await mf.writeAsString(jsonEncode(fullManifest));
        return;
      }
      final Map<String, dynamic> delta = {};
      fullManifest.forEach((relKey, val) {
        if (val is! Map) return;
        final rel = relKey.toString();
        final mod = _normTs((val['modified_time'] ?? '').toString());
        final poster = (val['poster'] ?? '$rel/folder.jpg').toString();
        final base = _dpkManifestFolders[rel];
        if (base == null || _normTs(base['modified_time'] ?? '') != mod || (base['poster'] ?? '') != poster) {
          delta[rel] = {'modified_time': mod, 'poster': poster};
        }
      });
      if (delta.isEmpty) {
        if (await mf.exists()) await mf.delete();
      } else {
        await mf.writeAsString(jsonEncode(delta));
      }
    } catch (_) {}
  }

  Future<void> _compactDiskManifestFile() async {
    try {
      final root = _cacheRoot;
      if (root == null) return;
      final mf = File('${root.path}/manifest.json');
      if (!await mf.exists()) return;
      final parsed = jsonDecode(await mf.readAsString());
      if (parsed is Map) {
        await _writeDeltaManifestFile(parsed);
      }
    } catch (_) {}
  }

  Future<void> _compactDiskThumbMapFile() async {
    try {
      final f = _thumbMapFile;
      if (f == null || !await f.exists()) return;
      final parsed = jsonDecode(await f.readAsString());
      if (parsed is Map) {
        parsed.forEach((k, v) {
          final ks = k.toString().trim().toLowerCase();
          final vs = v.toString().trim();
          if (ks.isNotEmpty && vs.isNotEmpty) {
            _thumbMap[ks] = vs;
          }
        });
      }
      await _saveThumbMap();
    } catch (_) {}
  }

  Future<Map<String, String>?> _fetchTextInMemory(
    String host,
    String pathWithQuery,
    String devId,
  ) async {
    try {
      final parsed = Uri.parse('http://$host:1000$pathWithQuery');
      final fetchQuery = Map<String, String>.from(parsed.queryParameters);
      if (devId.isNotEmpty) fetchQuery['device_id'] = devId;
      final fetchUri = parsed.replace(queryParameters: fetchQuery.isEmpty ? null : fetchQuery);

      final client = _getSyncHttpClient();
      final req = await client.getUrl(fetchUri);
      req.headers.set('Connection', 'keep-alive');
      req.headers.set('X-DP-Cache-Sync', '1');
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        final bytes = await _readAllBytes(resp).timeout(const Duration(seconds: 4));
        final bodyStr = utf8.decode(bytes, allowMalformed: true);
        final ct = resp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';
        return {'body': bodyStr, 'ct': ct};
      }
      await resp.drain().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
    return null;
  }

  // ==================== HYBRID (SINGLE PACK + DELTA) CATALOG SYNC ENGINE ====================
  Future<void> syncCatalogInBackground(String host, {bool forceRestart = false}) async {
    if (_isSyncing && !forceRestart) return;
    if (!forceRestart &&
        DateTime.now().difference(_lastCatalogSyncAt) < const Duration(seconds: 60)) {
      return;
    }
    if (forceRestart && _isSyncing) {
      // cache.dpk ကောင်းကောင်း ဒေါင်းနေဆဲဆိုရင် အသစ်ပြန်စပြီး မဖြတ်ချရန်
      if (_isDownloadingPack &&
          DateTime.now().difference(_lastPackChunkAt) < const Duration(seconds: 12)) {
        return;
      }
      _syncGeneration++;
      _resetSyncHttpClient();
    }
    _isSyncing = true;
    final int myGen = ++_syncGeneration;
    _syncDoneCount = 0;
    _syncTotalCount = 0;
    bool reportedCacheSync = false;
    String activeDevId = '';
    bool usedBlockingOverlay = false;

    try {
      final prefs = await SharedPreferences.getInstance();
      final devId = prefs.getString('device_id') ?? '';
      activeDevId = devId;
      final userName = await _getSavedUserName();

      final manifestFile = File('${_cacheRoot!.path}/manifest.json');
      final Map manifest = {};
      _dpkManifestFolders.forEach((rel, meta) {
        manifest[rel] = Map<String, String>.from(meta);
      });
      if (await manifestFile.exists()) {
        try {
          final parsedManifest = jsonDecode(await manifestFile.readAsString());
          if (parsedManifest is Map) {
            manifest.addAll(parsedManifest);
          }
        } catch (_) {}
      }

      final bool hasDpkOnDisk = await _dpkFile.exists() && await _dpkFile.length() > 1024;
      final bool hasValidDpk = hasDpkOnDisk && _dpkPageIndex.isNotEmpty;
      final int existingCatalogCount = manifest.isNotEmpty ? manifest.length : _dpkPageIndex.length;
      final bool isFreshOrCleared = existingCatalogCount < 20 && !hasValidDpk;

      if (isFreshOrCleared) {
        usedBlockingOverlay = true;
        syncUiNotifier.value = const CacheSyncUiState(
          isBlockingOverlay: true,
          isActive: true,
          progress: 0.02,
          stageTitle: 'Server နှင့် ချိတ်ဆက်စစ်ဆေးနေသည်...',
          detailText: 'Offline Cache ပြင်ဆင်နေပါသည်',
        );
      }

      // Check if Server has an up-to-date Single Pack (cache.dpk); if Server is actively building it, wait briefly
      var packInfo = await _fetchPackInfo(host);
      if (packInfo != null &&
          packInfo['exists'] != true &&
          packInfo['building'] == true &&
          _isOnline &&
          _syncGeneration == myGen) {
        for (int waitSec = 1; waitSec <= 30; waitSec++) {
          if (!_isOnline || _syncGeneration != myGen) break;
          if (syncUiNotifier.value.isBlockingOverlay) {
            syncUiNotifier.value = CacheSyncUiState(
              isBlockingOverlay: true,
              isActive: true,
              progress: 0.03,
              stageTitle: 'Server မှ Cache Pack ပြင်ဆင်နေပါသည်...',
              detailText: 'ခဏစောင့်ပါ (${waitSec}s)...',
            );
          }
          await Future.delayed(const Duration(seconds: 1));
          packInfo = await _fetchPackInfo(host);
          if (packInfo == null || packInfo['exists'] == true || packInfo['building'] != true) {
            break;
          }
        }
      }
      final bool packExists = packInfo != null && packInfo['exists'] == true;
      final bool serverConfirmedNoPack = packInfo != null &&
          packInfo['exists'] == false &&
          packInfo['building'] != true;
      final int packSizeBytes = (packInfo != null && packInfo['size_bytes'] is num)
          ? (packInfo['size_bytes'] as num).toInt()
          : 0;
      final int packItemCount = (packInfo != null && packInfo['item_count'] is num)
          ? (packInfo['item_count'] as num).toInt()
          : 0;

      final int localDpkBytes = hasDpkOnDisk ? await _dpkFile.length() : 0;
      final String serverPackProfile = (packInfo != null ? (packInfo['pack_profile'] ?? '') : '').toString().trim();
      final String serverTemplateSig = (packInfo != null ? (packInfo['template_sig'] ?? '') : '').toString().trim();
      final bool packProfileChanged = hasValidDpk &&
          serverPackProfile.isNotEmpty &&
          _dpkPackProfile != serverPackProfile;
      final bool templateSigChanged = hasValidDpk &&
          serverTemplateSig.isNotEmpty &&
          _dpkTemplateSig != serverTemplateSig;
      final bool serverPackMuchSmaller = hasValidDpk &&
          packSizeBytes > 10240 &&
          localDpkBytes > packSizeBytes + (5 * 1024 * 1024);

      // cache.dpk မရှိသေးသော ဖုန်းအသစ် / profile-template ပြောင်းသွားသော pack အဟောင်းများကို lean cache.dpk ဖြင့် အစားထိုးမည်
      final bool needsSinglePack = packExists &&
          packSizeBytes > 10240 &&
          (isFreshOrCleared ||
              !hasValidDpk ||
              packProfileChanged ||
              templateSigChanged ||
              serverPackMuchSmaller ||
              (packItemCount > 0 && (packItemCount - existingCatalogCount) >= 150));

      bool packInstalled = false;
      if (needsSinglePack && _isOnline && _syncGeneration == myGen) {
        reportedCacheSync = true;
        for (int attempt = 1; attempt <= 3; attempt++) {
          if (!_isOnline || _syncGeneration != myGen) break;
          packInstalled = await _downloadAndInstallCachePack(
            host,
            devId,
            expectedBytes: packSizeBytes,
            myGen: myGen,
            showBlockingOverlay: usedBlockingOverlay,
          );
          if (packInstalled) break;
          if (attempt < 3) {
            await Future.delayed(const Duration(seconds: 1));
          }
        }
        if (packInstalled) {
          _needsPackRetry = false;
          if (packInfo != null) {
            unawaited(_saveInstalledPackMeta(
              version: (packInfo['version'] ?? _dpkManifestVersion).toString().trim(),
              sizeBytes: packSizeBytes > 0 ? packSizeBytes : (await _dpkFile.exists() ? await _dpkFile.length() : 0),
              sha256: (packInfo['sha256'] ?? '').toString().trim(),
              itemCount: packItemCount,
            ));
          }
          await _deleteVpsPartialFiles();
          if (vpsUpdateNotifier.value.stage != 'idle') {
            vpsUpdateNotifier.value = const VpsCacheUpdateState.idle();
          }
          unawaited(_reportCacheProgress(
            host,
            await _getDeviceIdFast(),
            done: 90,
            total: 100,
            syncing: true,
          ));
          manifest.clear();
          _dpkManifestFolders.forEach((rel, meta) {
            manifest[rel] = Map<String, String>.from(meta);
          });
          if (await manifestFile.exists()) {
            try {
              final parsedAfter = jsonDecode(await manifestFile.readAsString());
              if (parsedAfter is Map) {
                manifest.addAll(parsedAfter);
              }
            } catch (_) {}
          }
          if (syncUiNotifier.value.isBlockingOverlay) {
            syncUiNotifier.value = CacheSyncUiState(
              isBlockingOverlay: true,
              isActive: true,
              progress: 0.94,
              stageTitle: 'နောက်ဆုံးတိုး ဇာတ်ကားများ စစ်ဆေးနေသည်...',
              detailText: 'ခဏစောင့်ပါ...',
            );
          }
        }
      }

      // cache.dpk မရှိသေးဘဲ server က pack မပို့နိုင်သေးပါက 170MB loose-file fallback ထဲ မဆင်းဘဲ 8s အကြာ ပြန်ကြိုးစားမည်
      if (!hasValidDpk && !packInstalled && !serverConfirmedNoPack) {
        if (_syncGeneration == myGen) {
          _needsPackRetry = true;
          _lastCatalogSyncAt = DateTime.fromMillisecondsSinceEpoch(0);
        }
        return;
      }
      _needsPackRetry = false;

      // Always refresh tiny user-specific JSONs; hold core HTML/JSON in RAM first so pages/ doesn't bloat with duplicates
      final userPaths = [
        if (userName.isNotEmpty) '/api/user/history?name=${Uri.encodeComponent(userName)}',
        if (userName.isNotEmpty) '/api/user/copied_movies?name=${Uri.encodeComponent(userName)}',
      ];
      for (final p in userPaths) {
        if (!_isOnline || _syncGeneration != myGen) break;
        await _prefetchTextPath(host, p, devId);
      }

      final corePaths = [
        '/',
        '/folder/MOVIES',
        '/folder/SERIES',
        '/cart',
        '/profile',
        '/api/folders/all',
      ];
      final Map<String, Map<String, String>> coreMemMap = {};
      if (!packInstalled) {
        for (final p in corePaths) {
          if (!_isOnline || _syncGeneration != myGen) break;
          final normKey = _normalizeRouteKey(Uri.parse('http://$host:1000$p'));
          if (!_dpkPageIndex.containsKey(normKey)) {
            final html = await _prefetchTextPath(host, p, devId);
            if (html != null) {
              coreMemMap[p] = {
                'body': html,
                'ct': p == '/api/folders/all' ? 'application/json; charset=utf-8' : 'text/html; charset=utf-8',
              };
            }
          } else if (p == '/' || p == '/folder/MOVIES' || p == '/folder/SERIES' || p == '/api/folders/all') {
            final fetched = await _fetchTextInMemory(host, p, devId);
            if (fetched != null) {
              coreMemMap[p] = fetched;
            }
          }
        }
      }

      final staticAssets = [
        '/static/detail.css',
        '/static/detail.js',
        '/static/logo.png',
        '/static/welcome.jpg',
        '/static/animation/folder.jpg',
        '/static/folder.jpg',
        '/static/watch_movies.jpg',
        '/static/watch_series.jpg',
      ];
      for (final staticPath in staticAssets) {
        if (!_isOnline || _syncGeneration != myGen) break;
        final sUri = Uri.parse('http://$host:1000$staticPath');
        final cKey = _normalizeCanonicalBinaryKey(sUri);
        // Never duplicate static assets already bundled in cache.dpk
        if (_dpkBinaryIndex.containsKey(cKey)) {
          continue;
        }
        await _syncSingleBinaryAsset(host, sUri, forceRefresh: false);
      }

      // Prefetch home ('/') featured images only if not already bundled in cache.dpk
      final homeHtml = (coreMemMap['/']?['body'] ?? '').toString();
      if (homeHtml.isNotEmpty) {
        for (final imgUri in _extractImageUrisFromHtml(host, homeHtml)) {
          if (!_isOnline || _syncGeneration != myGen) break;
          final cKey = _normalizeCanonicalBinaryKey(imgUri);
          if (_dpkBinaryIndex.containsKey(cKey)) continue;
          await _yieldIfUserBrowsing();
          await _syncSingleBinaryAsset(host, imgUri, forceRefresh: false);
        }
      }

      final Map uniqueFolders = {};

      for (final catPath in ['/folder/MOVIES', '/folder/SERIES']) {
        final html = (coreMemMap[catPath]?['body'] ?? '').toString();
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
        String? foldersJsonBody = coreMemMap['/api/folders/all']?['body'];
        if (foldersJsonBody == null || foldersJsonBody.isEmpty) {
          final memFolders = await _fetchTextInMemory(host, '/api/folders/all', devId);
          foldersJsonBody = memFolders?['body'];
        }
        if (foldersJsonBody != null && foldersJsonBody.isNotEmpty) {
          final body = foldersJsonBody;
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
      } catch (_) {}



      final List itemsToSync = [];
      final List existingItemsForPosterCheck = [];

      for (final entry in uniqueFolders.entries) {
        final rel = entry.key.toString();
        final item = entry.value as Map;
        final modTime = item['modified_time'].toString();

        final cleanRel = rel.replaceAll('\\', '/');
        final routeNorm = _normalizeRouteKey(
          Uri(scheme: 'http', host: host, port: 1000, path: '/folder/$cleanRel'),
        );
        final pageKey = _hashKey(routeNorm);
        final pageExistsOnDisk = File('${_pagesDir!.path}/$pageKey.json').existsSync();
        final inPack = _dpkPageIndex.containsKey(routeNorm);

        final cleanModTime = _normTs(modTime);
        final prev = manifest[rel];
        final prevMod = prev != null ? _normTs(prev['modified_time'].toString()) : '';
        final posterNorm = _normalizeCanonicalBinaryKey(
          Uri(path: '/api/poster', queryParameters: {'path': item['poster'].toString()}),
        );
        final packMod = _normTs(_dpkPosterVersions[posterNorm] ?? '');

        final bool matchedManifest = prev != null && prevMod == cleanModTime && pageExistsOnDisk;
        final bool matchedPack = inPack && (packMod.isEmpty || packMod == cleanModTime);
        final isChanged = !(matchedManifest || matchedPack);
        if (isChanged) {
          itemsToSync.add(item);
        } else {
          existingItemsForPosterCheck.add(item);
        }
      }

      _syncTotalCount = itemsToSync.length;
      _syncDoneCount = 0;
      if (_syncTotalCount > 0 && coreMemMap.isNotEmpty) {
        for (final entry in coreMemMap.entries) {
          final p = entry.key;
          if (p == '/' || p == '/folder/MOVIES' || p == '/folder/SERIES' || p == '/api/folders/all') {
            final parsed = Uri.parse('http://$host:1000$p');
            final cFile = File('${_pagesDir!.path}/${_hashKey(_normalizeRouteKey(parsed))}.json');
            await _savePageCache(cFile, entry.value['ct'] ?? 'text/html; charset=utf-8', entry.value['body'] ?? '');
          }
        }
      }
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

      // 1A. Poster-First Smooth Pass: User ရွေးနေချိန် အလိုအလျောက် ဦးစားပေးရပ်ပြီး Keep-Alive ဖြင့် ပိုစတာများ အရင်ဆွဲမည်
      const int posterBatchSize = 10;
      int postersFetched = 0;
      for (int i = 0; i < itemsToSync.length; i += posterBatchSize) {
        if (!_isOnline || _syncGeneration != myGen) break;
        await _yieldIfUserBrowsing();
        final end = (i + posterBatchSize < itemsToSync.length) ? i + posterBatchSize : itemsToSync.length;
        final batch = itemsToSync.sublist(i, end);

        await Future.wait(batch.map((item) async {
          final mod = item['modified_time'];
          final poster = (item['poster'] ?? '').toString();
          if (poster.isNotEmpty) {
            final cleanMod = mod != null ? _normTs(mod.toString()) : '';
            final posterQuery = 'path=${Uri.encodeComponent(poster)}${cleanMod.isNotEmpty ? '&v=$cleanMod' : ''}';
            final posterUri = Uri.parse('http://$host:1000/api/poster?$posterQuery');
            await _syncSingleBinaryAsset(host, posterUri, forceRefresh: true);
          }
        }));

        postersFetched = end;
        if (_syncTotalCount > 0 && _isOnline && _syncGeneration == myGen) {
          unawaited(_reportCacheProgress(
            host,
            devId,
            done: (postersFetched ~/ 2),
            total: _syncTotalCount,
            syncing: true,
          ));
        }
        if (!syncUiNotifier.value.isBlockingOverlay) {
          await Future.delayed(const Duration(milliseconds: 25));
        }
      }

      // 1B. Detail Pages Pass: ဇာတ်ကားတစ်ခုချင်းစီ၏ Detail HTML နှင့် အတွင်းပုံများကို User Browsing ကို မထိခိုက်စေဘဲ ဆွဲသိမ်းမည်
      const int batchSize = 6;
      for (int i = 0; i < itemsToSync.length; i += batchSize) {
        if (!_isOnline || _syncGeneration != myGen) break;
        await _yieldIfUserBrowsing();
        final end = (i + batchSize < itemsToSync.length) ? i + batchSize : itemsToSync.length;
        final batch = itemsToSync.sublist(i, end);

        await Future.wait(batch.map((item) async {
          final rel = item['relative_path'].toString();
          final mod = item['modified_time'];
          final poster = (item['poster'] ?? '').toString();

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

            final detailImages = _extractImageUrisFromHtml(host, detailHtml);
            for (final imgUri in detailImages) {
              if (!_isOnline || _syncGeneration != myGen) break;
              final canonImgKey = _normalizeCanonicalBinaryKey(imgUri);
              if (canonImgKey.startsWith('/api/thumbnail') || !canonImgKey.endsWith('/folder.jpg')) {
                continue;
              }
              if (_dpkBinaryIndex.containsKey(canonImgKey)) {
                continue;
              }
              final k = _hashKey(canonImgKey);
              final bin = File('${_postersDir!.path}/$k.bin');
              if (!bin.existsSync() || bin.lengthSync() <= 0) {
                await _syncSingleBinaryAsset(host, imgUri, forceRefresh: false);
              }
            }
          }
          _syncDoneCount++;
        }));

        if (_syncTotalCount > 0 && _isOnline) {
          if (syncUiNotifier.value.isBlockingOverlay) {
            final ratio = (_syncDoneCount / _syncTotalCount).clamp(0.0, 1.0);
            syncUiNotifier.value = CacheSyncUiState(
              isBlockingOverlay: true,
              isActive: true,
              progress: usedBlockingOverlay && _dpkPageIndex.isNotEmpty
                  ? (0.94 + ratio * 0.06)
                  : ratio,
              stageTitle: 'Offline Cache ဆွဲသိမ်းနေသည်...',
              detailText: '$_syncDoneCount / $_syncTotalCount',
            );
          }
          final int halfTotal = itemsToSync.length ~/ 2;
          final int reportedDone = (_syncDoneCount >= _syncTotalCount)
              ? _syncTotalCount
              : (halfTotal + (_syncDoneCount ~/ 2)).clamp(0, _syncTotalCount);
          unawaited(_reportCacheProgress(
            host,
            devId,
            done: reportedDone,
            total: _syncTotalCount,
            syncing: true,
          ));
        }

        if (i % 48 == 0 && i > 0) {
          try {
            await _writeDeltaManifestFile(manifest);
          } catch (_) {}
        }
        if (!syncUiNotifier.value.isBlockingOverlay) {
          await Future.delayed(const Duration(milliseconds: 30));
        }
      }

      if (_syncGeneration == myGen) {
        _lastCatalogSyncAt = DateTime.now();
        await _writeDeltaManifestFile(manifest);
        await _saveThumbMap();
        await _pruneDuplicateDiskCacheFiles(keepUpdatedCorePages: _syncTotalCount > 0);
        await buildPosterIndex();
        await _enforceCacheSizeLimit();
      }
    } catch (e) {
      debugPrint('[OfflineCache] Sync error: $e');
    } finally {
      if (_syncGeneration == myGen) {
        _isSyncing = false;
        if (usedBlockingOverlay || syncUiNotifier.value.isBlockingOverlay) {
          syncUiNotifier.value = const CacheSyncUiState.idle();
          catalogSyncCompletedVersion.value++;
        }
        _needsFinalCacheReport = true;
        if (_isOnline && (reportedCacheSync || _lastReportedCacheMb <= 0 || _dpkPageIndex.isNotEmpty)) {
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

  Future<int> _estimateCacheBytesFast() async {
    int total = 0;
    try {
      final dpk = _dpkFile;
      if (await dpk.exists()) {
        total += await dpk.length();
      }
    } catch (_) {}
    try {
      final dl = File('${_dpkFile.path}.download');
      if (await dl.exists()) {
        total += await dl.length();
      }
    } catch (_) {}
    if (_lastKnownCacheBytes > total) {
      total = _lastKnownCacheBytes;
    }
    return total;
  }

  Future<void> _reportCacheProgress(
    String host,
    String devId, {
    required int done,
    required int total,
    required bool syncing,
    int? precomputedBytes,
  }) async {
    // Intermediate progress ticks skip if another report is already in flight
    // to prevent isolate storms and out-of-order HTTP overwrites on the server.
    if (syncing && _activeProgressPost != null) return;

    final Future<void>? prev = _activeProgressPost;
    final Completer<void> myCompleter = Completer<void>();
    _activeProgressPost = myCompleter.future;

    try {
      if (!syncing && prev != null) {
        try {
          await prev.timeout(const Duration(seconds: 4));
        } catch (_) {}
      }

      String effectiveDevId = devId.trim();
      if (effectiveDevId.isEmpty) {
        effectiveDevId = await _getDeviceIdFast();
      }
      if (effectiveDevId.isEmpty) {
        // Wait for main.dart to initialize device_id; the 8s timer will retry automatically.
        if (!syncing) _needsFinalCacheReport = true;
        return;
      }
      _cachedDeviceId = effectiveDevId;

      int cacheBytes;
      if (!syncing) {
        cacheBytes = precomputedBytes ?? await getCacheSizeBytes();
        if (cacheBytes <= 0 && _lastKnownCacheBytes > 0) {
          cacheBytes = _lastKnownCacheBytes;
        }
        if (cacheBytes <= 0) {
          cacheBytes = await _estimateCacheBytesFast();
        }
      } else {
        cacheBytes = precomputedBytes ?? await _estimateCacheBytesFast();
      }
      final double cacheMb = double.parse((cacheBytes / (1024 * 1024)).toStringAsFixed(1));

      final int maxAttempts = syncing ? 1 : 3;
      final int connMs = syncing ? 1200 : 2500;
      final int respMs = syncing ? 1500 : 3000;
      bool delivered = false;

      for (int attempt = 1; attempt <= maxAttempts; attempt++) {
        HttpClient? client;
        try {
          client = HttpClient()..connectionTimeout = Duration(milliseconds: connMs);
          final req = await client.postUrl(Uri.parse('http://$host:1000/api/user/cache_progress'));
          req.headers.contentType = ContentType.json;
          req.headers.set('X-DP-Device-ID', effectiveDevId);
          if (_pendingClearAckCmd.isNotEmpty) {
            req.headers.set('X-DP-Clear-Cache-Ack', _pendingClearAckCmd);
          }
          req.add(utf8.encode(jsonEncode({
            'device_id': effectiveDevId,
            'done': done,
            'total': total,
            'syncing': syncing,
            'cache_mb': cacheMb,
          })));
          final resp = await req.close().timeout(Duration(milliseconds: respMs));
          final remoteCmd = resp.headers.value('x-dp-clear-cache-cmd');
          if (resp.statusCode == 200 && _pendingClearAckCmd.isNotEmpty && (remoteCmd ?? '').isEmpty) {
            _pendingClearAckCmd = '';
          }
          await resp.drain().timeout(const Duration(milliseconds: 800));
          client.close();
          if (resp.statusCode == 200) {
            delivered = true;
            _lastReportedCacheMb = cacheMb;
            _lastCacheCheckReportAt = DateTime.now();
            if (!syncing && !_isSyncing) {
              _needsFinalCacheReport = false;
            }
            if (remoteCmd != null && remoteCmd.trim().isNotEmpty) {
              unawaited(_handleRemoteClearCacheHeader(remoteCmd));
            }
            break;
          }
        } catch (_) {
          try {
            client?.close(force: true);
          } catch (_) {}
        }
        if (attempt < maxAttempts) {
          await Future.delayed(Duration(milliseconds: 400 * attempt));
        }
      }

      if (!syncing && !delivered) {
        _needsFinalCacheReport = true;
      }
    } finally {
      if (!myCompleter.isCompleted) {
        myCompleter.complete();
      }
      if (_activeProgressPost == myCompleter.future) {
        _activeProgressPost = null;
      }
    }
  }

  Future<String?> _prefetchTextPath(
    String host,
    String pathWithQuery,
    String devId, {
    int cacheDone = 0,
    int cacheTotal = 0,
  }) async {
    try {
      final parsed = Uri.parse('http://$host:1000$pathWithQuery');
      final cacheKey = _hashKey(_normalizeRouteKey(parsed));
      final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');

      final fetchQuery = Map<String, String>.from(parsed.queryParameters);
      if (devId.isNotEmpty) fetchQuery['device_id'] = devId;
      final fetchUri = parsed.replace(queryParameters: fetchQuery.isEmpty ? null : fetchQuery);

      final client = _getSyncHttpClient();
      final req = await client.getUrl(fetchUri);
      req.headers.set('Connection', 'keep-alive');
      req.headers.set('X-DP-Cache-Sync', '1');
      if (devId.isNotEmpty) {
        req.headers.set('X-DP-Device-ID', devId);
      }
      if (cacheTotal > 0) {
        req.headers.set('X-DP-Cache-Done', '$cacheDone');
        req.headers.set('X-DP-Cache-Total', '$cacheTotal');
      }
      final resp = await req.close().timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        final bytes = await _readAllBytes(resp).timeout(const Duration(seconds: 4));
        final bodyStr = utf8.decode(bytes, allowMalformed: true);
        final ct = resp.headers.contentType?.toString() ?? 'text/html; charset=utf-8';
        await _savePageCache(cacheFile, ct, bodyStr);
        return bodyStr;
      }
      await resp.drain().timeout(const Duration(milliseconds: 800));
    } catch (_) {}
    return null;
  }

  Future<_FetchedBinary?> _fetchBytesInMemory(
    String host,
    String pathAndQuery, {
    int timeoutMs = 1500,
  }) async {
    try {
      final client = _getSyncHttpClient();
      final targetUri = Uri.parse('http://$host:1000$pathAndQuery');
      final req = await client.getUrl(targetUri).timeout(Duration(milliseconds: timeoutMs));
      req.headers.set('Connection', 'keep-alive');
      final resp = await req.close().timeout(Duration(milliseconds: timeoutMs));
      if (resp.statusCode == HttpStatus.ok) {
        final bytes = await _readAllBytes(resp).timeout(Duration(milliseconds: timeoutMs));
        if (bytes.isNotEmpty) {
          final mime = resp.headers.contentType?.toString() ?? '';
          return _FetchedBinary(bytes: bytes, mime: mime);
        }
      }
      await resp.drain().timeout(const Duration(milliseconds: 500));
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
    int timeoutMs = 2500,
  }) async {
    try {
      final client = _getSyncHttpClient();
      final targetUri =
          Uri.parse('http://$host:1000${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}');
      final req = await client.getUrl(targetUri);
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
        await resp.drain();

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

  Future<void> _resetLooseCacheDirsFast() async {
    try {
      _dpkExtractingKeys.clear();
      _resolvedPosterCache.clear();
      _resolvedFolderCache.clear();
      _resolvedReviewCache.clear();
      _clearFlutterImageCache();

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

      unawaited(Future.delayed(const Duration(seconds: 1), () async {
        if (trashDirs.isNotEmpty) {
          await Future.wait(trashDirs.map(_deleteDirectoryFast));
        }
        await _sweepStaleTrashDirs();
      }));
    } catch (_) {}
  }

  /// Removes any loose files in `posters/` and `pages/` whose exact content is
  /// already bundled inside `cache.dpk` so total cache stays at single-copy size.
  Future<void> _pruneDuplicateDiskCacheFiles({bool keepUpdatedCorePages = false}) async {
    if (_dpkBinaryIndex.isEmpty && _dpkPageIndex.isEmpty) return;

    try {
      // Identify genuine delta folders (newer/changed compared to _dpkManifestFolders)
      final Set<String> deltaRouteHashes = {};
      final Set<String> deltaPosterHashes = {};
      if (_cacheRoot != null && _dpkManifestFolders.isNotEmpty) {
        final mf = File('${_cacheRoot!.path}/manifest.json');
        if (await mf.exists()) {
          try {
            final parsed = jsonDecode(await mf.readAsString());
            if (parsed is Map) {
              parsed.forEach((relKey, val) {
                if (val is! Map) return;
                final rel = relKey.toString().replaceAll('\\', '/').trim();
                final mod = _normTs((val['modified_time'] ?? '').toString());
                final poster = (val['poster'] ?? '$rel/folder.jpg').toString();
                final base = _dpkManifestFolders[rel];
                if (base == null ||
                    _normTs(base['modified_time'] ?? '') != mod ||
                    (base['poster'] ?? '') != poster) {
                  final rKey = _normalizeRouteKey(Uri(path: '/folder/$rel'));
                  deltaRouteHashes.add(_hashKey(rKey));
                  final pKey = _normalizeCanonicalBinaryKey(
                    Uri(path: '/api/poster', queryParameters: {'path': poster}),
                  );
                  deltaPosterHashes.add(_hashKey(pKey));
                }
              });
            }
          } catch (_) {}
        }
      }

      if (_postersDir != null && await _postersDir!.exists() && _dpkBinaryIndex.isNotEmpty) {
        final Map<String, String> packedHashToCanon = {};
        for (final canonKey in _dpkBinaryIndex.keys) {
          // Keep only the 2 materialized Watch-tab banners for 0ms Flutter FileImage rendering
          if (_isWatchBannerKey(canonKey)) continue;
          packedHashToCanon[_hashKey(canonKey)] = canonKey;
        }

        await for (final entity in _postersDir!.list(followLinks: false)) {
          if (entity is! File) continue;
          final fileName = entity.path.split('/').last;
          if (fileName.endsWith('.meta')) {
            final hash = fileName.substring(0, fileName.length - 5);
            if (!File('${_postersDir!.path}/$hash.bin').existsSync()) {
              try { await entity.delete(); } catch (_) {}
            }
            continue;
          }
          if (!fileName.endsWith('.bin')) continue;
          final hash = fileName.substring(0, fileName.length - 4);
          final canonKey = packedHashToCanon[hash];
          if (canonKey == null) continue;
          if (deltaPosterHashes.contains(hash)) continue;

          final metaFile = File('${_postersDir!.path}/$hash.meta');
          bool keepNewerDelta = false;
          if (await metaFile.exists()) {
            try {
              final meta = _parseBinaryMeta(await metaFile.readAsString(), 'image/jpeg');
              final storedTs = int.tryParse(_normTs(meta['v'] ?? '')) ?? 0;
              final packedTs = int.tryParse(_normTs(_dpkPosterVersions[canonKey] ?? '')) ?? _dpkBuiltAt;
              if (storedTs > 0 && packedTs > 0 && storedTs > packedTs + 60) {
                keepNewerDelta = true;
              }
            } catch (_) {}
          }

          if (!keepNewerDelta) {
            try {
              await entity.delete();
            } catch (_) {}
            try {
              if (await metaFile.exists()) await metaFile.delete();
            } catch (_) {}
          }
        }
      }

      if (_pagesDir != null && await _pagesDir!.exists() && _dpkPageIndex.isNotEmpty) {
        final Set<String> packedPageHashes = {};
        for (final routeKey in _dpkPageIndex.keys) {
          if (keepUpdatedCorePages &&
              (routeKey == '/' ||
                  routeKey == '/folder/movies' ||
                  routeKey == '/folder/series' ||
                  routeKey == '/api/folders/all')) {
            continue;
          }
          packedPageHashes.add(_hashKey(routeKey));
        }

        await for (final entity in _pagesDir!.list(followLinks: false)) {
          if (entity is! File || !entity.path.endsWith('.json')) continue;
          final fileName = entity.path.split('/').last;
          final hash = fileName.substring(0, fileName.length - 5);
          if (!packedPageHashes.contains(hash)) continue;
          if (deltaRouteHashes.contains(hash)) continue;

          bool keepNewerPage = false;
          if (keepUpdatedCorePages) {
            try {
              final raw = jsonDecode(await entity.readAsString());
              if (raw is Map && raw['updated_at'] is num && _dpkBuiltAt > 0) {
                final updatedSec = (raw['updated_at'] as num).toInt() ~/ 1000;
                if (updatedSec > _dpkBuiltAt + 60) {
                  keepNewerPage = true;
                }
              }
            } catch (_) {}
          }

          if (!keepNewerPage) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }

      _resolvedPosterCache.clear();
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
    try {
      final rootPath = (_cacheRoot ?? Directory('$_hiddenSystemDir/.cache')).path;
      final total = await compute(_computeCacheSizeIsolate, rootPath);
      _lastKnownCacheBytes = total;
      return total;
    } catch (_) {
      return _lastKnownCacheBytes > 0 ? _lastKnownCacheBytes : 0;
    }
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

  /// Clears offline cache instantaneously (~10ms) by renaming posters/pages
  /// folders aside, recreating empty directories immediately, and deleting the
  /// renamed trash folders in background batches without blocking the UI.
  Future<bool> clearOfflineCache({bool resyncAfter = true}) async {
    _syncGeneration++;
    _isSyncing = false;
    _isDownloadingPack = false;
    _activePackGen++;
    _needsPackRetry = false;
    _lastCatalogSyncAt = DateTime.fromMillisecondsSinceEpoch(0);
    _resetSyncHttpClient();
    await _closeDpkReader();
    _dpkBinaryIndex.clear();
    _dpkPageIndex.clear();
    _dpkPosterVersions.clear();
    _dpkManifestFolders.clear();
    _dpkBaseThumbMap.clear();
    _dpkExtractingKeys.clear();
    _dpkRamSliceCache.clear();
    _dpkRamSliceBytesUsed = 0;
    _dpkBuiltAt = 0;
    _packSwapEpoch++;
    _dpkManifestVersion = '';
    _dpkPackProfile = '';
    _dpkTemplateSig = '';
    _dpkDetailShellPre = '';
    _dpkDetailShellSuf = '';
    _installedPackVersion = '';
    _installedPackSize = 0;
    _installedPackSha256 = '';
    _installedPackItems = 0;
    _dismissedVpsVersion = '';
    pauseVpsCacheDownload(silent: true);
    vpsUpdateNotifier.value = const VpsCacheUpdateState.idle();
    _lastRouteRefreshAt.clear();
    _lastKnownCacheBytes = 0;
    _lastReportedCacheMb = -1.0;
    _needsFinalCacheReport = true;
    _thumbMap.clear();
    _copiedPathPosterMap.clear();
    _manifestPosterEntries.clear();
    _resolvedPosterCache.clear();
    _resolvedFolderCache.clear();
    _resolvedReviewCache.clear();
    _posterIndexLoaded = false;
    _syncDoneCount = 0;
    _syncTotalCount = 0;
    _clearFlutterImageCache();
    posterIndexVersion.value++;

    try {
      final root = _cacheRoot ?? Directory('$_hiddenSystemDir/.cache');
      final posters = _postersDir ?? Directory('${root.path}/posters');
      final pages = _pagesDir ?? Directory('${root.path}/pages');
      final stamp = DateTime.now().microsecondsSinceEpoch;

      for (final packFile in [
        File('${root.path}/cache.dpk'),
        File('${root.path}/cache.dpk.download'),
        File('${root.path}/cache.dpk.bak'),
        File('${root.path}/cache.dpk.vps.download'),
        File('${root.path}/cache.dpk.vps.meta.json'),
      ]) {
        try {
          if (await packFile.exists()) {
            await packFile.delete();
          }
        } catch (_) {}
      }
      await _deleteVpsPartsDir();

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

      unawaited(_clearInstalledPackPrefs());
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

      // Start re-sync IMMEDIATELY (0ms delay) right after cache clear
      if (resyncAfter) {
        if (_isOnline && _activeUpstreamHost != null) {
          unawaited(syncCatalogInBackground(_activeUpstreamHost!, forceRestart: true));
        } else {
          unawaited(checkConnectivityAndSync(forceSync: true));
        }
      } else if (_isOnline && _activeUpstreamHost != null) {
        final host = _activeUpstreamHost!;
        unawaited(() async {
          final devId = await _getDeviceIdFast();
          await _reportCacheProgress(host, devId, done: 0, total: 0, syncing: false, precomputedBytes: 0);
        }());
      }

      unawaited(Future.delayed(const Duration(seconds: 2), () async {
        if (trashDirs.isNotEmpty) {
          await Future.wait(trashDirs.map(_deleteDirectoryFast));
        }
        await _sweepStaleTrashDirs();
      }));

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
      if (f == null) return;
      if (_dpkBaseThumbMap.isEmpty) {
        if (_thumbMap.isEmpty) {
          if (await f.exists()) await f.delete();
        } else {
          await f.writeAsString(jsonEncode(_thumbMap));
        }
        return;
      }
      final Map<String, String> delta = {};
      _thumbMap.forEach((k, v) {
        if (_dpkBaseThumbMap[k] != v) {
          delta[k] = v;
        }
      });
      if (delta.isEmpty) {
        if (await f.exists()) await f.delete();
      } else {
        await f.writeAsString(jsonEncode(delta));
      }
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
      final canonKey = _normalizeCanonicalBinaryKey(uri);
      final key = _hashKey(canonKey);
      final f = File('${_postersDir!.path}/$key.bin');
      if (f.existsSync()) {
        try {
          if (f.lengthSync() > 0) return f;
        } catch (_) {}
      }
      final dpkEntry = _dpkBinaryIndex[canonKey];
      if (dpkEntry != null && !_dpkExtractingKeys.contains(key)) {
        _dpkExtractingKeys.add(key);
        unawaited(() async {
          try {
            final bytes = await _readDpkSlice(dpkEntry);
            if (bytes != null && bytes.isNotEmpty) {
              await f.writeAsBytes(bytes);
              _resolvedPosterCache.clear();
              posterIndexVersion.value++;
            }
          } catch (_) {
          } finally {
            _dpkExtractingKeys.remove(key);
          }
        }());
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

      // 1. Seed from RAM base thumb_map, then overlay saved delta thumb_map.json
      _dpkBaseThumbMap.forEach((k, v) {
        _thumbMap.putIfAbsent(k, () => v);
      });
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

      // 3. Load manifest from RAM (_dpkManifestFolders) + delta manifest.json for folder-name matching
      _manifestPosterEntries.clear();
      final Map<String, Map<String, String>> combinedManifest = {};
      _dpkManifestFolders.forEach((rel, meta) {
        combinedManifest[rel] = meta;
      });
      final manifestFile = File('${_cacheRoot!.path}/manifest.json');
      if (await manifestFile.exists()) {
        try {
          final parsed = jsonDecode(await manifestFile.readAsString());
          if (parsed is Map) {
            parsed.forEach((relKey, val) {
              if (val is Map) {
                final rel = relKey.toString().replaceAll('\\', '/').trim();
                final poster = (val['poster'] ?? '$rel/folder.jpg').toString().trim();
                final mod = (val['modified_time'] ?? '').toString();
                if (rel.isNotEmpty) {
                  combinedManifest[rel] = {'modified_time': mod, 'poster': poster};
                }
              }
            });
          }
        } catch (_) {}
      }
      combinedManifest.forEach((relKey, val) {
        final rel = relKey.replaceAll('\\', '/').trim();
        if (rel.isEmpty || !rel.contains('/')) return;
        final poster = (val['poster'] != null && val['poster']!.trim().isNotEmpty)
            ? val['poster']!.trim()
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

      // Sort longest folder name first so specific titles match before shorter prefixes
      _manifestPosterEntries.sort((a, b) => b.normFull.length.compareTo(a.normFull.length));

      _resolvedPosterCache.clear();
      _resolvedFolderCache.clear();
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

  File? _getCachedStaticAssetFileSync(String staticPath) {
    if (_postersDir == null || staticPath.isEmpty) return null;
    String clean = staticPath.replaceAll('\\', '/').trim();
    if (!clean.startsWith('/')) {
      clean = '/$clean';
    }
    final canonKey = _normalizeCanonicalBinaryKey(Uri(path: clean));
    final key = _hashKey(canonKey);
    final f = File('${_postersDir!.path}/$key.bin');
    if (f.existsSync()) {
      try {
        if (f.lengthSync() > 0) return f;
      } catch (_) {}
    }
    final dpkEntry = _dpkBinaryIndex[canonKey];
    if (dpkEntry != null && !_dpkExtractingKeys.contains(key)) {
      _dpkExtractingKeys.add(key);
      unawaited(() async {
        try {
          final bytes = await _readDpkSlice(dpkEntry);
          if (bytes != null && bytes.isNotEmpty) {
            await f.writeAsBytes(bytes);
            _resolvedPosterCache.clear();
            posterIndexVersion.value = posterIndexVersion.value + 1;
          }
        } catch (_) {
        } finally {
          _dpkExtractingKeys.remove(key);
        }
      }());
    }
    return null;
  }

  /// Dedicated lookup for the Watch ("ကြည့်မည်") tab category banners:
  /// Uses `/static/watch_movies.jpg` and `/static/watch_series.jpg` so they remain
  /// visually distinct from the HOME tab's `MOVIES/folder.jpg` and `SERIES/folder.jpg`,
  /// falling back to `folder.jpg` only if the dedicated watch banner is not cached yet.
  File? getCachedWatchBannerFileSync(String category) {
    final upper = category.trim().toUpperCase();
    final staticPath = upper == 'SERIES'
        ? '/static/watch_series.jpg'
        : '/static/watch_movies.jpg';
    final watchBanner = _getCachedStaticAssetFileSync(staticPath);
    if (watchBanner != null) return watchBanner;
    return _getCachedPosterFileByRel(
      upper == 'SERIES' ? 'SERIES/folder.jpg' : 'MOVIES/folder.jpg',
    );
  }

  /// Public wrapper to retrieve any cached poster/banner file by relative path
  /// (e.g. "MOVIES/folder.jpg", "SERIES/folder.jpg", "/static/watch_movies.jpg", or "MOVIES/Movie/folder.jpg").
  /// For top-level Watch-tab category banners ("MOVIES/folder.jpg" / "SERIES/folder.jpg"),
  /// automatically prefers `/static/watch_movies.jpg` and `/static/watch_series.jpg`.
  File? getCachedPosterFileByRelSync(String posterRel) {
    final norm = posterRel.replaceAll('\\', '/').trim().toLowerCase();
    final stripped = norm.startsWith('/') ? norm.substring(1) : norm;
    if (stripped.startsWith('static/')) {
      return _getCachedStaticAssetFileSync('/$stripped');
    }
    if (stripped == 'movies/folder.jpg') {
      final watchBanner = _getCachedStaticAssetFileSync('/static/watch_movies.jpg');
      if (watchBanner != null) return watchBanner;
    } else if (stripped == 'series/folder.jpg') {
      final watchBanner = _getCachedStaticAssetFileSync('/static/watch_series.jpg');
      if (watchBanner != null) return watchBanner;
    }
    return _getCachedPosterFileByRel(posterRel);
  }

  String _cleanFolderDisplayTitle(String raw) {
    return raw.replaceAll('##', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  bool _looksLikeSeriesEpisodeName(String fileName) {
    final lower = fileName.toLowerCase();
    if (RegExp(
      r'(?:^|[\s._\-\(\[])(s\d{1,2}\s*e\d{1,3}|ep(?:isode)?[\s._-]*\d{1,3}|e\d{1,3}|part[\s._-]*\d{1,2})(?=$|[\s._\-\)\]])',
    ).hasMatch(lower)) {
      return true;
    }
    return RegExp(r'[\s._-]+\d{1,3}\.(mp4|mkv|avi|mov|m4v|webm|ts)$').hasMatch(lower);
  }

  String _stripMediaRootPreserveCase(String rawPath) {
    String p = rawPath.trim();
    // Strip /api/poster?path=... wrapper if present
    final qIdx = p.indexOf('path=');
    if (qIdx != -1 && (p.startsWith('/api/') || p.startsWith('http'))) {
      p = p.substring(qIdx + 5);
      final amp = p.indexOf('&');
      if (amp != -1) p = p.substring(0, amp);
    }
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
    p = p.replaceAll('\\', '/').trim();
    while (p.contains('//')) {
      p = p.replaceAll('//', '/');
    }
    while (p.startsWith('/')) {
      p = p.substring(1);
    }
    // Strip drive/media root prefixes like F:/MEDIA/MOVIES/... or D:/media/SERIES/...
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
    return p.trim();
  }

  CachedFolderInfo _buildFolderInfoFromPosterRel(String posterRel, String fallbackFileName) {
    final String cleanPoster = _stripMediaRootPreserveCase(posterRel);

    String relDir = cleanPoster;
    final lowerRel = relDir.toLowerCase();
    if (lowerRel.endsWith('/folder.jpg') ||
        lowerRel.endsWith('/folder.jpeg') ||
        lowerRel.endsWith('/folder.png') ||
        lowerRel.endsWith('/folder.webp')) {
      relDir = relDir.substring(0, relDir.lastIndexOf('/'));
    } else if (relDir.contains('/') &&
        RegExp(r'\.(jpg|jpeg|png|webp|mp4|mkv|avi|mov|m4v)$', caseSensitive: false).hasMatch(relDir)) {
      relDir = relDir.substring(0, relDir.lastIndexOf('/'));
    }

    final parts = relDir.split('/').where((s) => s.trim().isNotEmpty).toList();
    String category = 'MOVIES';
    if (parts.isNotEmpty) {
      final top = parts.first.toUpperCase();
      if (top == 'SERIES') {
        category = 'SERIES';
      } else if (top == 'MOVIES') {
        category = 'MOVIES';
      } else if (_looksLikeSeriesEpisodeName(fallbackFileName)) {
        category = 'SERIES';
      }
    }

    // If nested season folder (e.g. SERIES/Show/Season 1), keep show-level folder for grouping
    // while remembering the raw relDir as well for review lookup
    String groupRel = relDir;
    if (parts.length >= 3 &&
        RegExp(r'^(season[\s._-]*\d+|s\d{1,2}|part[\s._-]*\d+)$', caseSensitive: false)
            .hasMatch(parts.last.trim())) {
      groupRel = parts.sublist(0, parts.length - 1).join('/');
    }

    final rawTitle = groupRel.contains('/') ? groupRel.split('/').last : groupRel;
    final displayTitle = _cleanFolderDisplayTitle(
      rawTitle.isNotEmpty ? rawTitle : _deriveTitleFromFileName(fallbackFileName),
    );
    final effectivePoster = cleanPoster.isNotEmpty ? cleanPoster : '$groupRel/folder.jpg';

    return CachedFolderInfo(
      relativePath: groupRel.isNotEmpty ? groupRel : '$category/$displayTitle',
      category: category,
      displayName: displayTitle,
      posterRel: effectivePoster,
      rawSubfolderPath: (relDir.isNotEmpty && relDir != groupRel) ? relDir : null,
    );
  }

  String _deriveTitleFromFileName(String fileName) {
    String s = fileName.replaceAll(RegExp(r'\.(mp4|mkv|avi|mov|webm|flv|ts|wmv|m4v|3gp|mpg|mpeg)$', caseSensitive: false), '');
    s = s.replaceAll('##', ' ');
    s = s.replaceAll(
      RegExp(
        r'(?:^|[\s._\-\(\[])(s\d{1,2}\s*e\d{1,3}|ep(?:isode)?[\s._-]*\d{1,3}|e\d{1,3}|part[\s._-]*\d{1,2}|1080p|720p|480p|360p|2160p|4k|web-?dl|bluray|hdrip|mmsub|mm\s*sub)(?=$|[\s._\-\)\]]).*$',
        caseSensitive: false,
      ),
      '',
    );
    s = s.replaceAll(RegExp(r'[\s._-]+\d{1,3}\s*$'), '');
    s = s.replaceAll(RegExp(r'[_\.]+'), ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.isNotEmpty ? s : fileName;
  }

  /// Resolves the Movie or Series folder info (category, relativePath, title, poster)
  /// for a downloaded video file using offline cache maps & manifest.
  CachedFolderInfo resolveFolderInfoForFileSync(String fileName) {
    final lowerKey = fileName.trim().toLowerCase();
    final cached = _resolvedFolderCache[lowerKey];
    if (cached != null) return cached;

    String? matchedPosterRel = _thumbMap[lowerKey] ?? _copiedPathPosterMap[lowerKey];

    if (matchedPosterRel == null && _manifestPosterEntries.isNotEmpty) {
      final fFull = _normalizeNameForMatch(fileName);
      final fNoEp = _normalizeNameForMatch(fileName, stripEpisode: true);
      final fNoEpYear = _normalizeNameForMatch(fileName, stripEpisode: true, stripYear: true);

      for (final e in _manifestPosterEntries) {
        if ((e.normFull.isNotEmpty && (fFull == e.normFull || fNoEp == e.normFull)) ||
            (e.normNoYear.isNotEmpty && (fNoEp == e.normNoYear || fNoEpYear == e.normNoYear))) {
          matchedPosterRel = e.posterRel;
          break;
        }
      }

      if (matchedPosterRel == null) {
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
            matchedPosterRel = e.posterRel;
            break;
          }
        }
      }
    }

    late final CachedFolderInfo info;
    if (matchedPosterRel != null && matchedPosterRel.isNotEmpty) {
      info = _buildFolderInfoFromPosterRel(matchedPosterRel, fileName);
    } else {
      final isSeries = _looksLikeSeriesEpisodeName(fileName);
      final category = isSeries ? 'SERIES' : 'MOVIES';
      final title = _deriveTitleFromFileName(fileName);
      info = CachedFolderInfo(
        relativePath: '$category/$title',
        category: category,
        displayName: title,
        posterRel: '$category/$title/folder.jpg',
      );
    }

    _resolvedFolderCache[lowerKey] = info;
    return info;
  }

  String _decodeHtmlEntities(String input) {
    var out = input
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&apos;', "'")
        .replaceAll('&nbsp;', ' ');
    out = out.replaceAllMapped(RegExp(r'&#(\d+);'), (m) {
      final code = int.tryParse(m.group(1) ?? '');
      return code != null ? String.fromCharCode(code) : m.group(0)!;
    });
    out = out.replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'), (m) {
      final code = int.tryParse(m.group(1) ?? '', radix: 16);
      return code != null ? String.fromCharCode(code) : m.group(0)!;
    });
    return out.trim();
  }

  String? _extractReviewFromHtml(String htmlStr) {
    if (htmlStr.isEmpty) return null;
    final patterns = [
      RegExp(
        r'''<div[^>]*class=["'][^"']*\breview-text\b[^"']*["'][^>]*>([\s\S]*?)</div>''',
        caseSensitive: false,
      ),
      RegExp(
        r'''<p[^>]*class=["'][^"']*\breview-text\b[^"']*["'][^>]*>([\s\S]*?)</p>''',
        caseSensitive: false,
      ),
    ];
    for (final re in patterns) {
      final match = re.firstMatch(htmlStr);
      if (match != null) {
        final cleaned = _decodeHtmlEntities(match.group(1) ?? '');
        if (cleaned.isNotEmpty &&
            cleaned.toLowerCase() != 'no review available.' &&
            cleaned.toLowerCase() != 'no review available') {
          return cleaned;
        }
      }
    }
    return null;
  }

  Future<String?> _readCachedPageBodyByNormRoute(String normRoute) async {
    if (normRoute.isEmpty) return null;
    final cacheKey = _hashKey(normRoute);
    if (_pagesDir != null) {
      final cacheFile = File('${_pagesDir!.path}/$cacheKey.json');
      if (await cacheFile.exists()) {
        try {
          final raw = jsonDecode(await cacheFile.readAsString());
          if (raw is Map && raw['body'] != null) {
            final body = raw['body'].toString();
            if (body.isNotEmpty) return body;
          }
        } catch (_) {}
      }
    }
    final dpkEntry = _dpkPageIndex[normRoute];
    if (dpkEntry != null) {
      final bytes = await _readDpkSlice(dpkEntry);
      if (bytes != null && bytes.isNotEmpty) {
        return utf8.decode(bytes, allowMalformed: true);
      }
    }
    return null;
  }

  String _makeNormalizedFolderRoute(String relPath) {
    String clean = _stripMediaRootPreserveCase(relPath);
    while (clean.endsWith('/')) {
      clean = clean.substring(0, clean.length - 1);
    }
    return '/folder/${clean.toLowerCase()}';
  }

  /// Extracts the cached synopsis / review text for a Movie or Series folder from:
  /// 1) Exact `pages/*.json` & `cache.dpk` route
  /// 2) Fuzzy normalized title match across `_dpkPageIndex` keys
  /// 3) Cached `/api/folders/all` JSON (`description` / `review`)
  /// 4) Live server fallback if online
  Future<String?> getCachedFolderReview(
    String relativePath, {
    List<String> extraRelPaths = const [],
    String? displayNameHint,
    String? categoryHint,
  }) async {
    final primaryRel = _stripMediaRootPreserveCase(relativePath);
    if (primaryRel.isEmpty) return null;

    final cacheLookupKey = primaryRel.toLowerCase();
    final cachedHit = _resolvedReviewCache[cacheLookupKey];
    if (cachedHit != null && cachedHit.isNotEmpty) {
      return cachedHit;
    }

    try {
      if (_cacheRoot == null || _pagesDir == null) {
        await _initDirectories();
      }
      if (_dpkPageIndex.isEmpty && await _dpkFile.exists()) {
        await _loadDpkIndex();
      }

      // Build deduplicated candidate normalized routes
      final candidateRoutes = <String>[];
      void addCandidateRel(String rel) {
        final c = _stripMediaRootPreserveCase(rel);
        if (c.isEmpty) return;
        final nr = _makeNormalizedFolderRoute(c);
        if (!candidateRoutes.contains(nr)) candidateRoutes.add(nr);
        final uriNorm = _normalizeRouteKey(Uri(path: '/folder/$c'));
        if (!candidateRoutes.contains(uriNorm)) candidateRoutes.add(uriNorm);
      }

      addCandidateRel(primaryRel);
      for (final extra in extraRelPaths) {
        addCandidateRel(extra);
      }

      // 1. Direct lookup in pages/*.json and cache.dpk
      for (final nr in candidateRoutes) {
        final htmlStr = await _readCachedPageBodyByNormRoute(nr);
        if (htmlStr != null && htmlStr.isNotEmpty) {
          final rev = _extractReviewFromHtml(htmlStr);
          if (rev != null && rev.isNotEmpty) {
            _resolvedReviewCache[cacheLookupKey] = rev;
            return rev;
          }
        }
      }

      // 2. Fuzzy title match across all `/folder/...` entries in `_dpkPageIndex`
      final rawTitle = (displayNameHint != null && displayNameHint.trim().isNotEmpty)
          ? displayNameHint.trim()
          : (primaryRel.contains('/') ? primaryRel.split('/').last : primaryRel);
      final targetNormFull = _normalizeNameForMatch(rawTitle);
      final targetNormNoYear = _normalizeNameForMatch(rawTitle, stripYear: true);
      final catPrefix = (categoryHint != null && categoryHint.trim().isNotEmpty)
          ? '/folder/${categoryHint.trim().toLowerCase()}/'
          : (primaryRel.toLowerCase().startsWith('series/')
              ? '/folder/series/'
              : '/folder/movies/');

      if (_dpkPageIndex.isNotEmpty && (targetNormFull.isNotEmpty || targetNormNoYear.isNotEmpty)) {
        final List<String> fuzzyKeys = [];
        for (final k in _dpkPageIndex.keys) {
          if (!k.startsWith('/folder/')) continue;
          if (k == '/folder/movies' || k == '/folder/series') continue;
          final segs = k.substring('/folder/'.length).split('/').where((s) => s.isNotEmpty).toList();
          if (segs.length < 2) continue;
          final folderSeg = segs.last;
          final kFull = _normalizeNameForMatch(folderSeg);
          final kNoYear = _normalizeNameForMatch(folderSeg, stripYear: true);

          final bool exactHit = (targetNormFull.isNotEmpty && kFull == targetNormFull) ||
              (targetNormNoYear.isNotEmpty && targetNormNoYear.length >= 3 && kNoYear == targetNormNoYear);
          if (exactHit) {
            if (k.startsWith(catPrefix)) {
              fuzzyKeys.insert(0, k);
            } else {
              fuzzyKeys.add(k);
            }
          }
        }

        for (final fk in fuzzyKeys) {
          if (candidateRoutes.contains(fk)) continue;
          final htmlStr = await _readCachedPageBodyByNormRoute(fk);
          if (htmlStr != null && htmlStr.isNotEmpty) {
            final rev = _extractReviewFromHtml(htmlStr);
            if (rev != null && rev.isNotEmpty) {
              _resolvedReviewCache[cacheLookupKey] = rev;
              return rev;
            }
          }
        }
      }

      // 3. Fallback: check cached `/api/folders/all` JSON (`description` or `review` field)
      final foldersJsonStr = await _readCachedPageBodyByNormRoute('/api/folders/all');
      if (foldersJsonStr != null && foldersJsonStr.isNotEmpty) {
        try {
          final parsed = jsonDecode(foldersJsonStr);
          if (parsed is List) {
            final primaryLower = primaryRel.toLowerCase();
            for (final item in parsed) {
              if (item is! Map) continue;
              final itemRel = _stripMediaRootPreserveCase((item['relative_path'] ?? '').toString());
              final itemName = (item['name'] ?? '').toString();
              final bool matched = itemRel.toLowerCase() == primaryLower ||
                  (targetNormFull.isNotEmpty && _normalizeNameForMatch(itemName) == targetNormFull) ||
                  (targetNormNoYear.isNotEmpty &&
                      targetNormNoYear.length >= 3 &&
                      _normalizeNameForMatch(itemName, stripYear: true) == targetNormNoYear);
              if (matched) {
                final rawDesc = (item['review'] ?? item['description'] ?? '').toString().trim();
                if (rawDesc.isNotEmpty &&
                    rawDesc.toLowerCase() != 'no review available.' &&
                    rawDesc.toLowerCase() != 'no review available') {
                  final cleaned = _decodeHtmlEntities(rawDesc);
                  if (cleaned.isNotEmpty) {
                    _resolvedReviewCache[cacheLookupKey] = cleaned;
                    return cleaned;
                  }
                }
              }
            }
          }
        } catch (_) {}
      }

      // 4. Online fallback: fetch live detail page if connected to server
      final host = _isOnline ? _activeUpstreamHost : null;
      if (host != null && host.isNotEmpty) {
        final encodedRel = primaryRel.split('/').map(Uri.encodeComponent).join('/');
        final liveHtml = await _prefetchTextPath(host, '/folder/$encodedRel', '');
        if (liveHtml != null && liveHtml.isNotEmpty) {
          final rev = _extractReviewFromHtml(liveHtml);
          if (rev != null && rev.isNotEmpty) {
            _resolvedReviewCache[cacheLookupKey] = rev;
            return rev;
          }
        }
      }
    } catch (_) {}

    return null;
  }
}

class CachedFolderInfo {
  final String relativePath;
  final String category; // 'MOVIES' or 'SERIES'
  final String displayName;
  final String posterRel;
  final String? rawSubfolderPath;

  const CachedFolderInfo({
    required this.relativePath,
    required this.category,
    required this.displayName,
    required this.posterRel,
    this.rawSubfolderPath,
  });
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


int _computeCacheSizeIsolate(String rootPath) {
  int total = 0;
  try {
    final root = Directory(rootPath);
    if (!root.existsSync()) return 0;
    for (final entity in root.listSync(recursive: true, followLinks: false)) {
      if (entity is File) {
        if (entity.path.contains('_trash_') || entity.path.contains('cache.dpk.vps.parts')) continue;
        final lowerName = entity.path.split('/').last.toLowerCase();
        if (lowerName == 'offline_cart.json' || lowerName == 'cache.dpk.vps.meta.json' || lowerName == 'cache.dpk.bak' || lowerName == 'cache.dpk.vps.download') continue;
        try {
          total += entity.lengthSync();
        } catch (_) {}
      }
    }
  } catch (_) {}
  return total;
}


class CacheSyncUiState {
  final bool isBlockingOverlay;
  final bool isActive;
  final double progress;
  final String stageTitle;
  final String detailText;

  const CacheSyncUiState({
    required this.isBlockingOverlay,
    required this.isActive,
    required this.progress,
    required this.stageTitle,
    required this.detailText,
  });

  const CacheSyncUiState.idle()
      : isBlockingOverlay = false,
        isActive = false,
        progress = 0.0,
        stageTitle = '',
        detailText = '';

  CacheSyncUiState copyWith({
    bool? isBlockingOverlay,
    bool? isActive,
    double? progress,
    String? stageTitle,
    String? detailText,
  }) {
    return CacheSyncUiState(
      isBlockingOverlay: isBlockingOverlay ?? this.isBlockingOverlay,
      isActive: isActive ?? this.isActive,
      progress: progress ?? this.progress,
      stageTitle: stageTitle ?? this.stageTitle,
      detailText: detailText ?? this.detailText,
    );
  }
}

class _FetchedBinary {
  final Uint8List bytes;
  final String mime;

  const _FetchedBinary({
    required this.bytes,
    required this.mime,
  });
}

class _DpkEntry {
  final int kind;
  final String key;
  final String mime;
  final int offset;
  final int length;

  const _DpkEntry({
    required this.kind,
    required this.key,
    required this.mime,
    required this.offset,
    required this.length,
  });
}

// Streaming SHA-256 executed inside compute() isolate using package:crypto (<128 KB RAM, no OOM on 25-80 MB packs).
Future<String> _computeFileSha256Isolate(String filePath) async {
  try {
    final file = File(filePath);
    if (!file.existsSync()) return '';
    final digest = await crypto.sha256.bind(file.openRead()).first;
    return digest.toString().toLowerCase();
  } catch (_) {
    return '';
  }
}

const List<int> _sha256K = [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

int _rotr32(int x, int n) {
  final v = x & 0xFFFFFFFF;
  return ((v >> n) | ((v << (32 - n)) & 0xFFFFFFFF)) & 0xFFFFFFFF;
}

String _sha256HexPureDart(Uint8List data) {
  int h0 = 0x6a09e667;
  int h1 = 0xbb67ae85;
  int h2 = 0x3c6ef372;
  int h3 = 0xa54ff53a;
  int h4 = 0x510e527f;
  int h5 = 0x9b05688c;
  int h6 = 0x1f83d9ab;
  int h7 = 0x5be0cd19;

  final int origLen = data.length;
  final int padZeroLen = ((56 - ((origLen + 1) % 64)) + 64) % 64;
  final int totalLen = origLen + 1 + padZeroLen + 8;
  final Uint8List padded = Uint8List(totalLen);
  padded.setRange(0, origLen, data);
  padded[origLen] = 0x80;

  final int bitLen = origLen * 8;
  final bd = ByteData.sublistView(padded);
  bd.setUint32(totalLen - 8, (bitLen ~/ 0x100000000) & 0xFFFFFFFF, Endian.big);
  bd.setUint32(totalLen - 4, bitLen & 0xFFFFFFFF, Endian.big);

  final Uint32List w = Uint32List(64);
  for (int off = 0; off < totalLen; off += 64) {
    for (int i = 0; i < 16; i++) {
      w[i] = bd.getUint32(off + i * 4, Endian.big);
    }
    for (int i = 16; i < 64; i++) {
      final int w15 = w[i - 15];
      final int w2 = w[i - 2];
      final int s0 = _rotr32(w15, 7) ^ _rotr32(w15, 18) ^ ((w15 & 0xFFFFFFFF) >> 3);
      final int s1 = _rotr32(w2, 17) ^ _rotr32(w2, 19) ^ ((w2 & 0xFFFFFFFF) >> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF;
    }

    int a = h0;
    int b = h1;
    int c = h2;
    int d = h3;
    int e = h4;
    int f = h5;
    int g = h6;
    int h = h7;

    for (int i = 0; i < 64; i++) {
      final int bigS1 = _rotr32(e, 6) ^ _rotr32(e, 11) ^ _rotr32(e, 25);
      final int ch = (e & f) ^ ((~e & 0xFFFFFFFF) & g);
      final int temp1 = (h + bigS1 + ch + _sha256K[i] + w[i]) & 0xFFFFFFFF;
      final int bigS0 = _rotr32(a, 2) ^ _rotr32(a, 13) ^ _rotr32(a, 22);
      final int maj = (a & b) ^ (a & c) ^ (b & c);
      final int temp2 = (bigS0 + maj) & 0xFFFFFFFF;

      h = g;
      g = f;
      f = e;
      e = (d + temp1) & 0xFFFFFFFF;
      d = c;
      c = b;
      b = a;
      a = (temp1 + temp2) & 0xFFFFFFFF;
    }

    h0 = (h0 + a) & 0xFFFFFFFF;
    h1 = (h1 + b) & 0xFFFFFFFF;
    h2 = (h2 + c) & 0xFFFFFFFF;
    h3 = (h3 + d) & 0xFFFFFFFF;
    h4 = (h4 + e) & 0xFFFFFFFF;
    h5 = (h5 + f) & 0xFFFFFFFF;
    h6 = (h6 + g) & 0xFFFFFFFF;
    h7 = (h7 + h) & 0xFFFFFFFF;
  }

  String hex32(int v) => (v & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
  return '${hex32(h0)}${hex32(h1)}${hex32(h2)}${hex32(h3)}${hex32(h4)}${hex32(h5)}${hex32(h6)}${hex32(h7)}';
}

class _VpsPartialMeta {
  final bool matched;
  final int committedBytes;
  final String etag;
  final String lastModified;
  final int chunkSize;

  const _VpsPartialMeta({
    required this.matched,
    required this.committedBytes,
    required this.etag,
    required this.lastModified,
    required this.chunkSize,
  });

  const _VpsPartialMeta.empty()
      : matched = false,
        committedBytes = 0,
        etag = '',
        lastModified = '',
        chunkSize = 0;
}

class _VpsSegItem {
  final int index;
  final int start;
  final int end;
  final File partFile;
  int bytes;
  bool done;
  int slowReconnects = 0;
  double lastSlowBps = 0.0;

  int get length => end - start + 1;

  _VpsSegItem({
    required this.index,
    required this.start,
    required this.end,
    required this.partFile,
    this.bytes = 0,
    this.done = false,
  });
}

class _SlowVpsStreamException implements Exception {
  final String message;
  const _SlowVpsStreamException(this.message);
  @override
  String toString() => message;
}

class VpsCacheUpdateState {
  final String stage; // idle | available | downloading | verifying | paused | done | error
  final bool dismissed;
  final String remoteVersion;
  final String remoteSha256;
  final int sizeBytes;
  final int downloadedBytes;
  final double progress;
  final int itemCount;
  final String updatedAt;
  final double speedMbps;
  final String message;

  const VpsCacheUpdateState({
    required this.stage,
    required this.dismissed,
    required this.remoteVersion,
    required this.remoteSha256,
    required this.sizeBytes,
    required this.downloadedBytes,
    required this.progress,
    required this.itemCount,
    required this.updatedAt,
    required this.speedMbps,
    required this.message,
  });

  const VpsCacheUpdateState.idle()
      : stage = 'idle',
        dismissed = false,
        remoteVersion = '',
        remoteSha256 = '',
        sizeBytes = 0,
        downloadedBytes = 0,
        progress = 0.0,
        itemCount = 0,
        updatedAt = '',
        speedMbps = 0.0,
        message = '';

  VpsCacheUpdateState copyWith({
    String? stage,
    bool? dismissed,
    String? remoteVersion,
    String? remoteSha256,
    int? sizeBytes,
    int? downloadedBytes,
    double? progress,
    int? itemCount,
    String? updatedAt,
    double? speedMbps,
    String? message,
  }) {
    return VpsCacheUpdateState(
      stage: stage ?? this.stage,
      dismissed: dismissed ?? this.dismissed,
      remoteVersion: remoteVersion ?? this.remoteVersion,
      remoteSha256: remoteSha256 ?? this.remoteSha256,
      sizeBytes: sizeBytes ?? this.sizeBytes,
      downloadedBytes: downloadedBytes ?? this.downloadedBytes,
      progress: progress ?? this.progress,
      itemCount: itemCount ?? this.itemCount,
      updatedAt: updatedAt ?? this.updatedAt,
      speedMbps: speedMbps ?? this.speedMbps,
      message: message ?? this.message,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'stage': stage,
      'dismissed': dismissed,
      'remote_version': remoteVersion,
      'size_bytes': sizeBytes,
      'downloaded_bytes': downloadedBytes,
      'progress': progress,
      'item_count': itemCount,
      'updated_at': updatedAt,
      'speed_mbps': speedMbps,
      'message': message,
    };
  }
}


class VpsApkUpdateInfo {
  final int versionCode;
  final String versionName;
  final String apkUrl;
  final int sizeBytes;
  final String sha256;
  final String changelog;

  const VpsApkUpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.apkUrl,
    this.sizeBytes = 0,
    this.sha256 = '',
    this.changelog = '',
  });
}
