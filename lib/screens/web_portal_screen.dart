import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import '../services/download_engine.dart';
import '../services/offline_cache_service.dart';
import 'downloader_screen.dart';

class WebPortalScreen extends StatefulWidget {
  final Function(int)? onTabChangeRequested;

  const WebPortalScreen({super.key, this.onTabChangeRequested});

  @override
  State<WebPortalScreen> createState() => _WebPortalScreenState();
}

class _WebPortalScreenState extends State<WebPortalScreen> {
  late final WebViewController _controller;
  final DownloadEngine _engine = DownloadEngine();
  bool _isLoading = true;
  bool _isConnectionError = false;
  DateTime? _lastBackPressTime;

  static const List<String> _servers = [
    'http://10.10.10.10:1000',
    'http://192.168.1.50:1000',
    'http://127.0.0.1:1000',
  ];

  static const String _userNameFilePath = '/storage/emulated/0/Download/DataPlus/user_name.txt';
  static const String _deviceIdFilePath = '/storage/emulated/0/Download/DataPlus/device_id.txt';
  static const String _oldDeviceIdFilePath = '/storage/emulated/0/Download/.Dataplus/.device_id';

  @override
  void initState() {
    super.initState();
    _initController();
    OfflineCacheService.instance.onlineNotifier.addListener(_onConnectivityChanged);
    _loadPortal();
  }

  @override
  void dispose() {
    OfflineCacheService.instance.onlineNotifier.removeListener(_onConnectivityChanged);
    super.dispose();
  }

  String _getRealServerUrl() {
    final host = OfflineCacheService.instance.activeUpstreamHost;
    if (host != null && host.isNotEmpty) {
      return 'http://$host:1000';
    }
    return 'http://10.10.10.10:1000';
  }

  Future<void> _loadPortal() async {
    setState(() {
      _isLoading = true;
      _isConnectionError = false;
    });

    await OfflineCacheService.instance.init();
    _controller.loadRequest(Uri.parse('${OfflineCacheService.instance.localBaseUrl}/'));
  }

  void _onConnectivityChanged() {
    if (!mounted) return;
    final isOnline = OfflineCacheService.instance.isOnline;

    if (isOnline) {
      // Online ပြန်ဖြစ်သည်နှင့် Offline စာတန်းကို ဖျောက်ပြီး Cart ကို Server နှင့် Sync လုပ်မည်
      _controller.runJavaScript('''
        (function() {
          var pill = document.getElementById('dpOfflinePill');
          if (pill) pill.remove();
          if (document.body && document.body.innerText.indexOf('ဤစာမျက်နှာကို ဖုန်းထဲတွင် Cache မသိမ်းရသေးပါ') !== -1) {
            window.location.href = '/';
            return;
          }
          try {
            var localCart = JSON.parse(localStorage.getItem('dp_cart') || '[]');
            var devId = localStorage.getItem('dp_device_id') || '';
            if (localCart.length > 0) {
              fetch('/api/cart/add_batch?device_id=' + encodeURIComponent(devId), {
                method: 'POST',
                headers: { 'Content-Type': 'application/json' },
                body: JSON.stringify({ paths: localCart })
              }).catch(function(){});
            }
          } catch(e) {}
        })();
      ''').catchError((_) {});
    } else {
      // Offline ဖြစ်သွားပါက အပေါ်ညာဘက်ထောင့်တွင် Offline (Cached) စာတန်း ပြပေးမည်
      _controller.runJavaScript('''
        (function() {
          if (!document.getElementById('dpOfflinePill') && document.body) {
            var d = document.createElement('div');
            d.id = 'dpOfflinePill';
            d.style.cssText = 'position:fixed;top:6px;right:8px;z-index:999999;background:rgba(180,83,9,0.92);color:#fff;border:1px solid #fbbf24;padding:3px 10px;border-radius:14px;font-size:11px;font-weight:bold;box-shadow:0 2px 10px rgba(0,0,0,0.6);pointer-events:none;';
            d.innerText = '📴 Offline (Cached)';
            document.body.appendChild(d);
          }
        })();
      ''').catchError((_) {});
    }
  }

  Future<String> _getPersistentDeviceId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      String? deviceId = prefs.getString('device_id');

