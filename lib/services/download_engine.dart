import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dp_stream_proxy.dart';
import 'watch_history_service.dart';
import 'offline_cache_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DownloadItem {
  final String url;
  final String name;
  String status;
  double progress;
  int sizeBytes;
  String speed;
  String eta;
  String date;
  String savePath;
  bool isPaused = false;
  bool isCanceled = false;
  bool isSelected = false;
  int _runGen = 0;
  VoidCallback? _abortActiveHttp;

  DownloadItem({
    required this.url,
    required this.name,
    this.status = 'queued',
    this.progress = 0.0,
    this.sizeBytes = 0,
    this.speed = '0.0 MB/s',
    this.eta = '--:--',
    required this.date,
    this.savePath = '',
  });
}

class DuplicateItem {
  final String url;
  final String name;
  final int existingSizeBytes;
  bool selected;

  DuplicateItem({
    required this.url,
    required this.name,
    this.existingSizeBytes = 0,
    this.selected = true,
  });
}

class DownloadEngine extends ChangeNotifier {
  static final DownloadEngine _instance = DownloadEngine._internal();
  factory DownloadEngine() => _instance;
  DownloadEngine._internal() {
    _loadPersistedThreads();
    updateStorageInfo();
  }

  static const String internalDownloadPath = '/storage/emulated/0/Download/.Dataplus/.videos';

  /// Natural alphanumeric comparator so "Ep 2.mp4" comes before "Ep 10.mp4".
  static final RegExp _naturalTokenRegex = RegExp(r'(\d+|\D+)');
  static int naturalCompare(String a, String b) {
    final aTokens = _naturalTokenRegex.allMatches(a).map((m) => m.group(0)!).toList();
    final bTokens = _naturalTokenRegex.allMatches(b).map((m) => m.group(0)!).toList();
    final minLen = aTokens.length < bTokens.length ? aTokens.length : bTokens.length;

    for (int i = 0; i < minLen; i++) {
      final at = aTokens[i];
      final bt = bTokens[i];
      final aNum = BigInt.tryParse(at);
      final bNum = BigInt.tryParse(bt);
      if (aNum != null && bNum != null) {
        final cmp = aNum.compareTo(bNum);
        if (cmp != 0) return cmp;
        if (at.length != bt.length) return at.length.compareTo(bt.length);
      } else {
        final cmp = at.toLowerCase().compareTo(bt.toLowerCase());
        if (cmp != 0) return cmp;
      }
    }
    return aTokens.length.compareTo(bTokens.length);
  }
  static const String legacyHiddenInternalPath = '/storage/emulated/0/Download/.Dataplus';
  static const String legacyInternalDownloadPath = '/storage/emulated/0/Download/DataPlus';
  static const Set<String> _allowedFinishedExtensions = {
    '.mp4', '.mkv', '.avi', '.mov', '.webm', '.flv', '.ts',
    '.wmv', '.m4v', '.3gp', '.mpg', '.mpeg', '.mp3', '.m4a', '.apk',
  };
  static const int defaultDownloadThreads = 8;
  static const int minDownloadThreads = 1;
  static const int maxDownloadThreads = 16;
  static const String _prefDownloadThreadsKey = 'server_download_threads';
  static const String _headerDownloadThreads = 'x-dp-download-threads';

  int activeDownloadThreads = defaultDownloadThreads;
  bool _threadsLoadedFromPrefs = false;
  static int get fixedDownloadThreads => _instance.activeDownloadThreads;

  int _clampThreads(int value) {
    if (value < minDownloadThreads) return minDownloadThreads;
    if (value > maxDownloadThreads) return maxDownloadThreads;
    return value;
  }

