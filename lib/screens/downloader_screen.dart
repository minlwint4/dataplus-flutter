import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_filex/open_filex.dart';
import 'package:android_intent_plus/android_intent.dart';
import 'package:android_intent_plus/flag.dart';
import '../services/download_engine.dart';
import '../services/dp_stream_proxy.dart';
import '../services/watch_history_service.dart';
import '../services/offline_cache_service.dart';
import '../main.dart';

enum DownloaderTabMode { queue, watch }

class DownloaderScreen extends StatefulWidget {
  final DownloaderTabMode mode;
  final bool isActiveTab;
  final ValueListenable<int>? resetToHomeNotifier;

  const DownloaderScreen({
    super.key,
    this.mode = DownloaderTabMode.queue,
    this.isActiveTab = true,
    this.resetToHomeNotifier,
  });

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

  bool _wasDownloading = false;
  bool _isVoucherShowing = false;
  bool _isDuplicateDialogShowing = false;

  // Watch Library state (Category -> Folder Grid -> Detail View + Multi-Select)
  String? _selectedWatchCategory; // null = Root, 'MOVIES', or 'SERIES'
  String? _selectedWatchFolderRel; // null = Category Grid, non-null = Movie/Series Detail
  final Set<String> _selectedFolderRels = <String>{};
  bool _isFolderSelectionMode = false;
  String? _activeDetailReview;
  String? _loadedReviewFolderRel;
  bool _isLoadingDetailReview = false;
  int _detailTabIndex = 0; // 0 = PLAY, 1 = ဇာတ်လမ်းအညွှန်း

  bool _isWatchSelectionMode = false;
  bool _isApkSelectionMode = false;
  bool _isWatchSearching = false;
  final TextEditingController _watchSearchController = TextEditingController();
  String _watchSearchQuery = '';

  bool get _isWatchMode => widget.mode == DownloaderTabMode.watch;

