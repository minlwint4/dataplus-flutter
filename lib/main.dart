import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:android_intent_plus/flag.dart';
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
        scaffoldBackgroundColor: const Color(0xFF09090B),
      ),
      home: const MainNavigationScreen(),
    );
  }
}

class MainNavigationScreen extends StatefulWidget {
  const MainNavigationScreen({super.key});

  static final ValueNotifier<ForcedUpdateInfo?> forcedUpdateNotifier =
      ValueNotifier<ForcedUpdateInfo?>(null);
  static final ValueNotifier<int> cartCountNotifier = ValueNotifier<int>(0);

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

    // Away from Shop LAN: check VPS optional APK update (never triggers Force Update Lock)
    if (isManual) {
      final vpsInfo = await OfflineCacheService.instance.checkVpsApkUpdateManual();
      if (context != null && context.mounted) {
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        if (vpsInfo != null) {
          if (vpsInfo.versionCode > currentVersionCode) {
            await showOptionalVpsApkUpdateDialog(context, vpsInfo);
            return false;
          } else {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('✅ နောက်ဆုံးထွက် ဗားရှင်း ($kAppVersion) ကို အသုံးပြုနေပါသည် (VPS)'),
                backgroundColor: const Color(0xFF238636),
                duration: const Duration(seconds: 3),
              ),
            );
            return false;
          }
        }
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('⚠️ Server နှင့် VPS သို့ ချိတ်ဆက်၍မရပါ — Wi-Fi / အင်တာနက်လိုင်း စစ်ဆေးပါ'),
            backgroundColor: Color(0xFFB91C1C),
            duration: Duration(seconds: 4),
          ),
        );
      }
    }
    return forcedUpdateNotifier.value != null;
  }

  /// Optional (dismissible) VPS APK update prompt — asks the user instead of forcing update.
  static Future<bool> showOptionalVpsApkUpdateDialog(
    BuildContext context,
    VpsApkUpdateInfo info,
  ) async {
    if (!context.mounted) return false;
    final String sizeText = info.sizeBytes > 0
        ? '${(info.sizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        : '';

    final shouldDownload = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141419),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(4),
          side: const BorderSide(color: Color(0xFFF59E0B), width: 1.2),
        ),
        title: const Row(
          children: [
            Icon(Icons.system_update_rounded, color: Color(0xFFF59E0B), size: 22),
            SizedBox(width: 8),
            Text(
              'App Update',
              style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'version အသစ် ${info.versionName} ထွက်ရှိပါသည်။ ဒေါင်းမလား',
              style: const TextStyle(
                color: Color(0xFFFAFAFA),
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                height: 1.45,
              ),
            ),
            if (sizeText.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                'ဖိုင်ဆိုဒ်: $sizeText (VPS)',
                style: const TextStyle(color: Color(0xFFA1A1AA), fontSize: 11.5),
              ),
            ],
            if (info.changelog.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                info.changelog,
                style: const TextStyle(color: Color(0xFFD4D4D8), fontSize: 12, height: 1.35),
              ),
            ],
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text(
              'ပိတ်မည်',
              style: TextStyle(color: Color(0xFFA1A1AA), fontWeight: FontWeight.w700),
            ),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF10B981),
              foregroundColor: const Color(0xFF052E16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            icon: const Icon(Icons.download_rounded, size: 16),
            label: const Text('ဒေါင်းမည်', style: TextStyle(fontWeight: FontWeight.w800)),
          ),
        ],
      ),
    );

    if (shouldDownload == true && context.mounted) {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => _DirectApkDownloadDialog(
          preferVpsOnly: true,
          overrideVpsUrl: info.apkUrl,
          versionName: info.versionName,
        ),
      );
      return true;
    }
    return false;
  }

  @override
  State<MainNavigationScreen> createState() => _MainNavigationScreenState();
}