  Future<void> _loadPersistedThreads() async {
    if (_threadsLoadedFromPrefs) return;
    _threadsLoadedFromPrefs = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getInt(_prefDownloadThreadsKey);
      if (saved != null && saved >= minDownloadThreads && saved <= maxDownloadThreads) {
        activeDownloadThreads = saved;
      }
    } catch (_) {}
  }

  Future<void> _applyServerThreads(int rawThreads, {bool notify = false}) async {
    if (rawThreads < minDownloadThreads || rawThreads > maxDownloadThreads) {
      rawThreads = _clampThreads(rawThreads);
    }
    final changed = activeDownloadThreads != rawThreads;
    activeDownloadThreads = rawThreads;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefDownloadThreadsKey, rawThreads);
    } catch (_) {}
    if (changed && notify) {
      notifyListeners();
    }
  }

  int? _parseThreadsFromHeaders(HttpHeaders headers) {
    final raw = headers.value(_headerDownloadThreads)?.trim();
    if (raw == null || raw.isEmpty) return null;
    final parsed = int.tryParse(raw);
    if (parsed == null || parsed <= 0) return null;
    return _clampThreads(parsed);
  }

  Future<void> refreshDownloadThreads({String? itemUrl}) =>
      _refreshDownloadThreadsFromServer(itemUrl);

  Future<int> _refreshDownloadThreadsFromServer(String? itemUrl) async {
    await _loadPersistedThreads();

    final candidates = <String>[];
    void addOrigin(String origin) {
      final clean = origin.trim();
      if (clean.isNotEmpty && !candidates.contains(clean)) {
        candidates.add(clean);
      }
    }

    if (itemUrl != null && itemUrl.trim().isNotEmpty) {
      final uri = Uri.tryParse(itemUrl.trim());
      if (uri != null && uri.hasScheme && uri.host.isNotEmpty) {
        final origin = uri.hasPort
            ? '${uri.scheme}://${uri.host}:${uri.port}'
            : '${uri.scheme}://${uri.host}';
        addOrigin(origin);
        if (uri.port != 1000) {
          addOrigin('http://${uri.host}:1000');
        }
      }
    }

    final activeHost = OfflineCacheService.instance.activeUpstreamHost?.trim() ?? '';
    if (activeHost.isNotEmpty) {
      addOrigin('http://$activeHost:1000');
    }

    for (final origin in candidates) {
      HttpClient? client;
      try {
        client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1500);
        final req = await client
            .getUrl(Uri.parse('$origin/api/download_config'))
            .timeout(const Duration(milliseconds: 1800));
        if (_activeDeviceId.isNotEmpty) {
          req.headers.add('X-DP-Device-ID', _activeDeviceId);
        }
        final resp = await req.close().timeout(const Duration(milliseconds: 2000));
        final headerThreads = _parseThreadsFromHeaders(resp.headers);

        if (resp.statusCode == HttpStatus.ok) {
          final body = await resp.transform(utf8.decoder).join().timeout(const Duration(milliseconds: 1500));
          client.close();

          int? serverThreads = headerThreads;
          try {
            final decoded = jsonDecode(body);
            if (decoded is Map) {
              final raw = decoded['download_threads'] ?? decoded['threads'];
              if (raw is int) {
                serverThreads = _clampThreads(raw);
              } else if (raw is num) {
                serverThreads = _clampThreads(raw.toInt());
              } else if (raw is String) {
                final p = int.tryParse(raw.trim());
                if (p != null && p > 0) serverThreads = _clampThreads(p);
              }
            }
          } catch (_) {}

          if (serverThreads != null) {
            await _applyServerThreads(serverThreads);
            return activeDownloadThreads;
          }
          break;
        }

        await resp.drain().timeout(const Duration(milliseconds: 600));
        client.close();
        if (headerThreads != null) {
          await _applyServerThreads(headerThreads);
          return activeDownloadThreads;
        }
      } catch (_) {
        try {
          client?.close(force: true);
        } catch (_) {}
      }
    }

    return activeDownloadThreads;
  }

  // 🔒 4KB Header XOR Scrambling bound to the phone's device_id
  static const int _scrambleHeaderSize = 4096;
  String _activeDeviceId = '';
  Uint8List? _activeDeviceKeyBytes;

  String sdDownloadPath = '';
  String storageTarget = 'internal';

  final List<DownloadItem> downloads = [];
  final List<DuplicateItem> duplicateQueue = [];
  final Map<DownloadItem, Future<bool>> _activeItemRuns = {};
  bool isDownloading = false;

  bool get hasDuplicates => duplicateQueue.isNotEmpty;

  final ValueNotifier<String> activeTab = ValueNotifier<String>('Queue');
  VoidCallback? onAllDownloadsFinished;

  int freeStorageBytes = 0;
  int totalStorageBytes = 0;

  bool isSdAvailable = false;
  int freeSdBytes = 0;
  int totalSdBytes = 0;

  String get _cleanSdBase {
    final p = sdDownloadPath.trim();
    return p.endsWith('/') ? p.substring(0, p.length - 1) : p;
  }

  String get currentActivePath {
    if (storageTarget == 'sdcard' && isSdAvailable && _cleanSdBase.isNotEmpty) {
      return '$_cleanSdBase/Download/.Dataplus/.videos';
    }
    return internalDownloadPath;
  }

  List<String> get allSearchPaths {
    final paths = <String>{
      internalDownloadPath,
      legacyHiddenInternalPath,
      legacyInternalDownloadPath,
    };
    if (isSdAvailable && _cleanSdBase.isNotEmpty) {
      paths.add('$_cleanSdBase/Download/.Dataplus/.videos');
      paths.add('$_cleanSdBase/Download/.Dataplus');
      paths.add('$_cleanSdBase/Download/DataPlus');

      // Also scan SD card root Download folders if readable (legacy / manual copies)
      final androidDataIdx = _cleanSdBase.indexOf('/Android/data/');
      if (androidDataIdx > 0) {
        final sdRoot = _cleanSdBase.substring(0, androidDataIdx);
        paths.add('$sdRoot/Download/.Dataplus/.videos');
        paths.add('$sdRoot/Download/.Dataplus');
        paths.add('$sdRoot/Download/DataPlus');
      }
    }
    return paths.toList();
  }

  bool _isAllowedFinishedFile(String name) {
    final lower = name.toLowerCase();
    if (lower.startsWith('.') ||
        lower == '.nomedia' ||
        lower == 'dataplus_update.apk' ||
        lower.endsWith('.tmp') ||
        lower.contains('.part')) {
      return false;
    }
    final dot = lower.lastIndexOf('.');
    if (dot == -1) return false;
    return _allowedFinishedExtensions.contains(lower.substring(dot));
  }

  Future<void> _ensureDeviceKeyReady() async {
    if (_activeDeviceId.isEmpty) {
      _activeDeviceId = await DpStreamProxy().getDeviceId();
    }
    _activeDeviceKeyBytes ??= await DpStreamProxy().getDeviceKeyBytes();
  }

  List<int> _scrambleChunkIfNeeded(List<int> data, int offset, bool enable) {
    final keyBytes = _activeDeviceKeyBytes;
    if (!enable || keyBytes == null || keyBytes.isEmpty || offset >= _scrambleHeaderSize || data.isEmpty) {
      return data;
    }
    final int remaining = _scrambleHeaderSize - offset;
    final int limit = data.length < remaining ? data.length : remaining;
    final Uint8List out = Uint8List.fromList(data);
    final int keyLen = keyBytes.length;
    for (int i = 0; i < limit; i++) {
      out[i] = out[i] ^ keyBytes[(offset + i) % keyLen];
    }
    return out;
  }

  Future<void> _setKeepScreenOn(bool enable) async {
    try {
      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('keepScreenOn', {'enable': enable});
    } catch (_) {}
  }

  Future<void> _startBackgroundService({String? title, String? desc}) async {
    try {
      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('startDownloadService', {
        'title': title ?? 'DATA PLUS Downloader',
        'desc': desc ?? 'ဖိုင်များ ဒေါင်းလုဒ်ဆွဲနေပါသည်...',
      });
    } catch (_) {}
  }

  Future<void> _stopBackgroundService() async {
    try {
      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('stopDownloadService');
    } catch (_) {}
  }

  Future<void> _ensureNoMediaFile(Directory dir) async {
    try {
      if (!await dir.exists()) return;
      final noMedia = File('${dir.path}/.nomedia');
      if (!await noMedia.exists()) {
        await noMedia.writeAsString('');
      }
    } catch (_) {}
  }

  Future<void> _ensureDownloadDirectory(String path) async {
    final dir = Directory(path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    // .Dataplus နှင့် .Dataplus/.videos (Internal / SD) နှစ်ခုလုံးတွင် Gallery ၌ မပေါ်စေရန် .nomedia ထည့်ထားမည်
    final lowerPath = path.toLowerCase();
    if (lowerPath.endsWith('/.dataplus/.videos')) {
      await _ensureNoMediaFile(dir.parent);
      await _ensureNoMediaFile(dir);
    } else if (lowerPath.endsWith('/.dataplus')) {
      await _ensureNoMediaFile(dir);
    }
  }

  Future<void> updateStorageInfo() async {
    try {
      const channel = MethodChannel('com.dataplus/storage');
      final res = await channel.invokeMethod('getStorageSpace');
      if (res != null) {
        totalStorageBytes = res['total'] ?? 0;
        freeStorageBytes = res['free'] ?? 0;

        isSdAvailable = res['sdAvailable'] ?? false;
        totalSdBytes = res['sdTotal'] ?? 0;
        freeSdBytes = res['sdFree'] ?? 0;
        sdDownloadPath = res['sdPath'] ?? '';

        if (storageTarget == 'sdcard' && !isSdAvailable) {
          storageTarget = 'internal';
        }

        await _ensureDownloadDirectory(currentActivePath);
        if (isSdAvailable && _cleanSdBase.isNotEmpty) {
          final sdHiddenRoot = Directory('$_cleanSdBase/Download/.Dataplus');
          final sdVideosDir = Directory('$_cleanSdBase/Download/.Dataplus/.videos');
          if (await sdHiddenRoot.exists()) {
            await _ensureNoMediaFile(sdHiddenRoot);
          }
          if (await sdVideosDir.exists()) {
            await _ensureNoMediaFile(sdVideosDir);
          }
        }
        await _scanLocalFiles();
        notifyListeners();
      }
    } catch (_) {}
  }

  Future<void> _scanLocalFiles() async {
    final paths = allSearchPaths;

    bool hasNew = false;
    for (var path in paths) {
      try {
        final dir = Directory(path);
        if (await dir.exists()) {
          final files = dir.listSync();
          for (var f in files) {
            if (f is File) {
              final name = f.path.split('/').last;
              if (!_isAllowedFinishedFile(name)) {
                continue;
              }

              if (!downloads.any((d) => d.name.toLowerCase() == name.toLowerCase() && d.status == 'finished')) {
                final stat = f.statSync();
                downloads.add(DownloadItem(
                  url: 'local_file',
                  name: name,
                  status: 'finished',
                  progress: 1.0,
                  sizeBytes: stat.size,
                  speed: 'COMPLETE ✅',
                  date: "${stat.modified.hour}:${stat.modified.minute.toString().padLeft(2, '0')}",
                  savePath: path,
                ));
                hasNew = true;
              }
            }
          }
        }
      } catch (_) {}
    }
    if (hasNew) notifyListeners();
  }

  Future<void> setStorageTarget(String target, {bool isAutoSwitch = false}) async {
    if (target == 'sdcard' && !isSdAvailable) return;
    storageTarget = target;
    if (!isAutoSwitch) {
      autoSwitchBannerMessage = null;
    }

    await _ensureDownloadDirectory(currentActivePath);

    for (var item in downloads) {
      if (item.status == 'queued' || item.status == 'paused') {
        if (item.savePath.isEmpty || (isAutoSwitch || !_hasPartialDownloadOnDisk(item))) {
          item.savePath = currentActivePath;
        }
      }
    }
    notifyListeners();
  }

  static const int _storageSafetyMarginBytes = 150 * 1024 * 1024; // 150 MB OS safety buffer
  String? autoSwitchBannerMessage;

  int get usableInternalFreeBytes {
    final usable = freeStorageBytes - _storageSafetyMarginBytes;
    return usable > 0 ? usable : 0;
  }

  int get usableSdFreeBytes {
    if (!isSdAvailable) return 0;
    final usable = freeSdBytes - _storageSafetyMarginBytes;
    return usable > 0 ? usable : 0;
  }

  int get combinedFreeBytes => freeStorageBytes + (isSdAvailable ? freeSdBytes : 0);

  int get totalQueuedBytes {
    return downloads
        .where((d) => d.status != 'finished')
        .fold(0, (sum, item) => sum + item.sizeBytes);
  }

  bool get isCombinedStorageEnough {
    if (totalQueuedBytes <= 0) return true;
    final totalUsable = usableInternalFreeBytes + usableSdFreeBytes;
    return totalQueuedBytes <= totalUsable || totalQueuedBytes <= combinedFreeBytes;
  }

  bool get isStorageLow {
    if (totalQueuedBytes <= 0) return false;
    final activeFree = (storageTarget == 'sdcard' && isSdAvailable) ? freeSdBytes : freeStorageBytes;
    if (totalQueuedBytes <= activeFree) return false;
    if (isSdAvailable && isCombinedStorageEnough) return false;
    return true;
  }

  String _extractFilename(String cleanUrl) {
    String filename = '';
    final uri = Uri.parse(cleanUrl);
    if (uri.path.contains('/api/download/apk')) {
      final appName = uri.queryParameters['app'] ?? 'dataplus';
      filename = "$appName.apk";
    } else {
      filename = Uri.decodeComponent(cleanUrl.split('/').last.split('?').first);
    }
    if (filename.isEmpty || filename == 'apk') {
      filename = "file_${DateTime.now().millisecondsSinceEpoch}.mp4";
    }
    return filename;
  }

  bool _shouldScrambleItem(DownloadItem item) {
    final lower = item.name.toLowerCase();
    return !lower.endsWith('.apk');
  }

  void addUrls(List<String> urls) {
    bool addedNew = false;
    bool addedDup = false;

    for (var u in urls) {
      final cleanUrl = u.trim();
      if (!cleanUrl.startsWith('http')) continue;

      final filename = _extractFilename(cleanUrl);
      final lowerName = filename.toLowerCase();
      OfflineCacheService.instance.registerDownloadUrlPoster(filename, cleanUrl);

      if (downloads.any((d) =>
          (d.url == cleanUrl || d.name.toLowerCase() == lowerName) &&
          d.status != 'finished')) {
        continue;
      }

      DownloadItem? existingFinished;
      for (var d in downloads) {
        if (d.status == 'finished' && d.name.toLowerCase() == lowerName) {
          existingFinished = d;
          break;
        }
      }

      File diskFile = File('$currentActivePath/$filename');
      bool existsOnDisk = diskFile.existsSync();
      if (!existsOnDisk) {
        for (final p in allSearchPaths) {
          final candidate = File('$p/$filename');
          if (candidate.existsSync()) {
            diskFile = candidate;
            existsOnDisk = true;
            break;
          }
        }
      }

      if (existingFinished != null || existsOnDisk) {
        if (!duplicateQueue.any((dup) => dup.name.toLowerCase() == lowerName)) {
          int existingSize = existingFinished?.sizeBytes ?? 0;
          if (existingSize <= 0 && existsOnDisk) {
            try {
              existingSize = diskFile.lengthSync();
            } catch (_) {}
          }
          duplicateQueue.add(DuplicateItem(
            url: cleanUrl,
            name: filename,
            existingSizeBytes: existingSize,
            selected: true,
          ));
          addedDup = true;
        }
        continue;
      }

      downloads.add(DownloadItem(
        url: cleanUrl,
        name: filename,
        date: "${DateTime.now().hour}:${DateTime.now().minute.toString().padLeft(2, '0')}",
        savePath: currentActivePath,
      ));
      addedNew = true;
    }

    if (addedNew || addedDup) {
      if (addedNew) {
        activeTab.value = 'Queue';
        _fetchSizes();
      }
      notifyListeners();
    }
  }

  void ignoreDuplicates(List<DuplicateItem> items) {
    final namesToRemove = items.map((e) => e.name.toLowerCase()).toSet();
    duplicateQueue.removeWhere((d) => namesToRemove.contains(d.name.toLowerCase()));
    notifyListeners();
  }

  void overwriteDuplicates(List<DuplicateItem> items, {bool autoStart = false}) {
    if (items.isEmpty) return;
    final namesToOverwrite = items.map((e) => e.name.toLowerCase()).toSet();

    duplicateQueue.removeWhere((d) => namesToOverwrite.contains(d.name.toLowerCase()));

    for (var dup in items) {
      final lowerName = dup.name.toLowerCase();

      downloads.removeWhere((d) => d.status == 'finished' && d.name.toLowerCase() == lowerName);

      final folder = currentActivePath;
      for (final p in allSearchPaths) {
        final oldFile = File('$p/${dup.name}');
        if (oldFile.existsSync()) {
          try {
            oldFile.deleteSync();
          } catch (_) {}
        }
        _cleanupTempFiles(p, dup.name);
      }

      OfflineCacheService.instance.registerDownloadUrlPoster(dup.name, dup.url);
      downloads.add(DownloadItem(
        url: dup.url,
        name: dup.name,
        date: "${DateTime.now().hour}:${DateTime.now().minute.toString().padLeft(2, '0')}",
        savePath: folder,
      ));
    }

    activeTab.value = 'Queue';
    _fetchSizes();
    notifyListeners();

    if (autoStart && !isDownloading) {
      _startWorker();
    }
  }

  void startAllQueued() {
    for (var item in downloads) {
      if (item.status == 'paused' || item.status == 'error') {
        item.status = 'queued';
        item.isPaused = false;
        item.isCanceled = false;
        item.speed = '0.0 MB/s';
      }
      if (item.status != 'finished') {
        item.isSelected = false;
      }
    }
    notifyListeners();
    if (!isDownloading) {
      _startWorker();
    }
  }

  /// Starts downloading ONLY the user-selected queue items, pausing all unselected items.
  void startSelected(List<DownloadItem> selectedItems) {
    if (selectedItems.isEmpty) return;
    final selectedSet = selectedItems.toSet();

    for (var item in downloads) {
      if (item.status == 'finished') continue;
      if (selectedSet.contains(item)) {
        if (item.status != 'downloading') {
          item.status = 'queued';
          item.isPaused = false;
          item.isCanceled = false;
          item.speed = '0.0 MB/s';
        }
        item.isSelected = false;
      } else {
        if (item.status == 'queued' || item.status == 'downloading') {
          item.status = 'paused';
          _signalItemStop(item, cancel: false);
          item.speed = 'Paused';
        }
      }
    }
    activeTab.value = 'Queue';
    notifyListeners();
    if (!isDownloading) {
      _startWorker();
    }
  }

  void pauseAll() {
    for (var item in downloads) {
      if (item.status == 'downloading' || item.status == 'queued') {
        item.status = 'paused';
        _signalItemStop(item, cancel: false);
        item.speed = 'Paused';
      }
    }
    _setKeepScreenOn(false);
    _stopBackgroundService();
    notifyListeners();
  }

  Future<void> _fetchSizes() async {
    final client = HttpClient();
    for (var item in downloads) {
      if (item.sizeBytes == 0 && item.status != 'finished') {
        try {
          final req = await client.headUrl(Uri.parse(item.url));
          final resp = await req.close();
          item.sizeBytes = resp.contentLength > 0 ? resp.contentLength : 0;
        } catch (_) {}
      }
    }
    client.close();
    notifyListeners();
  }

  void _signalItemStop(DownloadItem item, {required bool cancel}) {
    item._runGen++;
    if (cancel) {
      item.isCanceled = true;
      item.isPaused = true;
    } else {
      item.isPaused = true;
    }
    final abort = item._abortActiveHttp;
    item._abortActiveHttp = null;
    if (abort != null) {
      try {
        abort();
      } catch (_) {}
    }
  }

  File _resumeMetaFile(String folder, String name) => File('$folder/$name.resume.json');

  bool _hasPartialDownloadOnDisk(DownloadItem item) {
    final folder = item.savePath.trim();
    if (folder.isEmpty) return false;
    try {
      final tmp = File('$folder/${item.name}.tmp');
      final cp = _resumeMetaFile(folder, item.name);
      return tmp.existsSync() && cp.existsSync();
    } catch (_) {
      return false;
    }
  }

  void _deleteResumeMeta(String folder, String name) {
    try {
      final cp = _resumeMetaFile(folder, name);
      if (cp.existsSync()) cp.deleteSync();
      final cpTmp = File('${cp.path}.tmp');
      if (cpTmp.existsSync()) cpTmp.deleteSync();
    } catch (_) {}
  }

  void _saveResumeCheckpoint(String folder, String name, Map<String, dynamic> data) {
    try {
      final cp = _resumeMetaFile(folder, name);
      final cpTmp = File('${cp.path}.tmp');
      cpTmp.writeAsStringSync(jsonEncode(data), flush: true);
      if (cp.existsSync()) {
        try {
          cp.deleteSync();
        } catch (_) {}
      }
      cpTmp.renameSync(cp.path);
    } catch (_) {}
  }

  Map<String, dynamic>? _loadResumeCheckpoint(
    String folder,
    String name,
    int totalBytes,
    bool useScramble,
  ) {
    final cpFile = _resumeMetaFile(folder, name);
    final tmpFile = File('$folder/$name.tmp');
    if (!cpFile.existsSync() || !tmpFile.existsSync()) return null;

    try {
      final decoded = jsonDecode(cpFile.readAsStringSync());
      if (decoded is! Map) return null;
      if (decoded['version'] != 1) return null;
      if (decoded['scramble'] != useScramble) return null;

      final String mode = (decoded['mode'] ?? '').toString();
      final int savedTotal = (decoded['totalBytes'] is num)
          ? (decoded['totalBytes'] as num).toInt()
          : -1;
      final int tmpLen = tmpFile.lengthSync();

      if (mode == 'multipart') {
        if (totalBytes <= 0 || savedTotal != totalBytes || tmpLen != totalBytes) {
          _deleteResumeMeta(folder, name);
          return null;
        }
        final rawParts = decoded['parts'];
        if (rawParts is! List || rawParts.isEmpty) {
          _deleteResumeMeta(folder, name);
          return null;
        }
        final List<Map<String, int>> validParts = [];
        int expectedStart = 0;
        for (final rp in rawParts) {
          if (rp is! Map) {
            _deleteResumeMeta(folder, name);
            return null;
          }
          final int? pStart = (rp['start'] is num) ? (rp['start'] as num).toInt() : null;
          final int? pEnd = (rp['end'] is num) ? (rp['end'] as num).toInt() : null;
          final int? pNext = (rp['next'] is num) ? (rp['next'] as num).toInt() : null;
          if (pStart == null ||
              pEnd == null ||
              pNext == null ||
              pStart != expectedStart ||
              pEnd < pStart ||
              pEnd >= totalBytes ||
              pNext < pStart ||
              pNext > pEnd + 1) {
            _deleteResumeMeta(folder, name);
            return null;
          }
          validParts.add({'start': pStart, 'end': pEnd, 'next': pNext});
          expectedStart = pEnd + 1;
        }
        if (expectedStart != totalBytes) {
          _deleteResumeMeta(folder, name);
          return null;
        }
        return {
          'mode': 'multipart',
          'totalBytes': savedTotal,
          'parts': validParts,
        };
      }

      if (mode == 'single') {
        if (totalBytes > 0 && savedTotal > 0 && savedTotal != totalBytes) {
          _deleteResumeMeta(folder, name);
          return null;
        }
        final int savedNext = (decoded['next'] is num) ? (decoded['next'] as num).toInt() : -1;
        if (savedNext < 0 || savedNext > tmpLen) {
          _deleteResumeMeta(folder, name);
          return null;
        }
        if (totalBytes > 0 && savedNext > totalBytes) {
          _deleteResumeMeta(folder, name);
          return null;
        }
        return {
          'mode': 'single',
          'totalBytes': totalBytes > 0 ? totalBytes : savedTotal,
          'next': savedNext,
        };
      }

      _deleteResumeMeta(folder, name);
      return null;
    } catch (_) {
      return null;
    }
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

  void togglePauseResume(DownloadItem item) {
    if (item.status == 'downloading') {
      item.status = 'paused';
      _signalItemStop(item, cancel: false);
      item.speed = 'Paused';
      if (!downloads.any((d) => d.status == 'downloading' || d.status == 'queued')) {
        _setKeepScreenOn(false);
        _stopBackgroundService();
      }
      notifyListeners();
    } else if (item.status == 'paused' || item.status == 'error') {
      item.isPaused = false;
      item.isCanceled = false;
      item.status = 'queued';
      item.speed = 'Resuming...';
      activeTab.value = 'Queue';
      notifyListeners();
      if (!isDownloading) _startWorker();
    } else if (item.status == 'queued') {
      // Tapping Play on a specific queued item downloads that item immediately
      startSelected([item]);
    }
  }

  void _cleanupTempFiles(String folder, String name) {
    try {
      final tmp = File('$folder/$name.tmp');
      if (tmp.existsSync()) tmp.deleteSync();
      _deleteResumeMeta(folder, name);
      final merging = File('$folder/$name.merging');
      if (merging.existsSync()) merging.deleteSync();
      for (int i = 0; i < 16; i++) {
        final part = File('$folder/$name.part$i');
        if (part.existsSync()) part.deleteSync();
      }
    } catch (_) {}
  }

  bool _isUserApkFile(String name) {
    final lower = name.trim().toLowerCase();
    return lower.endsWith('.apk') && _isAllowedFinishedFile(name);
  }

  void _deleteFinishedFileOnDisk(DownloadItem item) {
    final targetName = item.name.trim();
    if (!_isAllowedFinishedFile(targetName)) return;
    final lowerTarget = targetName.toLowerCase();

    final foldersToCheck = <String>{};
    void addFolder(String raw) {
      String clean = raw.trim();
      while (clean.length > 1 && clean.endsWith('/')) {
        clean = clean.substring(0, clean.length - 1);
      }
      if (clean.isEmpty) return;
      if (clean.toLowerCase().endsWith('/$lowerTarget')) {
        clean = clean.substring(0, clean.length - targetName.length - 1);
      }
      if (clean.isNotEmpty) foldersToCheck.add(clean);
    }

    if (item.savePath.isNotEmpty) {
      addFolder(item.savePath);
      if (item.savePath.trim().toLowerCase().endsWith('/$lowerTarget')) {
        final directFile = File(item.savePath.trim());
        if (directFile.existsSync()) {
          try {
            directFile.deleteSync();
          } catch (e) {
            debugPrint('[DownloadEngine] Failed deleting ${directFile.path}: $e');
          }
        }
      }
    }
    for (final p in allSearchPaths) {
      addFolder(p);
    }

    for (final folder in foldersToCheck) {
      final file = File('$folder/$targetName');
      if (file.existsSync()) {
        try {
          file.deleteSync();
        } catch (e) {
          debugPrint('[DownloadEngine] Failed deleting ${file.path}: $e');
        }
      }
      try {
        final dir = Directory(folder);
        if (dir.existsSync()) {
          for (final entity in dir.listSync(followLinks: false)) {
            if (entity is File) {
              final fName = entity.path.split('/').last;
              if (fName.toLowerCase() == lowerTarget) {
                try {
                  entity.deleteSync();
                } catch (e) {
                  debugPrint('[DownloadEngine] Failed deleting ${entity.path}: $e');
                }
              }
            }
          }
        }
      } catch (e) {
        debugPrint('[DownloadEngine] Dir scan failed for $folder: $e');
      }
      _cleanupTempFiles(folder, targetName);
    }
  }

  void deleteFinishedItems(List<DownloadItem> items, {required bool deleteActualFile}) {
    for (var item in items) {
      final lowerName = item.name.trim().toLowerCase();
      if (deleteActualFile && _isAllowedFinishedFile(item.name)) {
        _deleteFinishedFileOnDisk(item);
        WatchHistoryService().removeByFileName(item.name);
        OfflineCacheService.instance.removeThumbMapping(item.name);
      }
      downloads.removeWhere(
        (d) =>
            identical(d, item) ||
            (deleteActualFile &&
                d.status == 'finished' &&
                d.name.trim().toLowerCase() == lowerName),
      );
    }
    updateStorageInfo();
    notifyListeners();
  }

  void deleteItem(DownloadItem item) {
    _signalItemStop(item, cancel: true);
    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    if (item.status == 'finished' && _isUserApkFile(item.name)) {
      _deleteFinishedFileOnDisk(item);
      final lowerName = item.name.trim().toLowerCase();
      downloads.removeWhere(
        (d) =>
            identical(d, item) ||
            (d.status == 'finished' && d.name.trim().toLowerCase() == lowerName),
      );
    } else {
      _cleanupTempFiles(folder, item.name);
      downloads.remove(item);
    }
    if (!downloads.any((d) => d.status == 'downloading' || d.status == 'queued')) {
      _stopBackgroundService();
    }
    updateStorageInfo();
    notifyListeners();
  }

  void deleteSelected(List<DownloadItem> items) {
    for (var it in items) {
      _signalItemStop(it, cancel: true);
      final folder = it.savePath.isNotEmpty ? it.savePath : currentActivePath;
      if (it.status == 'finished' && _isUserApkFile(it.name)) {
        _deleteFinishedFileOnDisk(it);
        final lowerName = it.name.trim().toLowerCase();
        downloads.removeWhere(
          (d) =>
              identical(d, it) ||
              (d.status == 'finished' && d.name.trim().toLowerCase() == lowerName),
        );
      } else {
        _cleanupTempFiles(folder, it.name);
        downloads.remove(it);
      }
    }
    if (!downloads.any((d) => d.status == 'downloading' || d.status == 'queued')) {
      _stopBackgroundService();
    }
    updateStorageInfo();
    notifyListeners();
  }

  void removeAll(String currentTab) {
    final toRemove = downloads
        .where((d) =>
            (currentTab == 'Finished' && d.status == 'finished') ||
            (currentTab == 'Queue' && d.status != 'finished'))
        .toList();
    for (var it in toRemove) {
      _signalItemStop(it, cancel: true);
      final folder = it.savePath.isNotEmpty ? it.savePath : currentActivePath;
      _cleanupTempFiles(folder, it.name);
      downloads.remove(it);
    }
    if (!downloads.any((d) => d.status == 'downloading' || d.status == 'queued')) {
      _stopBackgroundService();
    }
    updateStorageInfo();
    notifyListeners();
  }

  Future<int> _probeItemContentLength(DownloadItem item) async {
    if (item.sizeBytes > 0) return item.sizeBytes;
    HttpClient? client;
    try {
      client = HttpClient()..connectionTimeout = const Duration(seconds: 4);
      final req = await client.headUrl(Uri.parse(item.url));
      if (_activeDeviceId.isNotEmpty) {
        req.headers.add('X-DP-Device-ID', _activeDeviceId);
      }
      final resp = await req.close().timeout(const Duration(seconds: 4));
      final headerThreads = _parseThreadsFromHeaders(resp.headers);
      if (headerThreads != null) {
        await _applyServerThreads(headerThreads);
      }
      final len = resp.contentLength > 0 ? resp.contentLength : 0;
      await resp.drain();
      client.close();
      if (len > 0) {
        item.sizeBytes = len;
      }
      return len;
    } catch (_) {
      try {
        client?.close();
      } catch (_) {}
      return item.sizeBytes;
    }
  }

  bool _isOutOfSpaceError(Object e) {
    final msg = e.toString().toLowerCase();
    return msg.contains('no space left') ||
        msg.contains('enospc') ||
        msg.contains('errno = 28') ||
        msg.contains('not enough space') ||
        msg.contains('disk full');
  }

  Future<void> _startWorker() async {
    isDownloading = true;
    await _setKeepScreenOn(true);
    await _startBackgroundService();

    try {
      while (true) {
        final queued = downloads.where((d) => d.status == 'queued').toList();
        if (queued.isEmpty) break;

        final item = queued.first;
        final prevRun = _activeItemRuns[item];
        if (prevRun != null) {
          await prevRun;
        }
        if (item.status != 'queued' || item.isCanceled || item.isPaused) {
          continue;
        }

        final int myRunGen = ++item._runGen;
        item.status = 'downloading';
        item.isPaused = false;
        item.isCanceled = false;

        // Refresh live free space on both Internal and SD Card before each file
        await updateStorageInfo();
        final int neededBytes = await _probeItemContentLength(item);

        if (item.savePath.isEmpty) item.savePath = currentActivePath;

        // Do not trigger false storage auto-switch if this file already has a partial .tmp allocated
        int extraNeededBytes = neededBytes;
        if (neededBytes > 0 && item.savePath.isNotEmpty) {
          final cp = _loadResumeCheckpoint(
            item.savePath,
            item.name,
            neededBytes,
            _shouldScrambleItem(item),
          );
          if (cp != null) {
            if (cp['mode'] == 'multipart') {
              extraNeededBytes = 0;
            } else if (cp['mode'] == 'single') {
              final int nextOffset = (cp['next'] as int?) ?? 0;
              extraNeededBytes = (neededBytes - nextOffset).clamp(0, neededBytes);
            }
          }
        }

        if (isSdAvailable && extraNeededBytes > 0) {
          if (storageTarget == 'internal' &&
              extraNeededBytes > usableInternalFreeBytes &&
              extraNeededBytes <= usableSdFreeBytes) {
            autoSwitchBannerMessage =
                '🔄 ဖုန်း Storage ပြည့်သွားသဖြင့် SD Card ထဲသို့ အလိုအလျောက် ပြောင်းဒေါင်းနေပါသည်';
            await setStorageTarget('sdcard', isAutoSwitch: true);
            item.savePath = currentActivePath;
          } else if (storageTarget == 'sdcard' &&
              extraNeededBytes > usableSdFreeBytes &&
              extraNeededBytes <= usableInternalFreeBytes) {
            autoSwitchBannerMessage =
                '🔄 SD Card ပြည့်သွားသဖြင့် ဖုန်း Storage ထဲသို့ အလိုအလျောက် ပြောင်းဒေါင်းနေပါသည်';
            await setStorageTarget('internal', isAutoSwitch: true);
            item.savePath = currentActivePath;
          }
        }

        if (item.isPaused || item.isCanceled || item._runGen != myRunGen) {
          continue;
        }

        _startBackgroundService(
          title: item.name,
          desc: 'ဒေါင်းလုဒ်ဆွဲနေသည် (${queued.length} ဖိုင်ကျန်)...',
        );

        notifyListeners();

        bool retriedOnAlternateStorage = false;
        while (true) {
          try {
            await _ensureDownloadDirectory(item.savePath);
            final runFuture = _downloadSmartEngine(item, myRunGen);
            _activeItemRuns[item] = runFuture;
            final bool completed;
            try {
              completed = await runFuture;
            } finally {
              if (identical(_activeItemRuns[item], runFuture)) {
                _activeItemRuns.remove(item);
              }
            }
            if (completed && item._runGen == myRunGen && !item.isPaused && !item.isCanceled) {
              item.status = 'finished';
              item.progress = 1.0;
              item.speed = 'COMPLETE ✅';
              await updateStorageInfo();
            }
            break;
          } catch (e) {
            if (item.isPaused || item.isCanceled || item._runGen != myRunGen) break;

            // If current drive ran out of space mid-download and the other drive has space,
            // clean up partial temp file and automatically continue on the other drive.
            if (!retriedOnAlternateStorage && isSdAvailable && _isOutOfSpaceError(e)) {
              _cleanupTempFiles(item.savePath, item.name);
              await updateStorageInfo();
              final String altTarget = (storageTarget == 'internal') ? 'sdcard' : 'internal';
              final int altUsable = (altTarget == 'sdcard') ? usableSdFreeBytes : usableInternalFreeBytes;
              final bool altFits = (neededBytes > 0)
                  ? (neededBytes <= altUsable)
                  : (altUsable > 512 * 1024 * 1024);
              if (altFits) {
                retriedOnAlternateStorage = true;
                autoSwitchBannerMessage = (altTarget == 'sdcard')
                    ? '🔄 ဖုန်း Storage ပြည့်သွားသဖြင့် SD Card ထဲသို့ အလိုအလျောက် ပြောင်းဒေါင်းနေပါသည်'
                    : '🔄 SD Card ပြည့်သွားသဖြင့် ဖုန်း Storage ထဲသို့ အလိုအလျောက် ပြောင်းဒေါင်းနေပါသည်';
                await setStorageTarget(altTarget, isAutoSwitch: true);
                item.savePath = currentActivePath;
                item.progress = 0.0;
                item.speed = '0.0 MB/s';
                notifyListeners();
                continue;
              }
            }

            item.status = 'error';
            String errorMsg = e.toString().split('\n').first;
            if (_isOutOfSpaceError(e)) {
              item.speed = "Storage နေရာမလောက်ပါ!";
            } else if (errorMsg.contains('Permission')) {
              item.speed = "Storage Permission မရှိပါ!";
            } else if (errorMsg.contains('SocketException') || errorMsg.contains('HttpException')) {
              item.speed = "Network / Server ပြဿနာ";
            } else {
              item.speed = "Error: $errorMsg";
            }
            break;
          }
        }
        notifyListeners();
      }
    } finally {
      isDownloading = false;
      await _setKeepScreenOn(false);
      await _stopBackgroundService();
      notifyListeners();
    }

    if (!downloads.any((d) => d.status != 'finished')) {
      activeTab.value = 'Finished';
      onAllDownloadsFinished?.call();
    }
  }

  Future<bool> _downloadSmartEngine(DownloadItem item, int myRunGen) async {
    await _ensureDeviceKeyReady();
    final int configuredThreads = await _refreshDownloadThreadsFromServer(item.url);
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    int totalBytes = item.sizeBytes;
    final bool isApk = item.name.toLowerCase().endsWith('.apk');
    bool canMultiThread = !isApk && totalBytes >= 5 * 1024 * 1024;

    if (totalBytes <= 0) {
      try {
        final probeReq = await client.headUrl(Uri.parse(item.url));
        if (_activeDeviceId.isNotEmpty) {
          probeReq.headers.add('X-DP-Device-ID', _activeDeviceId);
        }
        final probeResp = await probeReq.close().timeout(const Duration(seconds: 5));
        final headerThreads = _parseThreadsFromHeaders(probeResp.headers);
        if (headerThreads != null) {
          await _applyServerThreads(headerThreads);
        }
        if (probeResp.headers.value('accept-ranges') == 'bytes') {
          canMultiThread = !isApk;
        }
        totalBytes = probeResp.contentLength > 0 ? probeResp.contentLength : 0;
        await probeResp.drain();
      } catch (_) {}
    }

    if (item.isPaused || item.isCanceled || item._runGen != myRunGen) {
      client.close();
      return false;
    }

    if (totalBytes >= 5 * 1024 * 1024 && !isApk) {
      canMultiThread = true;
    }

    final int threadsToUse = _clampThreads(
      activeDownloadThreads > 0 ? activeDownloadThreads : configuredThreads,
    );

    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    final bool useScramble = _shouldScrambleItem(item);
    final Map<String, dynamic>? resumeCheckpoint = _loadResumeCheckpoint(
      folder,
      item.name,
      totalBytes,
      useScramble,
    );

    try {
      if (resumeCheckpoint != null) {
        if (resumeCheckpoint['mode'] == 'multipart' && !isApk && totalBytes > 0) {
          return await _downloadMultiPartDynamic(
            item,
            totalBytes,
            threadsToUse,
            myRunGen,
            resumeCheckpoint: resumeCheckpoint,
          );
        }
        if (resumeCheckpoint['mode'] == 'single') {
          return await _downloadSingleStream(
            item,
            client,
            totalBytes,
            myRunGen,
            resumeCheckpoint: resumeCheckpoint,
          );
        }
      }

      if (!canMultiThread || totalBytes < 5 * 1024 * 1024 || isApk || threadsToUse <= 1) {
        return await _downloadSingleStream(item, client, totalBytes, myRunGen);
      } else {
        return await _downloadMultiPartDynamic(item, totalBytes, threadsToUse, myRunGen);
      }
    } finally {
      client.close();
    }
  }

  /// Computes an adaptive per-thread write buffer (1 MB–4 MB, 256 KB steps)
  /// capped by a ~32 MB filling-buffer RAM budget to cut random disk seeks
  /// without risking OOM on lower-RAM customer phones.
  int _computeAdaptiveWriteBuffer(int threads) {
    const int totalFillBudget = 32 * 1024 * 1024; // 32 MB across active fill buffers
    const int minPerThread = 1 * 1024 * 1024;     // 1 MB floor
    const int maxPerThread = 4 * 1024 * 1024;     // 4 MB cap
    const int alignStep = 256 * 1024;             // 256 KB alignment

    int raw = totalFillBudget ~/ (threads > 0 ? threads : 1);
    if (raw < minPerThread) raw = minPerThread;
    if (raw > maxPerThread) raw = maxPerThread;
    return (raw ~/ alignStep) * alignStep;
  }

  /// Downloads the file using server-configured parallel Range streams (1T–16T)
  /// with adaptive 1–4 MB buffered writes, 64 KB aligned part boundaries,
  /// serialized async disk IO, and exact per-part `.resume.json` checkpointing
  /// so Pause/Resume and Wi-Fi reconnects continue from the exact committed byte.
  Future<bool> _downloadMultiPartDynamic(
    DownloadItem item,
    int totalBytes,
    int configuredThreads,
    int myRunGen, {
    Map<String, dynamic>? resumeCheckpoint,
  }) async {
    const int maxPendingFlushBytes = 8 * 1024 * 1024; // 8 MB in-flight IO backpressure cap
    const int partAlign = 64 * 1024;                  // 64 KB boundary alignment for flash/SD writes
    const int maxRetriesPerPart = 3;

    item.sizeBytes = totalBytes;
    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    final tempFile = File('$folder/${item.name}.tmp');
    final finalFile = File('$folder/${item.name}');
    final bool useScramble = _shouldScrambleItem(item);

    final bool isResuming = resumeCheckpoint != null &&
        resumeCheckpoint['mode'] == 'multipart' &&
        resumeCheckpoint['parts'] is List &&
        tempFile.existsSync() &&
        tempFile.lengthSync() == totalBytes;

    final List<Map<String, int>> parts = [];
    if (isResuming) {
      for (final p in (resumeCheckpoint['parts'] as List)) {
        final mp = p as Map<String, int>;
        parts.add({
          'start': mp['start']!,
          'end': mp['end']!,
          'next': mp['next']!,
        });
      }
    } else {
      final int threads = _clampThreads(configuredThreads);
      _deleteResumeMeta(folder, item.name);
      if (tempFile.existsSync()) {
        try {
          tempFile.deleteSync();
        } catch (_) {}
      }
      int partSize = (totalBytes + threads - 1) ~/ threads;
      if (totalBytes >= threads * 1024 * 1024) {
        partSize = ((partSize + partAlign - 1) ~/ partAlign) * partAlign;
      }
      for (int i = 0; i < threads; i++) {
        final int start = i * partSize;
        if (start >= totalBytes) break;
        final int end = ((i + 1) * partSize - 1 < totalBytes)
            ? ((i + 1) * partSize - 1)
            : (totalBytes - 1);
        parts.add({'start': start, 'end': end, 'next': start});
      }
    }

    final int activePartCount = parts.length;
    final int pendingPartCount = parts.where((p) => p['next']! <= p['end']!).length;
    final int displayThreads = pendingPartCount > 0 ? pendingPartCount : activePartCount;
    final int writeBufLimit = _computeAdaptiveWriteBuffer(displayThreads);

    // Open without truncating on resume (in dart:io, FileMode.append uses O_RDWR|O_CREAT
    // without O_APPEND so setPosition writes strictly at the requested byte offset).
    final raf = await tempFile.open(mode: isResuming ? FileMode.append : FileMode.write);
    if (!isResuming) {
      try {
        raf.truncateSync(totalBytes);
      } catch (_) {}
    } else if (raf.lengthSync() != totalBytes) {
      try {
        raf.closeSync();
      } catch (_) {}
      _deleteResumeMeta(folder, item.name);
      throw HttpException('Temp file size mismatch during resume');
    }

    // Track ONLY offsets durably written to raf so checkpoints never skip unwritten bytes.
    final List<int> committedNext = parts.map((p) => p['next']!).toList();

    int computeCommittedTotal() {
      int sum = 0;
      for (int i = 0; i < parts.length; i++) {
        final int st = parts[i]['start']!;
        final int en = parts[i]['end']!;
        final int done = (committedNext[i] - st).clamp(0, en - st + 1);
        sum += done;
      }
      return sum;
    }

    void persistCheckpointNow() {
      if (item.isCanceled) return;
      final savedParts = <Map<String, int>>[];
      for (int i = 0; i < parts.length; i++) {
        savedParts.add({
          'start': parts[i]['start']!,
          'end': parts[i]['end']!,
          'next': committedNext[i],
        });
      }
      _saveResumeCheckpoint(folder, item.name, {
        'version': 1,
        'mode': 'multipart',
        'totalBytes': totalBytes,
        'scramble': useScramble,
        'parts': savedParts,
      });
    }

    // Persist initial / verified checkpoint immediately so even an instant pause is resumable.
    persistCheckpointNow();

    int totalDownloaded = computeCommittedTotal();
    int lastDownloaded = totalDownloaded;
    double smoothSpeedBps = 0.0;
    int lastTime = DateTime.now().millisecondsSinceEpoch;
    int lastCheckpointMs = lastTime;

    item.progress = (totalDownloaded / totalBytes).clamp(0.0, 0.99);
    notifyListeners();

    Object? workerError;
    bool aborted = false;

    bool isStopRequested() =>
        item.isPaused || item.isCanceled || item._runGen != myRunGen || aborted;

    // Serialized async disk writer so network reads overlap with OS IO without interleaving seeks.
    Future<void> writeChain = Future<void>.value();
    final List<Future<void>> activeFlushes = [];
    int pendingFlushBytes = 0;
    int lastRafOffset = -1;

    Future<void> enqueueWrite(int partIdx, int offset, Uint8List bytes) {
      if (bytes.isEmpty || aborted || item.isCanceled) return Future<void>.value();
      final int len = bytes.length;
      final List<int> toWrite = _scrambleChunkIfNeeded(bytes, offset, useScramble);
      pendingFlushBytes += len;
      final prev = writeChain;
      final completer = Completer<void>();
      writeChain = completer.future;
      activeFlushes.add(completer.future);

      () async {
        try {
          await prev;
          if (!aborted && !item.isCanceled) {
            if (lastRafOffset != offset) {
              await raf.setPosition(offset);
            }
            await raf.writeFrom(toWrite);
            lastRafOffset = offset + len;
            if (offset + len > committedNext[partIdx]) {
              committedNext[partIdx] = offset + len;
            }
          }
        } catch (e) {
          if (!aborted) {
            workerError ??= e;
            aborted = true;
          }
        } finally {
          pendingFlushBytes -= len;
          if (pendingFlushBytes < 0) pendingFlushBytes = 0;
          activeFlushes.remove(completer.future);
          if (!completer.isCompleted) {
            completer.complete();
          }
        }
      }();

      return completer.future;
    }

    final pClient = HttpClient()
      ..maxConnectionsPerHost = displayThreads + 4
      ..connectionTimeout = const Duration(seconds: 6)
      ..idleTimeout = const Duration(seconds: 20);

    void abortHttp() {
      try {
        pClient.close(force: true);
      } catch (_) {}
    }
    item._abortActiveHttp = abortHttp;

    Future<void> runPart(int partIdx) async {
      final int partStart = parts[partIdx]['start']!;
      final int partEnd = parts[partIdx]['end']!;
      int bufStartPos = parts[partIdx]['next']!;
      int attempt = 0;
      Future<void>? lastPartFlush;

      while (!isStopRequested() && bufStartPos <= partEnd) {
        final writeBuf = BytesBuilder(copy: false);
        Future<void>? flushWriteBuf() {
          if (writeBuf.isEmpty || aborted || item.isCanceled) return lastPartFlush;
          final Uint8List bytes = writeBuf.takeBytes();
          final int writeOffset = bufStartPos;
          bufStartPos += bytes.length;
          lastPartFlush = enqueueWrite(partIdx, writeOffset, bytes);
          return lastPartFlush;
        }

        try {
          final req = await pClient.getUrl(Uri.parse(item.url));
          req.headers.add(HttpHeaders.rangeHeader, 'bytes=$bufStartPos-$partEnd');
          req.headers.add('X-Threads', '$displayThreads');
          req.headers.add('Connection', 'keep-alive');
          if (_activeDeviceId.isNotEmpty) {
            req.headers.add('X-DP-Device-ID', _activeDeviceId);
          }
          final resp = await req.close().timeout(const Duration(seconds: 10));

          final headerThreads = _parseThreadsFromHeaders(resp.headers);
          if (headerThreads != null && headerThreads != activeDownloadThreads) {
            unawaited(_applyServerThreads(headerThreads));
          }

          final bool okStatus = resp.statusCode == HttpStatus.partialContent ||
              (bufStartPos == 0 && resp.statusCode == HttpStatus.ok);
          if (!okStatus) {
            await resp.drain();
            throw HttpException('Part $bufStartPos-$partEnd failed: ${resp.statusCode}');
          }
          if (resp.statusCode == HttpStatus.partialContent) {
            final crStart = _parseContentRangeStart(resp.headers.value('content-range'));
            if (crStart != null && crStart != bufStartPos) {
              await resp.drain();
              throw HttpException('Part range mismatch: expected $bufStartPos got $crStart');
            }
          }

          final int expectedRemaining = partEnd - bufStartPos + 1;
          int receivedInAttempt = 0;

          await for (var data in resp) {
            if (isStopRequested()) break;
            List<int> slice = data;
            final int left = expectedRemaining - receivedInAttempt;
            if (left <= 0) break;
            if (slice.length > left) {
              slice = slice.sublist(0, left);
            }
            writeBuf.add(slice);
            receivedInAttempt += slice.length;
            totalDownloaded += slice.length;

            if (writeBuf.length >= writeBufLimit) {
              while (!isStopRequested() &&
                  pendingFlushBytes >= maxPendingFlushBytes &&
                  activeFlushes.isNotEmpty) {
                await activeFlushes.first;
              }
              if (isStopRequested()) break;
              flushWriteBuf();
            }
          }

          // On Pause (not Cancel / disk error), flush already-downloaded buffer so zero MB is lost!
          if (!item.isCanceled && !aborted && writeBuf.isNotEmpty) {
            flushWriteBuf();
          }
          final pendingFlush = lastPartFlush;
          if (pendingFlush != null) {
            await pendingFlush;
          }

          if (bufStartPos > partEnd) {
            return;
          }
          if (isStopRequested()) {
            return;
          }

          // Stream closed early before reaching partEnd: retry from exact bufStartPos
          attempt++;
          if (attempt > maxRetriesPerPart) {
            throw HttpException('Part $partStart-$partEnd incomplete at $bufStartPos');
          }
          await Future.delayed(Duration(milliseconds: 250 * attempt));
        } catch (e) {
          if (!item.isCanceled && !aborted && writeBuf.isNotEmpty) {
            flushWriteBuf();
          }
          final pendingFlush = lastPartFlush;
          if (pendingFlush != null) {
            await pendingFlush;
          }
          if (isStopRequested()) return;
          attempt++;
          if (attempt > maxRetriesPerPart) {
            workerError ??= e;
            aborted = true;
            return;
          }
          await Future.delayed(Duration(milliseconds: 300 * attempt));
        }
      }
    }

    final timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (isStopRequested()) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final dt = (now - lastTime) / 1000.0;
      if (dt > 0) {
        final instantBps = (totalDownloaded - lastDownloaded) / dt;
        if (smoothSpeedBps <= 0) {
          smoothSpeedBps = instantBps;
        } else {
          smoothSpeedBps = smoothSpeedBps * 0.45 + instantBps * 0.55;
        }
        final speedMb = smoothSpeedBps / (1024 * 1024);

        item.speed = "${speedMb.toStringAsFixed(1)} MB/s (${displayThreads}T)";
        item.progress = (totalDownloaded / totalBytes).clamp(0.0, 0.99);

        if (smoothSpeedBps > 0) {
          final remSec = ((totalBytes - totalDownloaded) / smoothSpeedBps).round();
          item.eta = "${remSec ~/ 60}:${(remSec % 60).toString().padLeft(2, '0')}";
        }
        lastDownloaded = totalDownloaded;
        lastTime = now;

        if (now - lastCheckpointMs >= 2000) {
          lastCheckpointMs = now;
          persistCheckpointNow();
        }
        notifyListeners();
      }
    });

    try {
      await Future.wait(
        List.generate(parts.length, (i) => runPart(i)),
      );
    } finally {
      timer.cancel();
      if (item._abortActiveHttp == abortHttp) {
        item._abortActiveHttp = null;
      }
      try {
        pClient.close(force: true);
      } catch (_) {}
      await writeChain;
      if (!item.isCanceled) {
        try {
          await raf.flush();
        } catch (_) {}
      }
      try {
        raf.closeSync();
      } catch (_) {}
    }

    if (item.isCanceled) {
      _cleanupTempFiles(folder, item.name);
      return false;
    }

    final int finalCommittedBytes = computeCommittedTotal();
    final bool allPartsDone = List.generate(
      parts.length,
      (i) => committedNext[i] > parts[i]['end']!,
    ).every((done) => done);

    if (item.isPaused || item._runGen != myRunGen) {
      item.progress = (finalCommittedBytes / totalBytes).clamp(0.0, 0.99);
      persistCheckpointNow();
      return false;
    }

    if (workerError != null || !allPartsDone) {
      item.progress = (finalCommittedBytes / totalBytes).clamp(0.0, 0.99);
      persistCheckpointNow();
      throw workerError ?? HttpException('Download incomplete at $finalCommittedBytes / $totalBytes');
    }

    if (!tempFile.existsSync() || tempFile.lengthSync() != totalBytes) {
      _cleanupTempFiles(folder, item.name);
      throw HttpException('Downloaded file size verification failed');
    }

    if (finalFile.existsSync()) {
      try {
        finalFile.deleteSync();
      } catch (_) {}
    }
    await tempFile.rename(finalFile.path);
    _deleteResumeMeta(folder, item.name);
    return true;
  }

  Future<bool> _downloadSingleStream(
    DownloadItem item,
    HttpClient client,
    int totalBytes,
    int myRunGen, {
    Map<String, dynamic>? resumeCheckpoint,
  }) async {
    const int singleBufLimit = 4 * 1024 * 1024; // 4 MB sequential write buffer for 1T
    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    final tempFile = File('$folder/${item.name}.tmp');
    final finalFile = File('$folder/${item.name}');
    final bool useScramble = _shouldScrambleItem(item);

    int resumeFrom = 0;
    bool isResuming = false;
    if (resumeCheckpoint != null &&
        resumeCheckpoint['mode'] == 'single' &&
        tempFile.existsSync()) {
      final int savedNext = (resumeCheckpoint['next'] as int?) ?? 0;
      if (savedNext > 0 && savedNext <= tempFile.lengthSync()) {
        resumeFrom = savedNext;
        isResuming = true;
      }
    }

    if (totalBytes > 0 && isResuming && resumeFrom >= totalBytes) {
      if (finalFile.existsSync()) finalFile.deleteSync();
      await tempFile.rename(finalFile.path);
      _deleteResumeMeta(folder, item.name);
      return true;
    }

    void abortHttp() {
      try {
        client.close(force: true);
      } catch (_) {}
    }
    item._abortActiveHttp = abortHttp;

    bool stopped() => item.isPaused || item.isCanceled || item._runGen != myRunGen;

    HttpClientResponse resp;
    try {
      final req = await client.getUrl(Uri.parse(item.url));
      if (resumeFrom > 0) {
        req.headers.add(HttpHeaders.rangeHeader, 'bytes=$resumeFrom-');
      }
      req.headers.add('X-Threads', '1');
      if (_activeDeviceId.isNotEmpty) {
        req.headers.add('X-DP-Device-ID', _activeDeviceId);
      }
      resp = await req.close().timeout(const Duration(seconds: 10));
    } catch (e) {
      if (item._abortActiveHttp == abortHttp) {
        item._abortActiveHttp = null;
      }
      if (stopped()) return false;
      rethrow;
    }

    final headerThreads = _parseThreadsFromHeaders(resp.headers);
    if (headerThreads != null && headerThreads != activeDownloadThreads) {
      unawaited(_applyServerThreads(headerThreads));
    }

    if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable &&
        totalBytes > 0 &&
        resumeFrom >= totalBytes) {
      await resp.drain();
      if (item._abortActiveHttp == abortHttp) item._abortActiveHttp = null;
      if (finalFile.existsSync()) finalFile.deleteSync();
      await tempFile.rename(finalFile.path);
      _deleteResumeMeta(folder, item.name);
      return true;
    }

    if (resp.statusCode != HttpStatus.ok && resp.statusCode != HttpStatus.partialContent) {
      if (item._abortActiveHttp == abortHttp) item._abortActiveHttp = null;
      throw HttpException('Failed: ${resp.statusCode}');
    }

    // If server ignored Range and responded 200 OK, safely restart from byte 0 instead of appending.
    bool truncateToZero = false;
    if (resumeFrom > 0) {
      if (resp.statusCode == HttpStatus.ok) {
        resumeFrom = 0;
        isResuming = false;
        truncateToZero = true;
      } else {
        final crStart = _parseContentRangeStart(resp.headers.value('content-range'));
        if (crStart != null && crStart != resumeFrom) {
          _deleteResumeMeta(folder, item.name);
          await resp.drain();
          if (item._abortActiveHttp == abortHttp) item._abortActiveHttp = null;
          throw HttpException('Single-stream Content-Range mismatch: expected $resumeFrom got $crStart');
        }
      }
    }

    final int contentLenFromResp = resp.contentLength > 0 ? resp.contentLength : 0;
    final int totalLen = (totalBytes > 0)
        ? totalBytes
        : (resp.statusCode == HttpStatus.partialContent && contentLenFromResp > 0
            ? (resumeFrom + contentLenFromResp)
            : contentLenFromResp);
    item.sizeBytes = totalLen;

    if (!isResuming) {
      _deleteResumeMeta(folder, item.name);
    }

    final raf = await tempFile.open(mode: isResuming ? FileMode.append : FileMode.write);
    if (truncateToZero) {
      await raf.truncate(0);
      await raf.setPosition(0);
    } else if (isResuming) {
      if (raf.lengthSync() != resumeFrom) {
        await raf.truncate(resumeFrom);
      }
      await raf.setPosition(resumeFrom);
    }

    final writeBuf = BytesBuilder(copy: false);
    int bufStartOffset = resumeFrom;
    int committedOffset = resumeFrom;
    int downloaded = resumeFrom;
    int lastDownloaded = resumeFrom;
    double smoothSpeedBps = 0.0;
    int lastTime = DateTime.now().millisecondsSinceEpoch;
    int lastCheckpointMs = lastTime;

    void persistSingleCheckpoint() {
      if (item.isCanceled) return;
      _saveResumeCheckpoint(folder, item.name, {
        'version': 1,
        'mode': 'single',
        'totalBytes': totalLen,
        'scramble': useScramble,
        'next': committedOffset,
      });
    }

    if (totalLen > 0 && resumeFrom > 0) {
      item.progress = (resumeFrom / totalLen).clamp(0.0, 0.99);
    }
    persistSingleCheckpoint();
    notifyListeners();

    final timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (stopped()) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      final dt = (now - lastTime) / 1000.0;
      if (dt > 0) {
        final instantBps = (downloaded - lastDownloaded) / dt;
        if (smoothSpeedBps <= 0) {
          smoothSpeedBps = instantBps;
        } else {
          smoothSpeedBps = smoothSpeedBps * 0.45 + instantBps * 0.55;
        }
        final speedMb = smoothSpeedBps / (1024 * 1024);
        item.speed = "${speedMb.toStringAsFixed(1)} MB/s (1T)";
        if (totalLen > 0) {
          item.progress = (downloaded / totalLen).clamp(0.0, 0.99);
          if (smoothSpeedBps > 0) {
            final remSec = ((totalLen - downloaded) / smoothSpeedBps).round();
            item.eta = "${remSec ~/ 60}:${(remSec % 60).toString().padLeft(2, '0')}";
          }
        }
        lastDownloaded = downloaded;
        lastTime = now;
        if (now - lastCheckpointMs >= 2000) {
          lastCheckpointMs = now;
          persistSingleCheckpoint();
        }
        notifyListeners();
      }
    });

    Object? streamError;
    try {
      await for (var chunk in resp) {
        if (stopped()) break;
        writeBuf.add(chunk);
        downloaded += chunk.length;
        if (writeBuf.length >= singleBufLimit) {
          final bytes = writeBuf.takeBytes();
          final toWrite = _scrambleChunkIfNeeded(bytes, bufStartOffset, useScramble);
          await raf.writeFrom(toWrite);
          bufStartOffset += bytes.length;
          committedOffset = bufStartOffset;
        }
      }
    } catch (e) {
      if (!stopped()) {
        streamError = e;
      }
    } finally {
      timer.cancel();
      if (item._abortActiveHttp == abortHttp) {
        item._abortActiveHttp = null;
      }
      if (!item.isCanceled && writeBuf.isNotEmpty) {
        try {
          final bytes = writeBuf.takeBytes();
          final toWrite = _scrambleChunkIfNeeded(bytes, bufStartOffset, useScramble);
          await raf.writeFrom(toWrite);
          bufStartOffset += bytes.length;
          committedOffset = bufStartOffset;
        } catch (e) {
          streamError ??= e;
        }
      }
      if (!item.isCanceled) {
        try {
          await raf.flush();
        } catch (_) {}
      }
      try {
        raf.closeSync();
      } catch (_) {}
    }

    if (item.isCanceled) {
      _cleanupTempFiles(folder, item.name);
      return false;
    }

    if (stopped()) {
      if (totalLen > 0) {
        item.progress = (committedOffset / totalLen).clamp(0.0, 0.99);
      }
      persistSingleCheckpoint();
      return false;
    }

    if (streamError != null) {
      if (totalLen > 0) {
        item.progress = (committedOffset / totalLen).clamp(0.0, 0.99);
      }
      persistSingleCheckpoint();
      throw streamError;
    }

    if (totalLen > 0 && committedOffset < totalLen) {
      item.progress = (committedOffset / totalLen).clamp(0.0, 0.99);
      persistSingleCheckpoint();
      throw HttpException('Single-stream incomplete at $committedOffset / $totalLen');
    }

    if (finalFile.existsSync()) finalFile.deleteSync();
    await tempFile.rename(finalFile.path);
    _deleteResumeMeta(folder, item.name);
    return true;
  }
}