  @override
  void initState() {
    super.initState();
    engine.addListener(_handleEngineStateChange);
    watchHistory.addListener(_handleWatchHistoryChanged);
    watchHistory.init();
    widget.resetToHomeNotifier?.addListener(_resetWatchToHome);
    OfflineCacheService.instance.posterIndexVersion.addListener(_handlePosterIndexChanged);
    OfflineCacheService.instance.ensurePosterIndexReady();
    if (widget.isActiveTab) {
      _updateOrientations();
    }

    if (!_isWatchMode && engine.hasDuplicates) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _triggerDuplicateDialog();
      });
    }
  }

  @override
  void didUpdateWidget(covariant DownloaderScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.resetToHomeNotifier != widget.resetToHomeNotifier) {
      oldWidget.resetToHomeNotifier?.removeListener(_resetWatchToHome);
      widget.resetToHomeNotifier?.addListener(_resetWatchToHome);
    }
    if (widget.isActiveTab && !oldWidget.isActiveTab) {
      _updateOrientations();
      if (!_isWatchMode && engine.hasDuplicates && !_isDuplicateDialogShowing) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _triggerDuplicateDialog();
        });
      }
    }
    if (!widget.isActiveTab && oldWidget.isActiveTab) {
      if (_isWatchSelectionMode) _exitWatchSelectionMode();
      if (_isApkSelectionMode) _exitApkSelectionMode();
      if (_isFolderSelectionMode) _exitFolderSelectionMode();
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

  void _handleEngineStateChange() {
    if (_isWatchMode) return;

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

  void _enterWatchSelectionMode([DownloadItem? initialItem]) {
    HapticFeedback.mediumImpact();
    setState(() {
      _detailTabIndex = 0;
      _isWatchSelectionMode = true;
      for (final d in engine.downloads) {
        if (d.status == 'finished') {
          d.isSelected = false;
        }
      }
      if (initialItem != null) {
        initialItem.isSelected = true;
      }
    });
  }

  void _exitWatchSelectionMode() {
    setState(() {
      _isWatchSelectionMode = false;
      for (final d in engine.downloads) {
        if (d.status == 'finished') {
          d.isSelected = false;
        }
      }
    });
  }

  void _enterApkSelectionMode([DownloadItem? initialItem]) {
    HapticFeedback.mediumImpact();
    setState(() {
      _isApkSelectionMode = true;
      for (final d in engine.downloads) {
        if (d.status == 'finished' && d.name.toLowerCase().endsWith('.apk')) {
          d.isSelected = false;
        }
      }
      if (initialItem != null) {
        initialItem.isSelected = true;
      }
    });
  }

  void _exitApkSelectionMode() {
    setState(() {
      _isApkSelectionMode = false;
      for (final d in engine.downloads) {
        if (d.status == 'finished' && d.name.toLowerCase().endsWith('.apk')) {
          d.isSelected = false;
        }
      }
    });
  }

  void _enterFolderSelectionMode([String? initialFolderRel]) {
    HapticFeedback.mediumImpact();
    setState(() {
      _isApkSelectionMode = false;
      for (final d in engine.downloads) {
        if (d.status == 'finished' && d.name.toLowerCase().endsWith('.apk')) {
          d.isSelected = false;
        }
      }
      _isFolderSelectionMode = true;
      _selectedFolderRels.clear();
      if (initialFolderRel != null && initialFolderRel.isNotEmpty) {
        _selectedFolderRels.add(initialFolderRel);
      }
    });
  }

  void _exitFolderSelectionMode() {
    setState(() {
      _isFolderSelectionMode = false;
      _selectedFolderRels.clear();
    });
  }

  void _resetWatchToHome() {
    if (!mounted || !_isWatchMode) return;
    setState(() {
      _selectedWatchCategory = null;
      _selectedWatchFolderRel = null;
      _detailTabIndex = 0;
      _isLoadingDetailReview = false;
      _isWatchSelectionMode = false;
      _isApkSelectionMode = false;
      _isFolderSelectionMode = false;
      _selectedFolderRels.clear();
      _isWatchSearching = false;
      _watchSearchQuery = '';
      _watchSearchController.clear();
      for (final d in engine.downloads) {
        if (d.status == 'finished') d.isSelected = false;
      }
    });
  }

  void _openWatchFolderDetail(_WatchFolderGroup group) {
    final folderRel = group.info.relativePath;
    setState(() {
      _selectedWatchFolderRel = folderRel;
      _detailTabIndex = 0;
      _isWatchSelectionMode = false;
      _isApkSelectionMode = false;
      _isFolderSelectionMode = false;
      _selectedFolderRels.clear();
      for (final d in engine.downloads) {
        if (d.status == 'finished') d.isSelected = false;
      }
    });
    _ensureDetailReviewLoaded(group, forceReload: true);
  }

  Future<void> _ensureDetailReviewLoaded(_WatchFolderGroup group, {bool forceReload = false}) async {
    final folderRel = group.info.relativePath;
    if (!forceReload && _loadedReviewFolderRel == folderRel && _activeDetailReview != null) return;
    _loadedReviewFolderRel = folderRel;
    _activeDetailReview = null;
    _isLoadingDetailReview = true;
    if (mounted && _selectedWatchFolderRel == folderRel) {
      setState(() {});
    }
    try {
      final rev = await OfflineCacheService.instance.getCachedFolderReview(
        folderRel,
        extraRelPaths: group.extraRelPaths.toList(),
        displayNameHint: group.info.displayName,
        categoryHint: group.info.category,
      );
      if (mounted && _selectedWatchFolderRel == folderRel) {
        setState(() {
          _activeDetailReview = rev;
          _isLoadingDetailReview = false;
        });
      }
    } catch (_) {
      if (mounted && _selectedWatchFolderRel == folderRel) {
        setState(() {
          _activeDetailReview = null;
          _isLoadingDetailReview = false;
        });
      }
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
                borderRadius: BorderRadius.circular(3),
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
                      "အောက်ပါဖိုင်များသည် ကြည့်မည် / Storage ထဲတွင် ရှိပြီးသား ဖြစ်နေပါသည်။ အစားထိုးဒေါင်းမည် (Overwrite) လား ကျော်သွားမည် (Ignore) လား ရွေးချယ်ပါ -",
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

      if (files.isEmpty || !mounted || !_isVoucherShowing) return;

      final List<String> fullUrls = files.map((f) {
        final s = f.toString();
        return s.startsWith('http') ? s : '$workingServer$s';
      }).toList();

      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('playVoiceSequence', {'urls': fullUrls});
    } catch (_) {}
  }

  Future<void> _stopVoicePlayback() async {
    try {
      const channel = MethodChannel('com.dataplus/storage');
      await channel.invokeMethod('stopVoiceSequence');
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

  void _updateOrientations() {
    if (_isWatchMode || _isTabletDevice()) {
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
    widget.resetToHomeNotifier?.removeListener(_resetWatchToHome);
    _watchSearchController.dispose();
    _stopVoicePlayback();
    OfflineCacheService.instance.posterIndexVersion.removeListener(_handlePosterIndexChanged);
    watchHistory.removeListener(_handleWatchHistoryChanged);
    engine.removeListener(_handleEngineStateChange);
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
        padding: EdgeInsets.fromLTRB(4, isFinished ? 14 : 10, 10, isFinished ? 14 : 10),
        child: SizedBox(
          height: 22,
          width: 22,
          child: IgnorePointer(
            child: Checkbox(
              value: item.isSelected,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.compact,
              activeColor: const Color(0xFF00E676),
              checkColor: Colors.black,
              side: const BorderSide(color: Color(0xFF8B949E), width: 1.5),
              onChanged: (_) {},
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFinishedFallbackThumb({required bool isApk, double width = 44, double height = 60}) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: const Color(0xFF09090B),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(color: const Color(0xFF27272A), width: 0.9),
      ),
      child: Center(
        child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(
            color: isApk
                ? const Color(0xFF58A6FF).withOpacity(0.15)
                : const Color(0xFF00E676).withOpacity(0.15),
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

  Widget _buildFinishedThumbnail(
    DownloadItem item,
    bool isApk, {
    double width = 44,
    double height = 60,
    bool showPlayBadge = false,
  }) {
    if (isApk) {
      return _buildFinishedFallbackThumb(isApk: true, width: width, height: height);
    }
    final File? posterFile = OfflineCacheService.instance.getCachedPosterForFileSync(item.name);
    if (posterFile == null) {
      return _buildFinishedFallbackThumb(isApk: false, width: width, height: height);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(3),
      child: SizedBox(
        width: width,
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Image.file(
              posterFile,
              fit: BoxFit.cover,
              cacheWidth: 180,
              errorBuilder: (_, __, ___) =>
                  _buildFinishedFallbackThumb(isApk: false, width: width, height: height),
            ),
            if (showPlayBadge)
              Positioned(
                right: 3,
                bottom: 3,
                child: Container(
                  padding: const EdgeInsets.all(2),
                  decoration: BoxDecoration(
                    color: Colors.black.withOpacity(0.72),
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

  String _formatDurationMs(int ms) {
    final d = Duration(milliseconds: ms);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? "$h:$m:$s" : "$m:$s";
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
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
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
    int cacheBytes = OfflineCacheService.instance.cachedSizeBytes;
    bool isLoadingCacheSize = cacheBytes < 0;
    bool sizeFetchStarted = false;
    bool dialogOpen = true;

    final parentContext = context;
    showDialog(
      context: parentContext,
      builder: (ctx) => StatefulBuilder(
        builder: (modalCtx, setModalState) {
          if (!sizeFetchStarted) {
            sizeFetchStarted = true;
            OfflineCacheService.instance.getCacheSizeBytes().then((bytes) {
              if (dialogOpen && ctx.mounted) {
                setModalState(() {
                  cacheBytes = bytes;
                  isLoadingCacheSize = false;
                });
              }
            });
          }
          return AlertDialog(
            backgroundColor: const Color(0xFF1E232B),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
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
                  ValueListenableBuilder<bool>(
                    valueListenable: OfflineCacheService.instance.onlineNotifier,
                    builder: (_, isOnline, __) {
                      final canClearCache = isOnline && OfflineCacheService.instance.isOnline;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text("Offline Cache", style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                                  Text(
                                    isLoadingCacheSize ? "စစ်နေသည်..." : _formatBytes(cacheBytes),
                                    style: const TextStyle(color: Color(0xFFFBBF24), fontSize: 11, fontWeight: FontWeight.w600),
                                  ),
                                ],
                              ),
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  side: BorderSide(
                                    color: canClearCache ? const Color(0xFFF59E0B) : const Color(0xFF484F58),
                                  ),
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  minimumSize: Size.zero,
                                ),
                                onPressed: canClearCache
                                    ? () async {
                                        if (!OfflineCacheService.instance.isOnline) return;
                                        setModalState(() {
                                          cacheBytes = 0;
                                          isLoadingCacheSize = false;
                                        });
                                        await OfflineCacheService.instance.clearOfflineCache(resyncAfter: true);
                                        if (mounted) {
                                          ScaffoldMessenger.of(this.context).showSnackBar(
                                            const SnackBar(
                                              content: Text("✅ Cache ရှင်းပြီးပါပြီ — Offline Sync ပြန်စတင်နေပါသည်"),
                                              backgroundColor: Color(0xFF238636),
                                              duration: Duration(seconds: 2),
                                            ),
                                          );
                                        }
                                      }
                                    : null,
                                icon: Icon(
                                  canClearCache ? Icons.cleaning_services_rounded : Icons.lock_outline_rounded,
                                  size: 13,
                                  color: canClearCache ? const Color(0xFFFBBF24) : const Color(0xFF6E7681),
                                ),
                                label: Text(
                                  "Cache ရှင်းမည်",
                                  style: TextStyle(
                                    color: canClearCache ? const Color(0xFFFBBF24) : const Color(0xFF6E7681),
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          if (!canClearCache)
                            const Padding(
                              padding: EdgeInsets.only(top: 5),
                              child: Text(
                                "🔒 Offline ဖြစ်နေပါသည် — ဆိုင် Wi-Fi ချိတ်ဆက်ထားမှ Cache ရှင်းနိုင်ပါမည်",
                                style: TextStyle(color: Color(0xFF8B949E), fontSize: 10.5),
                              ),
                            ),
                        ],
                      );
                    },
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
                          MainNavigationScreen.checkLocalServerUpdate(parentContext, isManual: true);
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
    ).then((_) => dialogOpen = false);
  }

  Future<void> _confirmDelete({
    required List<DownloadItem> items,
    required String title,
    required bool isFinishedTab,
  }) async {
    if (isFinishedTab) {
      final bool isAllApk =
          items.isNotEmpty && items.every((e) => e.name.toLowerCase().endsWith('.apk'));
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: const Color(0xFF1E232B),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
          title: Row(
            children: [
              const Icon(Icons.delete_forever, color: Color(0xFFF85149), size: 24),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(color: Colors.white, fontSize: 15.5, fontWeight: FontWeight.bold),
                ),
              ),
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
              Text(
                isAllApk
                    ? "⚠️ ဖျက်လိုက်ပါက ဖုန်း/SD ကတ်ထဲမှ APK ဖိုင်ပါ တစ်ပါတည်း ပျက်သွားပါမည်။"
                    : "⚠️ ဖျက်လိုက်ပါက ဖုန်း/SD ကတ်ထဲမှ မူရင်းဗီဒီယိုဖိုင်ပါ တစ်ပါတည်း ပျက်သွားပါမည်။",
                style: const TextStyle(color: Color(0xFFF85149), fontSize: 11.5),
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
        if (_isWatchSelectionMode) {
          _isWatchSelectionMode = false;
        }
        if (_isApkSelectionMode) {
          _isApkSelectionMode = false;
          for (final d in engine.downloads) {
            if (d.status == 'finished' && d.name.toLowerCase().endsWith('.apk')) {
              d.isSelected = false;
            }
          }
        }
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

  // 🌟 ကြည့်မည် Tab မှ ဗီဒီယိုများကို Native Android ExoPlayer (Media3 + Direct 4KB XOR) ဖြင့် ဖွင့်ခြင်း
  Future<void> _openDownloadedFile(DownloadItem item, {List<DownloadItem>? playlistItems}) async {
    final sourceItems = playlistItems ??
        engine.downloads
            .where((d) => d.status == 'finished' && !d.name.toLowerCase().endsWith('.apk'))
            .toList();
    final finishedList = List<DownloadItem>.from(sourceItems)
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
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('⚠️ ဖုန်းထဲတွင် ဖိုင်မတွေ့ရှိတော့ပါ။')),
          );
        }
        return;
      }
    }

    final bool isApk = item.name.toLowerCase().endsWith('.apk');
    if (isApk) {
      await openApkInstaller(context, file);
      return;
    }

    final List<String> playlistPaths = [];
    final Map<String, int> resumePositions = {};
    await watchHistory.init();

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
        playlistPaths.add(fFile.path);
        final wp = watchHistory.getProgress(d.name);
        if (wp != null && wp.hasResumePoint) {
          resumePositions[d.name.trim().toLowerCase()] = wp.posMs;
        }
      }
    }

    int targetIndex = playlistPaths.indexOf(file.path);
    if (targetIndex == -1) {
      playlistPaths.insert(0, file.path);
      final wp = watchHistory.getProgress(item.name);
      if (wp != null && wp.hasResumePoint) {
        resumePositions[item.name.trim().toLowerCase()] = wp.posMs;
      }
      targetIndex = 0;
    }

    final keyBytes = await DpStreamProxy().getDeviceKeyBytes();
    if (!mounted) return;

    try {
      const channel = MethodChannel('com.dataplus/storage');
      final dynamic resultJson = await channel.invokeMethod('openNativePlayer', {
        'playlist': playlistPaths,
        'initialIndex': targetIndex,
        'keyBytes': keyBytes,
        'resumeJson': jsonEncode(resumePositions),
      });

      if (resultJson is String && resultJson.trim().isNotEmpty) {
        final decoded = jsonDecode(resultJson);
        if (decoded is Map) {
          decoded.forEach((fileName, info) {
            if (info is Map) {
              final int posMs = (info['posMs'] is num) ? (info['posMs'] as num).toInt() : 0;
              final int durMs = (info['durMs'] is num) ? (info['durMs'] as num).toInt() : 0;
              if (durMs > 0) {
                watchHistory.updateProgress(
                  fileName.toString(),
                  Duration(milliseconds: posMs),
                  Duration(milliseconds: durMs),
                  flushNow: true,
                );
              }
            }
          });
          watchHistory.flushSync();
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('⚠️ ဗီဒီယိုဖွင့်ရာတွင် အမှားဖြစ်ပေါ်ပါသည်: $e')),
        );
      }
    }

    if (mounted) {
      _updateOrientations();
      setState(() {});
    }
  }

  // ==========================================================================
  // TAB 1 UI: ဒေါင်းနေဆဲ (QUEUE / TRANSFER SCREEN)
  // ==========================================================================
  Widget _buildQueueScreen(BuildContext context) {
    final queueList = engine.downloads.where((d) => d.status != 'finished').toList();
    final qCount = queueList.length;
    final selectedItems = queueList.where((d) => d.isSelected).toList();
    final totalQueueBytes = queueList.fold(0, (sum, item) => sum + item.sizeBytes);
    final remainingQueueBytes = queueList.fold<int>(0, (sum, item) {
      final rem = (item.sizeBytes * (1.0 - item.progress.clamp(0.0, 1.0))).round();
      return sum + (rem > 0 ? rem : 0);
    });
    final isInternalActive = engine.storageTarget == 'internal';
    final isSdActive = engine.storageTarget == 'sdcard' && engine.isSdAvailable;
    final isInternalLow = remainingQueueBytes > 0 && remainingQueueBytes > engine.freeStorageBytes;
    final isSdLow = engine.isSdAvailable && remainingQueueBytes > 0 && remainingQueueBytes > engine.freeSdBytes;
    final isActiveStorageLow = isSdActive ? isSdLow : isInternalLow;
    final activeFreeBytes = isSdActive ? engine.freeSdBytes : engine.freeStorageBytes;
    final combinedFreeBytes = engine.freeStorageBytes + (engine.isSdAvailable ? engine.freeSdBytes : 0);
    final isCombinedEnough = engine.isSdAvailable &&
        remainingQueueBytes > 0 &&
        remainingQueueBytes <= (engine.usableInternalFreeBytes + engine.usableSdFreeBytes);
    final shortageBytes = (remainingQueueBytes - activeFreeBytes).clamp(0, remainingQueueBytes);
    final canSwitchToSd = isInternalActive && isInternalLow && engine.isSdAvailable && !isSdLow;
    final canSwitchToInternal = isSdActive && isSdLow && !isInternalLow;
    final bool isAnyDownloading =
        engine.downloads.any((d) => d.status == 'downloading' || engine.isDownloading);

    return Scaffold(
      backgroundColor: const Color(0xFF09090B),
      body: SafeArea(
        child: Column(
          children: [
            // Compact Cinema Obsidian AppBar
            Container(
              padding: const EdgeInsets.fromLTRB(12, 5, 8, 4),
              decoration: const BoxDecoration(
                color: Color(0xFF09090B),
                border: Border(bottom: BorderSide(color: Color(0xFF27272A), width: 0.8)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.downloading_rounded, color: Color(0xFF10B981), size: 20),
                  const SizedBox(width: 7),
                  const Text(
                    "ဒေါင်းနေဆဲ",
                    style: TextStyle(color: Colors.white, fontSize: 15.5, fontWeight: FontWeight.w800),
                  ),
                  if (qCount > 0) ...[
                    const SizedBox(width: 7),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                      decoration: BoxDecoration(
                        color: const Color(0xFF10B981).withOpacity(0.16),
                        borderRadius: BorderRadius.circular(2),
                        border: Border.all(color: const Color(0xFF10B981).withOpacity(0.6)),
                      ),
                      child: Text(
                        "$qCount",
                        style: const TextStyle(color: Color(0xFF10B981), fontSize: 11, fontWeight: FontWeight.w800),
                      ),
                    ),
                  ],
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.settings_outlined, color: Color(0xFFC9D1D9), size: 22),
                    onPressed: _showStorageSettingDialog,
                    tooltip: "Settings & Update",
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(),
                  ),
                  const SizedBox(width: 4),
                  PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert_rounded, color: Color(0xFFC9D1D9), size: 22),
                    color: const Color(0xFF1E232B),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    onSelected: (val) {
                      if (val == 'add_url') {
                        _showAddUrlDialog();
                      } else if (val == 'download_selected' && selectedItems.isNotEmpty) {
                        engine.startSelected(selectedItems);
                      } else if (val == 'select_all') {
                        setState(() {
                          final nextVal = !(queueList.isNotEmpty && queueList.every((d) => d.isSelected));
                          for (final d in queueList) {
                            d.isSelected = nextVal;
                          }
                        });
                      } else if (val == 'delete_selected' && selectedItems.isNotEmpty) {
                        _confirmDelete(
                          items: selectedItems,
                          title: "ရွေးထားသော စာရင်းဖျက်မည် (${selectedItems.length})",
                          isFinishedTab: false,
                        );
                      }
                    },
                    itemBuilder: (ctx) => [
                      const PopupMenuItem<String>(
                        value: 'add_url',
                        child: Row(
                          children: [
                            Icon(Icons.add_link_rounded, color: Color(0xFF00E676), size: 18),
                            SizedBox(width: 10),
                            Text("Download Link ထည့်ရန်", style: TextStyle(color: Colors.white, fontSize: 13)),
                          ],
                        ),
                      ),
                      if (qCount > 0)
                        PopupMenuItem<String>(
                          value: 'select_all',
                          child: Row(
                            children: [
                              const Icon(Icons.select_all_rounded, color: Color(0xFF58A6FF), size: 18),
                              const SizedBox(width: 10),
                              Text(
                                queueList.every((d) => d.isSelected) ? "ရွေးချယ်မှု ဖြုတ်မည်" : "အားလုံး ရွေးချယ်မည်",
                                style: const TextStyle(color: Colors.white, fontSize: 13),
                              ),
                            ],
                          ),
                        ),
                      if (selectedItems.isNotEmpty)
                        PopupMenuItem<String>(
                          value: 'download_selected',
                          child: Row(
                            children: [
                              const Icon(Icons.download_rounded, color: Color(0xFF00E676), size: 18),
                              const SizedBox(width: 10),
                              Text(
                                "ရွေးထားသည်များ ဒေါင်းမည် (${selectedItems.length})",
                                style: const TextStyle(color: Color(0xFF00E676), fontSize: 13, fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                        ),
                      if (selectedItems.isNotEmpty)
                        PopupMenuItem<String>(
                          value: 'delete_selected',
                          child: Row(
                            children: [
                              const Icon(Icons.delete_sweep_rounded, color: Color(0xFFF85149), size: 18),
                              const SizedBox(width: 10),
                              Text(
                                "ရွေးထားသည်များ ဖျက်မည် (${selectedItems.length})",
                                style: const TextStyle(color: Color(0xFFF85149), fontSize: 13, fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),

            // Compact 1-Line Storage Chips (Sharp Option C style)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 5, 10, 2),
              child: Row(
                children: [
                  Expanded(
                    child: InkWell(
                      onTap: () => engine.setStorageTarget('internal'),
                      borderRadius: BorderRadius.circular(3),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
                        decoration: BoxDecoration(
                          color: isInternalActive
                              ? (isInternalLow ? const Color(0xFF2B1418) : const Color(0xFF0E241C))
                              : const Color(0xFF141419),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(
                            color: isInternalActive
                                ? (isInternalLow ? const Color(0xFFF85149) : const Color(0xFF10B981))
                                : (isInternalLow ? const Color(0xFFF85149).withOpacity(0.45) : const Color(0xFF27272A)),
                            width: isInternalActive && isInternalLow ? 1.2 : 1,
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              isInternalLow ? Icons.warning_amber_rounded : Icons.phone_android_rounded,
                              size: 14,
                              color: isInternalActive
                                  ? (isInternalLow ? const Color(0xFFF85149) : const Color(0xFF00E676))
                                  : (isInternalLow ? const Color(0xFFF85149) : const Color(0xFF8B949E)),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                "ဖုန်း: ${_formatBytes(engine.freeStorageBytes)} free",
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: isInternalActive
                                      ? (isInternalLow ? const Color(0xFFFECACA) : Colors.white)
                                      : const Color(0xFF8B949E),
                                  fontSize: 11.5,
                                  fontWeight: isInternalActive ? FontWeight.bold : FontWeight.normal,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InkWell(
                      onTap: engine.isSdAvailable ? () => engine.setStorageTarget('sdcard') : null,
                      borderRadius: BorderRadius.circular(3),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
                        decoration: BoxDecoration(
                          color: isSdActive
                              ? (isSdLow ? const Color(0xFF2B1418) : const Color(0xFF0E241C))
                              : const Color(0xFF141419),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(
                            color: isSdActive
                                ? (isSdLow ? const Color(0xFFF85149) : const Color(0xFF10B981))
                                : (isSdLow ? const Color(0xFFF85149).withOpacity(0.45) : const Color(0xFF27272A)),
                            width: isSdActive && isSdLow ? 1.2 : 1,
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              isSdLow ? Icons.warning_amber_rounded : Icons.sd_card_rounded,
                              size: 14,
                              color: isSdActive
                                  ? (isSdLow ? const Color(0xFFF85149) : const Color(0xFF00E676))
                                  : (isSdLow
                                      ? const Color(0xFFF85149)
                                      : (engine.isSdAvailable ? const Color(0xFF8B949E) : const Color(0xFF484F58))),
                            ),
                            const SizedBox(width: 5),
                            Flexible(
                              child: Text(
                                engine.isSdAvailable
                                    ? "SD: ${_formatBytes(engine.freeSdBytes)} free"
                                    : "SD ကတ် မရှိပါ",
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: isSdActive
                                      ? (isSdLow ? const Color(0xFFFECACA) : Colors.white)
                                      : (engine.isSdAvailable ? const Color(0xFF8B949E) : const Color(0xFF484F58)),
                                  fontSize: 11.5,
                                  fontWeight: isSdActive ? FontWeight.bold : FontWeight.normal,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // Auto-Switch Status Banner when DownloadEngine spills over between Phone & SD
            if (engine.autoSwitchBannerMessage != null && engine.autoSwitchBannerMessage!.isNotEmpty)
              Container(
                margin: const EdgeInsets.fromLTRB(12, 7, 12, 2),
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFF0E293D),
                  borderRadius: BorderRadius.circular(3),
                  border: Border.all(color: const Color(0xFF38BDF8), width: 1.1),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.swap_horiz_rounded, color: Color(0xFF38BDF8), size: 20),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        engine.autoSwitchBannerMessage!,
                        style: const TextStyle(
                          color: Color(0xFFBAE6FD),
                          fontSize: 11.2,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    InkWell(
                      onTap: () {
                        setState(() {
                          engine.autoSwitchBannerMessage = null;
                        });
                      },
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(Icons.close_rounded, color: Color(0xFF7DD3FC), size: 16),
                      ),
                    ),
                  ],
                ),
              ),

            // Combined Storage Info Banner (Phone + SD Card together are enough)
            if (isActiveStorageLow && isCombinedEnough && !canSwitchToSd && !canSwitchToInternal)
              Container(
                margin: const EdgeInsets.fromLTRB(12, 7, 12, 2),
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                decoration: BoxDecoration(
                  color: const Color(0xFF0F2922),
                  borderRadius: BorderRadius.circular(3),
                  border: Border.all(color: const Color(0xFF00E676), width: 1.1),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const Icon(Icons.check_circle_outline_rounded, color: Color(0xFF00E676), size: 21),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            "ဖုန်း + SD Card နှစ်ခုပေါင်း နေရာလုံလောက်ပါသည် (${_formatBytes(combinedFreeBytes)} free)",
                            style: const TextStyle(
                              color: Color(0xFF86EFAC),
                              fontSize: 11.8,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            "လိုအပ်: ${_formatBytes(remainingQueueBytes)} • တစ်ခုပြည့်တာနဲ့ ကျန်တာထဲ အလိုအလျောက် ဆက်ဒေါင်းပေးပါမည်",
                            style: const TextStyle(
                              color: Color(0xFFD1FAE5),
                              fontSize: 10.8,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              )
            // Prominent Storage Warning Bar when even combined storage is not enough
            else if (isActiveStorageLow)
              Container(
                margin: const EdgeInsets.fromLTRB(12, 7, 12, 2),
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                decoration: BoxDecoration(
                  color: const Color(0xFF2D1216),
                  borderRadius: BorderRadius.circular(3),
                  border: Border.all(color: const Color(0xFFF85149), width: 1.2),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    const Icon(Icons.warning_amber_rounded, color: Color(0xFFF85149), size: 22),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            isSdActive ? "SD ကတ် နေရာမလောက်ပါ!" : "ဖုန်း Storage နေရာမလောက်ပါ!",
                            style: const TextStyle(
                              color: Color(0xFFFCA5A5),
                              fontSize: 12.2,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            "လိုအပ်: ${_formatBytes(remainingQueueBytes)} • လွတ်: ${_formatBytes(activeFreeBytes)} (လိုနေသေး: ${_formatBytes(shortageBytes)})",
                            style: const TextStyle(
                              color: Color(0xFFFEE2E2),
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (!canSwitchToSd && !canSwitchToInternal) ...[
                            const SizedBox(height: 2),
                            const Text(
                              "ကြည့်ပြီးသား ဇာတ်ကားအချို့ ဖျက်ပါ သို့မဟုတ် ဒေါင်းမည့်စာရင်း လျှော့ချပါ",
                              style: TextStyle(color: Color(0xFFFBBF24), fontSize: 10.5),
                            ),
                          ],
                        ],
                      ),
                    ),
                    if (canSwitchToSd) ...[
                      const SizedBox(width: 8),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF238636),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          minimumSize: Size.zero,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          elevation: 0,
                        ),
                        onPressed: () => engine.setStorageTarget('sdcard'),
                        child: const Text(
                          "SD ပြောင်းမည်",
                          style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ] else if (canSwitchToInternal) ...[
                      const SizedBox(width: 8),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF238636),
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          minimumSize: Size.zero,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          elevation: 0,
                        ),
                        onPressed: () => engine.setStorageTarget('internal'),
                        child: const Text(
                          "ဖုန်း ပြောင်းမည်",
                          style: TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ],
                  ],
                ),
              ),

            // Slim Action Row (Start All / Pause All + Total Size + Bulk Delete if selected)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 5, 10, 4),
              child: Row(
                children: [
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: selectedItems.isNotEmpty
                          ? const Color(0xFF10B981)
                          : (isAnyDownloading ? const Color(0xFFD97706) : const Color(0xFF10B981)),
                      disabledBackgroundColor: const Color(0xFF1F1F26),
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
                      minimumSize: Size.zero,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
                      elevation: 0,
                    ),
                    onPressed: qCount == 0
                        ? null
                        : () {
                            if (selectedItems.isNotEmpty) {
                              engine.startSelected(selectedItems);
                            } else if (isAnyDownloading) {
                              engine.pauseAll();
                            } else {
                              engine.startAllQueued();
                            }
                          },
                    icon: Icon(
                      selectedItems.isNotEmpty
                          ? Icons.download_rounded
                          : (isAnyDownloading ? Icons.pause_rounded : Icons.play_arrow_rounded),
                      size: 18,
                      color: qCount == 0 ? const Color(0xFF6E7681) : Colors.white,
                    ),
                    label: Text(
                      selectedItems.isNotEmpty
                          ? "ရွေးထားသည် ဒေါင်းမည် (${selectedItems.length})"
                          : (isAnyDownloading ? "ခေတ္တရပ်မည်" : "စတင်ဒေါင်းမည်"),
                      style: TextStyle(
                        color: qCount == 0 ? const Color(0xFF6E7681) : Colors.white,
                        fontSize: 11.8,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const Spacer(),
                  if (selectedItems.isNotEmpty) ...[
                    InkWell(
                      onTap: () {
                        setState(() {
                          final nextVal = !queueList.every((d) => d.isSelected);
                          for (final d in queueList) {
                            d.isSelected = nextVal;
                          }
                        });
                      },
                      borderRadius: BorderRadius.circular(6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFF161B22),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFF30363D)),
                        ),
                        child: Text(
                          queueList.every((d) => d.isSelected) ? "Unselect" : "Select All",
                          style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 11, fontWeight: FontWeight.bold),
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: () => _confirmDelete(
                        items: selectedItems,
                        title: "ရွေးထားသော စာရင်းဖျက်မည် (${selectedItems.length})",
                        isFinishedTab: false,
                      ),
                      borderRadius: BorderRadius.circular(6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: const Color(0xFF7F1D1D).withOpacity(0.5),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: const Color(0xFFF85149)),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.delete_outline, color: Color(0xFFF85149), size: 14),
                            const SizedBox(width: 3),
                            Text(
                              "${selectedItems.length}",
                              style: const TextStyle(color: Color(0xFFF85149), fontSize: 11, fontWeight: FontWeight.bold),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ] else if (qCount > 0) ...[
                    Text(
                      "စုစုပေါင်း: ${_formatBytes(totalQueueBytes)}",
                      style: const TextStyle(color: Color(0xFF8B949E), fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ],
                ],
              ),
            ),

            // Queue List
            Expanded(
              child: queueList.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.cloud_done_outlined, size: 46, color: Colors.white.withOpacity(0.18)),
                          const SizedBox(height: 10),
                          const Text(
                            "ဒေါင်းလုဒ်ဆွဲရန် ဖိုင်များ မရှိသေးပါ",
                            style: TextStyle(color: Color(0xFF8B949E), fontSize: 13.5),
                          ),
                          const SizedBox(height: 4),
                          const Text(
                            "'DATA PLUS' Tab မှ ဇာတ်ကားများ ရွေးချယ်ဒေါင်းလုဒ်ဆွဲနိုင်ပါသည်",
                            style: TextStyle(color: Color(0xFF6E7681), fontSize: 11.5),
                          ),
                        ],
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(10, 2, 10, 12),
                      itemCount: queueList.length,
                      itemBuilder: (context, index) {
                        final item = queueList[index];
                        final isActive = item.status == 'downloading';
                        final Color stripeColor = item.isSelected
                            ? const Color(0xFFF59E0B)
                            : (isActive
                                ? const Color(0xFF10B981)
                                : (item.isPaused ? const Color(0xFFF59E0B) : const Color(0xFF3F3F46)));
                        return Container(
                          margin: const EdgeInsets.symmetric(vertical: 3.5),
                          decoration: BoxDecoration(
                            color: const Color(0xFF141419),
                            borderRadius: BorderRadius.circular(3),
                            border: Border.all(
                              color: item.isSelected
                                  ? const Color(0xFFF59E0B)
                                  : (isActive ? const Color(0xFF10B981).withOpacity(0.75) : const Color(0xFF27272A)),
                              width: item.isSelected ? 1.2 : 1,
                            ),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(2.5),
                            child: Stack(
                              children: [
                                Positioned(
                                  left: 0,
                                  top: 0,
                                  bottom: 0,
                                  child: Container(width: 3, color: stripeColor),
                                ),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(7, 7, 9, 8),
                                  child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  _buildSelectionCheckbox(item, isFinished: false),
                                  InkWell(
                                    borderRadius: BorderRadius.circular(2),
                                    onTap: () => engine.togglePauseResume(item),
                                    child: Container(
                                      padding: const EdgeInsets.all(5),
                                      decoration: BoxDecoration(
                                        color: isActive ? const Color(0xFFD97706) : const Color(0xFF15803D),
                                        borderRadius: BorderRadius.circular(2),
                                      ),
                                      child: Icon(
                                        isActive ? Icons.pause_rounded : Icons.play_arrow_rounded,
                                        size: 15,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 9),
                                  Expanded(
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () {
                                        setState(() {
                                          item.isSelected = !item.isSelected;
                                        });
                                      },
                                      child: Text(
                                        item.name,
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.bold,
                                        ),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  InkWell(
                                    onTap: () => _confirmDelete(
                                      items: [item],
                                      title: "စာရင်းဖျက်ခြင်း",
                                      isFinishedTab: false,
                                    ),
                                    borderRadius: BorderRadius.circular(3),
                                    child: const Padding(
                                      padding: EdgeInsets.all(5.0),
                                      child: Icon(Icons.close_rounded, color: Color(0xFF8B949E), size: 19),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 6),
                              Padding(
                                padding: const EdgeInsets.only(left: 10),
                                child: Column(
                                  children: [
                                    Row(
                                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                      children: [
                                        Text(
                                          _formatBytes(item.sizeBytes),
                                          style: const TextStyle(color: Color(0xFF8B949E), fontSize: 11),
                                        ),
                                        Text(
                                          isActive
                                              ? "${item.speed} • ${item.eta}"
                                              : (item.isPaused ? "Paused" : "Queued"),
                                          style: TextStyle(
                                            color: isActive ? const Color(0xFF00E676) : const Color(0xFF8B949E),
                                            fontSize: 11,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        Text(
                                          "${(item.progress * 100).toStringAsFixed(0)}%",
                                          style: const TextStyle(color: Color(0xFFC9D1D9), fontSize: 11, fontWeight: FontWeight.w600),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 5),
                                    ClipRRect(
                                      borderRadius: BorderRadius.circular(2),
                                      child: LinearProgressIndicator(
                                        value: item.progress,
                                        backgroundColor: const Color(0xFF27272A),
                                        color: isActive ? const Color(0xFF10B981) : const Color(0xFF38BDF8),
                                        minHeight: 4,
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
                    ),
            ),
          ],
        ),
      ),
    );
  }

  // ==========================================================================
  // TAB 2 UI: ကြည့်မည် (MOVIES & SERIES FOLDERS + WEBVIEW DETAIL + CONTINUE)
  // ==========================================================================
  Widget _buildWatchLibraryScreen(BuildContext context) {
    final allFinished = engine.downloads
        .where((d) => d.status == 'finished')
        .toList()
      ..sort((a, b) => DownloadEngine.naturalCompare(a.name, b.name));

    final videoItems = allFinished.where((d) => !d.name.toLowerCase().endsWith('.apk')).toList();
    final apkItems = allFinished.where((d) => d.name.toLowerCase().endsWith('.apk')).toList();

    if (_isApkSelectionMode && apkItems.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _isApkSelectionMode) {
          setState(() {
            _isApkSelectionMode = false;
          });
        }
      });
    }

    // Group all finished videos into MOVIES and SERIES folders using OfflineCacheService
    final Map<String, _WatchFolderGroup> folderGroupsMap = {};
    for (final item in videoItems) {
      final info = OfflineCacheService.instance.resolveFolderInfoForFileSync(item.name);
      final existing = folderGroupsMap[info.relativePath];
      if (existing != null) {
        existing.files.add(item);
        if (info.rawSubfolderPath != null && info.rawSubfolderPath!.isNotEmpty) {
          existing.extraRelPaths.add(info.rawSubfolderPath!);
        }
      } else {
        final extras = <String>{};
        if (info.rawSubfolderPath != null && info.rawSubfolderPath!.isNotEmpty) {
          extras.add(info.rawSubfolderPath!);
        }
        folderGroupsMap[info.relativePath] = _WatchFolderGroup(
          info: info,
          files: [item],
          extraRelPaths: extras,
        );
      }
    }

    final List<_WatchFolderGroup> movieGroups = [];
    final List<_WatchFolderGroup> seriesGroups = [];
    for (final g in folderGroupsMap.values) {
      g.files.sort((a, b) => DownloadEngine.naturalCompare(a.name, b.name));
      if (g.info.category == 'SERIES') {
        seriesGroups.add(g);
      } else {
        movieGroups.add(g);
      }
    }
    movieGroups.sort((a, b) => DownloadEngine.naturalCompare(a.info.displayName, b.info.displayName));
    seriesGroups.sort((a, b) => DownloadEngine.naturalCompare(a.info.displayName, b.info.displayName));

    // Auto-clear selected folder if all its files were deleted
    _WatchFolderGroup? activeDetailGroup;
    if (_selectedWatchFolderRel != null) {
      activeDetailGroup = folderGroupsMap[_selectedWatchFolderRel!];
      if (activeDetailGroup == null || activeDetailGroup.files.isEmpty) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _selectedWatchFolderRel != null) {
            setState(() {
              _selectedWatchFolderRel = null;
              _detailTabIndex = 0;
              _isLoadingDetailReview = false;
              _isWatchSelectionMode = false;
            });
          }
        });
        activeDetailGroup = null;
      } else if (_loadedReviewFolderRel != activeDetailGroup.info.relativePath) {
        final targetGroup = activeDetailGroup;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _ensureDetailReviewLoaded(targetGroup);
        });
      }
    }

    // Find most recently watched unfinished video for Continue Watching
    DownloadItem? continueItem;
    WatchProgress? continueProgress;
    _WatchFolderGroup? continueGroup;
    int latestWatchTs = -1;
    for (final g in folderGroupsMap.values) {
      for (final item in g.files) {
        final wp = watchHistory.getProgress(item.name);
        if (wp != null && wp.hasResumePoint && wp.updatedAt > latestWatchTs) {
          latestWatchTs = wp.updatedAt;
          continueItem = item;
          continueProgress = wp;
          continueGroup = g;
        }
      }
    }

    // Auto-clear selected category if all files inside it were deleted
    String? effectiveWatchCategory = _selectedWatchCategory;
    if ((effectiveWatchCategory == 'MOVIES' && movieGroups.isEmpty) ||
        (effectiveWatchCategory == 'SERIES' && seriesGroups.isEmpty)) {
      effectiveWatchCategory = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _selectedWatchCategory != null) {
          setState(() {
            _selectedWatchCategory = null;
            _isFolderSelectionMode = false;
            _selectedFolderRels.clear();
          });
        }
      });
    }

    final queryLower = _watchSearchQuery.trim().toLowerCase();
    final bool canPopToRoot =
        !_isWatchSelectionMode &&
        !_isApkSelectionMode &&
        !_isFolderSelectionMode &&
        !_isWatchSearching &&
        _selectedWatchFolderRel == null &&
        effectiveWatchCategory == null;

    return PopScope(
      canPop: canPopToRoot,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_isWatchSelectionMode) {
          _exitWatchSelectionMode();
        } else if (_isApkSelectionMode) {
          _exitApkSelectionMode();
        } else if (_isFolderSelectionMode) {
          _exitFolderSelectionMode();
        } else if (_selectedWatchFolderRel != null) {
          setState(() {
            _selectedWatchFolderRel = null;
            _detailTabIndex = 0;
            _isLoadingDetailReview = false;
          });
        } else if (_isWatchSearching) {
          setState(() {
            _isWatchSearching = false;
            _watchSearchQuery = '';
            _watchSearchController.clear();
          });
        } else if (_selectedWatchCategory != null) {
          setState(() {
            _selectedWatchCategory = null;
          });
        }
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF09090B),
        body: SafeArea(
          child: activeDetailGroup != null
              ? _buildFolderDetailView(context, activeDetailGroup)
              : (effectiveWatchCategory != null
                  ? _buildCategoryGridView(
                      context,
                      category: effectiveWatchCategory,
                      groups: effectiveWatchCategory == 'SERIES' ? seriesGroups : movieGroups,
                      queryLower: queryLower,
                    )
                  : _buildWatchRootView(
                      context,
                      allFinishedCount: allFinished.length,
                      movieGroups: movieGroups,
                      seriesGroups: seriesGroups,
                      allGroups: folderGroupsMap.values.toList(),
                      apkItems: apkItems,
                      continueItem: continueItem,
                      continueProgress: continueProgress,
                      continueGroup: continueGroup,
                      queryLower: queryLower,
                    )),
        ),
      ),
    );
  }

  Widget _buildWatchSearchBar(String hintText) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 6),
      child: SizedBox(
        height: 34,
        child: TextField(
          controller: _watchSearchController,
          autofocus: true,
          style: const TextStyle(color: Colors.white, fontSize: 12.5),
          onChanged: (val) => setState(() => _watchSearchQuery = val),
          decoration: InputDecoration(
            filled: true,
            fillColor: const Color(0xFF141419),
            contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 0),
            hintText: hintText,
            hintStyle: const TextStyle(color: Color(0xFF71717A), fontSize: 12),
            prefixIcon: const Icon(Icons.search_rounded, color: Color(0xFF71717A), size: 17),
            suffixIcon: _watchSearchQuery.isNotEmpty
                ? IconButton(
                    icon: const Icon(Icons.close_rounded, color: Color(0xFF71717A), size: 16),
                    onPressed: () {
                      _watchSearchController.clear();
                      setState(() => _watchSearchQuery = '');
                    },
                  )
                : null,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(3),
              borderSide: const BorderSide(color: Color(0xFF27272A)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(3),
              borderSide: const BorderSide(color: Color(0xFF27272A)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(3),
              borderSide: const BorderSide(color: Color(0xFFF59E0B)),
            ),
          ),
        ),
      ),
    );
  }

  // ==========================================================================
  // LEVEL 1: ကြည့်မည် ROOT SCREEN (CONTINUE WATCHING + SIDE-BY-SIDE MOVIES/SERIES)
  // ==========================================================================
  Widget _buildWatchRootView(
    BuildContext context, {
    required int allFinishedCount,
    required List<_WatchFolderGroup> movieGroups,
    required List<_WatchFolderGroup> seriesGroups,
    required List<_WatchFolderGroup> allGroups,
    required List<DownloadItem> apkItems,
    required DownloadItem? continueItem,
    required WatchProgress? continueProgress,
    required _WatchFolderGroup? continueGroup,
    required String queryLower,
  }) {
    final int totalSeriesEpisodes = seriesGroups.fold<int>(0, (s, g) => s + g.files.length);
    final bool hasMovies = movieGroups.isNotEmpty;
    final bool hasSeries = seriesGroups.isNotEmpty && totalSeriesEpisodes > 0;
    final bool hasAnyVideoCategory = hasMovies || hasSeries;
    final bool showContinueCard =
        queryLower.isEmpty && continueItem != null && continueProgress != null;
    final bool showApkSelectionBar = _isApkSelectionMode && apkItems.isNotEmpty;
    final List<DownloadItem> selectedApks = apkItems.where((d) => d.isSelected).toList();

    final List<_WatchFolderGroup> searchMatchedGroups = queryLower.isEmpty
        ? const []
        : allGroups.where((g) {
            if (g.info.displayName.toLowerCase().contains(queryLower)) return true;
            return g.files.any((f) => f.name.toLowerCase().contains(queryLower));
          }).toList();

    return Column(
      children: [
        // Top AppBar (switches to APK selection bar when selecting .apk files to delete)
        if (showApkSelectionBar)
          Container(
            padding: const EdgeInsets.fromLTRB(8, 5, 10, 5),
            decoration: const BoxDecoration(
              color: Color(0xFF141419),
              border: Border(bottom: BorderSide(color: Color(0xFF27272A), width: 0.8)),
            ),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close_rounded, color: Colors.white, size: 22),
                  onPressed: _exitApkSelectionMode,
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(),
                ),
                const SizedBox(width: 6),
                Text(
                  "ရွေးထားသည် (${selectedApks.length})",
                  style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                InkWell(
                  onTap: () {
                    setState(() {
                      final allSel = apkItems.isNotEmpty && apkItems.every((d) => d.isSelected);
                      for (final d in apkItems) {
                        d.isSelected = !allSel;
                      }
                    });
                  },
                  borderRadius: BorderRadius.circular(3),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF21262D),
                      borderRadius: BorderRadius.circular(3),
                      border: Border.all(color: const Color(0xFF38BDF8).withOpacity(0.5)),
                    ),
                    child: Text(
                      apkItems.isNotEmpty && apkItems.every((d) => d.isSelected) ? "Unselect" : "Select All",
                      style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 11.5, fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFB91C1C),
                    disabledBackgroundColor: const Color(0xFF21262D),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    minimumSize: Size.zero,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
                    elevation: 0,
                  ),
                  onPressed: selectedApks.isEmpty
                      ? null
                      : () => _confirmDelete(
                            items: selectedApks,
                            title: selectedApks.length == 1
                                ? "APK ဖိုင် ဖျက်မည်"
                                : "APK ဖိုင်များ ဖျက်မည် (${selectedApks.length})",
                            isFinishedTab: true,
                          ),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16, color: Colors.white),
                  label: const Text(
                    "ဖျက်မည်",
                    style: TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          )
        else
          Container(
            padding: const EdgeInsets.fromLTRB(12, 5, 10, 4),
            decoration: const BoxDecoration(
              color: Color(0xFF09090B),
              border: Border(bottom: BorderSide(color: Color(0xFF27272A), width: 0.8)),
            ),
            child: Row(
              children: [
                const Icon(Icons.video_library_rounded, color: Color(0xFF38BDF8), size: 20),
                const SizedBox(width: 7),
                const Text(
                  "ကြည့်မည်",
                  style: TextStyle(color: Colors.white, fontSize: 15.5, fontWeight: FontWeight.w800),
                ),
                if (allFinishedCount > 0) ...[
                  const SizedBox(width: 7),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF38BDF8).withOpacity(0.16),
                      borderRadius: BorderRadius.circular(2),
                      border: Border.all(color: const Color(0xFF38BDF8).withOpacity(0.6)),
                    ),
                    child: Text(
                      "$allFinishedCount",
                      style: const TextStyle(color: Color(0xFF38BDF8), fontSize: 11, fontWeight: FontWeight.w800),
                    ),
                  ),
                ],
                const Spacer(),
                if (allFinishedCount > 0)
                  IconButton(
                    icon: Icon(
                      _isWatchSearching ? Icons.search_off_rounded : Icons.search_rounded,
                      color: _isWatchSearching ? const Color(0xFF00E676) : const Color(0xFFC9D1D9),
                      size: 22,
                    ),
                    onPressed: () {
                      setState(() {
                        _isWatchSearching = !_isWatchSearching;
                        if (!_isWatchSearching) {
                          _watchSearchQuery = '';
                          _watchSearchController.clear();
                        }
                      });
                    },
                    tooltip: "ဇာတ်ကား ရှာရန်",
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(),
                  ),
              ],
            ),
          ),

        if (_isWatchSearching)
          _buildWatchSearchBar("ကူးထားသော Movie / Series ရှာရန်..."),

        Expanded(
          child: allFinishedCount == 0
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.movie_outlined, size: 46, color: Colors.white.withOpacity(0.18)),
                      const SizedBox(height: 10),
                      const Text(
                        "ပြီးဆုံးသွားသော ဇာတ်ကားများ မရှိသေးပါ",
                        style: TextStyle(color: Color(0xFF8B949E), fontSize: 13.5),
                      ),
                    ],
                  ),
                )
              : (queryLower.isNotEmpty
                  ? (searchMatchedGroups.isEmpty
                      ? Center(
                          child: Text(
                            "'$_watchSearchQuery' နှင့် ကိုက်ညီသော ဇာတ်ကား မတွေ့ပါ",
                            style: const TextStyle(color: Color(0xFF8B949E), fontSize: 13.5),
                          ),
                        )
                      : _buildFolderGridWidget(searchMatchedGroups, isSelectionMode: false))
                  : ListView(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 18),
                      children: [
                        // 1. Continue Watching Spotlight Card
                        if (showContinueCard)
                          _buildContinueWatchingCard(
                            continueItem!,
                            continueProgress!,
                            continueGroup,
                          ),

                        // 2 & 3. Only show MOVIES / SERIES cards that actually have downloaded videos
                        if (hasAnyVideoCategory) ...[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(2, 0, 2, 7),
                            child: Row(
                              children: [
                                Container(
                                  width: 3,
                                  height: 14,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF59E0B),
                                    borderRadius: BorderRadius.circular(1),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                const Text(
                                  "ဇာတ်ကားအမျိုးအစား ရွေးချယ်ပါ",
                                  style: TextStyle(
                                    color: Color(0xFFC9D1D9),
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 520),
                              child: Column(
                                children: [
                                  if (hasMovies)
                                    _buildCategoryHeroCard(
                                      title: "MOVIES",
                                      subtitle: "${movieGroups.length} ကား",
                                      posterRel: "/static/watch_movies.jpg",
                                      hasFiles: true,
                                      fallbackIcon: Icons.movie_creation_rounded,
                                      accentColor: const Color(0xFFF59E0B),
                                      onTap: () {
                                        if (_isApkSelectionMode) {
                                          _exitApkSelectionMode();
                                          return;
                                        }
                                        setState(() {
                                          _selectedWatchCategory = 'MOVIES';
                                          _selectedWatchFolderRel = null;
                                          _isWatchSearching = false;
                                          _watchSearchQuery = '';
                                          _watchSearchController.clear();
                                        });
                                      },
                                    ),
                                  if (hasMovies && hasSeries) const SizedBox(height: 10),
                                  if (hasSeries)
                                    _buildCategoryHeroCard(
                                      title: "SERIES",
                                      subtitle: "${seriesGroups.length} စီးရီး • $totalSeriesEpisodes ပိုင်း",
                                      posterRel: "/static/watch_series.jpg",
                                      hasFiles: true,
                                      fallbackIcon: Icons.live_tv_rounded,
                                      accentColor: const Color(0xFF10B981),
                                      onTap: () {
                                        if (_isApkSelectionMode) {
                                          _exitApkSelectionMode();
                                          return;
                                        }
                                        setState(() {
                                          _selectedWatchCategory = 'SERIES';
                                          _selectedWatchFolderRel = null;
                                          _isWatchSearching = false;
                                          _watchSearchQuery = '';
                                          _watchSearchController.clear();
                                        });
                                      },
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],

                        // 4. Optional APK Installers section if any .apk files exist
                        if (apkItems.isNotEmpty) ...[
                          SizedBox(height: hasAnyVideoCategory ? 18 : 6),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(2, 0, 2, 8),
                            child: Row(
                              children: [
                                Container(
                                  width: 3.5,
                                  height: 14,
                                  decoration: BoxDecoration(
                                    color: const Color(0xFF58A6FF),
                                    borderRadius: BorderRadius.circular(2),
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  "APK ဖိုင်များ (${apkItems.length})",
                                  style: const TextStyle(
                                    color: Color(0xFFC9D1D9),
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                const Spacer(),
                                if (!showApkSelectionBar)
                                  InkWell(
                                    onTap: () => _enterApkSelectionMode(),
                                    borderRadius: BorderRadius.circular(8),
                                    child: const Padding(
                                      padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                      child: Text(
                                        "ရွေးဖျက်မည်",
                                        style: TextStyle(
                                          color: Color(0xFFF85149),
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          ...apkItems.map((apk) => _buildFileActionRow(
                                apk,
                                isApk: true,
                                folderPlaylist: null,
                                isSelectionMode: showApkSelectionBar,
                              )),
                        ],
                      ],
                    )),
        ),
      ],
    );
  }

  Widget _buildContinueWatchingCard(
    DownloadItem cw,
    WatchProgress wp,
    _WatchFolderGroup? group,
  ) {
    final pct = (wp.ratio * 100).toStringAsFixed(0);
    final remMs = (wp.durMs - wp.posMs).clamp(0, wp.durMs);
    return Container(
      margin: const EdgeInsets.fromLTRB(0, 2, 0, 10),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          colors: [Color(0xFF181A24), Color(0xFF101014)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(
          color: const Color(0xFF38BDF8).withOpacity(0.75),
          width: 1.1,
        ),
      ),
      child: InkWell(
        onTap: () {
          if (_isApkSelectionMode) {
            _exitApkSelectionMode();
            return;
          }
          _openDownloadedFile(cw, playlistItems: group?.files);
        },
        borderRadius: BorderRadius.circular(3),
        child: Padding(
          padding: const EdgeInsets.all(9),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF38BDF8).withOpacity(0.16),
                      borderRadius: BorderRadius.circular(2),
                      border: Border.all(
                        color: const Color(0xFF38BDF8).withOpacity(0.6),
                        width: 0.9,
                      ),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.play_circle_filled_rounded, color: Color(0xFF38BDF8), size: 14),
                        SizedBox(width: 5),
                        Text(
                          "ဆက်ကြည့်ရန်",
                          style: TextStyle(
                            color: Color(0xFF7DD3FC),
                            fontSize: 11,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFF09090B),
                      borderRadius: BorderRadius.circular(2),
                      border: Border.all(color: const Color(0xFF27272A)),
                    ),
                    child: Text(
                      "ကျန်ချိန် ${_formatDurationMs(remMs)}",
                      style: const TextStyle(
                        color: Color(0xFFFBBF24),
                        fontSize: 10.5,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _buildFinishedThumbnail(cw, false, width: 52, height: 74, showPlayBadge: true),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          cw.name,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            height: 1.25,
                          ),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: 7),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              "${_formatDurationMs(wp.posMs)} / ${_formatDurationMs(wp.durMs)}",
                              style: const TextStyle(
                                color: Color(0xFFBAE6FD),
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              "$pct%",
                              style: const TextStyle(
                                color: Color(0xFF00E676),
                                fontSize: 11.5,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(
                            value: wp.ratio,
                            backgroundColor: const Color(0xFF1E293B),
                            color: const Color(0xFF00E676),
                            minHeight: 5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFF10B981),
                      borderRadius: BorderRadius.circular(2),
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Color(0xFF09090B),
                      size: 20,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCategoryHeroCard({
    required String title,
    required String subtitle,
    required String posterRel,
    required bool hasFiles,
    required IconData fallbackIcon,
    required Color accentColor,
    required VoidCallback onTap,
  }) {
    final File? bannerFile = hasFiles
        ? OfflineCacheService.instance.getCachedWatchBannerFileSync(title)
        : null;
    final String watchStaticPath =
        title.toUpperCase() == 'SERIES' ? '/static/watch_series.jpg' : '/static/watch_movies.jpg';

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF141419),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(
          color: hasFiles ? const Color(0xFF3F3F46) : const Color(0xFF27272A),
          width: hasFiles ? 1.2 : 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(hasFiles ? 0.55 : 0.3),
            blurRadius: hasFiles ? 10 : 6,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(2),
        child: InkWell(
          onTap: onTap,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasFiles)
                bannerFile != null
                    ? Image.file(
                        bannerFile,
                        width: double.infinity,
                        fit: BoxFit.fitWidth,
                        gaplessPlayback: true,
                        errorBuilder: (_, __, ___) => SizedBox(
                          height: 140,
                          width: double.infinity,
                          child: _buildCategoryBannerFallback(fallbackIcon, accentColor),
                        ),
                      )
                    : (OfflineCacheService.instance.isOnline
                        ? Image.network(
                            '${OfflineCacheService.instance.localBaseUrl}$watchStaticPath',
                            width: double.infinity,
                            fit: BoxFit.fitWidth,
                            gaplessPlayback: true,
                            errorBuilder: (_, __, ___) => SizedBox(
                              height: 140,
                              width: double.infinity,
                              child: _buildCategoryBannerFallback(fallbackIcon, accentColor),
                            ),
                          )
                        : SizedBox(
                            height: 140,
                            width: double.infinity,
                            child: _buildCategoryBannerFallback(fallbackIcon, accentColor),
                          )),
              Container(
                padding: EdgeInsets.symmetric(horizontal: 12, vertical: hasFiles ? 7 : 10),
                decoration: const BoxDecoration(
                  color: Color(0xFF101014),
                  border: Border(top: BorderSide(color: Color(0xFF27272A), width: 0.8)),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          fallbackIcon,
                          color: hasFiles ? accentColor : accentColor.withOpacity(0.55),
                          size: 19,
                        ),
                        const SizedBox(width: 8),
                        Text(
                          title,
                          style: TextStyle(
                            color: hasFiles ? Colors.white : Colors.white.withOpacity(0.68),
                            fontSize: 15.5,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 1.4,
                          ),
                        ),
                      ],
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: (hasFiles ? accentColor : const Color(0xFF71717A)).withOpacity(0.14),
                        borderRadius: BorderRadius.circular(2),
                        border: Border.all(
                          color: (hasFiles ? accentColor : const Color(0xFF64748B)).withOpacity(0.5),
                          width: 0.9,
                        ),
                      ),
                      child: Text(
                        subtitle,
                        style: TextStyle(
                          color: hasFiles ? accentColor : const Color(0xFF94A3B8),
                          fontSize: 11.5,
                          fontWeight: FontWeight.bold,
                        ),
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
  }

  Widget _buildCategoryBannerFallback(IconData icon, Color accentColor) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFF1D263B), Color(0xFF111625)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Center(
        child: Icon(icon, size: 48, color: accentColor.withOpacity(0.85)),
      ),
    );
  }

  // ==========================================================================
  // LEVEL 2: MOVIES OR SERIES FOLDER GRID (WEBVIEW-STYLE 3:4 POSTER CARDS)
  // ==========================================================================
  Widget _buildCategoryGridView(
    BuildContext context, {
    required String category,
    required List<_WatchFolderGroup> groups,
    required String queryLower,
  }) {
    final isSeries = category == 'SERIES';
    final filteredGroups = queryLower.isEmpty
        ? groups
        : groups.where((g) {
            if (g.info.displayName.toLowerCase().contains(queryLower)) return true;
            return g.files.any((f) => f.name.toLowerCase().contains(queryLower));
          }).toList();

    final selectedFilesCount = filteredGroups
        .where((g) => _selectedFolderRels.contains(g.info.relativePath))
        .fold<int>(0, (sum, g) => sum + g.files.length);

    return Column(
      children: [
        if (_isFolderSelectionMode)
          Container(
            padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
            decoration: const BoxDecoration(
              color: Color(0xFF161B22),
              border: Border(bottom: BorderSide(color: Color(0xFF30363D), width: 0.8)),
            ),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close_rounded, color: Colors.white, size: 22),
                  onPressed: _exitFolderSelectionMode,
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(),
                ),
                const SizedBox(width: 6),
                Text(
                  "ရွေးထားသည် (${_selectedFolderRels.length})",
                  style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                InkWell(
                  onTap: () {
                    setState(() {
                      final allSel = filteredGroups.isNotEmpty &&
                          filteredGroups.every((g) => _selectedFolderRels.contains(g.info.relativePath));
                      _selectedFolderRels.clear();
                      if (!allSel) {
                        for (final g in filteredGroups) {
                          _selectedFolderRels.add(g.info.relativePath);
                        }
                      }
                    });
                  },
                  borderRadius: BorderRadius.circular(3),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF21262D),
                      borderRadius: BorderRadius.circular(3),
                      border: Border.all(color: const Color(0xFF38BDF8).withOpacity(0.5)),
                    ),
                    child: Text(
                      filteredGroups.isNotEmpty &&
                              filteredGroups.every((g) => _selectedFolderRels.contains(g.info.relativePath))
                          ? "Unselect"
                          : "Select All",
                      style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 11.5, fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFB91C1C),
                    disabledBackgroundColor: const Color(0xFF21262D),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    minimumSize: Size.zero,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
                    elevation: 0,
                  ),
                  onPressed: _selectedFolderRels.isEmpty
                      ? null
                      : () async {
                          final itemsToDelete = <DownloadItem>[];
                          for (final g in filteredGroups) {
                            if (_selectedFolderRels.contains(g.info.relativePath)) {
                              itemsToDelete.addAll(g.files);
                            }
                          }
                          await _confirmDelete(
                            items: itemsToDelete,
                            title: "ရွေးထားသော Folder (${_selectedFolderRels.length}) ခု ဖျက်မည်",
                            isFinishedTab: true,
                          );
                          if (mounted) _exitFolderSelectionMode();
                        },
                  icon: const Icon(Icons.delete_outline_rounded, size: 16, color: Colors.white),
                  label: Text(
                    selectedFilesCount > 0 ? "ဖျက်မည် ($selectedFilesCount)" : "ဖျက်မည်",
                    style: const TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          )
        else
          Container(
            padding: const EdgeInsets.fromLTRB(8, 8, 10, 6),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white, size: 19),
                  onPressed: () {
                    setState(() {
                      _selectedWatchCategory = null;
                      _isWatchSearching = false;
                      _watchSearchQuery = '';
                      _watchSearchController.clear();
                    });
                  },
                  tooltip: "နောက်သို့",
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(),
                ),
                const SizedBox(width: 4),
                Icon(
                  isSeries ? Icons.live_tv_rounded : Icons.movie_creation_rounded,
                  color: isSeries ? const Color(0xFF00E676) : const Color(0xFF38BDF8),
                  size: 20,
                ),
                const SizedBox(width: 7),
                Text(
                  category,
                  style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
                ),
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: const Color(0xFF238636).withOpacity(0.25),
                    borderRadius: BorderRadius.circular(3),
                    border: Border.all(color: const Color(0xFF00E676).withOpacity(0.5)),
                  ),
                  child: Text(
                    isSeries ? "${groups.length} စီးရီး" : "${groups.length} ကား",
                    style: const TextStyle(color: Color(0xFF00E676), fontSize: 11.5, fontWeight: FontWeight.bold),
                  ),
                ),
                const Spacer(),
                if (groups.isNotEmpty) ...[
                  IconButton(
                    icon: Icon(
                      _isWatchSearching ? Icons.search_off_rounded : Icons.search_rounded,
                      color: _isWatchSearching ? const Color(0xFF00E676) : const Color(0xFFC9D1D9),
                      size: 22,
                    ),
                    onPressed: () {
                      setState(() {
                        _isWatchSearching = !_isWatchSearching;
                        if (!_isWatchSearching) {
                          _watchSearchQuery = '';
                          _watchSearchController.clear();
                        }
                      });
                    },
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFC9D1D9), size: 22),
                    onPressed: () => _enterFolderSelectionMode(),
                    tooltip: "Folder ရွေးဖျက်ရန်",
                    padding: const EdgeInsets.all(6),
                    constraints: const BoxConstraints(),
                  ),
                ],
              ],
            ),
          ),

        if (_isWatchSearching && !_isFolderSelectionMode)
          _buildWatchSearchBar(isSeries ? "Series အမည် ရှာရန်..." : "Movie အမည် ရှာရန်..."),

        Expanded(
          child: filteredGroups.isEmpty
              ? Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        isSeries ? Icons.live_tv_outlined : Icons.movie_outlined,
                        size: 46,
                        color: Colors.white.withOpacity(0.18),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        queryLower.isNotEmpty
                            ? "'$_watchSearchQuery' နှင့် ကိုက်ညီသော ဇာတ်ကား မတွေ့ပါ"
                            : (isSeries
                                ? "ဒေါင်းပြီးသား SERIES များ မရှိသေးပါ"
                                : "ဒေါင်းပြီးသား MOVIES များ မရှိသေးပါ"),
                        style: const TextStyle(color: Color(0xFF8B949E), fontSize: 13.5),
                      ),
                    ],
                  ),
                )
              : _buildFolderGridWidget(filteredGroups, isSelectionMode: _isFolderSelectionMode),
        ),
      ],
    );
  }

  Widget _buildFolderGridWidget(
    List<_WatchFolderGroup> groups, {
    required bool isSelectionMode,
  }) {
    return GridView.builder(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 18),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 175,
        mainAxisSpacing: 12,
        crossAxisSpacing: 12,
        childAspectRatio: 0.60,
      ),
      itemCount: groups.length,
      itemBuilder: (context, idx) {
        final group = groups[idx];
        final isSelected = _selectedFolderRels.contains(group.info.relativePath);
        final File? posterFile =
            OfflineCacheService.instance.getCachedPosterFileByRelSync(group.info.posterRel) ??
                (group.files.isNotEmpty
                    ? OfflineCacheService.instance.getCachedPosterForFileSync(group.files.first.name)
                    : null);

        final int totalCount = group.files.length;
        int watchedCount = 0;
        double maxPartialRatio = 0.0;
        for (final f in group.files) {
          final wp = watchHistory.getProgress(f.name);
          if (wp != null) {
            if (wp.isCompleted) {
              watchedCount++;
            } else if (wp.hasResumePoint && wp.ratio > maxPartialRatio) {
              maxPartialRatio = wp.ratio;
            }
          }
        }
        final bool allCompleted = totalCount > 0 && watchedCount == totalCount;
        final double cardProgress = totalCount > 1
            ? (watchedCount / totalCount).clamp(0.0, 1.0)
            : (allCompleted ? 1.0 : maxPartialRatio);

        final String badgeText = group.info.category == 'SERIES'
            ? (watchedCount > 0 ? "$totalCount ပိုင်း • ပြီး $watchedCount" : "$totalCount ပိုင်း")
            : (allCompleted
                ? "✓ ကြည့်ပြီး"
                : (totalCount > 1 ? "$totalCount ဖိုင်" : _formatBytes(group.totalBytes)));

        return Container(
          decoration: BoxDecoration(
            color: const Color(0xFF141419),
            borderRadius: BorderRadius.circular(3),
            border: Border.all(
              color: isSelected
                  ? const Color(0xFFF59E0B)
                  : const Color(0xFF3F3F46),
              width: isSelected ? 1.8 : 1.1,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.4),
                blurRadius: 6,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: InkWell(
              onTap: () {
                if (isSelectionMode) {
                  setState(() {
                    if (isSelected) {
                      _selectedFolderRels.remove(group.info.relativePath);
                    } else {
                      _selectedFolderRels.add(group.info.relativePath);
                    }
                  });
                } else {
                  _openWatchFolderDetail(group);
                }
              },
              onLongPress: () {
                if (!isSelectionMode) {
                  _enterFolderSelectionMode(group.info.relativePath);
                } else {
                  setState(() {
                    if (isSelected) {
                      _selectedFolderRels.remove(group.info.relativePath);
                    } else {
                      _selectedFolderRels.add(group.info.relativePath);
                    }
                  });
                }
              },
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (posterFile != null)
                          Image.file(
                            posterFile,
                            fit: BoxFit.cover,
                            cacheWidth: 260,
                            errorBuilder: (_, __, ___) => _buildGridPosterPlaceholder(group),
                          )
                        else
                          _buildGridPosterPlaceholder(group),

                        // Bottom-right pill badge (Episode count / Watched / Size)
                        Positioned(
                          right: 5,
                          bottom: 5,
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2.5),
                            decoration: BoxDecoration(
                              color: allCompleted
                                  ? const Color(0xFF166534).withOpacity(0.92)
                                  : Colors.black.withOpacity(0.78),
                              borderRadius: BorderRadius.circular(2),
                              border: Border.all(
                                color: allCompleted
                                    ? const Color(0xFF10B981)
                                    : Colors.white.withOpacity(0.22),
                                width: 0.8,
                              ),
                            ),
                            child: Text(
                              badgeText,
                              style: TextStyle(
                                color: allCompleted ? const Color(0xFF86EFAC) : Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ),

                        if (isSelectionMode)
                          Positioned(
                            top: 6,
                            left: 6,
                            child: Container(
                              width: 22,
                              height: 22,
                              decoration: BoxDecoration(
                                color: isSelected ? const Color(0xFF00E676) : Colors.black.withOpacity(0.65),
                                shape: BoxShape.circle,
                                border: Border.all(color: Colors.white, width: 1.5),
                              ),
                              child: isSelected
                                  ? const Icon(Icons.check_rounded, size: 15, color: Colors.black)
                                  : null,
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (cardProgress > 0)
                    LinearProgressIndicator(
                      value: cardProgress,
                      minHeight: 3,
                      backgroundColor: const Color(0xFF21262D),
                      color: const Color(0xFF00E676),
                    ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(7, 7, 7, 8),
                    child: Text(
                      group.info.displayName,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        height: 1.25,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildGridPosterPlaceholder(_WatchFolderGroup group) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFF252A3A), Color(0xFF151924)],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Center(
        child: Icon(
          group.info.category == 'SERIES' ? Icons.live_tv_rounded : Icons.movie_rounded,
          size: 38,
          color: const Color(0xFF58A6FF).withOpacity(0.75),
        ),
      ),
    );
  }

  // ==========================================================================
  // LEVEL 3: MOVIE / SERIES DETAIL VIEW (POSTER + REVIEW + FILES WITH PLAY)
  // ==========================================================================
  Widget _buildDetailTopTabButton({
    required int index,
    required String label,
    required IconData icon,
    required IconData activeIcon,
    required Color accentColor,
  }) {
    final bool isSelected = _detailTabIndex == index;
    return Expanded(
      child: InkWell(
        onTap: () {
          if (_detailTabIndex != index) {
            setState(() {
              _detailTabIndex = index;
            });
          }
        },
        borderRadius: BorderRadius.circular(2),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(vertical: 6.5, horizontal: 8),
          decoration: BoxDecoration(
            gradient: isSelected
                ? LinearGradient(
                    colors: [
                      accentColor.withOpacity(0.20),
                      accentColor.withOpacity(0.06),
                    ],
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                  )
                : null,
            borderRadius: BorderRadius.circular(2),
            border: Border.all(
              color: isSelected ? accentColor.withOpacity(0.75) : Colors.transparent,
              width: 1.1,
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                isSelected ? activeIcon : icon,
                size: 17,
                color: isSelected ? accentColor : const Color(0xFF8B949E),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: isSelected ? Colors.white : const Color(0xFF8B949E),
                    fontSize: 13,
                    fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFolderDetailView(BuildContext context, _WatchFolderGroup group) {
    final files = group.files;
    final selectedItems = files.where((d) => d.isSelected).toList();
    final isSeries = group.info.category == 'SERIES';
    final File? posterFile =
        OfflineCacheService.instance.getCachedPosterFileByRelSync(group.info.posterRel) ??
            (files.isNotEmpty
                ? OfflineCacheService.instance.getCachedPosterForFileSync(files.first.name)
                : null);

    int watchedCount = 0;
    for (final f in files) {
      final wp = watchHistory.getProgress(f.name);
      if (wp != null && wp.isCompleted) watchedCount++;
    }

    final bool isReviewForCurrent = _loadedReviewFolderRel == group.info.relativePath;
    final bool isReviewLoading = _isLoadingDetailReview && isReviewForCurrent;
    final String? reviewText = isReviewForCurrent ? _activeDetailReview : null;

    return Column(
      children: [
        // Top Bar
        if (_isWatchSelectionMode)
          Container(
            padding: const EdgeInsets.fromLTRB(8, 8, 12, 8),
            decoration: const BoxDecoration(
              color: Color(0xFF161B22),
              border: Border(bottom: BorderSide(color: Color(0xFF30363D), width: 0.8)),
            ),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close_rounded, color: Colors.white, size: 22),
                  onPressed: _exitWatchSelectionMode,
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(),
                ),
                const SizedBox(width: 6),
                Text(
                  "ရွေးထားသည် (${selectedItems.length})",
                  style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                ),
                const Spacer(),
                InkWell(
                  onTap: () {
                    setState(() {
                      final allSel = files.isNotEmpty && files.every((d) => d.isSelected);
                      for (final d in files) {
                        d.isSelected = !allSel;
                      }
                    });
                  },
                  borderRadius: BorderRadius.circular(3),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF21262D),
                      borderRadius: BorderRadius.circular(3),
                      border: Border.all(color: const Color(0xFF38BDF8).withOpacity(0.5)),
                    ),
                    child: Text(
                      files.isNotEmpty && files.every((d) => d.isSelected) ? "Unselect" : "Select All",
                      style: const TextStyle(color: Color(0xFF58A6FF), fontSize: 11.5, fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFFB91C1C),
                    disabledBackgroundColor: const Color(0xFF21262D),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    minimumSize: Size.zero,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(3)),
                    elevation: 0,
                  ),
                  onPressed: selectedItems.isEmpty
                      ? null
                      : () => _confirmDelete(
                            items: selectedItems,
                            title: "ဖိုင်များ ဖျက်မည် (${selectedItems.length})",
                            isFinishedTab: true,
                          ),
                  icon: const Icon(Icons.delete_outline_rounded, size: 16, color: Colors.white),
                  label: const Text(
                    "ဖျက်မည်",
                    style: TextStyle(color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
          )
        else
          Container(
            padding: const EdgeInsets.fromLTRB(8, 8, 10, 6),
            child: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.arrow_back_ios_new_rounded, color: Colors.white, size: 19),
                  onPressed: () {
                    setState(() {
                      _selectedWatchFolderRel = null;
                      _detailTabIndex = 0;
                      _isLoadingDetailReview = false;
                      _isWatchSelectionMode = false;
                    });
                  },
                  tooltip: "နောက်သို့",
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Text(
                    group.info.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
                const SizedBox(width: 6),
                IconButton(
                  icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFF85149), size: 22),
                  onPressed: () {
                    if (files.length == 1) {
                      _confirmDelete(
                        items: files,
                        title: "ဇာတ်ကား ဖျက်မည်",
                        isFinishedTab: true,
                      );
                    } else {
                      _enterWatchSelectionMode();
                    }
                  },
                  tooltip: "ဖျက်မည်",
                  padding: const EdgeInsets.all(6),
                  constraints: const BoxConstraints(),
                ),
              ],
            ),
          ),

        // Top 2-Tab Bar: [ PLAY ] [ ဇာတ်လမ်းအညွှန်း ]
        if (!_isWatchSelectionMode)
          Container(
            margin: const EdgeInsets.fromLTRB(10, 4, 10, 6),
            padding: const EdgeInsets.all(3),
            decoration: BoxDecoration(
              color: const Color(0xFF141419),
              borderRadius: BorderRadius.circular(3),
              border: Border.all(color: const Color(0xFF27272A), width: 1.0),
            ),
            child: Row(
              children: [
                _buildDetailTopTabButton(
                  index: 0,
                  label: "PLAY",
                  icon: Icons.play_circle_outline_rounded,
                  activeIcon: Icons.play_circle_fill_rounded,
                  accentColor: const Color(0xFF00E676),
                ),
                const SizedBox(width: 6),
                _buildDetailTopTabButton(
                  index: 1,
                  label: "ဇာတ်လမ်းအညွှန်း",
                  icon: Icons.description_outlined,
                  activeIcon: Icons.description_rounded,
                  accentColor: const Color(0xFF4A9EFF),
                ),
              ],
            ),
          ),

        // Tab Content
        Expanded(
          child: (_detailTabIndex == 0 || _isWatchSelectionMode)
              ? ListView(
                  key: PageStorageKey<String>('detail_watch_${group.info.relativePath}'),
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 20),
                  children: [
                    // 1. TOP: Large Movie / Series Poster (folder.jpg) + Title + Stats Card
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFF141419),
                        borderRadius: BorderRadius.circular(3),
                        border: Border.all(color: const Color(0xFF27272A), width: 1.0),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 240),
                              child: AspectRatio(
                                aspectRatio: 0.72,
                                child: Container(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(3),
                                    border: Border.all(
                                      color: const Color(0xFF3F3F46),
                                      width: 1.1,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withOpacity(0.5),
                                        blurRadius: 12,
                                        offset: const Offset(0, 4),
                                      ),
                                    ],
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(2),
                                    child: posterFile != null
                                        ? Image.file(
                                            posterFile,
                                            fit: BoxFit.cover,
                                            cacheWidth: 600,
                                            errorBuilder: (_, __, ___) => _buildGridPosterPlaceholder(group),
                                          )
                                        : _buildGridPosterPlaceholder(group),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3.5),
                            decoration: BoxDecoration(
                              color: (isSeries ? const Color(0xFF238636) : const Color(0xFF1F6FEB))
                                  .withOpacity(0.22),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: isSeries ? const Color(0xFF00E676) : const Color(0xFF58A6FF),
                                width: 0.9,
                              ),
                            ),
                            child: Text(
                              isSeries ? "📺 SERIES" : "🎬 MOVIE",
                              style: TextStyle(
                                color: isSeries ? const Color(0xFF00E676) : const Color(0xFF58A6FF),
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            group.info.displayName,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 16.5,
                              fontWeight: FontWeight.bold,
                              height: 1.3,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            isSeries
                                ? "စုစုပေါင်း: ${files.length} ပိုင်း • ${_formatBytes(group.totalBytes)}"
                                : "ဖိုင်အရေအတွက်: ${files.length} ဖိုင် • ${_formatBytes(group.totalBytes)}",
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Color(0xFF94A3B8),
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (watchedCount > 0) ...[
                            const SizedBox(height: 5),
                            Text(
                              isSeries
                                  ? "✓ ကြည့်ပြီး $watchedCount / ${files.length} ပိုင်း"
                                  : "✓ ကြည့်ပြီးပါပြီ",
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Color(0xFF00E676),
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),

                    // 2. BOTTOM: Files List with Thumbnail + Play Button
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF141419),
                        borderRadius: BorderRadius.circular(3),
                        border: Border.all(color: const Color(0xFF27272A), width: 1),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                isSeries ? "📺 အပိုင်းများ (${files.length})" : "🎬 ဖိုင်စာရင်း (${files.length})",
                                style: const TextStyle(
                                  color: Color(0xFF4A9EFF),
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                              if (!_isWatchSelectionMode)
                                InkWell(
                                  onTap: () => _enterWatchSelectionMode(),
                                  borderRadius: BorderRadius.circular(8),
                                  child: const Padding(
                                    padding: EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    child: Text(
                                      "ရွေးဖျက်မည်",
                                      style: TextStyle(
                                        color: Color(0xFFF85149),
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const Divider(color: Color(0xFF283548), height: 16),
                          ...files.map((item) => _buildFileActionRow(
                                item,
                                isApk: false,
                                folderPlaylist: files,
                                isSelectionMode: _isWatchSelectionMode,
                              )),
                        ],
                      ),
                    ),
                  ],
                )
              : ListView(
                  key: PageStorageKey<String>('detail_review_${group.info.relativePath}'),
                  padding: const EdgeInsets.fromLTRB(12, 2, 12, 24),
                  children: [
                    if (isReviewLoading)
                      Container(
                        padding: const EdgeInsets.symmetric(vertical: 36, horizontal: 16),
                        decoration: BoxDecoration(
                          color: const Color(0xFF151A24),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: const Color(0xFF263247), width: 1),
                        ),
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.4,
                                color: Color(0xFF4A9EFF),
                              ),
                            ),
                            SizedBox(height: 12),
                            Text(
                              "ဇာတ်လမ်းအညွှန်း ဖတ်နေသည်...",
                              style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
                            ),
                          ],
                        ),
                      )
                    else if (reviewText != null && reviewText.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.all(15),
                        decoration: BoxDecoration(
                          color: const Color(0xFF1A1A2A),
                          borderRadius: BorderRadius.circular(4),
                          border: const Border(
                            left: BorderSide(color: Color(0xFF4A9EFF), width: 4),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Row(
                              children: [
                                Icon(Icons.description_outlined, color: Color(0xFF4A9EFF), size: 16),
                                SizedBox(width: 6),
                                Text(
                                  "ဇာတ်လမ်းအညွှန်း (REVIEW)",
                                  style: TextStyle(
                                    color: Color(0xFF4A9EFF),
                                    fontSize: 12,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: 0.4,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Text(
                              reviewText,
                              style: const TextStyle(
                                color: Color(0xFFE2E8F0),
                                fontSize: 13.5,
                                height: 1.6,
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      Container(
                        padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 20),
                        decoration: BoxDecoration(
                          color: const Color(0xFF151A24),
                          borderRadius: BorderRadius.circular(3),
                          border: Border.all(color: const Color(0xFF263247), width: 1),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.description_outlined,
                              size: 42,
                              color: Colors.white.withOpacity(0.22),
                            ),
                            const SizedBox(height: 10),
                            const Text(
                              "ဇာတ်လမ်းအညွှန်း မရှိသေးပါ",
                              style: TextStyle(
                                color: Color(0xFFC9D1D9),
                                fontSize: 14,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 4),
                            const Text(
                              "ဤဇာတ်ကားအတွက် Offline Cache ထဲတွင် အညွှန်းစာသား မတွေ့ရှိပါ",
                              textAlign: TextAlign.center,
                              style: TextStyle(color: Color(0xFF8B949E), fontSize: 12),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _buildFileActionRow(
    DownloadItem item, {
    required bool isApk,
    required List<DownloadItem>? folderPlaylist,
    required bool isSelectionMode,
  }) {
    final wp = isApk ? null : watchHistory.getProgress(item.name);

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 3.5),
      decoration: BoxDecoration(
        color: item.isSelected ? const Color(0xFF1E1A12) : const Color(0xFF141419),
        borderRadius: BorderRadius.circular(3),
        border: Border.all(
          color: item.isSelected ? const Color(0xFFF59E0B) : const Color(0xFF27272A),
          width: item.isSelected ? 1.3 : 1,
        ),
      ),
      child: InkWell(
        onTap: () {
          if (isSelectionMode) {
            setState(() {
              item.isSelected = !item.isSelected;
            });
          } else {
            _openDownloadedFile(item, playlistItems: folderPlaylist);
          }
        },
        onLongPress: () {
          if (!isSelectionMode) {
            if (isApk) {
              _enterApkSelectionMode(item);
            } else {
              _enterWatchSelectionMode(item);
            }
          } else {
            setState(() {
              item.isSelected = !item.isSelected;
            });
          }
        },
        borderRadius: BorderRadius.circular(3),
        child: Padding(
          padding: EdgeInsets.fromLTRB(isSelectionMode ? 4 : 8, 6, 8, 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              if (isSelectionMode) ...[
                _buildSelectionCheckbox(item, isFinished: true),
                const SizedBox(width: 2),
              ],
              _buildFinishedThumbnail(
                item,
                isApk,
                width: 56,
                height: 76,
                showPlayBadge: false,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      item.name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 13,
                        fontWeight: FontWeight.bold,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 5),
                    Row(
                      children: [
                        Text(
                          _formatBytes(item.sizeBytes),
                          style: const TextStyle(
                            color: Color(0xFF8B949E),
                            fontSize: 11,
                          ),
                        ),
                        if (wp != null && wp.isCompleted) ...[
                          const SizedBox(width: 8),
                          const Flexible(
                            child: Text(
                              "• ကြည့်ပြီး ✓",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: Color(0xFF00E676),
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ] else if (wp != null && wp.hasResumePoint) ...[
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              "• ${_formatDurationMs(wp.posMs)} / ${_formatDurationMs(wp.durMs)}",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: Color(0xFF58A6FF),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (wp != null && (wp.hasResumePoint || wp.isCompleted)) ...[
                      const SizedBox(height: 5),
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
                ),
              ),
              const SizedBox(width: 8),
              if (!isSelectionMode)
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    onTap: () => _openDownloadedFile(item, playlistItems: folderPlaylist),
                    borderRadius: BorderRadius.circular(2),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: isApk ? const Color(0xFF1D4ED8) : const Color(0xFF10B981),
                        borderRadius: BorderRadius.circular(2),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            isApk ? Icons.install_mobile_rounded : Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 17,
                          ),
                          const SizedBox(width: 3),
                          Text(
                            isApk ? "သွင်းမည်" : "Play",
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 11.5,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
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
    return ListenableBuilder(
      listenable: engine,
      builder: (context, _) {
        if (_isWatchMode) {
          return _buildWatchLibraryScreen(context);
        }
        return _buildQueueScreen(context);
      },
    );
  }
}

class _WatchFolderGroup {
  final CachedFolderInfo info;
  final List<DownloadItem> files;
  final Set<String> extraRelPaths;

  _WatchFolderGroup({
    required this.info,
    required this.files,
    Set<String>? extraRelPaths,
  }) : extraRelPaths = extraRelPaths ?? <String>{};

  int get totalBytes => files.fold<int>(0, (sum, f) => sum + f.sizeBytes);
}
