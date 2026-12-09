import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dp_stream_proxy.dart';
import 'watch_history_service.dart';
import 'offline_cache_service.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
    updateStorageInfo();
  }

  static const String internalDownloadPath = '/storage/emulated/0/Download/DataPlus';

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
  static const String legacyInternalDownloadPath = '/storage/emulated/0/Download/.Dataplus';
  static const Set<String> _allowedFinishedExtensions = {
    '.mp4', '.mkv', '.avi', '.mov', '.webm', '.flv', '.ts',
    '.wmv', '.m4v', '.3gp', '.mpg', '.mpeg', '.mp3', '.m4a', '.apk',
  };
  static const int minThreads24G = 3; // ဖုန်း ၁ လုံးထက်ပို၍ ပြိုင်တူဒေါင်းချိန် Thread 3 ခု
  static const int maxThreads5G = 8;  // ဖုန်း ၁ လုံးတည်း ဒေါင်းချိန် Thread 8 ခု

  // 🔒 4KB Header XOR Scrambling bound to the phone's device_id
  static const int _scrambleHeaderSize = 4096;
  String _activeDeviceId = '';
  Uint8List? _activeDeviceKeyBytes;

  String sdDownloadPath = '';
  String storageTarget = 'internal';

  final List<DownloadItem> downloads = [];
  final List<DuplicateItem> duplicateQueue = [];
  bool isDownloading = false;

  bool get hasDuplicates => duplicateQueue.isNotEmpty;

  final ValueNotifier<String> activeTab = ValueNotifier<String>('Queue');
  VoidCallback? onAllDownloadsFinished;

  int freeStorageBytes = 0;
  int totalStorageBytes = 0;

  bool isSdAvailable = false;
  int freeSdBytes = 0;
  int totalSdBytes = 0;

  String get currentActivePath {
    if (storageTarget == 'sdcard' && isSdAvailable && sdDownloadPath.isNotEmpty) {
      return '$sdDownloadPath/Download/DataPlus';
    }
    return internalDownloadPath;
  }

  List<String> get allSearchPaths {
    final paths = <String>[
      internalDownloadPath,
      legacyInternalDownloadPath,
    ];
    if (isSdAvailable && sdDownloadPath.isNotEmpty) {
      paths.add('$sdDownloadPath/Download/DataPlus');
      paths.add('$sdDownloadPath/Download/.Dataplus');
    }
    return paths;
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

  Future<void> _ensureDownloadDirectory(String path) async {
    final dir = Directory(path);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    // DataPlus ဖိုဒါ (Internal / SD) ထဲတွင် အရင်ဗားရှင်းမှ ကျန်ခဲ့သော .nomedia ရှိပါက ဖျက်ပေးမည်
    if (path.endsWith('/DataPlus')) {
      final noMedia = File('${dir.path}/.nomedia');
      if (await noMedia.exists()) {
        try {
          await noMedia.delete();
        } catch (_) {}
      }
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
        if (isSdAvailable && sdDownloadPath.isNotEmpty) {
          final sdDataPlus = Directory('$sdDownloadPath/Download/DataPlus');
          if (await sdDataPlus.exists()) {
            final sdNoMedia = File('${sdDataPlus.path}/.nomedia');
            if (await sdNoMedia.exists()) {
              try {
                await sdNoMedia.delete();
              } catch (_) {}
            }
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
    }
    if (hasNew) notifyListeners();
  }

  Future<void> setStorageTarget(String target) async {
    if (target == 'sdcard' && !isSdAvailable) return;
    storageTarget = target;

    await _ensureDownloadDirectory(currentActivePath);

    for (var item in downloads) {
      if (item.status == 'queued' || item.status == 'paused') {
        item.savePath = currentActivePath;
      }
    }
    notifyListeners();
  }

  int get totalQueuedBytes {
    return downloads
        .where((d) => d.status != 'finished')
        .fold(0, (sum, item) => sum + item.sizeBytes);
  }

  bool get isStorageLow {
    final activeFree = (storageTarget == 'sdcard' && isSdAvailable) ? freeSdBytes : freeStorageBytes;
    return totalQueuedBytes > activeFree && totalQueuedBytes > 0;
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
          item.isPaused = true;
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
        item.isPaused = true;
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

  void togglePauseResume(DownloadItem item) {
    if (item.status == 'downloading') {
      item.isPaused = true;
      item.status = 'paused';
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
      final merging = File('$folder/$name.merging');
      if (merging.existsSync()) merging.deleteSync();
      for (int i = 0; i < 16; i++) {
        final part = File('$folder/$name.part$i');
        if (part.existsSync()) part.deleteSync();
      }
    } catch (_) {}
  }

  void deleteFinishedItems(List<DownloadItem> items, {required bool deleteActualFile}) {
    for (var item in items) {
      if (deleteActualFile && _isAllowedFinishedFile(item.name)) {
        final foldersToCheck = <String>{
          if (item.savePath.isNotEmpty) item.savePath,
          ...allSearchPaths,
        };
        for (final folder in foldersToCheck) {
          final file = File('$folder/${item.name}');
          if (file.existsSync()) {
            try {
              file.deleteSync();
            } catch (_) {}
          }
          _cleanupTempFiles(folder, item.name);
        }
        WatchHistoryService().removeByFileName(item.name);
        OfflineCacheService.instance.removeThumbMapping(item.name);
      }
      downloads.remove(item);
    }
    updateStorageInfo();
    notifyListeners();
  }

  void deleteItem(DownloadItem item) {
    item.isCanceled = true;
    item.isPaused = true;
    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    _cleanupTempFiles(folder, item.name);
    downloads.remove(item);
    if (!downloads.any((d) => d.status == 'downloading' || d.status == 'queued')) {
      _stopBackgroundService();
    }
    updateStorageInfo();
    notifyListeners();
  }

  void deleteSelected(List<DownloadItem> items) {
    for (var it in items) {
      it.isCanceled = true;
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

  void removeAll(String currentTab) {
    final toRemove = downloads
        .where((d) =>
            (currentTab == 'Finished' && d.status == 'finished') ||
            (currentTab == 'Queue' && d.status != 'finished'))
        .toList();
    for (var it in toRemove) {
      it.isCanceled = true;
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

  Future<void> _startWorker() async {
    isDownloading = true;
    await _setKeepScreenOn(true);
    await _startBackgroundService();

    try {
      while (true) {
        final queued = downloads.where((d) => d.status == 'queued').toList();
        if (queued.isEmpty) break;

        final item = queued.first;
        item.status = 'downloading';
        item.isPaused = false;
        item.isCanceled = false;
        if (item.savePath.isEmpty) item.savePath = currentActivePath;

        _startBackgroundService(
          title: item.name,
          desc: 'ဒေါင်းလုဒ်ဆွဲနေသည် (${queued.length} ဖိုင်ကျန်)...',
        );

        notifyListeners();

        try {
          await _ensureDownloadDirectory(item.savePath);
          await _downloadSmartEngine(item);
          if (!item.isPaused && !item.isCanceled) {
            item.status = 'finished';
            item.progress = 1.0;
            item.speed = 'COMPLETE ✅';
            updateStorageInfo();
          }
        } catch (e) {
          if (!item.isPaused && !item.isCanceled) {
            item.status = 'error';
            String errorMsg = e.toString().split('\n').first;
            if (errorMsg.contains('Permission')) {
              item.speed = "Storage Permission မရှိပါ!";
            } else if (errorMsg.contains('SocketException') || errorMsg.contains('HttpException')) {
              item.speed = "Network / Server ပြဿနာ";
            } else {
              item.speed = "Error: $errorMsg";
            }
          }
        }
        notifyListeners();
      }
    } finally {
      isDownloading = false;
      await _setKeepScreenOn(false);
      await _stopBackgroundService();
    }

    if (!downloads.any((d) => d.status != 'finished')) {
      activeTab.value = 'Finished';
      onAllDownloadsFinished?.call();
    }
  }

  Future<void> _downloadSmartEngine(DownloadItem item) async {
    await _ensureDeviceKeyReady();
    final client = HttpClient();
    int totalBytes = item.sizeBytes;
    bool canMultiThread = false;
    int initialThreads = maxThreads5G;

    try {
      final probeReq = await client.headUrl(Uri.parse(item.url));
      if (_activeDeviceId.isNotEmpty) {
        probeReq.headers.add('X-DP-Device-ID', _activeDeviceId);
      }
      final probeResp = await probeReq.close();
      if (probeResp.headers.value('accept-ranges') == 'bytes') {
        canMultiThread = true;
      }
      if (totalBytes <= 0) {
        totalBytes = probeResp.contentLength > 0 ? probeResp.contentLength : 0;
      }
      final recHeader = probeResp.headers.value('x-recommended-threads');
      final parsedRec = int.tryParse((recHeader ?? '').trim());
      if (parsedRec != null) {
        initialThreads = parsedRec.clamp(minThreads24G, maxThreads5G);
      }
    } catch (_) {}

    if (totalBytes > 5 * 1024 * 1024 && !item.name.toLowerCase().endsWith('.apk')) {
      canMultiThread = true;
    }

    if (!canMultiThread || totalBytes < 5 * 1024 * 1024 || item.name.toLowerCase().endsWith('.apk')) {
      await _downloadSingleStream(item, client, totalBytes);
    } else {
      await _downloadMultiPartAdaptive(item, totalBytes, initialThreads: initialThreads);
    }
    client.close();
  }

  Future<void> _downloadMultiPartAdaptive(
    DownloadItem item,
    int totalBytes, {
    int initialThreads = maxThreads5G,
  }) async {
    item.sizeBytes = totalBytes;
    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    final tempFile = File('$folder/${item.name}.tmp');
    final finalFile = File('$folder/${item.name}');
    final bool useScramble = _shouldScrambleItem(item);

    if (tempFile.existsSync()) {
      try {
        tempFile.deleteSync();
      } catch (_) {}
    }

    final raf = await tempFile.open(mode: FileMode.write);
    try {
      raf.truncateSync(totalBytes);
    } catch (_) {}

    final int chunkSize = (totalBytes < 64 * 1024 * 1024) ? (2 * 1024 * 1024) : (4 * 1024 * 1024);
    final List chunkQueue = [];
    for (int offset = 0; offset < totalBytes; offset += chunkSize) {
      final int end = (offset + chunkSize - 1 < totalBytes) ? (offset + chunkSize - 1) : (totalBytes - 1);
      chunkQueue.add({'start': offset, 'end': end});
    }

    int nextChunkIdx = 0;
    int targetThreads = initialThreads.clamp(minThreads24G, maxThreads5G);
    int activeWorkers = 0;
    int scaleUpVotes = 0;
    int totalDownloaded = 0;
    int lastDownloaded = 0;
    double smoothSpeedBps = 0.0;
    int lastTime = DateTime.now().millisecondsSinceEpoch;

    Object? workerError;
    bool aborted = false;
    final allDoneCompleter = Completer<void>();

    final pClient = HttpClient()
      ..maxConnectionsPerHost = maxThreads5G + 2
      ..idleTimeout = const Duration(seconds: 15);

    late void Function() ensureWorkers;

    void applyServerRecommendedThreads(HttpClientResponse resp) {
      final raw = resp.headers.value('x-recommended-threads');
      final parsed = int.tryParse((raw ?? '').trim());
      if (parsed == null) return;
      final recommended = parsed.clamp(minThreads24G, maxThreads5G);

      if (recommended < targetThreads) {
        // နောက်ထပ်ဖုန်း ဝင်ဒေါင်းလာပါက 3T သို့ ချက်ချင်း ငြိမ်ငြိမ်လေး လျှော့ချပေးမည်
        targetThreads = recommended;
        scaleUpVotes = 0;
      } else if (recommended > targetThreads) {
        // တခြားဖုန်းများ ပြီးသွားပြီး ၁ လုံးတည်း ကျန်တော့မှ 8T သို့ ပြန်တင်မည်
        scaleUpVotes++;
        if (scaleUpVotes >= 2) {
          targetThreads = recommended;
          scaleUpVotes = 0;
          ensureWorkers();
        }
      } else {
        scaleUpVotes = 0;
      }
    }

    Future<void> runWorker() async {
      const int writeBufLimit = 256 * 1024; // 256KB write buffer to eliminate Flash/SD I/O stalls
      try {
        while (!item.isPaused && !item.isCanceled && !aborted) {
          if (activeWorkers > targetThreads) {
            break;
          }
          if (nextChunkIdx >= chunkQueue.length) {
            break;
          }

          final chunkInfo = chunkQueue[nextChunkIdx++] as Map;
          final int start = chunkInfo['start'] as int;
          final int end = chunkInfo['end'] as int;
          int bufStartPos = start;

          final req = await pClient.getUrl(Uri.parse(item.url));
          req.headers.add(HttpHeaders.rangeHeader, 'bytes=$start-$end');
          req.headers.add('X-Threads', '$targetThreads');
          if (_activeDeviceId.isNotEmpty) {
            req.headers.add('X-DP-Device-ID', _activeDeviceId);
          }
          final resp = await req.close();

          if (resp.statusCode != HttpStatus.partialContent && resp.statusCode != HttpStatus.ok) {
            throw HttpException('Chunk $start-$end failed: ${resp.statusCode}');
          }

          applyServerRecommendedThreads(resp);

          final writeBuf = BytesBuilder(copy: false);
          void flushWriteBuf() {
            if (writeBuf.isEmpty) return;
            final bytes = writeBuf.takeBytes();
            final toWrite = _scrambleChunkIfNeeded(bytes, bufStartPos, useScramble);
            raf.setPositionSync(bufStartPos);
            raf.writeFromSync(toWrite);
            bufStartPos += bytes.length;
          }

          await for (var data in resp) {
            if (item.isPaused || item.isCanceled || aborted) break;
            writeBuf.add(data);
            totalDownloaded += data.length;
            if (writeBuf.length >= writeBufLimit) {
              flushWriteBuf();
            }
          }

          if (!item.isPaused && !item.isCanceled && !aborted) {
            flushWriteBuf();
          }
        }
      } catch (e) {
        workerError ??= e;
        aborted = true;
      } finally {
        activeWorkers--;
        if (activeWorkers <= 0) {
          if (!allDoneCompleter.isCompleted) {
            allDoneCompleter.complete();
          }
        } else if (!item.isPaused && !item.isCanceled && !aborted && nextChunkIdx < chunkQueue.length) {
          ensureWorkers();
        }
      }
    }

    ensureWorkers = () {
      while (activeWorkers < targetThreads &&
          nextChunkIdx < chunkQueue.length &&
          !item.isPaused &&
          !item.isCanceled &&
          !aborted) {
        activeWorkers++;
        unawaited(runWorker());
      }
    };

    final timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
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

        item.speed = "${speedMb.toStringAsFixed(1)} MB/s (${targetThreads}T)";
        item.progress = (totalDownloaded / totalBytes).clamp(0.0, 0.99);

        if (smoothSpeedBps > 0) {
          final remSec = ((totalBytes - totalDownloaded) / smoothSpeedBps).round();
          item.eta = "${remSec ~/ 60}:${(remSec % 60).toString().padLeft(2, '0')}";
        }
        lastDownloaded = totalDownloaded;
        lastTime = now;
        notifyListeners();
      }
    });

    try {
      ensureWorkers();
      await allDoneCompleter.future;
      if (workerError != null && !item.isPaused && !item.isCanceled) {
        throw workerError!;
      }
      await raf.flush();
    } finally {
      timer.cancel();
      pClient.close(force: true);
      try {
        raf.closeSync();
      } catch (_) {}
    }

    if (item.isCanceled || item.isPaused) {
      if (item.isCanceled && tempFile.existsSync()) {
        try {
          tempFile.deleteSync();
        } catch (_) {}
      }
      return;
    }

    if (finalFile.existsSync()) {
      try {
        finalFile.deleteSync();
      } catch (_) {}
    }
    await tempFile.rename(finalFile.path);
  }

  Future<void> _downloadSingleStream(DownloadItem item, HttpClient client, int totalBytes) async {
    final folder = item.savePath.isNotEmpty ? item.savePath : currentActivePath;
    final tempFile = File('$folder/${item.name}.tmp');
    final finalFile = File('$folder/${item.name}');
    final bool useScramble = _shouldScrambleItem(item);

    final req = await client.getUrl(Uri.parse(item.url));
    req.headers.add('X-Threads', '1');
    if (_activeDeviceId.isNotEmpty) {
      req.headers.add('X-DP-Device-ID', _activeDeviceId);
    }
    final resp = await req.close();
    if (resp.statusCode != HttpStatus.ok && resp.statusCode != HttpStatus.partialContent) {
      throw HttpException('Failed: ${resp.statusCode}');
    }

    final totalLen = (totalBytes > 0) ? totalBytes : (resp.contentLength > 0 ? resp.contentLength : 0);
    item.sizeBytes = totalLen;

    final sink = tempFile.openWrite(mode: FileMode.write);
    int downloaded = 0;
    int lastDownloaded = 0;
    int lastTime = DateTime.now().millisecondsSinceEpoch;

    final timer = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final now = DateTime.now().millisecondsSinceEpoch;
      final dt = (now - lastTime) / 1000.0;
      if (dt > 0) {
        final speedBytes = (downloaded - lastDownloaded) / dt;
        final speedMb = speedBytes / (1024 * 1024);
        item.speed = "${speedMb.toStringAsFixed(1)} MB/s (1T)";
        if (totalLen > 0) {
          item.progress = (downloaded / totalLen).clamp(0.0, 0.99);
          if (speedBytes > 0) {
            final remSec = ((totalLen - downloaded) / speedBytes).round();
            item.eta = "${remSec ~/ 60}:${(remSec % 60).toString().padLeft(2, '0')}";
          }
        }
        lastDownloaded = downloaded;
        lastTime = now;
        notifyListeners();
      }
    });

    try {
      await for (var chunk in resp) {
        if (item.isPaused || item.isCanceled) break;
        final toWrite = _scrambleChunkIfNeeded(chunk, downloaded, useScramble);
        sink.add(toWrite);
        downloaded += chunk.length;
      }
      await sink.flush();
    } finally {
      timer.cancel();
      await sink.close();
    }

    if (item.isCanceled || item.isPaused) return;

    if (finalFile.existsSync()) finalFile.deleteSync();
    await tempFile.rename(finalFile.path);
  }
}