      final safeDir = Directory('/storage/emulated/0/Download/DataPlus');
      final safeFile = File(_deviceIdFilePath);
      final oldFile = File(_oldDeviceIdFilePath);

      try {
        if (await oldFile.exists()) {
          final oldContent = (await oldFile.readAsString()).trim();
          if (oldContent.isNotEmpty && (deviceId == null || deviceId.isEmpty)) {
            deviceId = oldContent;
          }
          try { await oldFile.delete(); } catch (_) {}
        }

        if (deviceId == null || deviceId.isEmpty) {
          if (await safeFile.exists()) {
            final content = (await safeFile.readAsString()).trim();
            if (content.isNotEmpty) {
              deviceId = content;
            }
          }
        }
      } catch (_) {}

      if (deviceId == null || deviceId.isEmpty) {
        final rand = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
        deviceId = 'dp_${rand}_${DateTime.now().millisecond}';
      }

      await prefs.setString('device_id', deviceId);
      try {
        if (!await safeDir.exists()) {
          await safeDir.create(recursive: true);
        }
        await safeFile.writeAsString(deviceId);
      } catch (_) {}

      return deviceId;
    } catch (_) {
      return 'dp_fallback_${DateTime.now().millisecondsSinceEpoch}';
    }
  }

  void _initController() {
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(const Color(0xFF0A0A0A))
      ..addJavaScriptChannel(
        'DataPlusUserBridge',
        onMessageReceived: (JavaScriptMessage message) {
          final name = message.message.trim();
          if (name.isNotEmpty) {
            _saveUserNamePermanently(name);
          }
        },
      )
      ..addJavaScriptChannel(
        'DataPlusDownloadBridge',
        onMessageReceived: (JavaScriptMessage message) {
          _processIncomingDownloadLinks(message.message);
        },
      )
      ..addJavaScriptChannel(
        'DataPlusStorageBridge',
        onMessageReceived: (JavaScriptMessage message) async {
          final msg = message.message.trim();
          if (msg.startsWith('target:')) {
            final target = msg.substring(7);
            await _engine.setStorageTarget(target);
          }
          _sendStorageToWeb();
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (NavigationRequest request) {
            final url = request.url;

            if (url.contains('/api/download/apk') ||
                url.toLowerCase().contains('.apk') ||
                url.contains('/api/download/file')) {
              _processIncomingDownloadLinks(url);
              return NavigationDecision.prevent;
            }

            if (url.startsWith('dataplus://') || url.startsWith('intent://')) {
              final matches = RegExp(r'https?://[^\s;"]+').allMatches(url);
              if (matches.isNotEmpty) {
                final links = matches.map((m) => m.group(0)!).toList();
                _processIncomingDownloadLinks(links.join('\n'));
              }
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onWebResourceError: (WebResourceError error) {
            if (error.isForMainFrame ?? true) {
              setState(() {
                _isLoading = false;
                _isConnectionError = true;
              });
            }
          },
          onPageStarted: (String url) {
            setState(() {
              _isConnectionError = false;
            });
          },
          onPageFinished: (String url) async {
            if (_isLoading) {
              setState(() => _isLoading = false);
            }

            await _sendStorageToWeb();

            final deviceId = await _getPersistentDeviceId();
            final savedName = await _getSavedUserName() ?? '';
            final isOfflineNow = !OfflineCacheService.instance.isOnline;

            await _controller.runJavaScript('''
              (function() {
                var devId = '$deviceId';
                var sName = '$savedName';
                var isOffline = $isOfflineNow;

                if (devId && devId !== '') {
                  window.DP_DEVICE_ID = devId;
                  localStorage.setItem('dp_device_id', devId);
                  if (window.setAppDeviceId) {
                    window.setAppDeviceId(devId);
                  }
                }

                if (sName && sName !== '' && sName.toUpperCase() !== 'GUEST') {
                  var curName = localStorage.getItem('dp_user_name') || localStorage.getItem('customer_name');
                  if (!curName || curName === '' || curName === 'Customer') {
                    localStorage.setItem('dp_user_name', sName);
                    localStorage.setItem('customer_name', sName);
                  }
                }

                if (isOffline && !document.getElementById('dpOfflinePill') && document.body) {
                  var pill = document.createElement('div');
                  pill.id = 'dpOfflinePill';
                  pill.style.cssText = 'position:fixed;top:6px;right:8px;z-index:999999;background:rgba(180,83,9,0.92);color:#fff;border:1px solid #fbbf24;padding:3px 10px;border-radius:14px;font-size:11px;font-weight:bold;box-shadow:0 2px 10px rgba(0,0,0,0.6);pointer-events:none;';
                  pill.innerText = '📴 Offline (Cached)';
                  document.body.appendChild(pill);
                }

                // Offline ဖြစ်နေချိန် trailer.mp4 ဖွင့်ကြည့်ပါက အသိပေးစာ ပြပေးခြင်း
                document.addEventListener('error', function(e) {
                  var el = e.target;
                  if (el && el.tagName === 'VIDEO' && isOffline) {
                    var msg = document.createElement('div');
                    msg.style.cssText = 'position:fixed;bottom:75px;left:50%;transform:translateX(-50%);background:#7c2d12;border:1px solid #fb923c;color:#fff;padding:10px 18px;border-radius:24px;font-size:12px;font-weight:bold;z-index:999999;white-space:nowrap;box-shadow:0 4px 16px rgba(0,0,0,0.8);';
                    msg.innerText = '📡 ဆိုင် Wi-Fi ချိတ်ဆက်ထားမှ Trailer ကြည့်ရှုနိုင်ပါမည်';
                    document.body.appendChild(msg);
                    setTimeout(function() { if (msg.parentElement) msg.remove(); }, 3000);
                  }
                }, true);

                var origSetItem = localStorage.setItem;
                localStorage.setItem = function(key, val) {
                  origSetItem.apply(this, arguments);
                  if ((key === 'customer_name' || key === 'dp_user_name') && val && window.DataPlusUserBridge) {
                    window.DataPlusUserBridge.postMessage(val);
                  }
                };

                if (navigator.clipboard) {
                  var origWriteText = navigator.clipboard.writeText;
                  navigator.clipboard.writeText = function(text) {
                    if (window.DataPlusDownloadBridge && typeof text === 'string' && text.indexOf('http') !== -1) {
                      window.DataPlusDownloadBridge.postMessage(text);
                    }
                    return origWriteText ? origWriteText.apply(navigator.clipboard, arguments) : Promise.resolve();
                  };
                }

                var origExec = document.execCommand;
                document.execCommand = function(cmd) {
                  if (cmd === 'copy') {
                    try {
                      var sel = window.getSelection().toString();
                      if (!sel) {
                        var activeEl = document.activeElement;
                        if (activeEl && (activeEl.tagName === 'TEXTAREA' || activeEl.tagName === 'INPUT')) {
                          sel = activeEl.value;
                        }
                      }
                      if (window.DataPlusDownloadBridge && sel && sel.indexOf('http') !== -1) {
                        window.DataPlusDownloadBridge.postMessage(sel);
                      }
                    } catch(e) {}
                  }
                  return origExec ? origExec.apply(document, arguments) : true;
                };

                document.addEventListener('click', function(e) {
                  var a = e.target.closest('a');
                  if (a && a.href && (a.href.indexOf('/api/download/apk') !== -1 || a.href.indexOf('.apk') !== -1)) {
                    e.preventDefault();
                    if (window.DataPlusDownloadBridge) {
                      window.DataPlusDownloadBridge.postMessage(a.href);
                    }
                    return;
                  }

                  var target = e.target.closest('button, a, div, input');
                  if (!target) return;
                  var txt = (target.innerText || target.value || '').toLowerCase();
                  if (txt.includes('ဖွင့်') || txt.includes('app') || txt.includes('download') || txt.includes('ဒေါင်း') || txt.includes('သွင်း')) {
                    setTimeout(function() {
                      var ta = document.querySelector('textarea');
                      if (ta && ta.value && ta.value.indexOf('http') !== -1) {
                        if (window.DataPlusDownloadBridge) {
                          window.DataPlusDownloadBridge.postMessage(ta.value);
                        }
                      }
                    }, 150);
                  }
                }, true);
              })();
            ''');
          },
        ),
      );

    if (_controller.platform is AndroidWebViewController) {
      final androidController = _controller.platform as AndroidWebViewController;
      androidController.setOnShowFileSelector((FileSelectorParams params) async {
        try {
          const channel = MethodChannel('com.dataplus/storage');
          final String? pickedPath = await channel.invokeMethod<String>('pickImage');
          if (pickedPath != null && pickedPath.isNotEmpty) {
            return [Uri.file(pickedPath).toString()];
          }
        } catch (_) {}
        return [];
      });
    }
  }

  Future<void> _processIncomingDownloadLinks(String payload) async {
    if (payload.trim().isEmpty) return;

    await OfflineCacheService.instance.checkConnectivityAndSync(forceSync: false);
    if (!OfflineCacheService.instance.isOnline) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('📡 Offline ဖြစ်နေပါသည် — ဆိုင် Wi-Fi ချိတ်ဆက်ပြီးမှ ဒေါင်းလုဒ်ဆွဲနိုင်ပါမည်'),
            backgroundColor: Color(0xFFB45309),
          ),
        );
      }
      return;
    }

    final realBaseUrl = _getRealServerUrl();
    final proxyBaseUrl = OfflineCacheService.instance.localBaseUrl;

    List<String> rawUrls = [];
    try {
      final decoded = jsonDecode(payload);
      if (decoded is List) {
        rawUrls = decoded.map((e) => e.toString().trim()).where((u) => u.isNotEmpty).toList();
      }
    } catch (_) {
      rawUrls = payload
          .split(RegExp(r'[\r\n,]+'))
          .map((e) => e.trim())
          .where((u) => u.isNotEmpty)
          .toList();
    }

    List<String> finalUrls = rawUrls.map((u) {
      String link = u;
      if (!link.startsWith('http')) {
        link = link.startsWith('/') ? '$realBaseUrl$link' : '$realBaseUrl/$link';
      } else if (link.startsWith(proxyBaseUrl)) {
        link = link.replaceFirst(proxyBaseUrl, realBaseUrl);
      } else {
        for (final server in _servers) {
          if (link.startsWith(server)) {
            link = link.replaceFirst(server, realBaseUrl);
            break;
          }
        }
      }
      return link;
    }).where((u) => u.startsWith('http')).toList();

    if (finalUrls.isNotEmpty) {
      _engine.addUrls(finalUrls);

      final mediaUrls = finalUrls.where((u) => !u.toLowerCase().endsWith('.apk')).toList();

      if (mediaUrls.isNotEmpty) {
        int mc = 0;
        int sc = 0;
        String detectedCode = '';

        for (final u in mediaUrls) {
          bool isSeries = false;
          final uri = Uri.tryParse(u);

          if (uri != null) {
            if (detectedCode.isEmpty) {
              detectedCode = uri.queryParameters['code'] ?? '';
            }

            final pathParam = uri.queryParameters['path'] ?? '';
            if (pathParam.toUpperCase().contains('SERIES')) {
              isSeries = true;
            }

            final fParam = uri.queryParameters['f'] ?? uri.queryParameters['ref'] ?? '';
            if (!isSeries && fParam.isNotEmpty) {
              try {
                String norm = fParam.replaceAll('-', '+').replaceAll('_', '/');
                while (norm.length % 4 != 0) {
                  norm += '=';
                }
                final decodedBytes = base64Decode(norm);
                final decodedPath = utf8.decode(decodedBytes, allowMalformed: true).toUpperCase();
                if (decodedPath.contains('SERIES')) {
                  isSeries = true;
                }
              } catch (_) {}
            }

            if (!isSeries) {
              final fullDecoded = Uri.decodeComponent(u).toUpperCase();
              if (fullDecoded.contains('SERIES')) {
                isSeries = true;
              }
            }
          }

          if (isSeries) {
            sc++;
          } else {
            mc++;
          }
        }

        try {
          final currentWebUrl = await _controller.currentUrl() ?? '';
          if (detectedCode.isEmpty) {
            final webMatch = RegExp(r'/download/([a-zA-Z0-9]+)').firstMatch(currentWebUrl);
            if (webMatch != null) {
              detectedCode = webMatch.group(1) ?? '';
            }
          }
        } catch (_) {}

        String custName = await _getSavedUserName() ?? 'Customer';

        if (detectedCode.isNotEmpty) {
          try {
            final client = HttpClient()..connectionTimeout = const Duration(milliseconds: 1500);
            final req = await client.getUrl(Uri.parse('$realBaseUrl/api/download/code_info/$detectedCode'));
            final resp = await req.close();
            if (resp.statusCode == HttpStatus.ok) {
              final body = await resp.transform(utf8.decoder).join();
              final data = jsonDecode(body);
              if (data['summary'] != null) {
                mc = data['summary']['movies_count'] ?? mc;
                sc = data['summary']['series_count'] ?? sc;
              }
              if (data['customer'] != null && (data['customer'] as String).isNotEmpty) {
                custName = data['customer'];
                if (custName.toUpperCase() != 'GUEST') {
                  _saveUserNamePermanently(custName);
                }
              }
            }
            client.close();
          } catch (_) {}
        }

        DownloaderScreen.setPendingVoucher(
          customerName: custName,
          movieCount: mc,
          seriesCount: sc,
          serverUrl: realBaseUrl,
        );
      }

      widget.onTabChangeRequested?.call(1);
    }
  }

  Future<void> _sendStorageToWeb() async {
    await _engine.updateStorageInfo();
    final storageData = jsonEncode({
      'free': _engine.freeStorageBytes,
      'total': _engine.totalStorageBytes,
      'sdAvailable': _engine.isSdAvailable,
      'sdFree': _engine.freeSdBytes,
      'sdTotal': _engine.totalSdBytes,
      'target': _engine.storageTarget,
    });
    try {
      await _controller.runJavaScript('''
        (function() {
          if (window.setAppStorageInfo) {
            window.setAppStorageInfo($storageData);
          } else {
            window.DP_DEVICE_STORAGE = $storageData;
          }
        })();
      ''');
    } catch (_) {}
  }

  Future<void> _saveUserNamePermanently(String name) async {
    final cleanName = name.trim();
    if (cleanName.isEmpty || cleanName.toUpperCase() == 'GUEST') return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('customer_name', cleanName);

      final dir = Directory('/storage/emulated/0/Download/DataPlus');
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final file = File(_userNameFilePath);
      await file.writeAsString(cleanName);
    } catch (_) {}
  }

  Future<String?> _getSavedUserName() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final pName = prefs.getString('customer_name')?.trim();
      if (pName != null && pName.isNotEmpty && pName.toUpperCase() != 'GUEST') return pName;

      final file = File(_userNameFilePath);
      if (await file.exists()) {
        final name = (await file.readAsString()).trim();
        if (name.isNotEmpty && name.toUpperCase() != 'GUEST') return name;
      }
    } catch (_) {}
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) async {
        if (didPop) return;

        if (await _controller.canGoBack()) {
          await _controller.goBack();
          return;
        }

        final now = DateTime.now();
        if (_lastBackPressTime == null ||
            now.difference(_lastBackPressTime!) > const Duration(seconds: 2)) {
          _lastBackPressTime = now;
          if (mounted) {
            ScaffoldMessenger.of(context).clearSnackBars();
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(
                content: Text(
                  'App မှ ထွက်ရန် နောက်တစ်ကြိမ် ထပ်နှိပ်ပါ',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold),
                ),
                duration: Duration(seconds: 2),
                backgroundColor: Color(0xFF262626),
                behavior: SnackBarBehavior.floating,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.all(Radius.circular(25)),
                ),
                margin: EdgeInsets.symmetric(horizontal: 50, vertical: 20),
              ),
            );
          }
          return;
        }

        SystemNavigator.pop();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFF0A0A0A),
        body: SafeArea(
          child: Stack(
            children: [
              WebViewWidget(controller: _controller),
              if (_isLoading)
                const Center(
                  child: CircularProgressIndicator(color: Color(0xFF00E676)),
                ),
              if (_isConnectionError && !_isLoading)
                Center(
                  child: Container(
                    margin: const EdgeInsets.all(24),
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E1E2E),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: Colors.white12),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.wifi_off_rounded, size: 48, color: Colors.orangeAccent),
                        const SizedBox(height: 12),
                        const Text(
                          'Local Cache Engine ပြန်လည်စတင်နေပါသည်',
                          style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 16),
                        ElevatedButton.icon(
                          onPressed: _loadPortal,
                          icon: const Icon(Icons.refresh, color: Colors.black),
                          label: const Text('ပြန်လည်ဖွင့်မည်', style: TextStyle(color: Colors.black, fontWeight: FontWeight.bold)),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF00E676),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
