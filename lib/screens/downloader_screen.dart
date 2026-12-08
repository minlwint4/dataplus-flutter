import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:android_intent_plus/flag.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import '../services/download_engine.dart';
import '../services/dp_stream_proxy.dart';
import '../services/watch_history_service.dart';
import '../services/offline_cache_service.dart';
import '../main.dart';

class DownloaderScreen extends StatefulWidget {
  const DownloaderScreen({super.key});

  static String? pendingCustomerName;
  static int pendingMovieCount = 0;
  static int pendingSeriesCount = 0;
  static String pendingServerUrl = 'http://10.10.10.10:1000';
  static bool hasPendingVoucher = false;

  static void setPendingVoucher({
    required String customerName,
    required int movieCount,
    required int seriesCount,
    required String serverUrl,
  }) {
    pendingCustomerName = customerName;
    pendingMovieCount = movieCount;
    pendingSeriesCount = seriesCount;
    pendingServerUrl = serverUrl;
    hasPendingVoucher = true;
  }

  @override
  State<DownloaderScreen> createState() => _DownloaderScreenState();
}

class _DownloaderScreenState extends State<DownloaderScreen> {
  final engine = DownloadEngine();
  final watchHistory = WatchHistoryService();
  late String currentTab;

  bool _wasDownloading = false;
  bool _isVoucherShowing = false;
  bool _isDuplicateDialogShowing = false;
  Player? _voicePlayer;