class _MainNavigationScreenState extends State<MainNavigationScreen>
    with WidgetsBindingObserver {
  final DownloadEngine _engine = DownloadEngine();
  final WebPortalController _webController = WebPortalController();
  final WebPortalController _cartController = WebPortalController();
  final ValueNotifier<int> _watchHomeResetTrigger = ValueNotifier<int>(0);
  int _currentIndex = 0;
  bool _directApkDialogOpen = false;
  bool _vpsApkPromptOpen = false;
  int _dismissedVpsApkCode = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    OfflineCacheService.instance.onlineNotifier.addListener(_onConnectivityChanged);
    OfflineCacheService.instance.directApkDownloadTrigger.addListener(_onDirectApkDownloadRequested);
    OfflineCacheService.instance.vpsApkUpdateNotifier.addListener(_onVpsApkUpdateDetected);
    _engine.activeTab.addListener(_onEngineTabChanged);
    _syncPersistentUser();

    Future.delayed(const Duration(milliseconds: 900), () {
      if (mounted) {
        MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);
        _onVpsApkUpdateDetected();
      }
    });
  }

  @override
  void dispose() {
    _engine.activeTab.removeListener(_onEngineTabChanged);
    OfflineCacheService.instance.vpsApkUpdateNotifier.removeListener(_onVpsApkUpdateDetected);
    OfflineCacheService.instance.onlineNotifier.removeListener(_onConnectivityChanged);
    OfflineCacheService.instance.directApkDownloadTrigger.removeListener(_onDirectApkDownloadRequested);
    _watchHomeResetTrigger.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onEngineTabChanged() {
    if (!mounted) return;
    final target = _engine.activeTab.value;
    if (target == 'Queue' && _currentIndex != 2) {
      _selectTab(2, syncEngine: false);
    } else if (target == 'Finished' && _currentIndex == 2) {
      _selectTab(3, syncEngine: false);
    }
  }

  void _selectTab(int index, {bool syncEngine = true, bool resetWatchHome = false}) {
    final clamped = index.clamp(0, 3);
    if (_currentIndex != clamped) {
      setState(() => _currentIndex = clamped);
    }
    if (clamped == 0) {
      _webController.navigateTo('/');
    } else if (clamped == 1) {
      _cartController.openCartTab(
        hasNewCartItems: MainNavigationScreen.cartCountNotifier.value > 0,
      );
    } else if (clamped == 3) {
      _watchHomeResetTrigger.value++;
      _engine.updateStorageInfo();
    }
    if (syncEngine) {
      if (clamped == 2 && _engine.activeTab.value != 'Queue') {
        _engine.activeTab.value = 'Queue';
      } else if (clamped == 3 && _engine.activeTab.value != 'Finished') {
        _engine.activeTab.value = 'Finished';
      }
    }
  }

  void _openProfileInWebView() {
    if (!mounted) return;
    setState(() => _currentIndex = 0);
    _webController.navigateTo('/profile');
  }

  void _openSettingSheet(BuildContext ctx) {
    if (!mounted) return;
    showModalBottomSheet<void>(
      context: ctx,
      backgroundColor: const Color(0xFF09090B),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(10)),
      ),
      builder: (sheetCtx) => FractionallySizedBox(
        heightFactor: 0.86,
        child: _NativeSettingScreen(
          onOpenProfile: () {
            Navigator.pop(sheetCtx);
            _openProfileInWebView();
          },
        ),
      ),
    );
  }

  void _onConnectivityChanged() {
    if (OfflineCacheService.instance.onlineNotifier.value && mounted) {
      MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);
    }
  }

  void _onDirectApkDownloadRequested() {
    if (!mounted || _directApkDialogOpen) return;
    if (MainNavigationScreen.forcedUpdateNotifier.value != null) return;
    _directApkDialogOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _DirectApkDownloadDialog(),
    ).whenComplete(() {
      _directApkDialogOpen = false;
    });
  }

  Future<void> _onVpsApkUpdateDetected() async {
    if (!mounted || _vpsApkPromptOpen || _directApkDialogOpen) return;
    if (MainNavigationScreen.forcedUpdateNotifier.value != null) return;
    if (OfflineCacheService.instance.isOnline) return;
    final info = OfflineCacheService.instance.vpsApkUpdateNotifier.value;
    if (info == null) return;
    if (info.versionCode <= MainNavigationScreen.getCurrentVersionCode()) return;
    if (_dismissedVpsApkCode == info.versionCode) return;

    _vpsApkPromptOpen = true;
    try {
      final started = await MainNavigationScreen.showOptionalVpsApkUpdateDialog(context, info);
      if (!started) {
        _dismissedVpsApkCode = info.versionCode;
      }
    } finally {
      _vpsApkPromptOpen = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      MainNavigationScreen.checkLocalServerUpdate(context, isManual: false);
      if (!OfflineCacheService.instance.isOnline) {
        unawaited(OfflineCacheService.instance.onAppResumed());
        unawaited(OfflineCacheService.instance.checkVpsCacheUpdate(manual: false));
      }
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
    Color activeAccent = const Color(0xFFF59E0B),
    Color activeTextColor = const Color(0xFFFEF3C7),
    Color badgeColor = const Color(0xFF10B981),
    bool showRightDivider = true,
  }) {
    final isSelected = _currentIndex == index;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _selectTab(index, resetWatchHome: index == 2 || index == 3),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          decoration: BoxDecoration(
            gradient: isSelected
                ? LinearGradient(
                    colors: [
                      activeAccent.withOpacity(0.18),
                      activeAccent.withOpacity(0.02),
                    ],
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                  )
                : null,
            border: Border(
              bottom: BorderSide(
                color: isSelected ? activeAccent : Colors.transparent,
                width: 2.5,
              ),
              right: showRightDivider
                  ? const BorderSide(color: Color(0xFF1F1F26), width: 1.0)
                  : BorderSide.none,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                isSelected ? activeIcon : icon,
                size: 15.0,
                color: isSelected ? activeAccent : const Color(0xFF71717A),
              ),
              const SizedBox(width: 3),
              Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.visible,
                style: TextStyle(
                  fontSize: 10.2,
                  letterSpacing: 0.0,
                  fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                  color: isSelected ? activeTextColor : const Color(0xFF71717A),
                ),
              ),
              if (badgeCount > 0) ...[
                const SizedBox(width: 4),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1),
                  decoration: BoxDecoration(
                    color: badgeColor,
                    borderRadius: BorderRadius.circular(2),
                  ),
                  child: Text(
                    badgeCount > 99 ? '99+' : '$badgeCount',
                    style: const TextStyle(
                      color: Color(0xFF09090B),
                      fontSize: 9.0,
                      fontWeight: FontWeight.w900,
                      height: 1.05,
                    ),
                  ),
                ),
              ],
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
                controller: _webController,
                initialRoute: '/',
                isActiveTab: _currentIndex == 0,
                onTabChangeRequested: (index) => _selectTab(index),
                onOpenSettingRequested: () => _openSettingSheet(context),
                onCartCountChanged: (cnt) => MainNavigationScreen.cartCountNotifier.value = cnt,
              ),
              WebPortalScreen(
                controller: _cartController,
                initialRoute: '/cart',
                isActiveTab: _currentIndex == 1,
                onTabChangeRequested: (index) => _selectTab(index),
                onOpenSettingRequested: () => _openSettingSheet(context),
                onCartCountChanged: (cnt) => MainNavigationScreen.cartCountNotifier.value = cnt,
              ),
              DownloaderScreen(
                mode: DownloaderTabMode.queue,
                isActiveTab: _currentIndex == 2,
                onOpenSetting: () => _openSettingSheet(context),
              ),
              DownloaderScreen(
                mode: DownloaderTabMode.watch,
                isActiveTab: _currentIndex == 3,
                resetToHomeNotifier: _watchHomeResetTrigger,
                onOpenSetting: () => _openSettingSheet(context),
              ),
            ],
          ),
          bottomNavigationBar: SafeArea(
            top: false,
            child: ListenableBuilder(
              listenable: Listenable.merge([_engine, MainNavigationScreen.cartCountNotifier]),
              builder: (context, _) {
                final cCount = MainNavigationScreen.cartCountNotifier.value;
                final qCount = _engine.downloads.where((d) => d.status != 'finished').length;
                final fCount = _engine.downloads.where((d) => d.status == 'finished').length;
                return Container(
                  height: 54,
                  decoration: const BoxDecoration(
                    color: Color(0xFF0E0E12),
                    border: Border(top: BorderSide(color: Color(0xFF27272A), width: 1.0)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildNavTabItem(
                        index: 0,
                        icon: Icons.home_outlined,
                        activeIcon: Icons.home_rounded,
                        label: 'HOME',
                        activeAccent: const Color(0xFFF59E0B),
                        activeTextColor: const Color(0xFFFEF3C7),
                        showRightDivider: false,
                      ),
                      _buildNavTabItem(
                        index: 1,
                        icon: Icons.shopping_cart_outlined,
                        activeIcon: Icons.shopping_cart_rounded,
                        label: 'CART',
                        badgeCount: cCount,
                        activeAccent: const Color(0xFFEF4444),
                        activeTextColor: const Color(0xFFFEE2E2),
                        badgeColor: const Color(0xFFEF4444),
                        showRightDivider: false,
                      ),
                      _buildNavTabItem(
                        index: 2,
                        icon: Icons.downloading_outlined,
                        activeIcon: Icons.downloading_rounded,
                        label: 'ဒေါင်းနေဆဲ',
                        badgeCount: qCount,
                        activeAccent: const Color(0xFF10B981),
                        activeTextColor: const Color(0xFFD1FAE5),
                        badgeColor: const Color(0xFF10B981),
                        showRightDivider: false,
                      ),
                      _buildNavTabItem(
                        index: 3,
                        icon: Icons.play_circle_outline_rounded,
                        activeIcon: Icons.play_circle_fill_rounded,
                        label: 'ကြည့်မည်',
                        badgeCount: fCount,
                        activeAccent: const Color(0xFF38BDF8),
                        activeTextColor: const Color(0xFFE0F2FE),
                        badgeColor: const Color(0xFF38BDF8),
                        showRightDivider: false,
                      ),

                    ],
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
        color: const Color(0xEB09090B),
        child: SafeArea(
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 360),
                child: Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: const Color(0xFF141419),
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: const Color(0xFFF59E0B).withOpacity(0.65),
                      width: 1.2,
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
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF59E0B).withOpacity(0.14),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(
                            color: const Color(0xFFF59E0B).withOpacity(0.45),
                          ),
                        ),
                        child: const Icon(
                          Icons.cloud_download_rounded,
                          color: Color(0xFFF59E0B),
                          size: 32,
                        ),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'DATA PLUS',
                        style: TextStyle(
                          color: Color(0xFFF59E0B),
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
                      const SizedBox(height: 14),
                      Text(
                        '$pctInt%',
                        style: const TextStyle(
                          color: Color(0xFF10B981),
                          fontSize: 28,
                          fontWeight: FontWeight.w900,
                          fontFamily: 'monospace',
                        ),
                      ),
                      const SizedBox(height: 8),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(2),
                        child: LinearProgressIndicator(
                          value: state.progress > 0 ? state.progress : null,
                          minHeight: 6,
                          backgroundColor: const Color(0xFF27272A),
                          color: const Color(0xFF10B981),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        state.detailText.isNotEmpty
                            ? state.detailText
                            : 'ခဏစောင့်ပါ...',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Color(0xFFA1A1AA),
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 16),
                      TextButton(
                        onPressed: () {
                          OfflineCacheService.instance.dismissBlockingOverlay();
                        },
                        style: TextButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          backgroundColor: const Color(0xFF1F1F26),
                          side: const BorderSide(color: Color(0xFF3F3F46)),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(3),
                          ),
                        ),
                        child: const Text(
                          'နောက်ကွယ်မှ ဆက်လုပ်ပြီး အခုဝင်ရွေးမည်',
                          style: TextStyle(
                            color: Color(0xFFFEF3C7),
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
// 🔄 SHARED APK RANGE-RESUME, 3-WORKER 2MB SEGMENTED & AUTO-RETRY ENGINE
// ============================================================================
int? _apkParseContentRangeStart(String? headerVal) {
  if (headerVal == null) return null;
  final s = headerVal.trim();
  if (!s.toLowerCase().startsWith('bytes ')) return null;
  final rest = s.substring(6).trim();
  final dash = rest.indexOf('-');
  if (dash <= 0) return null;
  return int.tryParse(rest.substring(0, dash).trim());
}

int? _apkParseContentRangeTotal(String? headerVal) {
  if (headerVal == null) return null;
  final slash = headerVal.lastIndexOf('/');
  if (slash == -1 || slash + 1 >= headerVal.length) return null;
  final totalStr = headerVal.substring(slash + 1).trim();
  if (totalStr == '*') return null;
  return int.tryParse(totalStr);
}

String _normalizeEtag(String raw) {
  var s = raw.trim();
  if (s.startsWith('W/') || s.startsWith('w/')) {
    s = s.substring(2).trim();
  }
  return s;
}

Future<void> _apkTruncateFileTo(File file, int targetLen) async {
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

Future<void> _apkDeletePartsDir(Directory partsDir) async {
  try {
    if (await partsDir.exists()) {
      await partsDir.delete(recursive: true);
    }
  } catch (_) {}
}

Future<void> _apkDeletePartialFiles(File tmpFile, File metaFile, [Directory? partsDir]) async {
  for (final f in [tmpFile, metaFile]) {
    try {
      if (await f.exists()) await f.delete();
    } catch (_) {}
  }
  if (partsDir != null) {
    await _apkDeletePartsDir(partsDir);
  }
}

Future<void> _apkDeletePartialIfUrlMatches(
  File tmpFile,
  File metaFile,
  Directory partsDir,
  String url,
) async {
  try {
    if (!await metaFile.exists()) return;
    final decoded = jsonDecode(await metaFile.readAsString());
    if (decoded is Map && (decoded['url'] ?? '').toString() == url) {
      await _apkDeletePartialFiles(tmpFile, metaFile, partsDir);
    }
  } catch (_) {}
}

Future<void> _apkSavePartialMeta(
  File metaFile, {
  required String url,
  required String versionName,
  required int totalBytes,
  required int downloadedBytes,
  required String etag,
  required String lastModified,
  int chunkSize = 0,
}) async {
  try {
    await metaFile.writeAsString(jsonEncode({
      'url': url,
      'version_name': versionName,
      'total_bytes': totalBytes,
      'downloaded_bytes': downloadedBytes,
      'etag': _normalizeEtag(etag),
      'last_modified': lastModified.trim(),
      if (chunkSize > 0) 'chunk_size': chunkSize,
    }));
  } catch (_) {}
}

class _ApkPartialState {
  final bool matched;
  final int committed;
  final int totalBytes;
  final String etag;
  final String lastModified;
  final int chunkSize;
  const _ApkPartialState({
    required this.matched,
    required this.committed,
    required this.totalBytes,
    required this.etag,
    required this.lastModified,
    this.chunkSize = 0,
  });

  const _ApkPartialState.empty()
      : matched = false,
        committed = 0,
        totalBytes = 0,
        etag = '',
        lastModified = '',
        chunkSize = 0;
}

Future<_ApkPartialState> _apkReadMatchingPartial(
  File tmpFile,
  File metaFile, {
  required String url,
  required String versionName,
}) async {
  try {
    if (!await metaFile.exists()) {
      return const _ApkPartialState.empty();
    }
    final decoded = jsonDecode(await metaFile.readAsString());
    if (decoded is! Map) {
      return const _ApkPartialState.empty();
    }
    if ((decoded['url'] ?? '').toString() != url) {
      return const _ApkPartialState.empty();
    }
    final savedVer = (decoded['version_name'] ?? '').toString().trim();
    if (versionName.isNotEmpty && savedVer.isNotEmpty && savedVer != versionName) {
      return const _ApkPartialState.empty();
    }
    final int savedTotal =
        (decoded['total_bytes'] is num) ? (decoded['total_bytes'] as num).toInt() : 0;
    final int savedDl =
        (decoded['downloaded_bytes'] is num) ? (decoded['downloaded_bytes'] as num).toInt() : 0;
    int valid = 0;
    if (await tmpFile.exists()) {
      final int fileLen = await tmpFile.length();
      valid = (savedDl > 0 && savedDl <= fileLen) ? savedDl : (savedDl == 0 ? 0 : fileLen);
      if (savedTotal > 0 && valid > savedTotal) valid = 0;
    }
    final int savedChunk =
        (decoded['chunk_size'] is num) ? (decoded['chunk_size'] as num).toInt() : 0;
    return _ApkPartialState(
      matched: true,
      committed: valid > 0 ? valid : 0,
      totalBytes: savedTotal,
      etag: _normalizeEtag((decoded['etag'] ?? '').toString()),
      lastModified: (decoded['last_modified'] ?? '').toString().trim(),
      chunkSize: savedChunk,
    );
  } catch (_) {
    return const _ApkPartialState.empty();
  }
}

class _ApkSegItem {
  final int index;
  final int start;
  final int end;
  final File partFile;
  int bytes;
  bool done;
  int slowReconnects = 0;
  double lastSlowBps = 0.0;

  int get length => end - start + 1;

  _ApkSegItem({
    required this.index,
    required this.start,
    required this.end,
    required this.partFile,
    this.bytes = 0,
    this.done = false,
  });
}

class _ApkSlowStreamException implements Exception {
  final String message;
  const _ApkSlowStreamException(this.message);
  @override
  String toString() => message;
}

class _ApkProbeResult {
  final bool reachable;
  final bool supportsRange;
  final bool permanentError;
  final int totalBytes;
  final String etag;
  final String lastModified;
  const _ApkProbeResult({
    required this.reachable,
    required this.supportsRange,
    required this.permanentError,
    required this.totalBytes,
    required this.etag,
    required this.lastModified,
  });
}

Future<_ApkProbeResult> _apkProbeMetaForRange(
  String rawUrl, {
  required Set<HttpClient> activeClients,
}) async {
  HttpClient? c;
  try {
    c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20)
      ..idleTimeout = const Duration(seconds: 30)
      ..autoUncompress = false;
    activeClients.add(c);
    final req = await c.getUrl(Uri.parse(rawUrl)).timeout(const Duration(seconds: 20));
    req.persistentConnection = false;
    req.headers.set('Connection', 'close');
    req.headers.set('Range', 'bytes=0-0');
    req.headers.set('Cache-Control', 'no-cache');
    req.headers.set('Accept-Encoding', 'identity');
    final resp = await req.close().timeout(const Duration(seconds: 30));
    final code = resp.statusCode;
    final crTotal = _apkParseContentRangeTotal(resp.headers.value('content-range'));
    final etag = _normalizeEtag(resp.headers.value('etag') ?? '');
    final lastMod = (resp.headers.value('last-modified') ?? '').trim();
    final contentLen = resp.contentLength;
    try {
      await resp.drain().timeout(const Duration(milliseconds: 500));
    } catch (_) {}
    if (code == 404 || code == 410) {
      return const _ApkProbeResult(
        reachable: true,
        supportsRange: false,
        permanentError: true,
        totalBytes: 0,
        etag: '',
        lastModified: '',
      );
    }
    if (code == HttpStatus.partialContent && crTotal != null && crTotal > 0) {
      return _ApkProbeResult(
        reachable: true,
        supportsRange: true,
        permanentError: false,
        totalBytes: crTotal,
        etag: etag,
        lastModified: lastMod,
      );
    }
    if (code == HttpStatus.ok) {
      return _ApkProbeResult(
        reachable: true,
        supportsRange: false,
        permanentError: false,
        totalBytes: contentLen > 0 ? contentLen : 0,
        etag: etag,
        lastModified: lastMod,
      );
    }
    return const _ApkProbeResult(
      reachable: false,
      supportsRange: false,
      permanentError: false,
      totalBytes: 0,
      etag: '',
      lastModified: '',
    );
  } catch (_) {
    return const _ApkProbeResult(
      reachable: false,
      supportsRange: false,
      permanentError: false,
      totalBytes: 0,
      etag: '',
      lastModified: '',
    );
  } finally {
    if (c != null) {
      try {
        c.close(force: true);
      } catch (_) {}
      activeClients.remove(c);
    }
  }
}

void _apkCloseAllClients(Set<HttpClient> activeClients) {
  for (final c in activeClients.toList()) {
    try {
      c.close(force: true);
    } catch (_) {}
  }
  activeClients.clear();
}

Future<bool> _apkSleepMs(int ms, bool Function() isCancelled) async {
  final int steps = math.max(1, (ms / 50).ceil());
  for (int i = 0; i < steps; i++) {
    if (isCancelled()) return false;
    await Future.delayed(const Duration(milliseconds: 50));
  }
  return !isCancelled();
}

Future<bool> _apkProbeUrlReachable(String rawUrl) async {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) return false;
  HttpClient? c;
  try {
    c = HttpClient()
      ..connectionTimeout = const Duration(seconds: 4)
      ..idleTimeout = const Duration(seconds: 6)
      ..autoUncompress = false;
    final req = await c.getUrl(uri);
    req.persistentConnection = false;
    req.headers.set('Connection', 'close');
    req.headers.set('Range', 'bytes=0-0');
    req.headers.set('Cache-Control', 'no-cache');
    req.headers.set('Accept-Encoding', 'identity');
    final resp = await req.close().timeout(const Duration(seconds: 6));
    final code = resp.statusCode;
    try {
      await resp.drain().timeout(const Duration(milliseconds: 500));
    } catch (_) {}
    c.close(force: true);
    return code == HttpStatus.ok ||
        code == HttpStatus.partialContent ||
        code == HttpStatus.requestedRangeNotSatisfiable;
  } catch (_) {
    try {
      c?.close(force: true);
    } catch (_) {}
    return false;
  }
}

Future<bool> _apkValidateFile(File f) async {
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

enum _ApkDlOutcome {
  success,
  permanentError,
  transientWaiting,
  canceled,
}

typedef _ApkProgressCallback = void Function({
  required int downloaded,
  required int total,
  required double speedMbps,
  String? statusText,
});

Future<_ApkDlOutcome> _downloadApkSingleStream({
  required String url,
  required bool isVps,
  required String versionName,
  required File tmpFile,
  required File metaFile,
  required File finalFile,
  required Directory partsDir,
  required Set<HttpClient> activeClients,
  required bool Function() isCancelled,
  required _ApkProgressCallback onProgress,
  required bool allowRangeResume,
  int initialCommitted = 0,
  int initialTotal = 0,
  String initialEtag = '',
  String initialLastMod = '',
}) async {
  int committed = allowRangeResume ? initialCommitted : 0;
  int total = initialTotal;
  String savedEtag = initialEtag;
  String savedLastMod = initialLastMod;
  bool restartedZero = false;
  int retryAttempt = 0;
  int slowReconnects = 0;
  double peakBps = 0.0;
  final List<int> backoffSecs = isVps ? const [2, 4, 6, 10, 15, 20] : const [1];
  const int flushLimit = 1024 * 1024; // 1 MB write buffer

  while (!isCancelled()) {
    if (total > 0 && committed >= total) break;

    HttpClient? client;
    RandomAccessFile? raf;
    int attemptBytes = 0;
    int flushedBytes = committed;
    bool slowTriggered = false;

    try {
      client = HttpClient()
        ..connectionTimeout = Duration(seconds: isVps ? 20 : 4)
        ..idleTimeout = Duration(seconds: isVps ? 30 : 15)
        ..autoUncompress = false;
      activeClients.add(client);

      final req = await client.getUrl(Uri.parse(url)).timeout(
            Duration(seconds: isVps ? 20 : 5),
          );
      req.persistentConnection = false;
      req.headers.set('Connection', 'close');
      req.headers.set('Cache-Control', 'no-cache');
      req.headers.set('Accept-Encoding', 'identity');
      if (allowRangeResume && committed > 0) {
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$committed-');
      }
      final resp = await req.close().timeout(Duration(seconds: isVps ? 30 : 10));

      if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
        final crTotal = _apkParseContentRangeTotal(resp.headers.value('content-range'));
        try {
          await resp.drain().timeout(const Duration(milliseconds: 500));
        } catch (_) {}
        if ((crTotal != null && committed == crTotal) || (total > 0 && committed == total)) {
          break;
        }
        if (!restartedZero) {
          restartedZero = true;
          committed = 0;
          total = 0;
          await _apkDeletePartialIfUrlMatches(tmpFile, metaFile, partsDir, url);
          continue;
        }
        return _ApkDlOutcome.permanentError;
      }

      if (resp.statusCode != HttpStatus.ok && resp.statusCode != HttpStatus.partialContent) {
        final code = resp.statusCode;
        try {
          await resp.drain().timeout(const Duration(milliseconds: 500));
        } catch (_) {}
        if (code == 404 || code == 410) {
          await _apkDeletePartialIfUrlMatches(tmpFile, metaFile, partsDir, url);
          return _ApkDlOutcome.permanentError;
        }
        throw HttpException('HTTP $code');
      }

      final String respEtag = _normalizeEtag(resp.headers.value('etag') ?? '');
      final String respLastMod = (resp.headers.value('last-modified') ?? '').trim();
      bool openAppend = false;

      if (allowRangeResume && committed > 0) {
        if (resp.statusCode == HttpStatus.ok) {
          committed = 0;
          total = resp.contentLength > 0 ? resp.contentLength : 0;
          savedEtag = respEtag;
          savedLastMod = respLastMod;
          openAppend = false;
        } else {
          final crStart = _apkParseContentRangeStart(resp.headers.value('content-range'));
          final crTotal = _apkParseContentRangeTotal(resp.headers.value('content-range'));
          final bool etagChanged = savedEtag.isNotEmpty && respEtag.isNotEmpty && savedEtag != respEtag;
          final bool lastModChanged = savedLastMod.isNotEmpty && respLastMod.isNotEmpty && savedLastMod != respLastMod;
          final bool totalChanged = total > 0 && crTotal != null && crTotal != total;
          if ((crStart != null && crStart != committed) || etagChanged || lastModChanged || totalChanged) {
            try {
              await resp.drain().timeout(const Duration(milliseconds: 500));
            } catch (_) {}
            if (!restartedZero) {
              restartedZero = true;
              committed = 0;
              total = 0;
              savedEtag = '';
              savedLastMod = '';
              await _apkDeletePartialFiles(tmpFile, metaFile, partsDir);
              continue;
            }
            return _ApkDlOutcome.permanentError;
          }
          if (crTotal != null && crTotal > 0) {
            total = crTotal;
          } else if (total <= 0 && resp.contentLength > 0) {
            total = committed + resp.contentLength;
          }
          if (respEtag.isNotEmpty) savedEtag = respEtag;
          if (respLastMod.isNotEmpty) savedLastMod = respLastMod;
          openAppend = true;
        }
      } else {
        committed = 0;
        total = resp.contentLength > 0 ? resp.contentLength : total;
        savedEtag = respEtag;
        savedLastMod = respLastMod;
      }

      if (openAppend) {
        if (!await tmpFile.exists()) {
          committed = 0;
          openAppend = false;
        } else {
          final curLen = await tmpFile.length();
          if (curLen > committed) {
            await _apkTruncateFileTo(tmpFile, committed);
          } else if (curLen < committed) {
            committed = curLen;
            continue;
          }
        }
      }

      flushedBytes = committed;
      raf = await tmpFile.open(mode: openAppend ? FileMode.append : FileMode.write);
      final writeBuf = BytesBuilder(copy: false);
      int downloaded = committed;
      int bytesSinceTick = 0;
      double smoothMbps = 0.0;
      final DateTime segStart = DateTime.now();
      DateTime winStart = segStart;
      int winBytes = 0;
      DateTime lastSpeedAt = segStart;
      DateTime lastUiAt = DateTime.fromMillisecondsSinceEpoch(0);
      DateTime lastMetaAt = segStart;

      if (isVps) {
        await _apkSavePartialMeta(
          metaFile,
          url: url,
          versionName: versionName,
          totalBytes: total,
          downloadedBytes: committed,
          etag: savedEtag,
          lastModified: savedLastMod,
        );
      }

      try {
        await for (final chunk in resp.timeout(Duration(seconds: isVps ? 25 : 20))) {
          if (isCancelled()) break;
          writeBuf.add(chunk);
          downloaded += chunk.length;
          attemptBytes += chunk.length;
          bytesSinceTick += chunk.length;
          winBytes += chunk.length;

          if (writeBuf.length >= flushLimit) {
            final bytes = writeBuf.takeBytes();
            await raf.writeFrom(bytes);
            committed += bytes.length;
            flushedBytes = committed;
            if (attemptBytes >= 128 * 1024) retryAttempt = 0;
          }

          final now = DateTime.now();
          final dtSec = now.difference(lastSpeedAt).inMilliseconds / 1000.0;
          if (dtSec >= 0.45) {
            final instBps = bytesSinceTick / dtSec;
            final instMbps = instBps / (1024 * 1024);
            smoothMbps = smoothMbps <= 0 ? instMbps : (smoothMbps * 0.45 + instMbps * 0.55);
            if (bytesSinceTick >= 64 * 1024 && instBps > peakBps) peakBps = instBps;
            bytesSinceTick = 0;
            lastSpeedAt = now;
          }

          if (isVps && allowRangeResume) {
            final double winSec = now.difference(winStart).inMilliseconds / 1000.0;
            if (winSec >= 10.0) {
              final double winBps = winBytes / winSec;
              final double totalSec = now.difference(segStart).inMilliseconds / 1000.0;
              final double threshBps = peakBps >= 220 * 1024
                  ? math.min(150.0 * 1024, math.max(56.0 * 1024, peakBps * 0.22))
                  : 48.0 * 1024;
              if (totalSec >= 10.0 && slowReconnects < 2 && winBps < threshBps) {
                slowTriggered = true;
                throw const _ApkSlowStreamException('Low speed');
              }
              winStart = now;
              winBytes = 0;
            }
          }

          if (isVps && now.difference(lastMetaAt) >= const Duration(seconds: 5)) {
            lastMetaAt = now;
            await _apkSavePartialMeta(
              metaFile,
              url: url,
              versionName: versionName,
              totalBytes: total,
              downloadedBytes: committed,
              etag: savedEtag,
              lastModified: savedLastMod,
            );
          }

          if (now.difference(lastUiAt) >= const Duration(milliseconds: 220)) {
            lastUiAt = now;
            onProgress(
              downloaded: downloaded,
              total: total,
              speedMbps: smoothMbps,
            );
          }
        }
      } finally {
        if (writeBuf.isNotEmpty) {
          try {
            final rem = writeBuf.takeBytes();
            await raf.writeFrom(rem);
            committed += rem.length;
            flushedBytes = committed;
          } catch (_) {}
        }
        try {
          await raf.flush();
        } catch (_) {}
        try {
          await raf.close();
        } catch (_) {}
        raf = null;
        if (isVps) {
          await _apkSavePartialMeta(
            metaFile,
            url: url,
            versionName: versionName,
            totalBytes: total,
            downloadedBytes: committed,
            etag: savedEtag,
            lastModified: savedLastMod,
          );
        }
      }

      if (isCancelled()) return _ApkDlOutcome.canceled;
      if (total > 0 && committed < total) {
        throw const HttpException('Connection closed early');
      }
      break;
    } catch (_) {
      try {
        await raf?.close();
      } catch (_) {}
      if (client != null) {
        try {
          client.close(force: true);
        } catch (_) {}
        activeClients.remove(client);
      }

      if (isCancelled()) return _ApkDlOutcome.canceled;

      try {
        if (await tmpFile.exists()) {
          final int len = await tmpFile.length();
          if (len > flushedBytes) {
            await _apkTruncateFileTo(tmpFile, flushedBytes);
            committed = flushedBytes;
          } else {
            committed = len;
          }
        }
      } catch (_) {}

      if (slowTriggered) {
        slowReconnects++;
        if (!await _apkSleepMs(300, isCancelled)) return _ApkDlOutcome.canceled;
        continue;
      }

      if (attemptBytes >= 128 * 1024) retryAttempt = 0;
      retryAttempt++;
      if (retryAttempt <= backoffSecs.length) {
        final waitSec = backoffSecs[retryAttempt - 1];
        onProgress(
          downloaded: committed,
          total: total,
          speedMbps: 0.0,
          statusText:
              'လိုင်းခဏပြတ် — ${waitSec}s အကြာ အလိုအလျောက် ပြန်ဆက်မည် ($retryAttempt/${backoffSecs.length})',
        );
        if (!await _apkSleepMs(waitSec * 1000, isCancelled)) return _ApkDlOutcome.canceled;
        continue;
      }
      return _ApkDlOutcome.transientWaiting;
    } finally {
      if (client != null) {
        try {
          client.close(force: true);
        } catch (_) {}
        activeClients.remove(client);
      }
    }
  }

  if (isCancelled()) return _ApkDlOutcome.canceled;
  final bool sizeOk = total <= 0 || committed == total;
  if (sizeOk && await _apkValidateFile(tmpFile)) {
    if (await finalFile.exists()) {
      try {
        await finalFile.delete();
      } catch (_) {}
    }
    await tmpFile.rename(finalFile.path);
    try {
      if (await metaFile.exists()) await metaFile.delete();
    } catch (_) {}
    await _apkDeletePartsDir(partsDir);
    onProgress(
      downloaded: committed,
      total: total > 0 ? total : committed,
      speedMbps: 0.0,
    );
    return _ApkDlOutcome.success;
  }
  if (isVps) {
    await _apkDeletePartialFiles(tmpFile, metaFile, partsDir);
  }
  return _ApkDlOutcome.permanentError;
}

Future<_ApkDlOutcome> _downloadApkSmart({
  required String url,
  required bool isVps,
  required String versionName,
  required String saveDirPath,
  required String saveApkPath,
  required Set<HttpClient> activeClients,
  required bool Function() isCancelled,
  required _ApkProgressCallback onProgress,
}) async {
  final saveDir = Directory(saveDirPath);
  try {
    if (!await saveDir.exists()) {
      await saveDir.create(recursive: true);
    }
  } catch (_) {}

  final tmpFile = File('$saveApkPath.tmp');
  final metaFile = File('$saveApkPath.meta.json');
  final partsDir = Directory('$saveApkPath.parts');
  final finalFile = File(saveApkPath);

  // Shop LAN: fast single-stream with 1 MB buffer (never spams shop PC with 3 threads)
  if (!isVps) {
    return _downloadApkSingleStream(
      url: url,
      isVps: false,
      versionName: versionName,
      tmpFile: tmpFile,
      metaFile: metaFile,
      finalFile: finalFile,
      partsDir: partsDir,
      activeClients: activeClients,
      isCancelled: isCancelled,
      onProgress: onProgress,
      allowRangeResume: false,
    );
  }

  // VPS Online: 3-worker 2 MB bounded fresh-TCP Range download + Low-Speed Watchdog
  const int defaultChunkSize = 2 * 1024 * 1024;
  const int maxWorkersCfg = 3;
  const int workerFlushLimit = 512 * 1024;
  const List<int> backoffSecs = [2, 4, 6, 10, 15, 20];

  int committed = 0;
  int total = 0;
  String savedEtag = '';
  String savedLastMod = '';
  int chunkSize = defaultChunkSize;
  bool restartedZero = false;

  final partial = await _apkReadMatchingPartial(
    tmpFile,
    metaFile,
    url: url,
    versionName: versionName,
  );
  if (partial.matched) {
    committed = partial.committed;
    total = partial.totalBytes;
    savedEtag = partial.etag;
    savedLastMod = partial.lastModified;
    if (partial.chunkSize >= 512 * 1024 && partial.chunkSize <= 8 * 1024 * 1024) {
      chunkSize = partial.chunkSize;
    }
    if (await tmpFile.exists()) {
      final int curLen = await tmpFile.length();
      if (curLen > committed) {
        await _apkTruncateFileTo(tmpFile, committed);
      } else if (curLen < committed) {
        committed = curLen;
        await _apkDeletePartsDir(partsDir);
      }
    } else if (committed > 0) {
      committed = 0;
      await _apkDeletePartsDir(partsDir);
    }
  } else {
    await _apkDeletePartialFiles(tmpFile, metaFile, partsDir);
  }

  // If total size is unknown, probe once with GET Range: bytes=0-0 (never HEAD)
  if (total <= 0) {
    int probeFail = 0;
    while (!isCancelled()) {
      final probe = await _apkProbeMetaForRange(url, activeClients: activeClients);
      if (isCancelled()) return _ApkDlOutcome.canceled;
      if (probe.permanentError) {
        await _apkDeletePartialIfUrlMatches(tmpFile, metaFile, partsDir, url);
        return _ApkDlOutcome.permanentError;
      }
      if (probe.reachable) {
        if (!probe.supportsRange || probe.totalBytes <= 0) {
          return _downloadApkSingleStream(
            url: url,
            isVps: true,
            versionName: versionName,
            tmpFile: tmpFile,
            metaFile: metaFile,
            finalFile: finalFile,
            partsDir: partsDir,
            activeClients: activeClients,
            isCancelled: isCancelled,
            onProgress: onProgress,
            allowRangeResume: false,
            initialTotal: probe.totalBytes,
          );
        }
        total = probe.totalBytes;
        savedEtag = probe.etag;
        savedLastMod = probe.lastModified;
        await _apkSavePartialMeta(
          metaFile,
          url: url,
          versionName: versionName,
          totalBytes: total,
          downloadedBytes: committed,
          etag: savedEtag,
          lastModified: savedLastMod,
          chunkSize: chunkSize,
        );
        break;
      }
      probeFail++;
      if (probeFail > backoffSecs.length) {
        return _ApkDlOutcome.transientWaiting;
      }
      final waitSec = backoffSecs[probeFail - 1];
      onProgress(
        downloaded: committed,
        total: 0,
        speedMbps: 0.0,
        statusText:
            'လိုင်းခဏပြတ် — ${waitSec}s အကြာ အလိုအလျောက် ပြန်ဆက်မည် ($probeFail/${backoffSecs.length})',
      );
      if (!await _apkSleepMs(waitSec * 1000, isCancelled)) return _ApkDlOutcome.canceled;
    }
  }

  while (!isCancelled()) {
    if (total > 0 && committed >= total) break;

    if (!await partsDir.exists()) {
      await partsDir.create(recursive: true);
    }

    final List<_ApkSegItem> segments = [];
    final Set<String> expectedNames = <String>{};
    int cursor = committed;
    int segIdx = 0;
    while (cursor < total) {
      final int nextBoundary = ((cursor ~/ chunkSize) + 1) * chunkSize;
      final int endInclusive = math.min(nextBoundary, total) - 1;
      final String name = 'seg_${cursor}_$endInclusive.part';
      expectedNames.add(name);
      final File pFile = File('${partsDir.path}/$name');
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
      segments.add(_ApkSegItem(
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

    try {
      await for (final entity in partsDir.list(followLinks: false)) {
        if (entity is File) {
          final n = entity.path.split('/').last;
          if (!expectedNames.contains(n)) {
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
    DateTime lastSpeedAt = DateTime.now();
    DateTime lastUiAt = DateTime.fromMillisecondsSinceEpoch(0);
    DateTime lastGlobalProgressAt = DateTime.now();

    bool stopLoop = false;
    bool restartRequested = false;
    bool switchSingleStream = false;
    bool permanentFail = false;
    bool enterWaiting = false;

    final List<_ApkSegItem> retryQueue = [];
    final Completer<bool> firstHeaderReady = Completer<bool>();
    Future<void> mergeChain = Future<void>.value();

    int calcDisplayed() {
      int unmerged = 0;
      for (int i = nextMergeIdx; i < segments.length; i++) {
        unmerged += segments[i].bytes;
      }
      final int tNow = committed + unmerged;
      return tNow > total ? total : tNow;
    }

    void pushUi({bool force = false, String? statusText}) {
      if (isCancelled() || stopLoop) return;
      final now = DateTime.now();
      final dtSec = now.difference(lastSpeedAt).inMilliseconds / 1000.0;
      if (dtSec >= 0.45) {
        final double instMbps = (bytesSinceSpeed / (1024 * 1024)) / dtSec;
        smoothMbps = smoothMbps <= 0 ? instMbps : (smoothMbps * 0.45 + instMbps * 0.55);
        bytesSinceSpeed = 0;
        lastSpeedAt = now;
      }
      if (!force && now.difference(lastUiAt) < const Duration(milliseconds: 220)) {
        return;
      }
      lastUiAt = now;
      onProgress(
        downloaded: calcDisplayed(),
        total: total,
        speedMbps: smoothMbps,
        statusText: statusText,
      );
    }

    Future<void> drainMerges() async {
      while (nextMergeIdx < segments.length &&
          segments[nextMergeIdx].done &&
          !isCancelled() &&
          !stopLoop) {
        final _ApkSegItem seg = segments[nextMergeIdx];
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
              await _apkTruncateFileTo(tmpFile, committed);
            } else if (curLen < committed) {
              throw const HttpException('Partial APK shorter than offset');
            }
          } else if (committed > 0) {
            throw const HttpException('Partial APK missing');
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
            throw const HttpException('Segment merge mismatch');
          }
          committed += segLen;
          nextMergeIdx++;
          await _apkSavePartialMeta(
            metaFile,
            url: url,
            versionName: versionName,
            totalBytes: total,
            downloadedBytes: committed,
            etag: savedEtag,
            lastModified: savedLastMod,
            chunkSize: chunkSize,
          );
          try {
            if (await seg.partFile.exists()) await seg.partFile.delete();
          } catch (_) {}
        } catch (_) {
          try {
            await dstRaf?.close();
          } catch (_) {}
          try {
            await srcRaf?.close();
          } catch (_) {}
          try {
            if (await tmpFile.exists() && await tmpFile.length() > committed) {
              await _apkTruncateFileTo(tmpFile, committed);
            }
          } catch (_) {}
          permanentFail = true;
          stopLoop = true;
          _apkCloseAllClients(activeClients);
          return;
        }
      }
    }

    Future<void> scheduleMerge() {
      mergeChain = mergeChain.then((_) => drainMerges());
      return mergeChain;
    }

    await scheduleMerge();
    if (isCancelled()) return _ApkDlOutcome.canceled;
    if (permanentFail) return _ApkDlOutcome.permanentError;
    if (committed >= total) break;

    _ApkSegItem? pickNext() {
      if (retryQueue.isNotEmpty) return retryQueue.removeAt(0);
      while (nextPickIdx < segments.length) {
        final cand = segments[nextPickIdx++];
        if (!cand.done) return cand;
      }
      return null;
    }

    pushUi(
      force: true,
      statusText: committed > 0
          ? 'VPS မှ ရောက်သည့်နေရာမှ ဆက်ဒေါင်းနေပါသည်...'
          : 'Server ပိတ်ထားသဖြင့် VPS မှ dataplus.apk ဒေါင်းနေပါသည်...',
    );

    Future<void> workerLoop(int workerId) async {
      try {
        while (!isCancelled() && !stopLoop) {
          if (workerId >= activeMaxWorkers && workerId > 0) return;
          final _ApkSegItem? seg = pickNext();
          if (seg == null) return;

          HttpClient? client;
          RandomAccessFile? segRaf;
          int attemptBytes = 0;
          int flushedBytes = seg.bytes;
          bool slowTriggered = false;
          bool needRequeue = false;
          int requeueDelayMs = 0;
          bool resetGlobal = false;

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
            activeClients.add(client);

            final req = await client.getUrl(Uri.parse(url)).timeout(const Duration(seconds: 20));
            req.persistentConnection = false;
            req.headers.set('Connection', 'close');
            req.headers.set('Cache-Control', 'no-cache');
            req.headers.set('Accept-Encoding', 'identity');
            req.headers.set(HttpHeaders.rangeHeader, 'bytes=$reqStart-$reqEnd');
            final resp = await req.close().timeout(const Duration(seconds: 30));

            if (isCancelled() || stopLoop) {
              try {
                await resp.drain().timeout(const Duration(milliseconds: 300));
              } catch (_) {}
              return;
            }

            if (resp.statusCode == HttpStatus.requestedRangeNotSatisfiable) {
              final crTotal = _apkParseContentRangeTotal(resp.headers.value('content-range'));
              try {
                await resp.drain().timeout(const Duration(milliseconds: 400));
              } catch (_) {}
              if (crTotal != null && crTotal != total && !restartedZero) {
                restartRequested = true;
                stopLoop = true;
                _apkCloseAllClients(activeClients);
                return;
              }
              try {
                if (await seg.partFile.exists()) await seg.partFile.delete();
              } catch (_) {}
              seg.bytes = 0;
              needRequeue = true;
              requeueDelayMs = 400;
              throw const HttpException('HTTP 416');
            }

            if (resp.statusCode == HttpStatus.ok) {
              try {
                await resp.drain().timeout(const Duration(milliseconds: 400));
              } catch (_) {}
              if (!firstHeaderReady.isCompleted) {
                switchSingleStream = true;
                stopLoop = true;
                firstHeaderReady.complete(false);
                _apkCloseAllClients(activeClients);
                return;
              }
              activeMaxWorkers = 1;
              needRequeue = true;
              requeueDelayMs = 1500;
              throw const HttpException('Unexpected HTTP 200');
            }

            if (resp.statusCode != HttpStatus.partialContent) {
              final code = resp.statusCode;
              try {
                await resp.drain().timeout(const Duration(milliseconds: 400));
              } catch (_) {}
              if (code == 404 || code == 410) {
                await _apkDeletePartialIfUrlMatches(tmpFile, metaFile, partsDir, url);
                permanentFail = true;
                stopLoop = true;
                _apkCloseAllClients(activeClients);
                return;
              }
              if (code == 429 || code == 503) {
                activeMaxWorkers = 1;
                needRequeue = true;
                requeueDelayMs = 3000;
                throw HttpException('HTTP $code');
              }
              throw HttpException('HTTP $code');
            }

            final int? crStart = _apkParseContentRangeStart(resp.headers.value('content-range'));
            final int? crTotal = _apkParseContentRangeTotal(resp.headers.value('content-range'));
            final String respEtag = _normalizeEtag(resp.headers.value('etag') ?? '');
            final String respLastMod = (resp.headers.value('last-modified') ?? '').trim();

            final bool etagChanged = savedEtag.isNotEmpty && respEtag.isNotEmpty && savedEtag != respEtag;
            final bool lastModChanged = savedLastMod.isNotEmpty && respLastMod.isNotEmpty && savedLastMod != respLastMod;
            final bool totalChanged = total > 0 && crTotal != null && crTotal != total;
            if (etagChanged || lastModChanged || totalChanged) {
              try {
                await resp.drain().timeout(const Duration(milliseconds: 400));
              } catch (_) {}
              if (!restartedZero) {
                restartRequested = true;
                stopLoop = true;
                _apkCloseAllClients(activeClients);
                return;
              }
              permanentFail = true;
              stopLoop = true;
              _apkCloseAllClients(activeClients);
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
              throw const HttpException('Content-Range mismatch');
            }

            if (savedEtag.isEmpty && respEtag.isNotEmpty) savedEtag = respEtag;
            if (savedLastMod.isEmpty && respLastMod.isNotEmpty) savedLastMod = respLastMod;

            if (!firstHeaderReady.isCompleted) {
              await _apkSavePartialMeta(
                metaFile,
                url: url,
                versionName: versionName,
                totalBytes: total,
                downloadedBytes: committed,
                etag: savedEtag,
                lastModified: savedLastMod,
                chunkSize: chunkSize,
              );
              if (!firstHeaderReady.isCompleted) {
                firstHeaderReady.complete(!isCancelled() && !stopLoop);
              }
            }
            if (isCancelled() || stopLoop) return;

            segRaf = await seg.partFile.open(mode: seg.bytes > 0 ? FileMode.append : FileMode.write);
            final writeBuf = BytesBuilder(copy: false);
            final DateTime segStart = DateTime.now();
            DateTime winStart = segStart;
            int winBytes = 0;
            DateTime wpStart = segStart;
            int wpBytes = 0;
            final int remNeeded = seg.length - seg.bytes;
            int gotThisResp = 0;

            try {
              await for (final chunk in resp.timeout(const Duration(seconds: 25))) {
                if (isCancelled() || stopLoop) break;
                final int take = math.min(chunk.length, remNeeded - gotThisResp);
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
                attemptBytes += take;
                bytesSinceSpeed += take;
                winBytes += take;
                wpBytes += take;
                lastGlobalProgressAt = DateTime.now();

                if (writeBuf.length >= workerFlushLimit) {
                  final outBytes = writeBuf.takeBytes();
                  await segRaf.writeFrom(outBytes);
                  flushedBytes += outBytes.length;
                  if (attemptBytes >= 128 * 1024) {
                    globalConsecFail = 0;
                    resetGlobal = true;
                  }
                }

                final now = DateTime.now();
                final double wpSec = now.difference(wpStart).inMilliseconds / 1000.0;
                if (wpSec >= 0.8) {
                  if (wpBytes >= 128 * 1024) {
                    final double wBps = wpBytes / wpSec;
                    if (wBps > peakWorkerBps) peakWorkerBps = wBps;
                  }
                  wpStart = now;
                  wpBytes = 0;
                }

                final double winSec = now.difference(winStart).inMilliseconds / 1000.0;
                if (winSec >= 10.0) {
                  final double winBps = winBytes / winSec;
                  final double totalSec = now.difference(segStart).inMilliseconds / 1000.0;
                  final double threshBps = peakWorkerBps >= 220 * 1024
                      ? math.min(150.0 * 1024, math.max(56.0 * 1024, peakWorkerBps * 0.22))
                      : 48.0 * 1024;
                  final bool allowWd = seg.slowReconnects < 2 ||
                      (seg.slowReconnects < 3 && seg.lastSlowBps >= 85.0 * 1024);
                  if (totalSec >= 8.0 && allowWd && winBps < threshBps) {
                    seg.lastSlowBps = winBps;
                    slowTriggered = true;
                    throw const _ApkSlowStreamException('Low speed');
                  }
                  winStart = now;
                  winBytes = 0;
                }

                pushUi();
                if (gotThisResp >= remNeeded) break;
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

            if (isCancelled() || stopLoop) return;

            if (flushedBytes >= seg.length) {
              seg.bytes = seg.length;
              seg.done = true;
              globalConsecFail = 0;
              pushUi(force: true);
              await scheduleMerge();
              continue;
            }

            seg.bytes = flushedBytes;
            needRequeue = true;
            if (attemptBytes >= 128 * 1024) {
              globalConsecFail = 0;
              requeueDelayMs = 150;
            } else {
              throw const HttpException('Segment closed early');
            }
          } catch (_) {
            try {
              await segRaf?.close();
            } catch (_) {}
            if (client != null) {
              try {
                client.close(force: true);
              } catch (_) {}
              activeClients.remove(client);
            }
            if (isCancelled() || stopLoop) return;

            try {
              if (await seg.partFile.exists()) {
                final int fLen = await seg.partFile.length();
                if (fLen > flushedBytes) {
                  await _apkTruncateFileTo(seg.partFile, flushedBytes);
                  seg.bytes = flushedBytes;
                } else {
                  seg.bytes = fLen;
                }
              } else {
                seg.bytes = 0;
              }
            } catch (_) {}

            retryQueue.insert(0, seg);

            if (slowTriggered) {
              seg.slowReconnects++;
              if (!await _apkSleepMs(300, isCancelled)) return;
              continue;
            }
            if (resetGlobal || attemptBytes >= 128 * 1024) {
              globalConsecFail = 0;
              if (!await _apkSleepMs(requeueDelayMs > 0 ? requeueDelayMs : 350, isCancelled)) {
                return;
              }
              continue;
            }
            globalConsecFail++;
            if (globalConsecFail > backoffSecs.length &&
                DateTime.now().difference(lastGlobalProgressAt) >= const Duration(seconds: 12)) {
              enterWaiting = true;
              stopLoop = true;
              _apkCloseAllClients(activeClients);
              return;
            }
            final int waitSec = requeueDelayMs > 0
                ? math.max(1, (requeueDelayMs / 1000).ceil())
                : backoffSecs[math.min(globalConsecFail, backoffSecs.length) - 1];
            if (DateTime.now().difference(lastGlobalProgressAt) >= const Duration(seconds: 3)) {
              pushUi(
                force: true,
                statusText:
                    'လိုင်းခဏပြတ် — ${waitSec}s အကြာ အလိုအလျောက် ပြန်ဆက်မည် (${math.min(globalConsecFail, backoffSecs.length)}/${backoffSecs.length})',
              );
            }
            if (!await _apkSleepMs(waitSec * 1000, isCancelled)) return;
            continue;
          } finally {
            if (client != null) {
              try {
                client.close(force: true);
              } catch (_) {}
              activeClients.remove(client);
            }
            if (needRequeue && !seg.done && !retryQueue.contains(seg) && !stopLoop && !isCancelled()) {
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
    if (rangeOk && !stopLoop && !isCancelled() && activeMaxWorkers > 1) {
      for (int wid = 1; wid < activeMaxWorkers; wid++) {
        allWorkers.add(workerLoop(wid));
      }
    }
    await Future.wait(allWorkers);
    await mergeChain;

    if (isCancelled()) return _ApkDlOutcome.canceled;
    if (permanentFail) return _ApkDlOutcome.permanentError;
    if (restartRequested && !restartedZero) {
      restartedZero = true;
      committed = 0;
      savedEtag = '';
      savedLastMod = '';
      await _apkDeletePartialFiles(tmpFile, metaFile, partsDir);
      continue;
    }
    if (switchSingleStream) {
      await _apkDeletePartsDir(partsDir);
      return _downloadApkSingleStream(
        url: url,
        isVps: true,
        versionName: versionName,
        tmpFile: tmpFile,
        metaFile: metaFile,
        finalFile: finalFile,
        partsDir: partsDir,
        activeClients: activeClients,
        isCancelled: isCancelled,
        onProgress: onProgress,
        allowRangeResume: false,
        initialTotal: total,
      );
    }
    if (enterWaiting) {
      return _ApkDlOutcome.transientWaiting;
    }
    if (committed < total) {
      if (!await _apkSleepMs(250, isCancelled)) return _ApkDlOutcome.canceled;
      continue;
    }
    break;
  }

  if (isCancelled()) return _ApkDlOutcome.canceled;
  final bool sizeOk = total <= 0 || committed == total;
  if (sizeOk && await _apkValidateFile(tmpFile)) {
    if (await finalFile.exists()) {
      try {
        await finalFile.delete();
      } catch (_) {}
    }
    await tmpFile.rename(finalFile.path);
    try {
      if (await metaFile.exists()) await metaFile.delete();
    } catch (_) {}
    await _apkDeletePartsDir(partsDir);
    onProgress(
      downloaded: committed,
      total: total > 0 ? total : committed,
      speedMbps: 0.0,
    );
    return _ApkDlOutcome.success;
  }
  await _apkDeletePartialFiles(tmpFile, metaFile, partsDir);
  return _ApkDlOutcome.permanentError;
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
  bool _isWaitingNetwork = false;
  bool _isCheckingServer = false;
  bool _canceled = false;
  int _downloadGen = 0;
  double _progress = 0.0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  double _speedMbps = 0.0;
  bool _hasValidLocalApk = false;
  bool _installAttempted = false;
  String? _statusMessage;
  bool _isErrorStatus = false;
  final Set<HttpClient> _activeClients = <HttpClient>{};
  Future<void>? _activeForceTask;
  Timer? _autoWaitTimer;
  String _waitProbeUrl = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _checkExistingApk();
  }

  @override
  void dispose() {
    _canceled = true;
    _downloadGen++;
    _autoWaitTimer?.cancel();
    _autoWaitTimer = null;
    _apkCloseAllClients(_activeClients);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      if (_isWaitingNetwork && !_isDownloading && _waitProbeUrl.isNotEmpty) {
        unawaited(_probeAndAutoResumeForce());
      }
      if (_installAttempted && !_isDownloading && !_isWaitingNetwork) {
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

  String _fmtMB(int bytes) {
    if (bytes <= 0) return '0.0 MB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  void _stopWaitTimer() {
    _autoWaitTimer?.cancel();
    _autoWaitTimer = null;
  }

  void _pauseForceDownload() {
    _canceled = true;
    _downloadGen++;
    _stopWaitTimer();
    _apkCloseAllClients(_activeClients);
    if (mounted) {
      setState(() {
        _isDownloading = false;
        _isWaitingNetwork = false;
        _speedMbps = 0.0;
        _isErrorStatus = false;
        _statusMessage = 'Update ခဏရပ်ထားပါသည် — ဆက်ဒေါင်းမည် နှိပ်၍ ပြန်ဆက်နိုင်ပါသည်။';
      });
    }
  }

  void _startWaitForNetworkForce(String probeUrl) {
    _waitProbeUrl = probeUrl;
    _stopWaitTimer();
    if (!mounted) return;
    setState(() {
      _isDownloading = false;
      _isWaitingNetwork = true;
      _speedMbps = 0.0;
      _isErrorStatus = false;
      _statusMessage =
          'အင်တာနက်လိုင်း ပြန်တက်ရန် စောင့်နေပါသည် — လိုင်းရသည်နှင့် အလိုအလျောက် ဆက်ဒေါင်းပါမည်။';
    });
    _autoWaitTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      unawaited(_probeAndAutoResumeForce());
    });
  }

  Future<void> _probeAndAutoResumeForce() async {
    if (!mounted || _isDownloading || !_isWaitingNetwork || _waitProbeUrl.isEmpty) return;
    final ok = await _apkProbeUrlReachable(_waitProbeUrl);
    if (ok && mounted && !_isDownloading && _isWaitingNetwork) {
      _stopWaitTimer();
      unawaited(_downloadAndInstall(autoTriggered: true));
    }
  }


  Future<_ApkDlOutcome> _downloadForceFromUrl(
    String url, {
    required bool isVps,
    required int myGen,
  }) {
    return _downloadApkSmart(
      url: url,
      isVps: isVps,
      versionName: widget.info.versionName.trim(),
      saveDirPath: _saveDirPath,
      saveApkPath: _saveApkPath,
      activeClients: _activeClients,
      isCancelled: () => _canceled || _downloadGen != myGen || !mounted,
      onProgress: ({
        required int downloaded,
        required int total,
        required double speedMbps,
        String? statusText,
      }) {
        if (!mounted || _canceled || _downloadGen != myGen) return;
        setState(() {
          _isErrorStatus = false;
          _downloadedBytes = downloaded;
          _totalBytes = total;
          _speedMbps = speedMbps;
          if (total > 0) {
            _progress = (downloaded / total).clamp(
              0.0,
              (speedMbps == 0.0 && downloaded == total) ? 1.0 : 0.99,
            );
          }
          if (statusText != null && statusText.isNotEmpty) {
            _statusMessage = statusText;
          } else if (isVps) {
            _statusMessage = '⬇️ VPS မှ ဗားရှင်းအသစ် (${widget.info.versionName}) ဒေါင်းနေပါသည်...';
          } else {
            _statusMessage = '⬇️ ဆိုင် Server (LAN) မှ (${widget.info.versionName}) ဒေါင်းနေပါသည်...';
          }
        });
      },
    );
  }

  Future<void> _downloadAndInstall({bool autoTriggered = false}) async {
    if (_isDownloading) return;
    _stopWaitTimer();
    _canceled = false;
    final int myGen = ++_downloadGen;

    setState(() {
      _isDownloading = true;
      _isWaitingNetwork = false;
      _isErrorStatus = false;
      _speedMbps = 0.0;
      _statusMessage = autoTriggered
          ? 'လိုင်းပြန်ရပြီ — အလိုအလျောက် ဆက်ဒေါင်းနေပါသည်...'
          : '⬇️ ဗားရှင်းအသစ် (${widget.info.versionName}) APK ချိတ်ဆက်နေပါသည်...';
    });

    final candidateUrls = <String>[];
    final vpsCandidates = <String>{};
    try {
      final uri = Uri.parse(widget.info.apkUrl);
      final tail = '${uri.path}${uri.hasQuery ? '?${uri.query}' : ''}';
      candidateUrls.add('http://10.10.10.10:1000$tail');
      candidateUrls.add('http://127.0.0.1:1000$tail');
      candidateUrls.add('http://192.168.1.50:1000$tail');
      if (!candidateUrls.contains(widget.info.apkUrl)) {
        candidateUrls.add(widget.info.apkUrl);
        if (uri.scheme == 'https') vpsCandidates.add(widget.info.apkUrl);
      }
    } catch (_) {
      candidateUrls.add(widget.info.apkUrl);
    }
    final vpsApk = OfflineCacheService.instance.vpsApkUrl.trim();
    if (vpsApk.isNotEmpty) {
      vpsCandidates.add(vpsApk);
      if (!candidateUrls.contains(vpsApk)) {
        candidateUrls.add(vpsApk);
      }
    }

    final Future<void>? prevTask = _activeForceTask;
    final Completer<void> taskDone = Completer<void>();
    final Future<void> myTask = taskDone.future;
    _activeForceTask = myTask;
    try {
        if (prevTask != null) {
          try {
            await prevTask.timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
        if (_canceled || _downloadGen != myGen || !mounted) return;

        final saveDir = Directory(_saveDirPath);
        try {
          if (!await saveDir.exists()) {
            await saveDir.create(recursive: true);
          }
        } catch (_) {}

        bool downloadOk = false;
        String lastTransientVpsUrl = '';

        for (final url in candidateUrls) {
          if (_canceled || _downloadGen != myGen || !mounted) return;
          final bool isVps = vpsCandidates.contains(url) ||
              url.toLowerCase().startsWith('https://');
          final outcome = await _downloadForceFromUrl(url, isVps: isVps, myGen: myGen);
          if (outcome == _ApkDlOutcome.success) {
            downloadOk = true;
            break;
          }
          if (outcome == _ApkDlOutcome.canceled) {
            return;
          }
          if (outcome == _ApkDlOutcome.transientWaiting && isVps) {
            lastTransientVpsUrl = url;
          }
        }

        if (!mounted || _downloadGen != myGen) return;

        if (downloadOk) {
          setState(() {
            _isDownloading = false;
            _isWaitingNetwork = false;
            _hasValidLocalApk = true;
            _speedMbps = 0.0;
          });
          await Future.delayed(const Duration(milliseconds: 350));
          if (mounted && !_canceled && _downloadGen == myGen) {
            await _launchApkInstaller();
          }
          return;
        }

        if (lastTransientVpsUrl.isNotEmpty) {
          _startWaitForNetworkForce(lastTransientVpsUrl);
          return;
        }

        setState(() {
          _isDownloading = false;
          _isWaitingNetwork = false;
          _speedMbps = 0.0;
          _isErrorStatus = true;
          _statusMessage =
              '⚠️ Update APK ဒေါင်းလုဒ်ဆွဲ၍ မအောင်မြင်ပါ — ဆိုင် Wi-Fi (သို့) အင်တာနက်လိုင်း စစ်ဆေးပြီး ပြန်စမ်းပါ။';
        });
    } finally {
      if (identical(_activeForceTask, myTask)) {
        _activeForceTask = null;
      }
      if (!taskDone.isCompleted) {
        taskDone.complete();
      }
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
        backgroundColor: const Color(0xFF09090B),
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: const Color(0xFF141419),
                    borderRadius: BorderRadius.circular(4),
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
                          color: const Color(0xFF09090B),
                          borderRadius: BorderRadius.circular(3),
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
                          color: const Color(0xFF09090B),
                          borderRadius: BorderRadius.circular(3),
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
                      if (_isDownloading || _isWaitingNetwork) ...[
                        const SizedBox(height: 16),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: _progress > 0 ? _progress : null,
                            minHeight: 7,
                            backgroundColor: const Color(0xFF21262D),
                            color: _isWaitingNetwork
                                ? const Color(0xFFF59E0B)
                                : const Color(0xFF00E676),
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          '${(_progress * 100).toStringAsFixed(0)}%'
                          '${_totalBytes > 0 ? "  •  ${_fmtMB(_downloadedBytes)} / ${_fmtMB(_totalBytes)}" : (_downloadedBytes > 0 ? "  •  ${_fmtMB(_downloadedBytes)}" : "")}'
                          '${_speedMbps >= 0.05 ? "  •  ${_speedMbps.toStringAsFixed(2)} MB/s" : ""}',
                          style: TextStyle(
                            color: _isWaitingNetwork
                                ? const Color(0xFFFBBF24)
                                : const Color(0xFF00E676),
                            fontWeight: FontWeight.bold,
                            fontSize: 12,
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
                            borderRadius: BorderRadius.circular(3),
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
                              borderRadius: BorderRadius.circular(3),
                            ),
                          ),
                          onPressed: _isDownloading
                              ? _pauseForceDownload
                              : () => _downloadAndInstall(),
                          icon: Icon(
                            _isDownloading
                                ? Icons.pause_rounded
                                : (_isWaitingNetwork || _installAttempted
                                    ? Icons.refresh_rounded
                                    : Icons.download_rounded),
                            size: 18,
                            color: Colors.white,
                          ),
                          label: Text(
                            _isDownloading
                                ? 'ခဏရပ်မည် (ဒေါင်းနေသည်...)'
                                : (_isWaitingNetwork
                                    ? 'အခုပြန်စမ်းမည် (လိုင်းစောင့်နေသည်)'
                                    : (_installAttempted
                                        ? 'APK ပြန်ဒေါင်းပြီး Update မည်'
                                        : (_downloadedBytes > 0
                                            ? 'ဆက်ဒေါင်းပြီး Install လုပ်မည်'
                                            : 'အခုပဲ Update ဒေါင်းပြီး Install လုပ်မည်'))),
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
                                borderRadius: BorderRadius.circular(3),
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


// ============================================================================
// 📥 DIRECT IN-APP APK DOWNLOAD & AUTO-INSTALL DIALOG
//    Bypasses the Downloader Queue tab completely. Tries Shop LAN first, then
//    automatically falls back to the VPS Share Link when LAN is offline.
// ============================================================================
class _DirectApkDownloadDialog extends StatefulWidget {
  final bool preferVpsOnly;
  final String? overrideVpsUrl;
  final String? versionName;

  const _DirectApkDownloadDialog({
    this.preferVpsOnly = false,
    this.overrideVpsUrl,
    this.versionName,
  });

  @override
  State<_DirectApkDownloadDialog> createState() => _DirectApkDownloadDialogState();
}

class _DirectApkDownloadDialogState extends State<_DirectApkDownloadDialog>
    with WidgetsBindingObserver {
  static const String _saveDirPath = '/storage/emulated/0/Download/.Dataplus';
  static const String _saveApkPath = '/storage/emulated/0/Download/.Dataplus/dataplus_update.apk';

  bool _isDownloading = false;
  bool _isWaitingNetwork = false;
  bool _isDone = false;
  bool _isError = false;
  bool _canceled = false;
  int _downloadGen = 0;
  double _progress = 0.0;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  double _speedMbps = 0.0;
  String _sourceLabel = 'စစ်ဆေးနေသည်...';
  String _statusText = 'ဆိုင် Server နှင့် VPS ချိတ်ဆက်မှု စစ်ဆေးနေပါသည်...';
  static Future<void>? _activeDirectTask;
  final Set<HttpClient> _activeClients = <HttpClient>{};
  Timer? _autoWaitTimer;
  String _waitProbeUrl = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startAutoDownload();
  }

  @override
  void dispose() {
    _canceled = true;
    _downloadGen++;
    _autoWaitTimer?.cancel();
    _autoWaitTimer = null;
    _apkCloseAllClients(_activeClients);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        mounted &&
        _isWaitingNetwork &&
        !_isDownloading &&
        !_canceled &&
        _waitProbeUrl.isNotEmpty) {
      unawaited(_probeAndAutoResumeDirect());
    }
  }

  void _stopDirectWaitTimer() {
    _autoWaitTimer?.cancel();
    _autoWaitTimer = null;
  }


  void _startWaitForNetworkDirect(String probeUrl) {
    _waitProbeUrl = probeUrl;
    _stopDirectWaitTimer();
    if (!mounted || _canceled) return;
    setState(() {
      _isDownloading = false;
      _isWaitingNetwork = true;
      _isError = false;
      _speedMbps = 0.0;
      _sourceLabel = 'လိုင်းစောင့်နေ';
      _statusText =
          'အင်တာနက်လိုင်း ပြန်တက်ရန် စောင့်နေပါသည် — လိုင်းရသည်နှင့် အလိုအလျောက် ဆက်ဒေါင်းပါမည်။';
    });
    _autoWaitTimer = Timer.periodic(const Duration(seconds: 6), (_) {
      unawaited(_probeAndAutoResumeDirect());
    });
  }

  Future<void> _probeAndAutoResumeDirect() async {
    if (!mounted || _canceled || _isDownloading || !_isWaitingNetwork || _waitProbeUrl.isEmpty) {
      return;
    }
    final ok = await _apkProbeUrlReachable(_waitProbeUrl);
    if (ok && mounted && !_canceled && !_isDownloading && _isWaitingNetwork) {
      _stopDirectWaitTimer();
      unawaited(_startAutoDownload(autoTriggered: true));
    }
  }

  String _fmtMB(int bytes) {
    if (bytes <= 0) return '0.0 MB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<bool> _isApkFileValid(File f) async {
    try {
      if (!await f.exists()) return false;
      final len = await f.length();
      if (len < 512 * 1024) return false;
      final raf = await f.open();
      final header = await raf.read(2);
      await raf.close();
      return header.length == 2 && header[0] == 0x50 && header[1] == 0x4B; // 'PK'
    } catch (_) {
      return false;
    }
  }

  Future<String?> _findFastLanApkUrl() async {
    final activeHost = OfflineCacheService.instance.activeUpstreamHost;
    final hosts = <String>[
      if (activeHost != null && activeHost.isNotEmpty) activeHost,
      '10.10.10.10',
      '127.0.0.1',
      '192.168.1.50',
    ].toSet().toList();

    Future<String?> probeHost(String host) async {
      HttpClient? c;
      try {
        c = HttpClient()..connectionTimeout = const Duration(milliseconds: 1100);
        final uri = Uri.parse('http://$host:1000/dataplus.apk');
        final req = await c.getUrl(uri);
        req.headers.set('Range', 'bytes=0-0');
        req.headers.set('Cache-Control', 'no-cache');
        final resp = await req.close().timeout(const Duration(milliseconds: 1700));
        final code = resp.statusCode;
        try {
          await resp.drain().timeout(const Duration(milliseconds: 300));
        } catch (_) {}
        c.close(force: true);
        if (code == HttpStatus.ok || code == HttpStatus.partialContent) {
          return uri.toString();
        }
      } catch (_) {
        try {
          c?.close(force: true);
        } catch (_) {}
      }
      return null;
    }

    // If OfflineCacheService already knows LAN is live, check that host immediately
    if (OfflineCacheService.instance.isOnline && activeHost != null && activeHost.isNotEmpty) {
      final hit = await probeHost(activeHost);
      if (hit != null) return hit;
    }

    // Otherwise probe all LAN candidates in parallel (~1.7s worst case when server is off)
    final results = await Future.wait(hosts.map(probeHost));
    for (final hit in results) {
      if (hit != null) return hit;
    }
    return null;
  }

  Future<_ApkDlOutcome> _downloadFromUrl(
    String url, {
    required bool isVps,
    required int myGen,
  }) {
    if (mounted && !_canceled && _downloadGen == myGen) {
      setState(() {
        _sourceLabel = isVps ? '🌐 VPS Online' : '🏠 Shop LAN';
        _isError = false;
      });
    }
    return _downloadApkSmart(
      url: url,
      isVps: isVps,
      versionName: (widget.versionName ?? '').trim(),
      saveDirPath: _saveDirPath,
      saveApkPath: _saveApkPath,
      activeClients: _activeClients,
      isCancelled: () => _canceled || _downloadGen != myGen || !mounted,
      onProgress: ({
        required int downloaded,
        required int total,
        required double speedMbps,
        String? statusText,
      }) {
        if (!mounted || _canceled || _downloadGen != myGen) return;
        setState(() {
          _sourceLabel = isVps ? '🌐 VPS Online' : '🏠 Shop LAN';
          _isError = false;
          _downloadedBytes = downloaded;
          _totalBytes = total;
          _speedMbps = speedMbps;
          if (total > 0) {
            _progress = (downloaded / total).clamp(
              0.0,
              (speedMbps == 0.0 && downloaded == total) ? 1.0 : 0.99,
            );
          }
          if (statusText != null && statusText.isNotEmpty) {
            _statusText = statusText;
          } else if (isVps) {
            _statusText = 'Server ပိတ်ထားသဖြင့် VPS မှ dataplus.apk ဒေါင်းနေပါသည်...';
          } else {
            _statusText = 'ဆိုင် Server (LAN) မှ dataplus.apk ဒေါင်းနေပါသည်...';
          }
        });
      },
    );
  }

  Future<void> _launchInstaller() async {
    final apkFile = File(_saveApkPath);
    if (!await _isApkFileValid(apkFile)) {
      if (mounted) {
        setState(() {
          _isError = true;
          _statusText = '⚠️ APK ဖိုင် မပြည့်စုံပါ — ပြန်လည်ဒေါင်းလုဒ်ဆွဲပေးပါ။';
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

    if (mounted) {
      setState(() {
        _isError = !launched;
        _statusText = launched
            ? '✅ ဒေါင်းလုဒ်ပြီးပါပြီ — Install မျက်နှာပြင် ဖွင့်ပေးနေပါသည်...'
            : '⚠️ Installer ဖွင့်မရပါ — "Install unknown apps" ခွင့်ပြုပြီး "Install ဖွင့်မည်" ကို ထပ်နှိပ်ပါ။';
      });
    }
  }

  Future<void> _startAutoDownload({bool autoTriggered = false}) async {
    if (_isDownloading) return;
    _stopDirectWaitTimer();
    _canceled = false;
    final int myGen = ++_downloadGen;

    setState(() {
      _isDownloading = true;
      _isWaitingNetwork = false;
      _isDone = false;
      _isError = false;
      _speedMbps = 0.0;
      _sourceLabel = autoTriggered ? '🌐 ပြန်ဆက်နေ' : 'စစ်ဆေးနေသည်...';
      _statusText = autoTriggered
          ? 'လိုင်းပြန်ရပြီ — အလိုအလျောက် ဆက်ဒေါင်းနေပါသည်...'
          : 'ဆိုင် Server နှင့် ချိတ်ဆက်မှု စစ်ဆေးနေပါသည်...';
    });

    final Future<void>? prevTask = _activeDirectTask;
    final Completer<void> taskDone = Completer<void>();
    final Future<void> myTask = taskDone.future;
    _activeDirectTask = myTask;
    try {
        if (prevTask != null) {
          try {
            await prevTask.timeout(const Duration(seconds: 5));
          } catch (_) {}
        }
        if (_canceled || _downloadGen != myGen || !mounted) return;

        bool ok = false;
        String vpsWaitUrl = '';

        // 1. Try Shop LAN first unless explicitly requested from VPS update prompt
        if (!widget.preferVpsOnly) {
          final lanUrl = await _findFastLanApkUrl();
          if (_canceled || _downloadGen != myGen || !mounted) return;
          if (lanUrl != null) {
            final lanOut = await _downloadFromUrl(lanUrl, isVps: false, myGen: myGen);
            if (lanOut == _ApkDlOutcome.success) {
              ok = true;
            } else if (lanOut == _ApkDlOutcome.canceled) {
              return;
            }
          }
        }

        // 2. Download from VPS share link with Range resume + auto-retry
        if (!ok && !_canceled && _downloadGen == myGen && mounted) {
          final vpsUrl = (widget.overrideVpsUrl != null && widget.overrideVpsUrl!.trim().isNotEmpty)
              ? widget.overrideVpsUrl!.trim()
              : OfflineCacheService.instance.vpsApkUrl.trim();
          if (vpsUrl.isNotEmpty) {
            final vpsOut = await _downloadFromUrl(vpsUrl, isVps: true, myGen: myGen);
            if (vpsOut == _ApkDlOutcome.success) {
              ok = true;
            } else if (vpsOut == _ApkDlOutcome.canceled) {
              return;
            } else if (vpsOut == _ApkDlOutcome.transientWaiting) {
              vpsWaitUrl = vpsUrl;
            }
          }
        }

        if (_canceled || _downloadGen != myGen || !mounted) return;

        if (ok) {
          setState(() {
            _isDownloading = false;
            _isWaitingNetwork = false;
            _isDone = true;
            _isError = false;
          });
          await Future.delayed(const Duration(milliseconds: 250));
          if (mounted && !_canceled && _downloadGen == myGen) {
            await _launchInstaller();
          }
          return;
        }

        if (vpsWaitUrl.isNotEmpty) {
          _startWaitForNetworkDirect(vpsWaitUrl);
          return;
        }

        setState(() {
          _isDownloading = false;
          _isWaitingNetwork = false;
          _isDone = false;
          _isError = true;
          _sourceLabel = 'ချိတ်ဆက်မရပါ';
          _statusText =
              '❌ ဆိုင် Server ပိတ်ထားပြီး အင်တာနက်လိုင်းလည်း ချိတ်ဆက်မရပါ — Wi-Fi / SIM Data စစ်ဆေးပြီး ပြန်စမ်းပါ။';
        });
    } finally {
      if (identical(_activeDirectTask, myTask)) {
        _activeDirectTask = null;
      }
      if (!taskDone.isCompleted) {
        taskDone.complete();
      }
    }
  }

  void _cancelAndClose() {
    // Keep partial .tmp + .meta.json on disk so reopening resumes automatically!
    _canceled = true;
    _downloadGen++;
    _stopDirectWaitTimer();
    _apkCloseAllClients(_activeClients);
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final pct = (_progress * 100).clamp(0, 100).round();
    final sizeLine = _totalBytes > 0
        ? '${_fmtMB(_downloadedBytes)} / ${_fmtMB(_totalBytes)}'
        : (_downloadedBytes > 0 ? _fmtMB(_downloadedBytes) : '');
    final speedPart = _speedMbps >= 0.05 ? ' • ${_speedMbps.toStringAsFixed(2)} MB/s' : '';

    return PopScope(
      canPop: !_isDownloading,
      child: Dialog(
        backgroundColor: const Color(0xFF141419),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(4),
          side: BorderSide(
            color: _isError
                ? const Color(0xFFEF4444)
                : (_isDone ? const Color(0xFF10B981) : const Color(0xFFF59E0B)),
            width: 1.2,
          ),
        ),
        insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      _isError
                          ? Icons.error_outline_rounded
                          : (_isDone
                              ? Icons.check_circle_rounded
                              : Icons.android_rounded),
                      color: _isError
                          ? const Color(0xFFF87171)
                          : (_isDone ? const Color(0xFF10B981) : const Color(0xFFF59E0B)),
                      size: 22,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        (widget.versionName != null && widget.versionName!.trim().isNotEmpty)
                            ? 'DATA PLUS v${widget.versionName!.trim()}'
                            : 'DATA PLUS App (dataplus.apk)',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: const Color(0xFF09090B),
                        borderRadius: BorderRadius.circular(2),
                        border: Border.all(color: const Color(0xFF3F3F46)),
                      ),
                      child: Text(
                        _sourceLabel,
                        style: const TextStyle(
                          color: Color(0xFF7DD3FC),
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  _statusText,
                  style: TextStyle(
                    color: _isError ? const Color(0xFFFCA5A5) : const Color(0xFFD4D4D8),
                    fontSize: 12,
                    height: 1.4,
                  ),
                ),
                if (_isDownloading || _isWaitingNetwork || _isDone) ...[
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '$pct%',
                        style: const TextStyle(
                          color: Color(0xFF10B981),
                          fontSize: 15,
                          fontWeight: FontWeight.w900,
                          fontFamily: 'monospace',
                        ),
                      ),
                      Text(
                        '$sizeLine$speedPart',
                        style: const TextStyle(
                          color: Color(0xFFA1A1AA),
                          fontSize: 11,
                          fontFamily: 'monospace',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: (_isDone || _progress > 0) ? _progress : null,
                      minHeight: 6,
                      backgroundColor: const Color(0xFF27272A),
                      color: _isWaitingNetwork
                          ? const Color(0xFFF59E0B)
                          : const Color(0xFF10B981),
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (_isDownloading)
                      TextButton(
                        onPressed: _cancelAndClose,
                        style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFFFCA5A5),
                        ),
                        child: const Text('ပယ်ဖျက်မည်', style: TextStyle(fontWeight: FontWeight.w700)),
                      ),
                    if (!_isDownloading) ...[
                      TextButton(
                        onPressed: () => Navigator.of(context).pop(),
                        style: TextButton.styleFrom(
                          foregroundColor: const Color(0xFFA1A1AA),
                        ),
                        child: const Text('ပိတ်မည်', style: TextStyle(fontWeight: FontWeight.w700)),
                      ),
                      const SizedBox(width: 6),
                      if (_isDone)
                        ElevatedButton.icon(
                          onPressed: _launchInstaller,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF10B981),
                            foregroundColor: const Color(0xFF052E16),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
                          ),
                          icon: const Icon(Icons.install_mobile_rounded, size: 16),
                          label: const Text('Install ဖွင့်မည်', style: TextStyle(fontWeight: FontWeight.w800)),
                        )
                      else
                        ElevatedButton.icon(
                          onPressed: () => _startAutoDownload(),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFFF59E0B),
                            foregroundColor: const Color(0xFF09090B),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
                          ),
                          icon: const Icon(Icons.refresh_rounded, size: 16),
                          label: Text(
                            _isWaitingNetwork ? 'အခုပြန်စမ်း' : (_downloadedBytes > 0 ? 'ဆက်ဒေါင်းမည်' : 'ပြန်စမ်းမည်'),
                            style: const TextStyle(fontWeight: FontWeight.w800),
                          ),
                        ),
                    ],
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


// ============================================================================
// ⚙️ NATIVE SETTING SCREEN
//    Contains Profile (opens WebView /profile), Cache size/clear, & Update check.
//    Intentionally excludes App Ver and Download Link ထည့်ရန်.
// ============================================================================
class _NativeSettingScreen extends StatefulWidget {
  final VoidCallback onOpenProfile;

  const _NativeSettingScreen({required this.onOpenProfile});

  @override
  State<_NativeSettingScreen> createState() => _NativeSettingScreenState();
}

class _NativeSettingScreenState extends State<_NativeSettingScreen> {
  int _cacheBytes = -1;
  bool _loadingCache = true;
  bool _clearingCache = false;
  String _userName = '';

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  Future<void> _loadInfo() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = (prefs.getString('customer_name') ?? '').trim();
      if (mounted) {
        setState(() => _userName = saved.isEmpty ? 'Guest' : saved);
      }
    } catch (_) {}
    final bytes = await OfflineCacheService.instance.getCacheSizeBytes();
    if (mounted) {
      setState(() {
        _cacheBytes = bytes;
        _loadingCache = false;
      });
    }
  }

  String _fmtCache(int bytes) {
    if (bytes < 0) return 'တွက်နေသည်...';
    if (bytes == 0) return '0 MB';
    final gb = bytes / (1024 * 1024 * 1024);
    if (gb >= 1.0) return '${gb.toStringAsFixed(2)} GB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _clearCache() async {
    if (_clearingCache) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141419),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        title: const Text('Cache ရှင်းမည်လား?', style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold)),
        content: const Text('Offline Cache ကို ရှင်းပြီး ပြန်လည်စစ်ဆေးပါမည်။', style: TextStyle(color: Color(0xFFA1A1AA), fontSize: 13)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('မလုပ်တော့ပါ', style: TextStyle(color: Color(0xFFA1A1AA)))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('ရှင်းမည်', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _clearingCache = true);
    await OfflineCacheService.instance.clearOfflineCache(resyncAfter: true);
    await _loadInfo();
    if (mounted) {
      setState(() => _clearingCache = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('✅ Cache ရှင်းပြီးပါပြီ'), backgroundColor: Color(0xFF238636)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      appBar: AppBar(
        backgroundColor: const Color(0xFF141419),
        elevation: 0,
        automaticallyImplyLeading: false,
        title: const Row(
          children: [
            Icon(Icons.settings_rounded, color: Color(0xFFF59E0B), size: 20),
            SizedBox(width: 8),
            Text('SETTING', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w800)),
          ],
        ),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 10),
            child: Center(
              child: TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFFCA5A5),
                  backgroundColor: const Color(0xFF7F1D1D).withOpacity(0.35),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(3),
                    side: const BorderSide(color: Color(0xFFEF4444), width: 0.9),
                  ),
                ),
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 15, color: Color(0xFFFCA5A5)),
                label: const Text(
                  'ထွက်မည်',
                  style: TextStyle(
                    color: Color(0xFFFCA5A5),
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
          ),
        ],
        bottom: const PreferredSize(
          preferredSize: Size.fromHeight(1.5),
          child: Divider(height: 1.5, thickness: 1.5, color: Color(0xFFF59E0B)),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(12),
        children: [
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF141419),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: const Color(0xFF27272A)),
            ),
            child: ListTile(
              onTap: widget.onOpenProfile,
              leading: Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withOpacity(0.15),
                  borderRadius: BorderRadius.circular(4),
                ),
                child: const Icon(Icons.person_rounded, color: Color(0xFFF59E0B), size: 22),
              ),
              title: const Text('Profile', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 14.5)),
              subtitle: Text(_userName.isEmpty ? 'အကောင့်နှင့် ကူးယူမှတ်တမ်း' : '$_userName • ကူးယူမှတ်တမ်း', style: const TextStyle(color: Color(0xFFA1A1AA), fontSize: 12)),
              trailing: const Icon(Icons.chevron_right_rounded, color: Color(0xFFA1A1AA)),
            ),
          ),
          const SizedBox(height: 10),
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF141419),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: const Color(0xFF27272A)),
            ),
            child: Column(
              children: [
                ListTile(
                  leading: const Icon(Icons.storage_rounded, color: Color(0xFF38BDF8), size: 22),
                  title: const Text('Offline Cache', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14)),
                  subtitle: Text(_loadingCache ? 'စစ်ဆေးနေသည်...' : _fmtCache(_cacheBytes), style: const TextStyle(color: Color(0xFFA1A1AA), fontSize: 12)),
                  trailing: TextButton(
                    onPressed: _clearingCache ? null : _clearCache,
                    child: Text(_clearingCache ? 'ရှင်းနေသည်...' : 'ရှင်းမည်', style: const TextStyle(color: Color(0xFFF87171), fontWeight: FontWeight.w800)),
                  ),
                ),
                const Divider(height: 1, color: Color(0xFF27272A)),
                ListTile(
                  onTap: () => MainNavigationScreen.checkLocalServerUpdate(context, isManual: true),
                  leading: const Icon(Icons.system_update_rounded, color: Color(0xFF10B981), size: 22),
                  title: const Text('Update စစ်မည်', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14)),
                  subtitle: const Text('ဆိုင် Server ဗားရှင်းအသစ် စစ်ဆေးရန်', style: TextStyle(color: Color(0xFFA1A1AA), fontSize: 12)),
                  trailing: const Icon(Icons.chevron_right_rounded, color: Color(0xFFA1A1AA)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF141419),
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: const Color(0xFF27272A)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Developer Mode & USB Debugging',
                  style: TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 3),
                const Text(
                  'ဖွင့်ရန် အဆင့် (၂) ဆင့်:',
                  style: TextStyle(color: Color(0xFFA1A1AA), fontSize: 11.5),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF1F6FEB),
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                        ),
                        onPressed: () async {
                          bool opened = false;
                          try {
                            const miuiIntent = AndroidIntent(
                              action: 'android.intent.action.MAIN',
                              package: 'com.android.settings',
                              componentName: 'com.android.settings.Settings\$MyDeviceInfoActivity',
                              flags: <int>[Flag.FLAG_ACTIVITY_NEW_TASK],
                            );
                            if (await miuiIntent.canResolveActivity() == true) {
                              await miuiIntent.launch();
                              opened = true;
                            }
                          } catch (_) {}
                          if (!opened) {
                            try {
                              const infoIntent = AndroidIntent(
                                action: 'android.settings.DEVICE_INFO_SETTINGS',
                                flags: <int>[Flag.FLAG_ACTIVITY_NEW_TASK],
                              );
                              await infoIntent.launch();
                              opened = true;
                            } catch (_) {}
                          }
                          if (!opened) {
                            try {
                              const settingsIntent = AndroidIntent(
                                action: 'android.settings.SETTINGS',
                                flags: <int>[Flag.FLAG_ACTIVITY_NEW_TASK],
                              );
                              await settingsIntent.launch();
                            } catch (_) {}
                          }
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text("ℹ️ 'My device' > 'Detailed info and specs' ထဲမှ 'OS version' ကို ၇ ချက် နှိပ်ပါ"),
                                duration: Duration(seconds: 4),
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.phone_android, size: 15, color: Colors.white),
                        label: const Text('၁။ My device', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF238636),
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                        ),
                        onPressed: () async {
                          try {
                            const devIntent = AndroidIntent(
                              action: 'android.settings.APPLICATION_DEVELOPMENT_SETTINGS',
                              flags: <int>[Flag.FLAG_ACTIVITY_NEW_TASK],
                            );
                            await devIntent.launch();
                          } catch (_) {
                            const settingsIntent = AndroidIntent(
                              action: 'android.settings.SETTINGS',
                              flags: <int>[Flag.FLAG_ACTIVITY_NEW_TASK],
                            );
                            await settingsIntent.launch();
                          }
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text("⚡ Developer Options ထဲမှ 'USB debugging' ကို On ပေးပါ"),
                                duration: Duration(seconds: 3),
                              ),
                            );
                          }
                        },
                        icon: const Icon(Icons.adb_rounded, size: 15, color: Colors.white),
                        label: const Text('၂။ USB Debug', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
