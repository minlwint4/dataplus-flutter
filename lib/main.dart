import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'screens/web_portal_screen.dart';
import 'screens/downloader_screen.dart';
import 'services/download_engine.dart';
import 'services/offline_cache_service.dart';

const String kAppVersion = String.fromEnvironment('APP_VERSION', defaultValue: '1.0.0');

class ForcedUpdateInfo {
  final int versionCode;
  final String versionName;
  final String apkUrl;
  final String changelog;

  const ForcedUpdateInfo({
    required this.versionCode,
    required this.versionName,
    required this.apkUrl,
    required this.changelog,
  });
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isAndroid) {
    if (!await Permission.storage.isGranted) {
      await Permission.storage.request();
    }
    if (!await Permission.manageExternalStorage.isGranted) {
      await Permission.manageExternalStorage.request();
    }
  }
  await MainNavigationScreen.restorePersistedForcedUpdate();
  await OfflineCacheService.instance.init();
  runApp(const DataPlusApp());
}

class DataPlusApp extends StatelessWidget {
  const DataPlusApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'DATA_PLUS',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0A0A0A),
      ),
      home: const MainNavigationScreen(),
    );
  }
}

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  static final ValueNotifier<ForcedUpdateInfo?> forcedUpdateNotifier =
      ValueNotifier<ForcedUpdateInfo?>(null);

  static const String _prefReqCode = 'forced_update_version_code';
  static const String _prefReqName = 'forced_update_version_name';
  static const String _prefReqUrl = 'forced_update_apk_url';
  static const String _prefReqLog = 'forced_update_changelog';

  static int getCurrentVersionCode() {
    try {
      final parts = kAppVersion.split('.');
      if (parts.length >= 3) {
        return int.parse(parts.last);
      }
    } catch (_) {}
    return 1;
  }

  /// Restores any previously detected mandatory update so the user cannot
  /// bypass it by restarting the app offline. Automatically unlocks once
  /// the installed app's version code reaches or exceeds the required code.
  static Future<void> restorePersistedForcedUpdate() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedCode = prefs.getInt(_prefReqCode) ?? 0;
      final currentCode = getCurrentVersionCode();
      if (savedCode > currentCode) {
        forcedUpdateNotifier.value = ForcedUpdateInfo(
          versionCode: savedCode,
          versionName: prefs.getString(_prefReqName) ?? '1.0.$savedCode',
          apkUrl: prefs.getString(_prefReqUrl) ??
              'http://10.10.10.10:1000/api/download/apk?app=dataplus',
          changelog: prefs.getString(_prefReqLog) ?? 'လုပ်ဆောင်ချက်အသစ်များ ပါဝင်ပါသည်',
        );
      } else if (savedCode > 0) {
        await clearPersistedForcedUpdate();
      }
    } catch (_) {}
  }

  static Future<void> _persistForcedUpdate(ForcedUpdateInfo info) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt(_prefReqCode, info.versionCode);
      await prefs.setString(_prefReqName, info.versionName);
      await prefs.setString(_prefReqUrl, info.apkUrl);
      await prefs.setString(_prefReqLog, info.changelog);
    } catch (_) {}
  }

  static Future<void> clearPersistedForcedUpdate() async {
    forcedUpdateNotifier.value = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_prefReqCode);
      await prefs.remove(_prefReqName);
      await prefs.remove(_prefReqUrl);
      await prefs.remove(_prefReqLog);
    } catch (_) {}
  }

  static Future<bool> checkLocalServerUpdate(BuildContext? context, {bool isManual = false}) async {
    final activeHost = OfflineCacheService.instance.activeUpstreamHost;
    final possibleIps = <String>[
      if (activeHost != null && activeHost.isNotEmpty) activeHost,
      '10.10.10.10',
      '127.0.0.1',
      '192.168.1.50',
    ].toSet().toList();
    final int currentVersionCode = getCurrentVersionCode();

    if (isManual && context != null && context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('🔍 Update အသစ် ရှိ/မရှိ စစ်ဆေးနေပါသည်...'),
          backgroundColor: Color(0xFF1F6FEB),
          duration: Duration(seconds: 6),
        ),
      );
    }

    for (var ip in possibleIps) {
      HttpClient? client;
      try {
        client = HttpClient();
        client.connectionTimeout = const Duration(milliseconds: 1500);

        final req = await client.getUrl(Uri.parse('http://$ip:1000/api/app_version'));
        final resp = await req.close().timeout(const Duration(milliseconds: 2500));

        if (resp.statusCode == 200) {
          final body = await resp.transform(utf8.decoder).join();
          final data = jsonDecode(body);

          final String serverVersionName =
              (data['version_name'] ?? data['version'] ?? '1.0.0').toString();
          final dynamic rawCode = data['version_code'] ?? 999;
          final int serverVersionCode =
              rawCode is int ? rawCode : int.tryParse(rawCode.toString()) ?? 999;

          final String apkUrl = 'http://$ip:1000/api/download/apk?app=dataplus';
          final String changelog =
              (data['changelog'] ?? 'လုပ်ဆောင်ချက်အသစ်များ ပါဝင်ပါသည်').toString();

          client.close();

          if (serverVersionCode > currentVersionCode) {
            if (isManual && context != null && context.mounted) {
              ScaffoldMessenger.of(context).hideCurrentSnackBar();
            }
            final info = ForcedUpdateInfo(
              versionCode: serverVersionCode,
              versionName: serverVersionName,
              apkUrl: apkUrl,
              changelog: changelog,
            );
            await _persistForcedUpdate(info);
            forcedUpdateNotifier.value = info;
            return true;
          } else {
            await clearPersistedForcedUpdate();
            if (isManual && context != null && context.mounted) {
              ScaffoldMessenger.of(context).hideCurrentSnackBar();
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text('✅ နောက်ဆုံးထွက် ဗားရှင်း ($kAppVersion) ကို အသုံးပြုနေပါသည် ($ip)'),
                  backgroundColor: const Color(0xFF238636),
                  duration: const Duration(seconds: 3),
                ),
              );
            }
            return false;
          }
        }
        await resp.drain();
        client.close();
      } catch (_) {
        try {
          client?.close();
        } catch (_) {}
      }
    }

    if (isManual && context != null && context.mounted) {
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('⚠️ Server သို့ ချိတ်ဆက်၍မရပါ (10.10.10.10 နှင့် 192.168.1.50 ကို စစ်ဆေးပါ)'),
          backgroundColor: Color(0xFFB91C1C),
          duration: Duration(seconds: 4),
        ),
      );
    }
    return forcedUpdateNotifier.value != null;
  }

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen>
    with WidgetsBindingObserver {
  final DownloadEngine _engine = DownloadEngine();
  final ValueNotifier<int> _watchHomeResetTrigger = ValueNotifier<int>(0);
  int _currentIndex = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    OfflineCacheService.instance.onlineNotifier.addListener(_onConnectivityChanged);
    _engine.activeTab.addListener(_onEngineTabChanged);
    _syncPersistentUser();

    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted) {
        MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);
      }
    });
  }

  @override
  void dispose() {
    _engine.activeTab.removeListener(_onEngineTabChanged);
    OfflineCacheService.instance.onlineNotifier.removeListener(_onConnectivityChanged);
    _watchHomeResetTrigger.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onEngineTabChanged() {
    if (!mounted) return;
    final target = _engine.activeTab.value;
    if (target == 'Queue' && _currentIndex != 1) {
      _selectTab(1, syncEngine: false);
    } else if (target == 'Finished' && _currentIndex == 1) {
      _selectTab(2, syncEngine: false);
    }
  }

  void _selectTab(int index, {bool syncEngine = true, bool resetWatchHome = false}) {
    final clamped = index.clamp(0, 2);
    if (_currentIndex != clamped) {
      setState(() => _currentIndex = clamped);
    }
    if (clamped == 2 && resetWatchHome) {
      _watchHomeResetTrigger.value++;
    }
    if (syncEngine) {
      if (clamped == 1 && _engine.activeTab.value != 'Queue') {
        _engine.activeTab.value = 'Queue';
      } else if (clamped == 2 && _engine.activeTab.value != 'Finished') {
        _engine.activeTab.value = 'Finished';
      }
    }
  }

  void _onConnectivityChanged() {
    if (OfflineCacheService.instance.onlineNotifier.value && mounted) {
      MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);
    }
  }

  Future<String> _getPersistentDeviceId(SharedPreferences prefs) async {
    String? deviceId = prefs.getString('device_id')?.trim();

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

      if (await oldVisibleFile.exists()) {
        final oldContent = (await oldVisibleFile.readAsString()).trim();
        if (oldContent.isNotEmpty && (deviceId == null || deviceId.isEmpty)) {
          deviceId = oldContent;
        }
      }

      if (await legacyDotFile.exists()) {
        final oldContent = (await legacyDotFile.readAsString()).trim();
        if (oldContent.isNotEmpty && (deviceId == null || deviceId.isEmpty)) {
          deviceId = oldContent;
        }
      }
    } catch (_) {}

    if (deviceId == null || deviceId.isEmpty) {
      final rand = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      deviceId = 'dp_${rand}_${DateTime.now().millisecond}';
    }

    await prefs.setString('device_id', deviceId);
    try {
      if (!await hiddenDir.exists()) {
        await hiddenDir.create(recursive: true);
      }
      final noMedia = File('${hiddenDir.path}/.nomedia');
      if (!await noMedia.exists()) {
        try {
          await noMedia.create();
        } catch (_) {}
      }
      await hiddenFile.writeAsString(deviceId);
      if (await oldVisibleFile.exists()) {
        try {
          await oldVisibleFile.delete();
        } catch (_) {}
      }
      if (await legacyDotFile.exists()) {
        try {
          await legacyDotFile.delete();
        } catch (_) {}
      }
    } catch (_) {}

    return deviceId;
  }

  Future<void> _syncPersistentUser() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final deviceId = await _getPersistentDeviceId(prefs);
      final localName = prefs.getString('customer_name') ?? '';

      final possibleIps = ['10.10.10.10', '127.0.0.1', '192.168.1.50'];
      for (var ip in possibleIps) {
        HttpClient? client;
        try {
          client = HttpClient();
          client.connectionTimeout = const Duration(seconds: 1);
          final req = await client.postUrl(Uri.parse('http://$ip:1000/api/user/sync_device'));
          req.headers.set('Content-Type', 'application/json');
          req.add(utf8.encode(jsonEncode({
            'device_id': deviceId,
            'name': localName,
          })));
          final resp = await req.close();

          if (resp.statusCode == 200) {
            final body = await resp.transform(utf8.decoder).join();
            final data = jsonDecode(body);
            if (data['success'] == true && data['name'] != null) {
              final String serverName = data['name'].toString().trim();
              if (serverName.isNotEmpty && serverName.toUpperCase() != 'GUEST') {
                await prefs.setString('customer_name', serverName);
              }
            }
            client.close();
            break;
          }
          client.close();
        } catch (_) {
          try {
            client?.close();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Widget _buildNavTabItem({
    required int index,
    required IconData icon,
    required IconData activeIcon,
    required String label,
    int badgeCount = 0,
    Color activeAccent = const Color(0xFF00E676),
    Color badgeColor = const Color(0xFF00E676),
  }) {
    final isSelected = _currentIndex == index;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _selectTab(index, resetWatchHome: index == 2),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          margin: const EdgeInsets.symmetric(horizontal: 2.5),
          padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 6),
          decoration: BoxDecoration(
            gradient: isSelected
                ? LinearGradient(
                    colors: [
                      activeAccent.withOpacity(0.24),
                      activeAccent.withOpacity(0.10),
                    ],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  )
                : null,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
              color: isSelected ? activeAccent.withOpacity(0.75) : Colors.transparent,
              width: 1.1,
            ),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: activeAccent.withOpacity(0.16),
                      blurRadius: 10,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : null,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  AnimatedContainer(
                    duration: const Duration(milliseconds: 220),
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: isSelected ? activeAccent.withOpacity(0.18) : Colors.transparent,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      isSelected ? activeIcon : icon,
                      size: 17.5,
                      color: isSelected ? activeAccent : const Color(0xFF8B949E),
                    ),
                  ),
                  if (badgeCount > 0)
                    Positioned(
                      right: -8,
                      top: -4,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                        decoration: BoxDecoration(
                          color: badgeColor,
                          borderRadius: BorderRadius.circular(9),
                          border: Border.all(color: const Color(0xFF121824), width: 1.1),
                          boxShadow: [
                            BoxShadow(
                              color: badgeColor.withOpacity(0.45),
                              blurRadius: 4,
                            ),
                          ],
                        ),
                        child: Text(
                          badgeCount > 99 ? '99+' : '$badgeCount',
                          style: const TextStyle(
                            color: Colors.black,
                            fontSize: 9,
                            fontWeight: FontWeight.w900,
                            height: 1.05,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.8,
                    letterSpacing: 0.1,
                    fontWeight: isSelected ? FontWeight.w800 : FontWeight.w500,
                    color: isSelected ? Colors.white : const Color(0xFF8B949E),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<ForcedUpdateInfo?>(
      valueListenable: MainNavigationScreen.forcedUpdateNotifier,
      builder: (context, forcedUpdate, _) {
        if (forcedUpdate != null) {
          return _ForceUpdateLockScreen(info: forcedUpdate);
        }

        return ValueListenableBuilder<CacheSyncUiState>(
          valueListenable: OfflineCacheService.instance.syncUiNotifier,
          builder: (context, syncUi, _) {
            return Stack(
              children: [
                Scaffold(
          body: IndexedStack(
            index: _currentIndex,
            children: [
              WebPortalScreen(
                onTabChangeRequested: (index) => _selectTab(index),
              ),
              DownloaderScreen(
                mode: DownloaderTabMode.queue,
                isActiveTab: _currentIndex == 1,
              ),
              DownloaderScreen(
                mode: DownloaderTabMode.watch,
                isActiveTab: _currentIndex == 2,
                resetToHomeNotifier: _watchHomeResetTrigger,
              ),
            ],
          ),
          bottomNavigationBar: SafeArea(
            top: false,
            child: ListenableBuilder(
              listenable: _engine,
              builder: (context, _) {
                final qCount = _engine.downloads.where((d) => d.status != 'finished').length;
                final fCount = _engine.downloads.where((d) => d.status == 'finished').length;
                return Container(
                  padding: const EdgeInsets.fromLTRB(10, 6, 10, 7),
                  decoration: const BoxDecoration(
                    color: Color(0xFF0B0F17),
                    border: Border(top: BorderSide(color: Color(0xFF1E293B), width: 0.9)),
                  ),
                  child: Container(
                    height: 46,
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF141B29), Color(0xFF101622)],
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                      ),
                      borderRadius: BorderRadius.circular(25),
                      border: Border.all(color: const Color(0xFF263247), width: 1.0),
                      boxShadow: const [
                        BoxShadow(
                          color: Colors.black54,
                          blurRadius: 12,
                          offset: Offset(0, 3),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        _buildNavTabItem(
                          index: 0,
                          icon: Icons.explore_outlined,
                          activeIcon: Icons.explore_rounded,
                          label: 'DATA PLUS',
                          activeAccent: const Color(0xFF00E676),
                        ),
                        _buildNavTabItem(
                          index: 1,
                          icon: Icons.downloading_outlined,
                          activeIcon: Icons.downloading_rounded,
                          label: 'ဒေါင်းနေဆဲ',
                          badgeCount: qCount,
                          activeAccent: const Color(0xFF00E676),
                          badgeColor: const Color(0xFF00E676),
                        ),
                        _buildNavTabItem(
                          index: 2,
                          icon: Icons.play_circle_outline_rounded,
                          activeIcon: Icons.play_circle_fill_rounded,
                          label: 'ကြည့်မည်',
                          badgeCount: fCount,
                          activeAccent: const Color(0xFF38BDF8),
                          badgeColor: const Color(0xFF38BDF8),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
                if (syncUi.isBlockingOverlay)
                  _CacheSyncLoadingOverlay(state: syncUi),
              ],
            );
          },
        );
      },
    );
  }
}

class _CacheSyncLoadingOverlay extends StatelessWidget {
  final CacheSyncUiState state;

  const _CacheSyncLoadingOverlay({required this.state});

  @override
  Widget build(BuildContext context) {
    final pctInt = (state.progress * 100).clamp(0, 100).round();
    return Positioned.fill(
      child: Material(
        color: const Color(0xEB090D14),
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Container(
                  padding: const EdgeInsets.all(22),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF151C28), Color(0xFF0F1520)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(
                      color: const Color(0xFF00E676).withOpacity(0.55),
                      width: 1.3,
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black87,
                        blurRadius: 24,
                        offset: Offset(0, 8),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFF00E676).withOpacity(0.14),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.cloud_download_rounded,
                          color: Color(0xFF00E676),
                          size: 34,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'DATA PLUS',
                        style: TextStyle(
                          color: Color(0xFF00E676),
                          fontSize: 16,
                          fontWeight: FontWeight.w900,
                          letterSpacing: 2,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        state.stageTitle.isNotEmpty
                            ? state.stageTitle
                            : 'Offline Cache ပြင်ဆင်နေပါသည်...',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        '$pctInt%',
                        style: const TextStyle(
                          color: Color(0xFF00E676),
                          fontSize: 28,
                          fontWeight: FontWeight.w900,
                          fontFamily: 'monospace',
                        ),
                      ),
                      const SizedBox(height: 10),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: LinearProgressIndicator(
                          value: state.progress > 0 ? state.progress : null,
                          minHeight: 8,
                          backgroundColor: const Color(0xFF1E293B),
                          color: const Color(0xFF00E676),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        state.detailText.isNotEmpty
                            ? state.detailText
                            : 'ခဏစောင့်ပါ...',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFF94A3B8),
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 18),
                      TextButton(
                        onPressed: () {
                          OfflineCacheService.instance.dismissBlockingOverlay();
                        },
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          backgroundColor: const Color(0xFF1E293B),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(20),
                          ),
                        ),
                        child: const Text(
                          'နောက်ကွယ်မှ ဆက်လုပ်ပြီး အခုဝင်ရွေးမည်',
                          style: TextStyle(
                            color: Color(0xFFBAE6FD),
                            fontSize: 11.5,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ============================================================================
// 🔒 MANDATORY FORCE-UPDATE LOCK SCREEN
//    Blocks the entire app when a newer version is required. Even if download
//    or APK installation fails or is canceled, the user remains locked here
//    and cannot continue using the outdated version.
// ============================================================================
class _ForceUpdateLockScreen extends StatefulWidget {
  final ForcedUpdateInfo info;

  const _ForceUpdateLockScreen({required this.info});

  @override
  State<_ForceUpdateLockScreen> createState() => _ForceUpdateLockScreenState();
}

class _ForceUpdateLockScreenState extends State<_ForceUpdateLockScreen>
    with WidgetsBindingObserver {
  static const String _saveDirPath = '/storage/emulated/0/Download/.Dataplus';
  static const String _saveApkPath = '/storage/emulated/0/Download/.Dataplus/dataplus_update.apk';

  bool _isDownloading = false;
  bool _isCheckingServer = false;
  double _progress = 0.0;
  bool _hasValidLocalApk = false;
  bool _installAttempted = false;
  String? _statusMessage;
  bool _isErrorStatus = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkExistingApk();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      if (_installAttempted && !_isDownloading) {
        setState(() {
          _isErrorStatus = true;
          _statusMessage =
              '⚠️ ဗားရှင်းအသစ် Install မအောင်မြင်သေးပါ (သို့) ပယ်ဖျက်ထားပါသည်။\n'
              'ဗားရှင်းအဟောင်းဖြင့် ဆက်လက်အသုံးပြု၍ မရပါ။\n'
              '• "Install unknown apps" ခွင့်ပြုထားကြောင်း စစ်ဆေးပါ။\n'
              '• "App not installed" ဖြစ်ပါက ဗားရှင်းအဟောင်းကို Uninstall လုပ်ပြီးမှ အသစ်ပြန်သွင်းပေးပါ။';
        });
      }
      _checkExistingApk();
    }
  }

  Future<bool> _isApkFileValid(File f) async {
    try {
      if (!await f.exists()) return false;
      final len = await f.length();
      if (len < 512 * 1024) return false;
      final raf = await f.open();
      final header = await raf.read(2);
      await raf.close();
      return header.length == 2 && header[0] == 0x50 && header[1] == 0x4B; // 'PK' zip magic
    } catch (_) {
      return false;
    }
  }

  Future<void> _checkExistingApk() async {
    final valid = await _isApkFileValid(File(_saveApkPath));
    if (mounted) {
      setState(() {
        _hasValidLocalApk = valid;
      });
    }
  }

  Future<void> _launchApkInstaller() async {
    final apkFile = File(_saveApkPath);
    if (!await _isApkFileValid(apkFile)) {
      if (mounted) {
        setState(() {
          _hasValidLocalApk = false;
          _isErrorStatus = true;
          _statusMessage = '⚠️ APK ဖိုင် မပြည့်စုံပါ — ကျေးဇူးပြု၍ ထပ်မံဒေါင်းလုဒ်ဆွဲပါ။';
        });
      }
      return;
    }

    if (Platform.isAndroid) {
      try {
        if (!await Permission.requestInstallPackages.isGranted) {
          await Permission.requestInstallPackages.request();
        }
      } catch (_) {}
    }

    if (mounted) {
      setState(() {
        _installAttempted = true;
        _isErrorStatus = false;
        _statusMessage =
            '📦 Install မျက်နှာပြင် ဖွင့်ပေးနေပါသည်... ဗားရှင်းအသစ် Install ပြီးမှသာ App ကို ဆက်သုံးနိုင်ပါမည်။';
      });
    }

    bool launched = false;
    try {
      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('openFile', {
        'path': _saveApkPath,
        'mimeType': 'application/vnd.android.package-archive',
      });
      launched = true;
    } catch (_) {
      try {
        final res = await OpenFilex.open(
          _saveApkPath,
          type: 'application/vnd.android.package-archive',
        );
        launched = res.type == ResultType.done;
      } catch (_) {}
    }

    if (!launched && mounted) {
      setState(() {
        _isErrorStatus = true;
        _statusMessage =
            '⚠️ APK Installer ဖွင့်၍မရပါ — Settings ထဲတွင် "Install unknown apps" ခွင့်ပြုပြီး ထပ်မံနှိပ်ပေးပါ။';
      });
    }
  }

  Future<void> _downloadAndInstall() async {
    if (_isDownloading) return;
    setState(() {
      _isDownloading = true;
      _progress = 0.0;
      _isErrorStatus = false;
      _statusMessage = '⬇️ ဗားရှင်းအသစ် (${widget.info.versionName}) APK ဒေါင်းလုဒ်ဆွဲနေသည်...';
    });

    final candidateUrls = <String>[];
    try {
      final uri = Uri.parse(widget.info.apkUrl);
      final tail = '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
      candidateUrls.add('http://10.10.10.10:1000$tail');
      candidateUrls.add('http://127.0.0.1:1000$tail');
      candidateUrls.add('http://192.168.1.50:1000$tail');
      if (!candidateUrls.contains(widget.info.apkUrl)) {
        candidateUrls.add(widget.info.apkUrl);
      }
    } catch (_) {
      candidateUrls.add(widget.info.apkUrl);
    }

    bool downloadOk = false;
    final saveDir = Directory(_saveDirPath);
    try {
      if (!await saveDir.exists()) {
        await saveDir.create(recursive: true);
      }
    } catch (_) {}

    final file = File(_saveApkPath);

    for (final url in candidateUrls) {
      HttpClient? client;
      try {
        if (await file.exists()) {
          try {
            await file.delete();
          } catch (_) {}
        }

        client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
        final req = await client.getUrl(Uri.parse(url));
        final resp = await req.close().timeout(const Duration(seconds: 15));

        if (resp.statusCode == 200) {
          final total = resp.contentLength;
          final sink = file.openWrite();
          int downloaded = 0;

          await for (final chunk in resp) {
            sink.add(chunk);
            downloaded += chunk.length;
            if (total > 0 && mounted) {
              setState(() {
                _progress = (downloaded / total).clamp(0.0, 1.0);
              });
            }
          }
          await sink.flush();
          await sink.close();
          client.close();

          final bool sizeMatched = total <= 0 || downloaded == total;
          if (sizeMatched && await _isApkFileValid(file)) {
            downloadOk = true;
            break;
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

    if (!mounted) return;

    setState(() {
      _isDownloading = false;
      _hasValidLocalApk = downloadOk;
    });

    if (downloadOk) {
      await Future.delayed(const Duration(milliseconds: 350));
      if (mounted) {
        await _launchApkInstaller();
      }
    } else {
      setState(() {
        _isErrorStatus = true;
        _statusMessage =
            '⚠️ Update APK ဒေါင်းလုဒ်ဆွဲ၍ မအောင်မြင်ပါ — ဆိုင် Wi-Fi (သို့) USB ချိတ်ဆက်မှုကို စစ်ဆေးပြီး ထပ်မံကြိုးစားပါ။';
      });
    }
  }

  Future<void> _recheckServerVersion() async {
    if (_isCheckingServer || _isDownloading) return;
    setState(() {
      _isCheckingServer = true;
      _isErrorStatus = false;
      _statusMessage = '🔍 Server ဗားရှင်း ပြန်လည်စစ်ဆေးနေသည်...';
    });

    final stillLocked = await MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);

    if (mounted) {
      setState(() {
        _isCheckingServer = false;
        if (stillLocked) {
          _isErrorStatus = true;
          _statusMessage =
              '🔒 ဗားရှင်းအသစ် (${widget.info.versionName}) လိုအပ်နေဆဲ ဖြစ်ပါသည်။ ဗားရှင်းအဟောင်းဖြင့် ဆက်သွား၍ မရပါ။';
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = widget.info;
    return PopScope(
      canPop: false,
      child: Scaffold(
        backgroundColor: const Color(0xFF0A0D12),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: const Color(0xFF161B22),
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: const Color(0xFFEF4444), width: 1.4),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black54,
                        blurRadius: 18,
                        offset: Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: const Color(0xFFEF4444).withOpacity(0.14),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(
                          Icons.system_security_update_warning_rounded,
                          color: Color(0xFFF87171),
                          size: 40,
                        ),
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        'ဗားရှင်းအသစ် မဖြစ်မနေ လိုအပ်ပါသည်',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 17,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0D1117),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: const Color(0xFF30363D)),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              kAppVersion,
                              style: const TextStyle(
                                color: Color(0xFFF87171),
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 8),
                              child: Icon(Icons.arrow_forward_rounded, size: 15, color: Color(0xFF8B949E)),
                            ),
                            Text(
                              info.versionName,
                              style: const TextStyle(
                                color: Color(0xFF00E676),
                                fontSize: 12.5,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 14),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFF0D1117),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF21262D)),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'အသစ်ပါဝင်ချက်များ:',
                              style: TextStyle(
                                color: Color(0xFF58A6FF),
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              info.changelog,
                              style: const TextStyle(
                                color: Color(0xFFC9D1D9),
                                fontSize: 12.5,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'ဗားရှင်းအဟောင်းဖြင့် ဆက်လက်အသုံးပြု၍ မရပါ။ ဗားရှင်းအသစ် Install အောင်မြင်မှသာ App ကို ဆက်လက်အသုံးပြုနိုင်ပါမည်။',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Color(0xFFFCA5A5),
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          height: 1.4,
                        ),
                      ),
                      if (_isDownloading) ...[
                        const SizedBox(height: 16),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: _progress > 0 ? _progress : null,
                            minHeight: 7,
                            backgroundColor: const Color(0xFF21262D),
                            color: const Color(0xFF00E676),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${(_progress * 100).toStringAsFixed(0)}%',
                          style: const TextStyle(
                            color: Color(0xFF00E676),
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                      ],
                      if (_statusMessage != null) ...[
                        const SizedBox(height: 14),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: _isErrorStatus
                                ? const Color(0xFF7F1D1D).withOpacity(0.45)
                                : const Color(0xFF0F2942).withOpacity(0.65),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: _isErrorStatus
                                  ? const Color(0xFFEF4444)
                                  : const Color(0xFF38BDF8),
                            ),
                          ),
                          child: Text(
                            _statusMessage!,
                            style: TextStyle(
                              color: _isErrorStatus
                                  ? const Color(0xFFFECACA)
                                  : const Color(0xFFBAE6FD),
                              fontSize: 11.8,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 18),
                      SizedBox(
                        width: double.infinity,
                        height: 44,
                        child: ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF238636),
                            disabledBackgroundColor: const Color(0xFF30363D),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(8),
                            ),
                          ),
                          onPressed: _isDownloading ? null : _downloadAndInstall,
                          icon: Icon(
                            _installAttempted ? Icons.refresh_rounded : Icons.download_rounded,
                            size: 18,
                            color: Colors.white,
                          ),
                          label: Text(
                            _isDownloading
                                ? 'ဒေါင်းလုဒ်ဆွဲနေသည်...'
                                : (_installAttempted
                                    ? 'APK ပြန်ဒေါင်းပြီး Update မည်'
                                    : 'အခုပဲ Update ဒေါင်းပြီး Install လုပ်မည်'),
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ),
                      if (_hasValidLocalApk && !_isDownloading) ...[
                        const SizedBox(height: 8),
                        SizedBox(
                          width: double.infinity,
                          height: 40,
                          child: OutlinedButton.icon(
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: Color(0xFF58A6FF)),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            onPressed: _launchApkInstaller,
                            icon: const Icon(Icons.install_mobile_rounded, size: 17, color: Color(0xFF58A6FF)),
                            label: const Text(
                              'ဒေါင်းပြီးသား APK ဖြင့် ပြန် Install လုပ်မည်',
                              style: TextStyle(
                                color: Color(0xFF58A6FF),
                                fontWeight: FontWeight.bold,
                                fontSize: 12.5,
                              ),
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 8),
                      TextButton.icon(
                        onPressed: (_isDownloading || _isCheckingServer) ? null : _recheckServerVersion,
                        icon: const Icon(Icons.sync_rounded, size: 15, color: Color(0xFF8B949E)),
                        label: Text(
                          _isCheckingServer ? 'စစ်ဆေးနေသည်...' : 'Server ဗားရှင်း ပြန်စစ်မည်',
                          style: const TextStyle(color: Color(0xFF8B949E), fontSize: 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