  @override
  void initState() {
    super.initState();
    currentTab = engine.activeTab.value;
    engine.activeTab.addListener(_handleTabChange);
    engine.addListener(_handleEngineStateChange);
    watchHistory.addListener(_handleWatchHistoryChanged);
    watchHistory.init();
    OfflineCacheService.instance.posterIndexVersion.addListener(_handlePosterIndexChanged);
    OfflineCacheService.instance.ensurePosterIndexReady();
    _updateOrientations(currentTab);

    if (engine.hasDuplicates) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _triggerDuplicateDialog();
      });
    }
  }

  void _handleWatchHistoryChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _handlePosterIndexChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _handleTabChange() {
    if (mounted) {
      setState(() {
        currentTab = engine.activeTab.value;
      });
      _updateOrientations(currentTab);
    }
  }

  void _handleEngineStateChange() {
    if (engine.hasDuplicates && !_isDuplicateDialogShowing && mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _triggerDuplicateDialog();
      });
    }

    final bool isDownloading = engine.downloads.any((d) => d.status == 'downloading' || engine.isDownloading);
    final int qCount = engine.downloads.where((d) => d.status != 'finished').length;
    final int fCount = engine.downloads.where((d) => d.status == 'finished').length;

    if (isDownloading) {
      _wasDownloading = true;
    } else if (_wasDownloading && qCount == 0 && fCount > 0) {
      _wasDownloading = false;
      _triggerVoucherAndVoice();
    }
  }

  // 🌟 Finished / Storage ထဲတွင် ရှိပြီးသား ဖိုင်အမည်တူ တွေ့ရှိပါက Overwrite / Ignore ရွေးချယ်ခိုင်းခြင်း
  Future<void> _triggerDuplicateDialog() async {
    if (!mounted || !engine.hasDuplicates || _isDuplicateDialogShowing) return;
    _isDuplicateDialogShowing = true;

    try {
      await showDialog(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => StatefulBuilder(
          builder: (context, setModalState) {
            final dups = List<DuplicateItem>.from(engine.duplicateQueue);
            final selectedCount = dups.where((d) => d.selected).length;
            final allSelected = dups.isNotEmpty && selectedCount == dups.length;

            return AlertDialog(
              backgroundColor: const Color(0xFF1E232B),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: const BorderSide(color: Color(0xFFD97706), width: 1.2),
              ),
              titlePadding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
              contentPadding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
              title: Row(
                children: [
                  const Icon(Icons.file_copy_rounded, color: Color(0xFFF59E0B), size: 22),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      "ဖိုင်ရှိပြီးသား တွေ့ရှိပါသည် (${dups.length})",
                      style: const TextStyle(color: Colors.white, fontSize: 14.5, fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: double.maxFinite,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      "အောက်ပါဖိုင်များသည် Finished / Storage ထဲတွင် ရှိပြီးသား ဖြစ်နေပါသည်။ အစားထိုးဒေါင်းမည် (Overwrite) လား ကျော်သွားမည် (Ignore) လား ရွေးချယ်ပါ -",
                      style: TextStyle(color: Color(0xFFC9D1D9), fontSize: 12),
                    ),
                    if (dups.length > 1) ...[
                      const SizedBox(height: 6),
                      InkWell(
                        onTap: () {
                          setModalState(() {
                            final nextVal = !allSelected;
                            for (var item in dups) {
                              item.selected = nextVal;
                            }
                          });
                        },
                        child: Row(
                          children: [
                            SizedBox(
                              width: 22,
                              height: 22,
                              child: Checkbox(
                                value: allSelected,
                                activeColor: const Color(0xFF00E676),
                                side: const BorderSide(color: Color(0xFF8B949E)),
                                onChanged: (val) {
                                  setModalState(() {
                                    final nextVal = val ?? false;
                                    for (var item in dups) {
                                      item.selected = nextVal;
                                    }
                                  });
                                },
                              ),
                            ),
                            const SizedBox(width: 6),
                            const Text(
                              "အားလုံး ရွေးချယ်မည် (Select All)",
                              style: TextStyle(color: Color(0xFF58A6FF), fontSize: 12, fontWeight: FontWeight.bold),
                            ),
                          ],
                        ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 240),
                      child: Container(
                        decoration: BoxDecoration(
                          color: const Color(0xFF0F1824),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: const Color(0xFF30363D)),
                        ),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: dups.length,
                          separatorBuilder: (_, __) => const Divider(color: Color(0xFF21262D), height: 1),
                          itemBuilder: (context, idx) {
                            final dup = dups[idx];
                            return CheckboxListTile(
                              value: dup.selected,
                              dense: true,
                              controlAffinity: ListTileControlAffinity.leading,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                              activeColor: const Color(0xFF00E676),
                              checkColor: Colors.black,
                              title: Text(
                                dup.name,
                                style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              subtitle: dup.existingSizeBytes > 0
                                  ? Text(
                                      "ရှိပြီးသားဆိုဒ်: ${_formatBytes(dup.existingSizeBytes)}",
                                      style: const TextStyle(color: Color(0xFF8B949E), fontSize: 10.5),
                                    )
                                  : null,
                              onChanged: (val) {
                                setModalState(() {
                                  dup.selected = val ?? false;
                                });
                              },
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actionsPadding: const EdgeInsets.fromLTRB(14, 4, 14, 12),
              actions: [
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          side: const BorderSide(color: Color(0xFF8B949E)),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: () {
                          engine.ignoreDuplicates(dups);
                          if (engine.downloads.where((d) => d.status != 'finished').isEmpty) {
                            DownloaderScreen.hasPendingVoucher = false;
                          }
                          Navigator.pop(ctx);
                        },
                        icon: const Icon(Icons.skip_next_rounded, size: 17, color: Color(0xFFC9D1D9)),
                        label: const Text(
                          "Ignore (ကျော်မည်)",
                          style: TextStyle(color: Color(0xFFC9D1D9), fontWeight: FontWeight.bold, fontSize: 12),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFFD97706),
                          disabledBackgroundColor: const Color(0xFF30363D),
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: selectedCount > 0
                            ? () {
                                final toOverwrite = dups.where((d) => d.selected).toList();
                                final toIgnore = dups.where((d) => !d.selected).toList();
                                if (toIgnore.isNotEmpty) {
                                  engine.ignoreDuplicates(toIgnore);
                                }
                                engine.overwriteDuplicates(toOverwrite, autoStart: true);
                                Navigator.pop(ctx);
                              }
                            : null,
                        icon: const Icon(Icons.refresh_rounded, size: 17, color: Colors.white),
                        label: Text(
                          dups.length > 1 ? "Overwrite ($selectedCount)" : "Overwrite (အစားထိုးမည်)",
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
      );
    } finally {
      _isDuplicateDialogShowing = false;
    }
  }

  void _triggerVoucherAndVoice() {
    if (!DownloaderScreen.hasPendingVoucher || _isVoucherShowing) return;

    Future.delayed(const Duration(milliseconds: 500), () {
      if (!mounted || !DownloaderScreen.hasPendingVoucher || _isVoucherShowing) return;

      _isVoucherShowing = true;
      _showVoucherDialog(
        customerName: DownloaderScreen.pendingCustomerName ?? 'Customer',
        movieCount: DownloaderScreen.pendingMovieCount,
        seriesCount: DownloaderScreen.pendingSeriesCount,
        serverUrl: DownloaderScreen.pendingServerUrl,
      ).then((_) {
        _isVoucherShowing = false;
        DownloaderScreen.hasPendingVoucher = false;
        _stopVoicePlayback();
      });
    });
  }

  Future<void> _playPhoneVoiceSequence(String serverUrl, int totalPrice) async {
    try {
      final List<String> targetServers = [
        serverUrl,
        'http://10.10.10.10:1000',
        'http://192.168.1.50:1000',
      ].toSet().toList();

      List<dynamic> files = [];
      String workingServer = serverUrl;

      for (final srv in targetServers) {
        if (srv.isEmpty) continue;
        try {
          final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1500);
          final req = await client.getUrl(Uri.parse('$srv/api/voice/price_files?price=$totalPrice'));
          final resp = await req.close();
          if (resp.statusCode == HttpStatus.ok) {
            final body = await resp.transform(utf8.decoder).join();
            final data = jsonDecode(body);
            files = data['files'] ?? [];
            workingServer = srv;
            client.close();
            if (files.isNotEmpty) break;
          } else {
            client.close();
          }
        } catch (_) {}
      }

      if (files.isEmpty || !mounted) return;

      await _stopVoicePlayback();
      final player = Player();
      _voicePlayer = player;

      for (final relativeUrl in files) {
        if (!_isVoucherShowing || !mounted || _voicePlayer != player) break;
        final fullUrl = '$workingServer$relativeUrl';

        try {
          final done = Completer<void>();
          late StreamSubscription<bool> sub;
          sub = player.stream.completed.listen((completed) {
            if (completed && !done.isCompleted) {
              done.complete();
            }
          });
          await player.open(Media(fullUrl), play: true);
          await done.future.timeout(const Duration(seconds: 8), onTimeout: () {});
          await sub.cancel();
          await Future.delayed(const Duration(milliseconds: 60));
        } catch (_) {}
      }

      if (_voicePlayer == player) {
        _voicePlayer = null;
        await player.dispose();
      }
    } catch (_) {}
  }

  Future<void> _stopVoicePlayback() async {
    try {
      final p = _voicePlayer;
      _voicePlayer = null;
      if (p != null) {
        await p.stop();
        await p.dispose();
      }
    } catch (_) {}
  }

  Future<void> _sendPrintJob(BuildContext ctx, String serverUrl, String customer, int mc, int sc) async {
    final List<String> targetServers = [
      serverUrl,
      'http://10.10.10.10:1000',
      'http://192.168.1.50:1000',
    ].toSet().toList();

    bool printSuccess = false;
    String lastError = "ဆာဗာသို့ ချိတ်ဆက်မရပါ";

    for (final target in targetServers) {
      if (target.isEmpty) continue;
      try {
        final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 2000);
        final req = await client.postUrl(Uri.parse('$target/api/voucher/print'));
        req.headers.set('Content-Type', 'application/json');
        req.add(utf8.encode(jsonEncode({
          'customer': customer,
          'movie_count': mc,
          'series_count': sc,
        })));
        final resp = await req.close();
        final respBody = await resp.transform(utf8.decoder).join();
        client.close();

        if (resp.statusCode == HttpStatus.ok) {
          printSuccess = true;
          break;
        } else {
          lastError = "Server ($target): HTTP ${resp.statusCode} - $respBody";
        }
      } catch (e) {
        lastError = "ချိတ်ဆက်မှုမအောင်မြင်ပါ ($target): $e";
      }
    }

    if (!ctx.mounted) return;

    if (printSuccess) {
      ScaffoldMessenger.of(ctx).showSnackBar(
        const SnackBar(
          content: Text("✅ ဘောက်ချာ ထုတ်ပြီးပါပြီ"),
          backgroundColor: Color(0xFF238636),
          duration: Duration(seconds: 2),
        ),
      );
    } else {
      ScaffoldMessenger.of(ctx).showSnackBar(
        SnackBar(
          content: Text("⚠️ $lastError"),
          backgroundColor: const Color(0xFFB91C1C),
          duration: const Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _showVoucherDialog({
    required String customerName,
    required int movieCount,
    required int seriesCount,
    required String serverUrl,
  }) async {
    final int mBundles = movieCount ~/ 4;
    final int mBundleCount = mBundles * 4;
    final int mBundlePrice = mBundles * 1000;
    final int mRemCount = movieCount % 4;
    final int mRemPrice = mRemCount * 300;
    final int movieTotal = mBundlePrice + mRemPrice;

    final int seriesRate;
    if (seriesCount >= 40) {
      seriesRate = 100;
    } else if (seriesCount >= 10) {
      seriesRate = 120;
    } else {
      seriesRate = 150;
    }
    final int seriesTotal = seriesCount * seriesRate;

    final int grandTotal = movieTotal + seriesTotal;
    final String nowStr = DateTime.now().toString().substring(0, 16);

    _playPhoneVoiceSequence(serverUrl, grandTotal);

    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E232B),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 0),
        contentPadding: const EdgeInsets.fromLTRB(20, 14, 20, 14),
        title: const Column(
          children: [
            Text(
              "DATA PLUS",
              style: TextStyle(
                color: Color(0xFF00E676),
                fontSize: 18,
                fontWeight: FontWeight.bold,
                letterSpacing: 2,
              ),
            ),
            SizedBox(height: 3),
            Text(
              "ငွေရှင်းပြေစာ (Voucher)",
              style: TextStyle(color: Color(0xFF8B949E), fontSize: 11),
            ),
            Divider(color: Color(0xFF30363D), height: 16),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text("Customer: $customerName", style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.bold)),
                  Text(nowStr, style: const TextStyle(color: Color(0xFF8B949E), fontSize: 11)),
                ],
              ),
              const SizedBox(height: 12),
              if (movieCount > 0) ...[
                Text(
                  "MOVIES ($movieCount)",
                  style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 12.5, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                if (mBundleCount > 0) _buildVoucherRow("$mBundleCount x 250", "$mBundlePrice"),
                if (mRemCount > 0) _buildVoucherRow("$mRemCount x 300", "$mRemPrice"),
                const SizedBox(height: 10),
              ],
              if (seriesCount > 0) ...[
                Text(
                  "SERIES ($seriesCount)",
                  style: const TextStyle(color: Color(0xFF00E676), fontSize: 12.5, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                _buildVoucherRow("$seriesCount x $seriesRate", "$seriesTotal"),
                const SizedBox(height: 10),
              ],
              const Divider(color: Color(0xFF30363D), height: 16),
              _buildVoucherRow("TOTAL", "$grandTotal Ks", isTotal: true),
            ],
          ),
        ),
        actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
        actions: [
          Row(
            children: [
              Expanded(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF1F6FEB),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                  ),
                  onPressed: () {
                    _sendPrintJob(context, serverUrl, customerName, movieCount, seriesCount);
                  },
                  icon: const Icon(Icons.receipt_long, size: 16, color: Colors.white),
                  label: const Text(
                    "ဘောက်ချာယူမယ်",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF238636),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                  ),
                  onPressed: () {
                    _stopVoicePlayback();
                    Navigator.pop(ctx);
                  },
                  child: const Text(
                    "OK (ပိတ်မည်)",
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildVoucherRow(String left, String right, {bool isTotal = false}) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2.5),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            left,
            style: TextStyle(
              color: isTotal ? Colors.white : const Color(0xFFC9D1D9),
              fontSize: isTotal ? 14 : 12,
              fontWeight: isTotal ? FontWeight.bold : FontWeight.normal,
              fontFamily: 'monospace',
            ),
          ),
          Text(
            right,
            style: TextStyle(
              color: isTotal ? const Color(0xFF00E676) : Colors.white,
              fontSize: isTotal ? 15 : 12,
              fontWeight: isTotal ? FontWeight.bold : FontWeight.normal,
              fontFamily: 'monospace',
            ),
          ),
        ],
      ),
    );
  }

  bool _isTabletDevice() {
    try {
      final views = WidgetsBinding.instance.platformDispatcher.views;
      if (views.isNotEmpty) {
        final view = views.first;
        final displayDpr = view.display.devicePixelRatio;
        if (displayDpr > 0) {
          final displayLogical = view.display.size / displayDpr;
          if (displayLogical.shortestSide >= 600) return true;
        }
        final dpr = view.devicePixelRatio;
        if (dpr > 0) {
          final logical = view.physicalSize / dpr;
          if (logical.shortestSide >= 600) return true;
        }
      }
    } catch (_) {}
    return false;
  }

  void _updateOrientations(String tab) {
    if (tab == 'Finished' || _isTabletDevice()) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  @override
  void dispose() {
    _stopVoicePlayback();
    OfflineCacheService.instance.posterIndexVersion.removeListener(_handlePosterIndexChanged);
    watchHistory.removeListener(_handleWatchHistoryChanged);
    engine.removeListener(_handleEngineStateChange);
    engine.activeTab.removeListener(_handleTabChange);
    if (_isTabletDevice()) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
    super.dispose();
  }

  Widget _buildSelectionCheckbox(DownloadItem item, {required bool isFinished}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        setState(() {
          item.isSelected = !item.isSelected;
        });
      },
      child: Padding(
        padding: EdgeInsets.fromLTRB(6, isFinished ? 16 : 10, 14, isFinished ? 16 : 10),
        child: SizedBox(
          height: 22,
          width: 22,
          child: IgnorePointer(
            child: Checkbox(
              value: item.isSelected,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              activeColor: const Color(0xFF238636),
              side: const BorderSide(color: Color(0xFF8B949E), width: 1.5),
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFinishedFallbackThumb({required bool isApk}) {
    return Container(
      width: 44,
      height: 60,
      decoration: BoxDecoration(
        color: const Color(0xFF0D1117),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFF2B3A4F), width: 0.8),
      ),
      child: Center(
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: isApk
                ? const Color(0xFF58A6FF).withOpacity(0.14)
                : const Color(0xFF00E676).withOpacity(0.14),
            shape: BoxShape.circle,
          ),
          child: Icon(
            isApk ? Icons.android : Icons.play_arrow_rounded,
            size: 20,
            color: isApk ? const Color(0xFF58A6FF) : const Color(0xFF00E676),
          ),
        ),
      ),
    );
  }

  Widget _buildFinishedThumbnail(DownloadItem item, bool isApk) {
    if (isApk) {
      return _buildFinishedFallbackThumb(isApk: true);
    }
    final File? posterFile = OfflineCacheService.instance.getCachedPosterForFileSync(item.name);
    if (posterFile == null) {
      return _buildFinishedFallbackThumb(isApk: false);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: SizedBox(
        width: 44,
        height: 60,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Image.file(
              posterFile,
              fit: BoxFit.cover,
              cacheWidth: 120,
              errorBuilder: (_, __, ___) => _buildFinishedFallbackThumb(isApk: false),
            ),
            Positioned(
              right: 3,
              bottom: 3,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.68),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.play_arrow_rounded,
                  size: 13,
                  color: Color(0xFF00E676),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return "0 MB";
    double mb = bytes / (1024 * 1024);
    if (mb >= 1024) return "${(mb / 1024).toStringAsFixed(1)} GB";
    return "${mb.toStringAsFixed(1)} MB";
  }

  Future<void> _showAddUrlDialog() async {
    final textController = TextEditingController();
    try {
      final clipData = await Clipboard.getData(Clipboard.kTextPlain);
      final clipText = clipData?.text?.trim() ?? '';
      if (clipText.startsWith('http')) {
        textController.text = clipText;
      }
    } catch (_) {}

    if (!mounted) return;

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF1E232B),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        title: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Row(
              children: [
                Icon(Icons.add_link, color: Color(0xFF00E676), size: 22),
                SizedBox(width: 8),
                Text("Download Link ထည့်ရန်", style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold)),
              ],
            ),
            IconButton(
              onPressed: () => Navigator.pop(ctx),
              icon: const Icon(Icons.close, color: Color(0xFF8B949E), size: 20),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              tooltip: "ပိတ်မည်",
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: textController,
              maxLines: 4,
              minLines: 2,
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: InputDecoration(
                filled: true,
                fillColor: const Color(0xFF0F1824),
                hintText: "http://... download link များ paste ချပါ\n(တစ်ကြောင်းလျှင် link တစ်ခု)",
                hintStyle: const TextStyle(color: Color(0xFF8B949E), fontSize: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFF30363D)),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                  borderSide: const BorderSide(color: Color(0xFF00E676)),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null && data!.text!.isNotEmpty) {
                    textController.text = data.text!.trim();
                  }
                },
                icon: const Icon(Icons.content_paste, size: 14, color: Color(0xFF58A6FF)),
                label: const Text("Paste Link", style: TextStyle(color: Color(0xFF58A6FF), fontSize: 12)),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => textController.clear(),
            child: const Text("ပယ်ဖျက်", style: TextStyle(color: Color(0xFF8B949E))),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text("ပိတ်မည်", style: TextStyle(color: Color(0xFF8B949E))),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF238636),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
            ),
            onPressed: () {
              final raw = textController.text.trim();
              if (raw.isNotEmpty) {
                final urls = raw
                    .split(RegExp(r'[\r\n,]+'))
                    .map((e) => e.trim())
                    .where((e) => e.startsWith('http'))
                    .toList();
                if (urls.isNotEmpty) {
                  engine.addUrls(urls);
                  if (engine.downloads.any((d) => d.status == 'queued')) {
                    engine.startAllQueued();
                  }
                }
              }
              Navigator.pop(ctx);
            },
            child: const Text("ဒေါင်းလုဒ်စမည်", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
  }

  void _showStorageSettingDialog() {
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, setModalState) {
          return AlertDialog(
            backgroundColor: const Color(0xFF1E232B),
            title: const Row(
              children: [
                Icon(Icons.settings_suggest, color: Color(0xFF58A6FF), size: 22),
                SizedBox(width: 8),
                Text("Settings & Update", style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold)),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text("ဒေါင်းလုဒ် သိမ်းဆည်းမည့်နေရာ:", style: TextStyle(color: Color(0xFF8B949E), fontSize: 12, fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  RadioListTile<String>(
                    value: 'internal',
                    groupValue: engine.storageTarget,
                    activeColor: const Color(0xFF00E676),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text("📱 ဖုန်း Storage (Internal)", style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.bold)),
                    subtitle: Text("လက်ကျန်: ${_formatBytes(engine.freeStorageBytes)}", style: const TextStyle(color: Color(0xFF8B949E), fontSize: 11)),
                    onChanged: (val) {
                      if (val != null) {
                        engine.setStorageTarget(val);
                        setModalState(() {});
                        setState(() {});
                      }
                    },
                  ),
                  RadioListTile<String>(
                    value: 'sdcard',
                    groupValue: engine.storageTarget,
                    activeColor: const Color(0xFF00E676),
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: Row(
                      children: [
                        const Text("💾 SD ကတ် (Memory Card)", style: TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.bold)),
                        if (!engine.isSdAvailable)
                          const Text(" (မရှိပါ)", style: TextStyle(color: Color(0xFFF85149), fontSize: 11)),
                      ],
                    ),
                    subtitle: Text(
                      engine.isSdAvailable ? "လက်ကျန်: ${_formatBytes(engine.freeSdBytes)}" : "ဖုန်းထဲတွင် SD ကတ် ထည့်မထားပါ",
                      style: TextStyle(color: engine.isSdAvailable ? const Color(0xFF8B949E) : const Color(0xFFF85149), fontSize: 11),
                    ),
                    onChanged: engine.isSdAvailable
                        ? (val) {
                            if (val != null) {
                              engine.setStorageTarget(val);
                              setModalState(() {});
                              setState(() {});
                            }
                          }
                        : null,
                  ),
                  const Divider(color: Color(0xFF30363D), height: 18),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text("App Version", style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                          Text(kAppVersion, style: TextStyle(color: Color(0xFF58A6FF), fontSize: 11)),
                        ],
                      ),
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF238636),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          minimumSize: Size.zero,
                        ),
                        onPressed: () {
                          Navigator.pop(ctx);
                          MainNavigationScreen.checkLocalServerUpdate(context, isManual: true);
                        },
                        icon: const Icon(Icons.refresh, size: 14, color: Colors.white),
                        label: const Text("Update စစ်မည်", style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
                      )
                    ],
                  ),
                  const Divider(color: Color(0xFF30363D), height: 18),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        "Developer Mode & USB Debugging",
                        style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                      ),
                      const SizedBox(height: 3),
                      const Text(
                        "ဖွင့်ရန် အဆင့် (၂) ဆင့်:",
                        style: TextStyle(color: Color(0xFF8B949E), fontSize: 11),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF1F6FEB),
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                                minimumSize: Size.zero,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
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

                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        "ℹ️ 'My device' > 'Detailed info and specs' ထဲမှ 'OS version' ကို ၇ ချက် နှိပ်ပါ",
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                                      ),
                                      duration: Duration(seconds: 5),
                                      backgroundColor: Color(0xFF1E293B),
                                    ),
                                  );
                                }
                              },
                              icon: const Icon(Icons.phone_android, size: 13, color: Colors.white),
                              label: const Text(
                                "၁။ My device",
                                style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: ElevatedButton.icon(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF238636),
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                                minimumSize: Size.zero,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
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

                                if (mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    const SnackBar(
                                      content: Text(
                                        "⚡ Developer Options ထဲမှ 'USB debugging' ကို On ပေးပါ",
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                                      ),
                                      duration: Duration(seconds: 4),
                                      backgroundColor: Color(0xFF1E293B),
                                    ),
                                  );
                                }
                              },
                              icon: const Icon(Icons.adb_rounded, size: 13, color: Colors.white),
                              label: const Text(
                                "၂။ USB Debug",
                                style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text("ပိတ်မည်", style: TextStyle(color: Color(0xFF8B949E))),
              )
            ],
          );
        },
      ),
    );
  }

  Future<void> _confirmDelete({
    required List<DownloadItem> items,
    required String title,
    required bool isFinishedTab,
  }) async {
    if (isFinishedTab) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF1E232B),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          title: Row(
            children: [
              const Icon(Icons.delete_forever, color: Color(0xFFF85149), size: 26),
              const SizedBox(width: 8),
              Text(title, style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold)),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                items.length == 1
                    ? "'${items.first.name}' ကို ဖုန်းထဲမှ အပြီးတိုင် ဖျက်ရန် သေချာပါသလား?"
                    : "ရွေးချယ်ထားသော (${items.length}) ဖိုင်ကို ဖုန်းထဲမှ အပြီးတိုင် ဖျက်ရန် သေချာပါသလား?",
                style: const TextStyle(color: Color(0xFFC9D1D9), fontSize: 13.5),
              ),
              const SizedBox(height: 8),
              const Text(
                "⚠️ ဖျက်လိုက်ပါက ဖုန်း/SD ကတ်ထဲမှ မူရင်းဗီဒီယိုဖိုင်ပါ တစ်ပါတည်း ပျက်သွားပါမည်။",
                style: TextStyle(color: Color(0xFFF85149), fontSize: 11.5),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text("မဖျက်ပါ", style: TextStyle(color: Color(0xFF8B949E))),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFB91C1C),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              ),
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text("အပြီးဖျက်မည်", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
            ),
          ],
        ),
      );

      if (confirmed == true) {
        engine.deleteFinishedItems(items, deleteActualFile: true);
        setState(() {});
      }
    } else {
      engine.deleteSelected(items);
      setState(() {});
    }
  }

  static Future<void> openApkInstaller(BuildContext context, File file) async {
    const mimeType = 'application/vnd.android.package-archive';
    try {
      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('openFile', {
        'path': file.path,
        'mimeType': mimeType,
      });
    } catch (_) {
      final result = await OpenFilex.open(file.path, type: mimeType);
      if (result.type != ResultType.done && context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('⚠️ ${result.message}')));
      }
    }
  }

  // 🌟 Finished ထဲမှ ဗီဒီယိုများကို Built-in All-Format MediaKit Player ဖြင့်သာ ဖွင့်ခြင်း
  Future<void> _openDownloadedFile(DownloadItem item) async {
    final finishedList = engine.downloads
        .where((d) => d.status == 'finished' && !d.name.toLowerCase().endsWith('.apk'))
        .toList()
      ..sort((a, b) => DownloadEngine.naturalCompare(a.name, b.name));

    final folder = item.savePath.isNotEmpty ? item.savePath : engine.currentActivePath;
    var file = File('$folder/${item.name}');

    if (!await file.exists()) {
      bool found = false;
      for (final candidateDir in engine.allSearchPaths) {
        final altFile = File('$candidateDir/${item.name}');
        if (await altFile.exists()) {
          file = altFile;
          found = true;
          break;
        }
      }
      if (!found) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('⚠️ ဖုန်းထဲတွင် ဖိုင်မတွေ့ရှိတော့ပါ။')));
        }
        return;
      }
    }

    final bool isApk = item.name.toLowerCase().endsWith('.apk');
    if (isApk) {
      await openApkInstaller(context, file);
      return;
    }

    final List<File> playlistFiles = [];
    for (var d in finishedList) {
      final fFolder = d.savePath.isNotEmpty ? d.savePath : engine.currentActivePath;
      var fFile = File('$fFolder/${d.name}');
      if (!fFile.existsSync()) {
        for (final candidateDir in engine.allSearchPaths) {
          final altFile = File('$candidateDir/${d.name}');
          if (altFile.existsSync()) {
            fFile = altFile;
            break;
          }
        }
      }
      if (fFile.existsSync()) {
        playlistFiles.add(fFile);
      }
    }

    int targetIndex = playlistFiles.indexWhere((f) => f.path == file.path);
    if (targetIndex == -1) targetIndex = 0;

    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DataPlusVideoPlayerScreen(
          playlist: playlistFiles,
          initialIndex: targetIndex,
        ),
      ),
    );
    _updateOrientations(currentTab);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        final qCount = engine.downloads.where((d) => d.status != 'finished').length;
        final fCount = engine.downloads.where((d) => d.status == 'finished').length;

        final currentList = engine.downloads.where((d) =>
          (currentTab == 'Finished' && d.status == 'finished') ||
          (currentTab == 'Queue' && d.status != 'finished')
        ).toList();
        if (currentTab == 'Finished') {
          currentList.sort((a, b) => DownloadEngine.naturalCompare(a.name, b.name));
        }
        final selectedItems = currentList.where((d) => d.isSelected).toList();

        final totalQueueBytes = engine.downloads
            .where((d) => d.status != 'finished')
            .fold(0, (sum, item) => sum + item.sizeBytes);

        final isInternalActive = engine.storageTarget == 'internal';
        final isSdActive = engine.storageTarget == 'sdcard';
        final bool isAnyDownloading = engine.downloads.any((d) => d.status == 'downloading' || engine.isDownloading);

        return Scaffold(
          backgroundColor: const Color(0xFF101317),
          body: SafeArea(
            child: Column(
              children: [
                if (currentTab == 'Queue') ...[
                  Container(
                    margin: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF16222F),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: engine.isStorageLow ? const Color(0xFFFF4444) : const Color(0xFF2563EB),
                        width: 1.0,
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: InkWell(
                            onTap: () => engine.setStorageTarget('internal'),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                              decoration: BoxDecoration(
                                color: isInternalActive ? const Color(0xFF1E2F44) : const Color(0xFF0F1824),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: isInternalActive ? const Color(0xFF00E676) : const Color(0xFF2B3A4F)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      const Row(
                                        children: [
                                          Icon(Icons.phone_android, color: Color(0xFF00E676), size: 13),
                                          SizedBox(width: 3),
                                          Text("ဖုန်း Storage", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 10.5)),
                                        ],
                                      ),
                                      if (isInternalActive)
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                          decoration: BoxDecoration(color: const Color(0xFF00E676), borderRadius: BorderRadius.circular(3)),
                                          child: const Text("သုံးနေ", style: TextStyle(color: Colors.black, fontSize: 8.5, fontWeight: FontWeight.bold)),
                                        )
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(_formatBytes(engine.freeStorageBytes), style: const TextStyle(color: Color(0xFF00E676), fontWeight: FontWeight.bold, fontSize: 12)),
                                      Text("/ ${_formatBytes(engine.totalStorageBytes)}", style: const TextStyle(color: Color(0xFF8B949E), fontSize: 9.5)),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(2),
                                    child: LinearProgressIndicator(
                                      value: engine.totalStorageBytes > 0 ? (1.0 - (engine.freeStorageBytes / engine.totalStorageBytes)) : 0.0,
                                      backgroundColor: const Color(0xFF263342),
                                      color: const Color(0xFF00E676),
                                      minHeight: 3.5,
                                    ),
                                  )
                                ],
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: InkWell(
                            onTap: engine.isSdAvailable ? () => engine.setStorageTarget('sdcard') : null,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                              decoration: BoxDecoration(
                                color: isSdActive ? const Color(0xFF1E2F44) : const Color(0xFF0F1824),
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: isSdActive ? const Color(0xFF00E676) : const Color(0xFF2B3A4F)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      const Row(
                                        children: [
                                          Icon(Icons.sd_card, color: Color(0xFF00E676), size: 13),
                                          SizedBox(width: 3),
                                          Text("SD ကတ်", style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 10.5)),
                                        ],
                                      ),
                                      if (isSdActive)
                                        Container(
                                          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                                          decoration: BoxDecoration(color: const Color(0xFF00E676), borderRadius: BorderRadius.circular(3)),
                                          child: const Text("သုံးနေ", style: TextStyle(color: Colors.black, fontSize: 8.5, fontWeight: FontWeight.bold)),
                                        )
                                    ],
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(engine.isSdAvailable ? _formatBytes(engine.freeSdBytes) : "မရှိပါ", style: const TextStyle(color: Color(0xFF00E676), fontWeight: FontWeight.bold, fontSize: 12)),
                                      Text(engine.isSdAvailable ? "/ ${_formatBytes(engine.totalSdBytes)}" : "", style: const TextStyle(color: Color(0xFF8B949E), fontSize: 9.5)),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(2),
                                    child: LinearProgressIndicator(
                                      value: (engine.isSdAvailable && engine.totalSdBytes > 0) ? (1.0 - (engine.freeSdBytes / engine.totalSdBytes)) : 0.0,
                                      backgroundColor: const Color(0xFF263342),
                                      color: const Color(0xFF00E676),
                                      minHeight: 3.5,
                                    ),
                                  )
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF16222F),
                      borderRadius: BorderRadius.circular(6),
                      border: Border.all(color: const Color(0xFF2563EB), width: 0.8),
                    ),
                    child: Row(
                      children: [
                        const Text("ဒေါင်းလုဒ်အစုအဝေးအရွယ်အစား: ", style: TextStyle(color: Color(0xFF8B949E), fontSize: 11.5)),
                        Text(_formatBytes(totalQueueBytes), style: const TextStyle(color: Color(0xFF00E676), fontWeight: FontWeight.bold, fontSize: 12)),
                      ],
                    ),
                  ),
                  Container(
                    margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    child: SizedBox(
                      width: double.infinity,
                      height: 38,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: isAnyDownloading ? const Color(0xFFD97706) : const Color(0xFF238636),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                        ),
                        onPressed: () {
                          if (isAnyDownloading) {
                            engine.pauseAll();
                          } else {
                            engine.startAllQueued();
                          }
                        },
                        icon: Icon(isAnyDownloading ? Icons.pause : Icons.play_arrow, size: 18, color: Colors.white),
                        label: Text(
                          isAnyDownloading ? "ခေတ္တရပ်မည် (Pause All)" : "စတင်ဒေါင်းမည် (Start All)",
                          style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                  ),
                ],

                Container(
                  margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFF16222F),
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: const Color(0xFF2563EB), width: 0.8),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Icon(currentTab == 'Finished' ? Icons.video_library : Icons.hourglass_empty, color: const Color(0xFF58A6FF), size: 16),
                          const SizedBox(width: 6),
                          Text(
                            currentTab == 'Finished' ? "FINISHED (ဗီဒီယိုများ - $fCount)" : "QUEUE (ဆိုင်းငံ့စာရင်း - $qCount)",
                            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          OutlinedButton(
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(color: Color(0xFF2563EB)),
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
                              minimumSize: const Size(0, 28),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
                            ),
                            onPressed: currentList.isEmpty
                                ? null
                                : () {
                                    setState(() {
                                      final selectVal = !currentList.every((d) => d.isSelected);
                                      for (var d in currentList) {
                                        d.isSelected = selectVal;
                                      }
                                    });
                                  },
                            child: Text(
                              currentList.isNotEmpty && currentList.every((d) => d.isSelected)
                                  ? "Unselect"
                                  : "Select All",
                              style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 11),
                            ),
                          ),
                          const SizedBox(width: 8),
                          IconButton(
                            onPressed: () {
                              if (selectedItems.isEmpty) {
                                ScaffoldMessenger.of(context).clearSnackBars();
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      "⚠️ ဖျက်မည့်ဖိုင်ကို အရင်ရွေးချယ်ပါ (အားလုံးဖျက်လိုပါက Select All ကို အရင်နှိပ်ပါ)",
                                      style: TextStyle(color: Colors.white, fontSize: 12),
                                    ),
                                    backgroundColor: Color(0xFF1E293B),
                                    duration: Duration(seconds: 2),
                                  ),
                                );
                                return;
                              }
                              _confirmDelete(
                                items: selectedItems,
                                title: currentTab == 'Finished'
                                    ? "ရွေးထားသော ဗီဒီယိုများ ဖျက်မည် (${selectedItems.length})"
                                    : "ရွေးထားသော ဆိုင်းငံ့စာရင်း ဖျက်မည် (${selectedItems.length})",
                                isFinishedTab: currentTab == 'Finished',
                              );
                            },
                            icon: Icon(
                              Icons.delete_sweep_rounded,
                              color: selectedItems.isNotEmpty
                                  ? const Color(0xFFF85149)
                                  : const Color(0xFF6E7681),
                              size: 26,
                            ),
                            tooltip: selectedItems.isNotEmpty
                                ? "ရွေးထားသည်များ ဖျက်မည် (${selectedItems.length})"
                                : "ဖျက်မည့်ဖိုင်ကို အရင်ရွေးပါ",
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                          ),
                        ],
                      )
                    ],
                  ),
                ),

                Expanded(
                  child: currentList.isEmpty
                      ? Center(
                          child: Text(
                            currentTab == 'Finished' ? "ပြီးဆုံးသွားသော ဇာတ်ကားများ မရှိသေးပါ" : "ဒေါင်းလုဒ်ဆွဲရန် ဖိုင်များ မရှိသေးပါ",
                            style: const TextStyle(color: Color(0xFF8B949E), fontSize: 13),
                          ),
                        )
                      : ListView.builder(
                          itemCount: currentList.length,
                          itemBuilder: (context, index) {
                            final item = currentList[index];
                            final isFinished = currentTab == 'Finished';
                            final bool isApk = item.name.toLowerCase().endsWith('.apk');

                            return Card(
                              color: const Color(0xFF161B22),
                              margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                                side: BorderSide(
                                  color: item.isSelected ? const Color(0xFF238636) : const Color(0xFF2B3A4F),
                                  width: item.isSelected ? 1.5 : 1,
                                ),
                              ),
                              child: InkWell(
                                onTap: isFinished ? () => _openDownloadedFile(item) : null,
                                borderRadius: BorderRadius.circular(8),
                                child: Padding(
                                  padding: EdgeInsets.fromLTRB(4, isFinished ? 6 : 8, 10, isFinished ? 6 : 12),
                                  child: isFinished
                                      ? Row(
                                          crossAxisAlignment: CrossAxisAlignment.center,
                                          children: [
                                            _buildSelectionCheckbox(item, isFinished: true),
                                            const SizedBox(width: 4),
                                            _buildFinishedThumbnail(item, isApk),
                                            const SizedBox(width: 10),
                                            Expanded(
                                              child: Builder(
                                                builder: (_) {
                                                  final wp = isApk ? null : watchHistory.getProgress(item.name);
                                                  String fmtMs(int ms) {
                                                    final d = Duration(milliseconds: ms);
                                                    final h = d.inHours;
                                                    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
                                                    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
                                                    return h > 0 ? "$h:$m:$s" : "$m:$s";
                                                  }
                                                  return Column(
                                                    crossAxisAlignment: CrossAxisAlignment.start,
                                                    mainAxisSize: MainAxisSize.min,
                                                    children: [
                                                      Text(
                                                        item.name,
                                                        style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold),
                                                        maxLines: 2,
                                                        overflow: TextOverflow.ellipsis,
                                                      ),
                                                      const SizedBox(height: 5),
                                                      Row(
                                                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                                        children: [
                                                          Text(_formatBytes(item.sizeBytes), style: const TextStyle(color: Color(0xFF8B949E), fontSize: 11)),
                                                          if (wp != null && wp.isCompleted)
                                                            const Flexible(
                                                              child: Padding(
                                                                padding: EdgeInsets.only(left: 6),
                                                                child: Text(
                                                                  "ကြည့်ပြီး ✓",
                                                                  maxLines: 1,
                                                                  overflow: TextOverflow.ellipsis,
                                                                  style: TextStyle(color: Color(0xFF00E676), fontSize: 10.5, fontWeight: FontWeight.bold),
                                                                ),
                                                              ),
                                                            )
                                                          else if (wp != null && wp.hasResumePoint)
                                                            Flexible(
                                                              child: Padding(
                                                                padding: const EdgeInsets.only(left: 6),
                                                                child: Text(
                                                                  "ကြည့်လက်စ ${fmtMs(wp.posMs)} / ${fmtMs(wp.durMs)}",
                                                                  maxLines: 1,
                                                                  overflow: TextOverflow.ellipsis,
                                                                  style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 10.5, fontWeight: FontWeight.w600),
                                                                ),
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                      if (wp != null && (wp.hasResumePoint || wp.isCompleted)) ...[
                                                        const SizedBox(height: 4),
                                                        ClipRRect(
                                                          borderRadius: BorderRadius.circular(2),
                                                          child: LinearProgressIndicator(
                                                            value: wp.isCompleted ? 1.0 : wp.ratio,
                                                            backgroundColor: const Color(0xFF21262D),
                                                            color: wp.isCompleted ? const Color(0xFF00E676) : const Color(0xFF58A6FF),
                                                            minHeight: 3,
                                                          ),
                                                        ),
                                                      ],
                                                    ],
                                                  );
                                                },
                                              ),
                                            ),
                                            const SizedBox(width: 6),
                                            InkWell(
                                              onTap: () => _confirmDelete(
                                                items: [item],
                                                title: "ဖိုင်ဖျက်ခြင်း",
                                                isFinishedTab: true,
                                              ),
                                              child: const Padding(
                                                padding: EdgeInsets.all(4.0),
                                                child: Icon(Icons.delete_outline, color: Color(0xFFF85149), size: 22),
                                              ),
                                            ),
                                          ],
                                        )
                                      : Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Row(
                                              children: [
                                                _buildSelectionCheckbox(item, isFinished: false),
                                                const SizedBox(width: 6),
                                                InkWell(
                                                  borderRadius: BorderRadius.circular(20),
                                                  onTap: () => engine.togglePauseResume(item),
                                                  child: Padding(
                                                    padding: const EdgeInsets.all(4),
                                                    child: Container(
                                                      padding: const EdgeInsets.all(5),
                                                      decoration: BoxDecoration(
                                                        color: item.status == 'downloading' ? const Color(0xFFD97706) : const Color(0xFF238636),
                                                        shape: BoxShape.circle,
                                                      ),
                                                      child: Icon(
                                                        item.status == 'downloading' ? Icons.pause : Icons.play_arrow,
                                                        size: 15,
                                                        color: Colors.white,
                                                      ),
                                                    ),
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                Expanded(
                                                  child: Text(
                                                    item.name,
                                                    style: const TextStyle(color: Colors.white, fontSize: 13.5, fontWeight: FontWeight.bold),
                                                    maxLines: 2,
                                                    overflow: TextOverflow.ellipsis,
                                                  ),
                                                ),
                                                const SizedBox(width: 8),
                                                InkWell(
                                                  onTap: () => _confirmDelete(
                                                    items: [item],
                                                    title: "စာရင်းဖျက်ခြင်း",
                                                    isFinishedTab: false,
                                                  ),
                                                  child: const Padding(
                                                    padding: EdgeInsets.all(4.0),
                                                    child: Icon(Icons.delete_outline, color: Color(0xFFF85149), size: 22),
                                                  ),
                                                ),
                                              ],
                                            ),
                                            const SizedBox(height: 4),
                                            Padding(
                                              padding: const EdgeInsets.only(left: 6),
                                              child: Column(
                                                children: [
                                                  Row(
                                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                                    children: [
                                                      Text(_formatBytes(item.sizeBytes), style: const TextStyle(color: Color(0xFF8B949E), fontSize: 11)),
                                                      Text("${item.speed} • ${item.eta}", style: const TextStyle(color: Color(0xFF00E676), fontSize: 11, fontWeight: FontWeight.bold)),
                                                      Text("${(item.progress * 100).toStringAsFixed(0)}%", style: const TextStyle(color: Color(0xFF8B949E), fontSize: 11)),
                                                    ],
                                                  ),
                                                  const SizedBox(height: 6),
                                                  ClipRRect(
                                                    borderRadius: BorderRadius.circular(3),
                                                    child: LinearProgressIndicator(
                                                      value: item.progress,
                                                      backgroundColor: const Color(0xFF21262D),
                                                      color: const Color(0xFF00E676),
                                                      minHeight: 4,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                ),
                              ),
                            );
                          },
                        ),
                ),

                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  color: const Color(0xFF16222F),
                  child: Row(
                    children: [
                      IconButton(
                        icon: const Icon(Icons.settings_suggest, color: Color(0xFF58A6FF), size: 24),
                        onPressed: _showStorageSettingDialog,
                        tooltip: "Settings",
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Row(
                          children: [
                            Expanded(
                              child: InkWell(
                                onTap: () => engine.activeTab.value = 'Queue',
                                child: Container(
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  decoration: BoxDecoration(
                                    color: currentTab == 'Queue' ? const Color(0xFF1F6FEB) : const Color(0xFF0F1824),
                                    borderRadius: BorderRadius.circular(18),
                                    border: Border.all(color: currentTab == 'Queue' ? const Color(0xFF58A6FF) : const Color(0xFF2B3A4F)),
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      const Icon(Icons.downloading, size: 16, color: Colors.white),
                                      const SizedBox(width: 6),
                                      Text("Queue ($qCount)", style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            InkWell(
                              onTap: _showAddUrlDialog,
                              borderRadius: BorderRadius.circular(18),
                              child: Container(
                                padding: const EdgeInsets.all(7),
                                decoration: const BoxDecoration(
                                  color: Color(0xFF00E676),
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.add, size: 20, color: Colors.black),
                              ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: InkWell(
                                onTap: () => engine.activeTab.value = 'Finished',
                                child: Container(
                                  padding: const EdgeInsets.symmetric(vertical: 8),
                                  decoration: BoxDecoration(
                                    color: currentTab == 'Finished' ? const Color(0xFF238636) : const Color(0xFF0F1824),
                                    borderRadius: BorderRadius.circular(18),
                                    border: Border.all(color: currentTab == 'Finished' ? const Color(0xFF00E676) : const Color(0xFF2B3A4F)),
                                  ),
                                  child: Row(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    children: [
                                      const Icon(Icons.check_circle_outline, size: 16, color: Colors.white),
                                      const SizedBox(width: 6),
                                      Text("Finished ($fCount)", style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

// ============================================================================
// 🎬 DATA PLUS ALL-FORMAT MX-STYLE PLAYER (MEDIA_KIT / LIBMPV + 4KB XOR DECRYPT)
//    • Supports MP4, MKV, AVI, MOV, FLV, WMV, H.264 8/10-bit, H.265, AC3, DTS
//    • Real Hardware Screen Brightness (0% - 100%) via Android Window Brightness
//    • System Volume (0% - 100%) + MX-style SW Audio Boost (101% - 200%)
//    • HW/SW Decoder Toggle + Audio/Subtitle Track Selector + Playlist Prev/Next
// ============================================================================
class DataPlusVideoPlayerScreen extends StatefulWidget {
  final List<File> playlist;
  final int initialIndex;

  const DataPlusVideoPlayerScreen({
    super.key,
    required this.playlist,
    required this.initialIndex,
  });

  @override
  State<DataPlusVideoPlayerScreen> createState() => _DataPlusVideoPlayerScreenState();
}

class _DataPlusVideoPlayerScreenState extends State<DataPlusVideoPlayerScreen> {
  static const MethodChannel _platformChannel = MethodChannel('com.dataplus/storage');

  late int _currentIndex;
  late final Player _player;
  late final VideoController _videoController;

  bool _isReady = false;
  bool _isPlaying = false;
  bool _isBuffering = true;
  bool _hasError = false;
  String _errorText = '';

  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  Tracks _tracks = const Tracks();
  Track _activeTrack = const Track();

  bool _showControls = true;
  bool _isLocked = false;
  bool _isLandscape = true;
  bool _useHardwareDecode = true;
  Timer? _hideTimer;

  int _aspectMode = 0; // 0 = Fit, 1 = Stretch, 2 = Zoom
  double _playbackSpeed = 1.0;

  // 🔊 MX-style Volume: 0.0..1.0 = System Volume (0-100%), 1.0..2.0 = SW Boost (101-200%)
  double _volumeLevel = 1.0;
  bool _hasNativeSystemVolume = false;

  // ☀️ MX-style Hardware Brightness: 0.01..1.0 (0% - 100% real screen brightness)
  double _brightness = 0.7;
  bool _hasNativeBrightness = false;

  // Center / Side HUD
  String? _centerHudText;
  IconData? _centerHudIcon;
  double? _hudBarValue; // 0.0..1.0 for brightness, 0.0..2.0 for volume
  bool _hudIsVolume = false;
  Timer? _hudTimer;

  Duration? _dragSeekTarget;
  bool _didRestorePosition = false;
  bool _isAdvancingNext = false;

  final List<StreamSubscription> _subs = [];

  @override
  void initState() {
    super.initState();
    _currentIndex = widget.initialIndex;
    _player = Player();
    _videoController = VideoController(_player);

    _enterFullscreenLandscape();
    _setKeepScreenOn(true);
    _initNativeControlsAndStart();
  }

  void _saveCurrentWatchPosition({bool flushNow = false}) {
    if (_duration <= Duration.zero || _currentIndex < 0 || _currentIndex >= widget.playlist.length) {
      return;
    }
    final fileName = widget.playlist[_currentIndex].path.split('/').last;
    WatchHistoryService().updateProgress(fileName, _position, _duration, flushNow: flushNow);
  }

  Future<void> _initNativeControlsAndStart() async {
    await WatchHistoryService().init();
    // Allow libmpv software audio boost up to 200% (like MX Player SW boost)
    try {
      if (_player.platform is NativePlayer) {
        final native = _player.platform as NativePlayer;
        await native.setProperty('volume-max', '200');
        await native.setProperty('hwdec', 'auto-safe');
      }
    } catch (_) {}

    // Read current Android hardware brightness via screen_brightness 1.0.1 (Flutter 3.24 compatible)
    try {
      final b = await ScreenBrightness().current;
      _hasNativeBrightness = true;
      _brightness = b.clamp(0.05, 1.0);
    } catch (_) {
      try {
        final b = await ScreenBrightness().system;
        _hasNativeBrightness = true;
        _brightness = b.clamp(0.05, 1.0);
      } catch (_) {
        _hasNativeBrightness = false;
        _brightness = 1.0;
      }
    }

    // Read current Android system media volume via flutter_volume_controller plugin (no MainActivity.kt needed)
    try {
      await FlutterVolumeController.updateShowSystemUI(false);
      final v = await FlutterVolumeController.getVolume();
      if (v != null) {
        _hasNativeSystemVolume = true;
        _volumeLevel = v.clamp(0.0, 1.0);
      }
    } catch (_) {
      _hasNativeSystemVolume = false;
      _volumeLevel = 1.0;
    }

    _attachPlayerStreams();
    await _loadCurrentVideo();
  }

  void _attachPlayerStreams() {
    _subs.add(_player.stream.playing.listen((playing) {
      if (!mounted) return;
      setState(() => _isPlaying = playing);
      if (!playing) {
        _saveCurrentWatchPosition(flushNow: true);
      } else if (_showControls) {
        _startHideTimer();
      }
    }));

    _subs.add(_player.stream.buffering.listen((buffering) {
      if (!mounted) return;
      setState(() => _isBuffering = buffering);
    }));

    _subs.add(_player.stream.duration.listen((dur) {
      if (!mounted) return;
      setState(() {
        _duration = dur;
        if (dur > Duration.zero) {
          _isReady = true;
        }
      });
      if (!_didRestorePosition && dur > const Duration(seconds: 10)) {
        _didRestorePosition = true;
        final fileName = widget.playlist[_currentIndex].path.split('/').last;
        final wp = WatchHistoryService().getProgress(fileName);
        if (wp != null && wp.hasResumePoint) {
          final savedPos = Duration(milliseconds: wp.posMs);
          if (savedPos > const Duration(seconds: 2) && savedPos < dur - const Duration(seconds: 5)) {
            _player.seek(savedPos);
            _showHud(Icons.restore_rounded, "ကြည့်လက်စမှ ပြန်ဖွင့်သည် (${_formatDuration(savedPos)})");
          }
        }
      }
    }));

    _subs.add(_player.stream.position.listen((pos) {
      if (!mounted) return;
      _position = pos;
      if (_duration > Duration.zero) {
        _saveCurrentWatchPosition(flushNow: false);
      }
      setState(() {});
    }));

    _subs.add(_player.stream.tracks.listen((tracks) {
      if (!mounted) return;
      setState(() => _tracks = tracks);
    }));

    _subs.add(_player.stream.track.listen((track) {
      if (!mounted) return;
      setState(() => _activeTrack = track);
    }));

    _subs.add(_player.stream.completed.listen((completed) {
      if (!mounted || !completed || _isAdvancingNext) return;
      if (_duration > Duration.zero) {
        final fileName = widget.playlist[_currentIndex].path.split('/').last;
        WatchHistoryService().markCompleted(fileName, _duration);
      }
      if (_currentIndex < widget.playlist.length - 1) {
        _isAdvancingNext = true;
        _playNext();
      }
    }));

    _subs.add(_player.stream.error.listen((err) {
      if (!mounted || err.trim().isEmpty) return;
      // Ignore benign mpv warnings; show only if video never initialized
      if (!_isReady && _duration == Duration.zero) {
        setState(() {
          _hasError = true;
          _errorText = err;
        });
      }
    }));
  }

  Future<void> _setKeepScreenOn(bool enable) async {
    try {
      await _platformChannel.invokeMethod('keepScreenOn', {'enable': enable});
    } catch (_) {}
  }

  Future<void> _applyBrightness(double value) async {
    _brightness = value.clamp(0.01, 1.0);
    if (_hasNativeBrightness) {
      try {
        await ScreenBrightness().setScreenBrightness(_brightness);
      } catch (_) {}
    }
    _showHud(
      _brightness <= 0.15 ? Icons.brightness_low_rounded : (_brightness >= 0.75 ? Icons.brightness_high_rounded : Icons.brightness_medium_rounded),
      "အလင်းအမှောင်: ${(_brightness * 100).round()}%",
      barValue: _brightness,
      isVolume: false,
    );
  }

  Future<void> _applyVolume(double value) async {
    _volumeLevel = value.clamp(0.0, 2.0); // 0% to 200% (MX Player Boost!)
    final int pct = (_volumeLevel * 100).round();

    if (_hasNativeSystemVolume) {
      if (_volumeLevel <= 1.0) {
        try {
          await FlutterVolumeController.setVolume(_volumeLevel);
        } catch (_) {}
        await _setMpvVolume(100.0);
      } else {
        try {
          await FlutterVolumeController.setVolume(1.0);
        } catch (_) {}
        await _setMpvVolume(_volumeLevel * 100.0); // 101..200% SW Boost
      }
    } else {
      // Fallback: full 0..200% software amplification via libmpv
      await _setMpvVolume(_volumeLevel * 100.0);
    }

    final bool isBoosted = pct > 100;
    _showHud(
      pct == 0 ? Icons.volume_off_rounded : (isBoosted ? Icons.campaign_rounded : Icons.volume_up_rounded),
      isBoosted ? "အသံ: $pct% (BOOST)" : "အသံ: $pct%",
      barValue: _volumeLevel,
      isVolume: true,
    );
  }

  Future<void> _setMpvVolume(double volPercent) async {
    final clamped = volPercent.clamp(0.0, 200.0);
    try {
      if (_player.platform is NativePlayer) {
        final native = _player.platform as NativePlayer;
        await native.setProperty('volume-max', '200');
        await native.setProperty('volume', clamped.toStringAsFixed(0));
      } else {
        await _player.setVolume(clamped.clamp(0.0, 100.0));
      }
    } catch (_) {
      try {
        await _player.setVolume(clamped.clamp(0.0, 100.0));
      } catch (_) {}
    }
  }

  Future<void> _toggleDecoder() async {
    _useHardwareDecode = !_useHardwareDecode;
    try {
      if (_player.platform is NativePlayer) {
        final native = _player.platform as NativePlayer;
        await native.setProperty('hwdec', _useHardwareDecode ? 'auto-safe' : 'no');
      }
    } catch (_) {}
    if (mounted) {
      setState(() {});
      _showHud(
        Icons.memory_rounded,
        _useHardwareDecode ? "Decoder: HW+ (Hardware)" : "Decoder: SW (Software)",
      );
      _startHideTimer();
    }
  }

  void _enterFullscreenLandscape() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
  }

  void _toggleOrientation() {
    setState(() {
      _isLandscape = !_isLandscape;
    });
    if (_isLandscape) {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations([
        DeviceOrientation.portraitUp,
      ]);
    }
    _startHideTimer();
  }

  Future<void> _loadCurrentVideo() async {
    _didRestorePosition = false;
    _isAdvancingNext = false;
    setState(() {
      _isReady = false;
      _isBuffering = true;
      _hasError = false;
      _errorText = '';
      _position = Duration.zero;
      _duration = Duration.zero;
    });

    try {
      final file = widget.playlist[_currentIndex];
      final localUrl = await DpStreamProxy().getPlayableUrl(file);

      await _player.open(Media(localUrl), play: true);
      await _player.setRate(_playbackSpeed);
      if (_volumeLevel > 1.0) {
        await _setMpvVolume(_volumeLevel * 100.0);
      } else if (!_hasNativeSystemVolume) {
        await _setMpvVolume(_volumeLevel * 100.0);
      } else {
        await _setMpvVolume(100.0);
      }

      if (mounted) {
        setState(() => _isReady = true);
        _startHideTimer();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _hasError = true;
          _errorText = e.toString();
        });
      }
    }
  }

  void _playPrevious() {
    if (_currentIndex > 0) {
      _saveCurrentWatchPosition(flushNow: true);
      _currentIndex--;
      _loadCurrentVideo();
    } else {
      _showHud(Icons.skip_previous_rounded, "ပထမဆုံး ဇာတ်ကား ဖြစ်ပါသည်");
    }
  }

  void _playNext() {
    if (_currentIndex < widget.playlist.length - 1) {
      _saveCurrentWatchPosition(flushNow: true);
      _currentIndex++;
      _loadCurrentVideo();
    } else {
      _showHud(Icons.skip_next_rounded, "နောက်ဆုံး ဇာတ်ကား ဖြစ်ပါသည်");
    }
  }

  void _startHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 4), () {
      if (mounted && _isPlaying) {
        setState(() {
          _showControls = false;
        });
      }
    });
  }

  void _toggleControls() {
    setState(() {
      _showControls = !_showControls;
    });
    if (_showControls) {
      _startHideTimer();
    }
  }

  void _showHud(IconData icon, String text, {double? barValue, bool isVolume = false}) {
    _hudTimer?.cancel();
    setState(() {
      _centerHudIcon = icon;
      _centerHudText = text;
      _hudBarValue = barValue;
      _hudIsVolume = isVolume;
    });
    _hudTimer = Timer(const Duration(milliseconds: 1000), () {
      if (mounted) {
        setState(() {
          _centerHudText = null;
          _centerHudIcon = null;
          _hudBarValue = null;
        });
      }
    });
  }

  void _seekRelative(Duration offset) {
    if (!_isReady || _duration == Duration.zero) return;
    var target = _position + offset;
    if (target < Duration.zero) target = Duration.zero;
    if (target > _duration) target = _duration;
    _player.seek(target);
    _showHud(
      offset.isNegative ? Icons.replay_10_rounded : Icons.forward_10_rounded,
      "${offset.isNegative ? '-10s' : '+10s'} (${_formatDuration(target)})",
    );
    _startHideTimer();
  }

  void _cycleAspectRatio() {
    setState(() {
      _aspectMode = (_aspectMode + 1) % 3;
    });
    final labels = ['မူရင်းအချိုး (Fit)', 'မျက်နှာပြင်အပြည့် (Stretch)', 'အနားဖြတ်အပြည့် (Zoom)'];
    _showHud(Icons.aspect_ratio_rounded, labels[_aspectMode]);
    _startHideTimer();
  }

  void _cycleSpeed() {
    const speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0];
    final nextIdx = (speeds.indexOf(_playbackSpeed) + 1) % speeds.length;
    _playbackSpeed = speeds[nextIdx];
    _player.setRate(_playbackSpeed);
    _showHud(Icons.speed_rounded, "အမြန်နှုန်း ${_playbackSpeed}x");
    _startHideTimer();
  }

  void _showAudioAndSubtitleSheet() {
    _hideTimer?.cancel();
    final audioList = _tracks.audio.where((t) => t.id != 'auto' && t.id != 'no').toList();
    final subList = _tracks.subtitle.where((t) => t.id != 'auto' && t.id != 'no').toList();

    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF161B22),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(14),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                "🔊 အသံလိုင်း (Audio Track)",
                style: TextStyle(color: Color(0xFF00E676), fontWeight: FontWeight.bold, fontSize: 13.5),
              ),
              const SizedBox(height: 4),
              if (audioList.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 6),
                  child: Text("မူရင်းအသံလိုင်း (Default)", style: TextStyle(color: Colors.white70, fontSize: 12)),
                )
              else
                ...audioList.map((t) {
                  final selected = _activeTrack.audio.id == t.id;
                  final label = [
                    if (t.title != null && t.title!.isNotEmpty) t.title!,
                    if (t.language != null && t.language!.isNotEmpty) t.language!.toUpperCase(),
                    'Track #${t.id}',
                  ].join(' • ');
                  return ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(
                      selected ? Icons.radio_button_checked : Icons.radio_button_off,
                      color: selected ? const Color(0xFF00E676) : Colors.white54,
                      size: 18,
                    ),
                    title: Text(label, style: const TextStyle(color: Colors.white, fontSize: 12.5)),
                    onTap: () {
                      _player.setAudioTrack(t);
                      Navigator.pop(ctx);
                      _showHud(Icons.audiotrack_rounded, "Audio: $label");
                    },
                  );
                }),
              const Divider(color: Color(0xFF30363D), height: 18),
              const Text(
                "💬 စာတန်းထိုး (Subtitles)",
                style: TextStyle(color: Color(0xFF58A6FF), fontWeight: FontWeight.bold, fontSize: 13.5),
              ),
              const SizedBox(height: 4),
              ListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  _activeTrack.subtitle.id == 'no' ? Icons.radio_button_checked : Icons.radio_button_off,
                  color: _activeTrack.subtitle.id == 'no' ? const Color(0xFF00E676) : Colors.white54,
                  size: 18,
                ),
                title: const Text("ပိတ်ထားမည် (Off)", style: TextStyle(color: Colors.white, fontSize: 12.5)),
                onTap: () {
                  _player.setSubtitleTrack(SubtitleTrack.no());
                  Navigator.pop(ctx);
                  _showHud(Icons.subtitles_off_rounded, "စာတန်းထိုး ပိတ်ထားသည်");
                },
              ),
              ...subList.map((t) {
                final selected = _activeTrack.subtitle.id == t.id;
                final label = [
                  if (t.title != null && t.title!.isNotEmpty) t.title!,
                  if (t.language != null && t.language!.isNotEmpty) t.language!.toUpperCase(),
                  'Sub #${t.id}',
                ].join(' • ');
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    selected ? Icons.radio_button_checked : Icons.radio_button_off,
                    color: selected ? const Color(0xFF00E676) : Colors.white54,
                    size: 18,
                  ),
                  title: Text(label, style: const TextStyle(color: Colors.white, fontSize: 12.5)),
                  onTap: () {
                    _player.setSubtitleTrack(t);
                    Navigator.pop(ctx);
                    _showHud(Icons.subtitles_rounded, "Subtitle: $label");
                  },
                );
              }),
            ],
          ),
        ),
      ),
    ).then((_) => _startHideTimer());
  }

  String _formatDuration(Duration d) {
    final hours = d.inHours;
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (hours > 0) {
      return "$hours:$minutes:$seconds";
    }
    return "$minutes:$seconds";
  }

  BoxFit get _currentBoxFit {
    if (_aspectMode == 1) return BoxFit.fill;
    if (_aspectMode == 2) return BoxFit.cover;
    return BoxFit.contain;
  }

  @override
  void dispose() {
    _saveCurrentWatchPosition(flushNow: true);
    WatchHistoryService().flushSync();
    _hideTimer?.cancel();
    _hudTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _player.dispose();
    _setKeepScreenOn(false);
    if (_hasNativeBrightness) {
      try {
        ScreenBrightness().resetScreenBrightness();
      } catch (_) {}
    }
    if (_hasNativeSystemVolume) {
      try {
        FlutterVolumeController.updateShowSystemUI(true);
      } catch (_) {}
    }
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final currentFile = widget.playlist[_currentIndex];
    final title = currentFile.path.split('/').last;
    final maxMs = _duration.inMilliseconds > 0 ? _duration.inMilliseconds.toDouble() : 1.0;
    final curMs = _position.inMilliseconds.toDouble().clamp(0.0, maxMs);

    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        fit: StackFit.expand,
        children: [
          if (!_hasError)
            Video(
              controller: _videoController,
              controls: NoVideoControls,
              fit: _currentBoxFit,
              fill: Colors.black,
              wakelock: false,
              subtitleViewConfiguration: const SubtitleViewConfiguration(
                style: TextStyle(
                  height: 1.35,
                  fontSize: 22.0,
                  color: Color(0xFFF0FE09),
                  fontWeight: FontWeight.w600,
                  shadows: [
                    Shadow(offset: Offset(1.2, 1.2), blurRadius: 3.0, color: Colors.black),
                  ],
                ),
                textAlign: TextAlign.center,
                padding: EdgeInsets.fromLTRB(16, 0, 16, 28),
              ),
            )
          else
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24.0),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline, color: Colors.orangeAccent, size: 48),
                    const SizedBox(height: 12),
                    const Text(
                      "ဤဗီဒီယိုကို ဖွင့်ရာတွင် ပြဿနာဖြစ်ပေါ်နေပါသည်",
                      style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      _errorText,
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF1F6FEB)),
                          onPressed: () {
                            _useHardwareDecode = false;
                            _loadCurrentVideo();
                          },
                          icon: const Icon(Icons.memory_rounded, color: Colors.white),
                          label: const Text("SW Decoder ဖြင့် ပြန်ဖွင့်မည်", style: TextStyle(color: Colors.white)),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: const Text("ပြန်ထွက်မည်", style: TextStyle(color: Colors.white70)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

          if (_isBuffering && !_hasError)
            const Center(
              child: CircularProgressIndicator(color: Color(0xFF00E676)),
            ),

          // Software dimming fallback only when native brightness channel is unavailable
          if (!_hasNativeBrightness && _brightness < 1.0)
            IgnorePointer(
              child: Container(
                color: Colors.black.withOpacity(((1.0 - _brightness) * 0.82).clamp(0.0, 0.82)),
              ),
            ),

          // Gesture layer (Tap, Double-tap Seek, Vertical Brightness/Volume Boost, Horizontal Seek)
          if (!_hasError)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
              onDoubleTapDown: (details) {
                if (_isLocked) return;
                final dx = details.localPosition.dx;
                if (dx < size.width * 0.38) {
                  _seekRelative(const Duration(seconds: -10));
                } else if (dx > size.width * 0.62) {
                  _seekRelative(const Duration(seconds: 10));
                } else {
                  _player.playOrPause();
                  _showHud(
                    _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    _isPlaying ? "ခေတ္တရပ်ထားသည်" : "ဆက်ဖွင့်နေသည်",
                  );
                }
              },
              onVerticalDragUpdate: (details) {
                if (_isLocked) return;
                final delta = -(details.primaryDelta ?? 0.0) / (size.height * 0.55);
                final isLeftSide = details.localPosition.dx < size.width / 2;
                if (isLeftSide) {
                  _applyBrightness(_brightness + delta);
                } else {
                  // Right side: 0% to 200% (0.0 .. 2.0) for MX-style Boost
                  _applyVolume(_volumeLevel + (delta * 1.5));
                }
              },
              onHorizontalDragStart: (_) {
                if (_isLocked || _duration == Duration.zero) return;
                _dragSeekTarget = _position;
              },
              onHorizontalDragUpdate: (details) {
                if (_isLocked || _dragSeekTarget == null || _duration == Duration.zero) return;
                final totalSec = _duration.inSeconds;
                final seekDeltaSec = ((details.primaryDelta ?? 0.0) / size.width) * (totalSec > 600 ? 180 : 90);
                final nextMillis = (_dragSeekTarget!.inMilliseconds + (seekDeltaSec * 1000).round())
                    .clamp(0, _duration.inMilliseconds);
                _dragSeekTarget = Duration(milliseconds: nextMillis);
                _showHud(
                  Icons.fast_forward_rounded,
                  "${_formatDuration(_dragSeekTarget!)} / ${_formatDuration(_duration)}",
                );
              },
              onHorizontalDragEnd: (_) {
                if (_isLocked || _dragSeekTarget == null) return;
                _player.seek(_dragSeekTarget!);
                _dragSeekTarget = null;
                _startHideTimer();
              },
              child: const SizedBox.expand(),
            ),

          // MX-style Center HUD (with Boost color indicator when Volume > 100%)
          if (_centerHudText != null)
            Center(
              child: IgnorePointer(
                child: Container(
                  width: _hudBarValue != null ? 195 : null,
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.78),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: (_hudIsVolume && (_hudBarValue ?? 0) > 1.0)
                          ? const Color(0xFFF59E0B)
                          : Colors.white24,
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_centerHudIcon != null)
                        Icon(
                          _centerHudIcon,
                          color: (_hudIsVolume && (_hudBarValue ?? 0) > 1.0)
                              ? const Color(0xFFF59E0B)
                              : const Color(0xFF00E676),
                          size: 34,
                        ),
                      const SizedBox(height: 6),
                      Text(
                        _centerHudText!,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 13.5,
                          fontWeight: FontWeight.bold,
                        ),
                        textAlign: TextAlign.center,
                      ),
                      if (_hudBarValue != null) ...[
                        const SizedBox(height: 8),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: _hudIsVolume
                                ? (_hudBarValue! / 2.0).clamp(0.0, 1.0)
                                : _hudBarValue!.clamp(0.0, 1.0),
                            minHeight: 6,
                            backgroundColor: Colors.white24,
                            color: (_hudIsVolume && _hudBarValue! > 1.0)
                                ? const Color(0xFFF59E0B)
                                : const Color(0xFF00E676),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),

          if (_isLocked && _showControls)
            Positioned(
              left: 24,
              top: 24,
              child: SafeArea(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.black87,
                    side: const BorderSide(color: Color(0xFF00E676), width: 1.5),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
                  ),
                  onPressed: () {
                    setState(() => _isLocked = false);
                    _showHud(Icons.lock_open_rounded, "သော့ပြန်ဖွင့်ပြီး");
                    _startHideTimer();
                  },
                  icon: const Icon(Icons.lock_outline_rounded, color: Color(0xFF00E676), size: 20),
                  label: const Text("သော့ဖွင့်ရန် နှိပ်ပါ", style: TextStyle(color: Colors.white, fontSize: 12)),
                ),
              ),
            ),

          if (!_isLocked && _showControls && !_hasError) ...[
            // Top Controls Bar
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 14),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [Colors.black87, Colors.transparent],
                  ),
                ),
                child: SafeArea(
                  bottom: false,
                  child: Row(
                    children: [
                      IconButton(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      // HW / SW Decoder Switch (MX Player style)
                      InkWell(
                        onTap: _toggleDecoder,
                        borderRadius: BorderRadius.circular(6),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                          margin: const EdgeInsets.symmetric(horizontal: 3),
                          decoration: BoxDecoration(
                            color: Colors.white12,
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: _useHardwareDecode ? const Color(0xFF00E676) : const Color(0xFFF59E0B),
                              width: 1,
                            ),
                          ),
                          child: Text(
                            _useHardwareDecode ? "HW+" : "SW",
                            style: TextStyle(
                              color: _useHardwareDecode ? const Color(0xFF00E676) : const Color(0xFFF59E0B),
                              fontWeight: FontWeight.bold,
                              fontSize: 11,
                            ),
                          ),
                        ),
                      ),
                      // Audio / Subtitle Tracks
                      IconButton(
                        onPressed: _showAudioAndSubtitleSheet,
                        tooltip: "Audio / Subtitles",
                        icon: const Icon(Icons.subtitles_rounded, color: Colors.white, size: 20),
                      ),
                      // Playback Speed
                      TextButton.icon(
                        onPressed: _cycleSpeed,
                        style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 6)),
                        icon: const Icon(Icons.speed, color: Color(0xFF00E676), size: 17),
                        label: Text(
                          "${_playbackSpeed}x",
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12),
                        ),
                      ),
                      // Screen Rotation
                      IconButton(
                        onPressed: _toggleOrientation,
                        tooltip: "မျက်နှာပြင် လှည့်မည်",
                        icon: const Icon(Icons.screen_rotation_rounded, color: Colors.white, size: 20),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // Bottom Controls Bar
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(14, 16, 14, 10),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [Colors.black87, Colors.transparent],
                  ),
                ),
                child: SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Text(
                            _formatDuration(_position),
                            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                          Expanded(
                            child: SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 3.5,
                                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                                activeTrackColor: const Color(0xFF00E676),
                                inactiveTrackColor: Colors.white24,
                                thumbColor: const Color(0xFF00E676),
                              ),
                              child: Slider(
                                value: curMs,
                                min: 0.0,
                                max: maxMs,
                                onChanged: (val) {
                                  _player.seek(Duration(milliseconds: val.round()));
                                  _startHideTimer();
                                },
                              ),
                            ),
                          ),
                          Text(
                            _formatDuration(_duration),
                            style: const TextStyle(color: Colors.white70, fontSize: 12),
                          ),
                        ],
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          IconButton(
                            onPressed: () {
                              setState(() => _isLocked = true);
                              _showHud(Icons.lock_rounded, "မျက်နှာပြင် သော့ခတ်ထားသည်");
                            },
                            tooltip: "Lock Screen",
                            icon: const Icon(Icons.lock_open_rounded, color: Colors.white),
                          ),
                          Row(
                            children: [
                              IconButton(
                                onPressed: _currentIndex > 0 ? _playPrevious : null,
                                icon: Icon(
                                  Icons.skip_previous_rounded,
                                  color: _currentIndex > 0 ? Colors.white : Colors.white24,
                                  size: 28,
                                ),
                                tooltip: "ရှေ့တစ်ကား",
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                onPressed: () => _seekRelative(const Duration(seconds: -10)),
                                icon: const Icon(Icons.replay_10_rounded, color: Colors.white, size: 26),
                              ),
                              const SizedBox(width: 8),
                              InkWell(
                                onTap: () {
                                  _player.playOrPause();
                                  _startHideTimer();
                                },
                                borderRadius: BorderRadius.circular(30),
                                child: Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: const BoxDecoration(
                                    color: Color(0xFF00E676),
                                    shape: BoxShape.circle,
                                  ),
                                  child: Icon(
                                    _isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                    color: Colors.black,
                                    size: 28,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                onPressed: () => _seekRelative(const Duration(seconds: 10)),
                                icon: const Icon(Icons.forward_10_rounded, color: Colors.white, size: 26),
                              ),
                              const SizedBox(width: 8),
                              IconButton(
                                onPressed: _currentIndex < widget.playlist.length - 1 ? _playNext : null,
                                icon: Icon(
                                  Icons.skip_next_rounded,
                                  color: _currentIndex < widget.playlist.length - 1 ? Colors.white : Colors.white24,
                                  size: 28,
                                ),
                                tooltip: "နောက်တစ်ကား",
                              ),
                            ],
                          ),
                          IconButton(
                            onPressed: _cycleAspectRatio,
                            tooltip: "Aspect Ratio",
                            icon: const Icon(Icons.aspect_ratio_rounded, color: Colors.white),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
