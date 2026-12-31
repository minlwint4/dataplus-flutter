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
import '../main.dart';

class WebPortalController {
  _WebPortalScreenState? _state;

  void navigateTo(String route) {
    _state?.navigateToRoute(route);
  }

  void refreshStorage() {
    _state?.refreshStorageBridge();
  }

  Future<void> openCartTab({required bool hasNewCartItems}) async {
    await _state?.openCartTab(hasNewCartItems: hasNewCartItems);
  }
}

class WebPortalScreen extends StatefulWidget {
  final Function(int)? onTabChangeRequested;
  final VoidCallback? onOpenSettingRequested;
  final ValueChanged<int>? onCartCountChanged;
  final WebPortalController? controller;
  final String initialRoute;
  final bool isActiveTab;

  const WebPortalScreen({
    super.key,
    this.onTabChangeRequested,
    this.onOpenSettingRequested,
    this.onCartCountChanged,
    this.controller,
    this.initialRoute = '/',
    this.isActiveTab = true,
  });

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

  static const String _hiddenSystemDir = '/storage/emulated/0/Download/.Dataplus';
  static const String _userNameFilePath = '/storage/emulated/0/Download/.Dataplus/user_name.txt';
  static const String _oldUserNameFilePath = '/storage/emulated/0/Download/DataPlus/user_name.txt';
  static const String _deviceIdFilePath = '/storage/emulated/0/Download/.Dataplus/device_id.txt';
  static const String _oldVisibleDeviceIdFilePath = '/storage/emulated/0/Download/DataPlus/device_id.txt';
  static const String _oldDeviceIdFilePath = '/storage/emulated/0/Download/.Dataplus/.device_id';

  @override
  void initState() {
    super.initState();
    widget.controller?._state = this;
    _initController();
    OfflineCacheService.instance.onlineNotifier.addListener(_onConnectivityChanged);
    OfflineCacheService.instance.catalogSyncCompletedVersion.addListener(_onCatalogPackCompleted);
    _loadPortal();
  }

  @override
  void dispose() {
    if (identical(widget.controller?._state, this)) {
      widget.controller?._state = null;
    }
    OfflineCacheService.instance.catalogSyncCompletedVersion.removeListener(_onCatalogPackCompleted);
    OfflineCacheService.instance.onlineNotifier.removeListener(_onConnectivityChanged);
    super.dispose();
  }

  void navigateToRoute(String route) {
    if (!mounted) return;
    final cleanRoute = route.startsWith('/') ? route : '/$route';
    final uri = Uri.parse('${OfflineCacheService.instance.localBaseUrl}$cleanRoute');
    setState(() {
      _isConnectionError = false;
    });
    _controller.loadRequest(uri);
  }

  Future<void> refreshStorageBridge() async {
    if (!mounted) return;
    await _sendStorageToWeb();
  }

  Future<void> openCartTab({required bool hasNewCartItems}) async {
    if (!mounted) return;
    String curUrl = '';
    try {
      curUrl = await _controller.currentUrl() ?? '';
    } catch (_) {}
    final curPath = Uri.tryParse(curUrl)?.path.toLowerCase() ?? '';

    // Keep the /download/<code> ("DOWNLOADER ဖြင့် ဒေါင်းမည်") page open in CART
    // unless the user has actually added new items to Cart.
    if (curPath.startsWith('/download/')) {
      if (!hasNewCartItems) {
        return;
      }
      navigateToRoute('/cart');
      await _sendStorageToWeb();
      return;
    }

    // If already on /cart, refresh items without disrupting active code-entry / submitted UI
    if (curPath == '/cart') {
      try {
        await _controller.runJavaScript('''
          (function() {
            if (typeof loadCart === 'function' && !window.isCodeSectionOpen && !window.isSavingCart && !window.isCartSavedSuccess) {
              loadCart();
            }
          })();
        ''');
      } catch (_) {}
      await _sendStorageToWeb();
      return;
    }

    navigateToRoute('/cart');
    await _sendStorageToWeb();
  }

  void _onCatalogPackCompleted() {
    if (!mounted) return;
    if (_isConnectionError) {
      _loadPortal();
    }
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
    final route = widget.initialRoute.startsWith('/') ? widget.initialRoute : '/${widget.initialRoute}';
    _controller.loadRequest(Uri.parse('${OfflineCacheService.instance.localBaseUrl}$route'));
  }

  Future<void> _applyOfflineUiStateToWeb(bool isOffline) async {
    await _controller.runJavaScript('''
      (function() {
        window.__DP_IS_OFFLINE = $isOffline;

        function showDpLockToast(msg) {
          var old = document.getElementById("dpLockToast");
          if (old) old.remove();
          var t = document.createElement("div");
          t.id = "dpLockToast";
          t.style.cssText = "position:fixed;bottom:76px;left:50%;transform:translateX(-50%);background:#7c2d12;border:1px solid #fb923c;color:#fff;padding:9px 18px;border-radius:24px;font-size:12px;font-weight:bold;z-index:999999;white-space:nowrap;box-shadow:0 4px 16px rgba(0,0,0,0.85);";
          t.innerText = msg;
          document.body.appendChild(t);
          setTimeout(function() { if (t.parentElement) t.remove(); }, 2500);
        }
        window.__dpShowToast = showDpLockToast;

        // 1. Offline Badge ပြသခြင်း / ဖျောက်ခြင်း
        var pill = document.getElementById("dpOfflinePill");
        if (window.__DP_IS_OFFLINE) {
          if (!pill && document.body) {
            var d = document.createElement("div");
            d.id = "dpOfflinePill";
            d.style.cssText = "position:fixed;top:6px;right:8px;z-index:999999;background:rgba(180,83,9,0.92);color:#fff;border:1px solid #fbbf24;padding:3px 10px;border-radius:14px;font-size:11px;font-weight:bold;box-shadow:0 2px 10px rgba(0,0,0,0.6);pointer-events:none;";
            d.innerText = "Offline (Cached)";
            document.body.appendChild(d);
          }
        } else {
          if (pill) pill.remove();
        }

        // 2. Offline ဖြစ်နေချိန် User Name ပြောင်းလဲခြင်းကို ပိတ်ထားခြင်း
        if (!window.__origChangeUserName && typeof window.changeUserName === "function") {
          window.__origChangeUserName = window.changeUserName;
        }
        if (typeof window.changeUserName === "function") {
          window.changeUserName = function() {
            if (window.__DP_IS_OFFLINE) {
              showDpLockToast("Offline ဖြစ်နေပါသည် — ဆိုင် Wi-Fi ချိတ်ဆက်ပြီးမှ အမည်ပြောင်းနိုင်ပါမည်");
              return;
            }
            if (window.__origChangeUserName) {
              return window.__origChangeUserName.apply(this, arguments);
            }
          };
        }

        window.__applyDpOfflineLocks = function() {
          var offline = !!window.__DP_IS_OFFLINE;

          // Header ပေါ်ရှိ User Badge ကို မှိန်ထားခြင်း
          var userBadge = document.getElementById("userBadge");
          if (userBadge) {
            userBadge.style.opacity = offline ? "0.6" : "1";
          }

          // Cart စာမျက်နှာရှိ "စာရင်းပို့မည်" ခလုတ်ကို မှိန်ပြီး နှိပ်မရအောင် ပိတ်ထားခြင်း
          var allBtns = document.querySelectorAll("button, input[type='submit'], input[type='button'], a");
          var foundCartSubmit = false;
          for (var i = 0; i < allBtns.length; i++) {
            var el = allBtns[i];
            var txt = (el.innerText || el.value || "").trim();
            var oc = (el.getAttribute("onclick") || "");
            var isCartSendBtn = txt.indexOf("စာရင်းပို့မည်") !== -1 ||
                                oc.indexOf("submitOrder") !== -1 ||
                                oc.indexOf("sendOrder") !== -1;

            if (isCartSendBtn) {
              foundCartSubmit = true;
              if (offline) {
                el.setAttribute("data-dp-cart-locked", "1");
                el.disabled = true;
                el.style.opacity = "0.35";
                el.style.filter = "grayscale(100%)";
                el.style.pointerEvents = "none";
                el.style.cursor = "not-allowed";

                if (!document.getElementById("dpCartOfflineNote") && el.parentElement) {
                  var note = document.createElement("div");
                  note.id = "dpCartOfflineNote";
                  note.style.cssText = "margin-top:8px;padding:7px 12px;border-radius:10px;background:rgba(180,83,9,0.22);border:1px solid rgba(251,191,36,0.5);color:#fbbf24;font-size:12px;font-weight:bold;text-align:center;";
                  note.innerText = "Offline ဖြစ်နေပါသည် — ဆိုင် Wi-Fi ချိတ်ဆက်ပြီးမှ စာရင်းပို့နိုင်ပါမည်";
                  el.parentElement.appendChild(note);
                }
              } else if (el.getAttribute("data-dp-cart-locked") === "1") {
                el.removeAttribute("data-dp-cart-locked");
                el.disabled = false;
                el.style.opacity = "";
                el.style.filter = "";
                el.style.pointerEvents = "";
                el.style.cursor = "";
              }
            }

            // Profile စာမျက်နှာရှိ အမည်ပြောင်း/သိမ်း ခလုတ်များကို Offline တွင် ပိတ်ထားခြင်း
            var isNameEditBtn = txt.indexOf("အမည်ပြောင်း") !== -1 ||
                                txt.indexOf("အမည်သိမ်း") !== -1 ||
                                oc.indexOf("updateName") !== -1 ||
                                oc.indexOf("saveName") !== -1;
            if (isNameEditBtn) {
              if (offline) {
                el.setAttribute("data-dp-name-locked", "1");
                el.disabled = true;
                el.style.opacity = "0.38";
                el.style.pointerEvents = "none";
              } else if (el.getAttribute("data-dp-name-locked") === "1") {
                el.removeAttribute("data-dp-name-locked");
                el.disabled = false;
                el.style.opacity = "";
                el.style.pointerEvents = "";
              }
            }
          }

          if (!offline || !foundCartSubmit) {
            var oldNote = document.getElementById("dpCartOfflineNote");
            if (oldNote) oldNote.remove();
          }

          // Profile စာမျက်နှာရှိ Name Input Box များကို Offline တွင် ပြင်မရအောင် ပိတ်ထားခြင်း
          var nameInputs = document.querySelectorAll("#profileNameInput, #userNameInput, #editUserNameInput, input[name='user_name']");
          for (var j = 0; j < nameInputs.length; j++) {
            var inp = nameInputs[j];
            if (offline) {
              inp.setAttribute("data-dp-inp-locked", "1");
              inp.disabled = true;
              inp.style.opacity = "0.5";
            } else if (inp.getAttribute("data-dp-inp-locked") === "1") {
              inp.removeAttribute("data-dp-inp-locked");
              inp.disabled = false;
              inp.style.opacity = "";
            }
          }
        };

        window.__applyDpOfflineLocks();

        // 💾 Combined Storage (Phone + SD Card) support on Cart page
        window.__dpApplyCombinedCartStorage = function(st) {
          st = st || window.DP_DEVICE_STORAGE;
          if (!st || window.__DP_IS_OFFLINE) return;
          if (window.location.pathname.indexOf("/cart") === -1) return;

          var freeInt = Number(st.free || 0);
          var sdAvail = !!st.sdAvailable;
          var freeSd = sdAvail ? Number(st.sdFree || 0) : 0;
          var combinedFree = freeInt + freeSd;
          if (!sdAvail || freeSd <= 0) return;

          // Parse required cart bytes from global summary or DOM text
          var reqBytes = 0;
          if (typeof window.__dpLastCartTotalBytes === "number" && window.__dpLastCartTotalBytes > 0) {
            reqBytes = window.__dpLastCartTotalBytes;
          } else if (document.body) {
            var bodyTxt = document.body.innerText || "";
            var mSize = bodyTxt.match(/(?:စုစုပေါင်းဆိုဒ်|Total Size|ဆိုဒ်)[^0-9]{0,20}([0-9]+(?:\.[0-9]+)?)\s*(GB|MB)/i);
            if (mSize) {
              var numVal = parseFloat(mSize[1]);
              var unit = mSize[2].toUpperCase();
              reqBytes = unit === "GB" ? Math.round(numVal * 1024 * 1024 * 1024) : Math.round(numVal * 1024 * 1024);
            }
          }

          if (reqBytes <= 0) return;
          var activeFree = (st.target === "sdcard") ? freeSd : freeInt;
          var needsCombined = (reqBytes > activeFree) && (reqBytes <= combinedFree);

          var allBtns = document.querySelectorAll("button, input[type='submit'], input[type='button'], a");
          var submitBtn = null;
          for (var i = 0; i < allBtns.length; i++) {
            var el = allBtns[i];
            var txt = (el.innerText || el.value || "").trim();
            var oc = (el.getAttribute("onclick") || "");
            if (txt.indexOf("စာရင်းပို့မည်") !== -1 || oc.indexOf("submitOrder") !== -1 || oc.indexOf("sendOrder") !== -1) {
              submitBtn = el;
              break;
            }
          }

          if (needsCombined) {
            if (submitBtn) {
              submitBtn.disabled = false;
              submitBtn.removeAttribute("disabled");
              submitBtn.classList.remove("disabled");
              submitBtn.style.opacity = "1";
              submitBtn.style.filter = "";
              submitBtn.style.pointerEvents = "auto";
              submitBtn.style.cursor = "pointer";
            }

            // Hide single-storage insufficient warning elements on Cart when combined storage is enough
            var warnEls = document.querySelectorAll("[id*='warn' i], [id*='storage' i], [class*='warn' i], [class*='alert' i], .error-box");
            for (var w = 0; w < warnEls.length; w++) {
              var we = warnEls[w];
              if (we.id === "dpCombinedStorageBanner") continue;
              var wt = (we.innerText || "");
              if (wt.indexOf("နေရာမလောက်") !== -1 || wt.indexOf("Storage မလောက်") !== -1 || wt.indexOf("လွတ်နေရာ မလုံလောက်") !== -1) {
                we.style.display = "none";
                we.setAttribute("data-dp-hidden-warn", "1");
              }
            }

            var fmtGb = function(b) { return (b / (1024 * 1024 * 1024)).toFixed(1) + " GB"; };
            var banner = document.getElementById("dpCombinedStorageBanner");
            if (!banner && submitBtn && submitBtn.parentElement) {
              banner = document.createElement("div");
              banner.id = "dpCombinedStorageBanner";
              banner.style.cssText = "margin:8px 0;padding:8px 12px;border-radius:10px;background:rgba(16,185,129,0.16);border:1px solid rgba(52,211,153,0.55);color:#6ee7b7;font-size:12px;font-weight:bold;line-height:1.4;text-align:center;";
              submitBtn.parentElement.insertBefore(banner, submitBtn);
            }
            if (banner) {
              banner.style.display = "block";
              banner.innerText = "✅ ဖုန်း (" + fmtGb(freeInt) + ") + SD (" + fmtGb(freeSd) + ") = စုစုပေါင်း " + fmtGb(combinedFree) + " လုံလောက်ပါသည် — တစ်ခုပြည့်တာနဲ့ ကျန်တာထဲ အလိုအလျောက် ဆက်ဒေါင်းပေးပါမည်။";
            }
          } else {
            var oldBanner = document.getElementById("dpCombinedStorageBanner");
            if (oldBanner) oldBanner.style.display = "none";
          }
        };

        if (!window.__dpCartFetchHooked && window.fetch) {
          window.__dpCartFetchHooked = true;
          var origFetch = window.fetch;
          window.fetch = function(input, init) {
            var p = origFetch.apply(this, arguments);
            try {
              var u = (typeof input === "string") ? input : (input && input.url ? input.url : "");
              if (u.indexOf("/api/cart/") !== -1) {
                p.then(function(resp) {
                  try {
                    resp.clone().json().then(function(data) {
                      if (data && typeof data.total_mb === "number") {
                        window.__dpLastCartTotalBytes = Math.round(data.total_mb * 1024 * 1024);
                      } else if (data && typeof data.total_bytes === "number") {
                        window.__dpLastCartTotalBytes = data.total_bytes;
                      }
                      if (window.__dpApplyCombinedCartStorage) {
                        setTimeout(window.__dpApplyCombinedCartStorage, 60);
                      }
                    }).catch(function(){});
                  } catch (e) {}
                }).catch(function(){});
              }
            } catch (e) {}
            return p;
          };
        }

        if (window.__dpApplyCombinedCartStorage) {
          window.__dpApplyCombinedCartStorage();
        }

        // 🖼️ Show folder.jpg poster on trailer.mp4, hide big centered play icon, add bottom Play bar & tap-poster-to-play
        window.__dpEnsureTrailerStyle = function() {
          if (document.getElementById("dpTrailerUiStyle")) return;
          var style = document.createElement("style");
          style.id = "dpTrailerUiStyle";
          style.textContent =
            "video::-webkit-media-controls-overlay-play-button," +
            "video::-webkit-media-controls-start-playback-button{" +
            "display:none!important;opacity:0!important;visibility:hidden!important;" +
            "width:0!important;height:0!important;pointer-events:none!important;" +
            "-webkit-appearance:none!important;transform:scale(0)!important;}" +
            ".dp-video-wrap{position:relative!important;display:block!important;width:100%;line-height:0;}" +
            ".dp-video-wrap>video{display:block;width:100%;margin:0!important;}" +
            ".dp-trailer-bottom-bar{position:absolute;left:0;right:0;bottom:0;z-index:25;" +
            "display:flex;align-items:center;justify-content:flex-start;" +
            "padding:24px 10px 10px 10px;" +
            "background:linear-gradient(to top,rgba(0,0,0,0.84) 0%,rgba(0,0,0,0.36) 60%,rgba(0,0,0,0) 100%);" +
            "cursor:pointer;box-sizing:border-box;-webkit-tap-highlight-color:transparent;}" +
            ".dp-trailer-play-pill{display:inline-flex;align-items:center;gap:6px;" +
            "padding:5px 12px;border-radius:999px;background:rgba(13,17,23,0.86);" +
            "border:1px solid rgba(0,230,118,0.72);color:#fff;font-size:12px;font-weight:700;" +
            "line-height:1.25;letter-spacing:0.2px;box-shadow:0 2px 10px rgba(0,0,0,0.55);pointer-events:none;}" +
            ".dp-trailer-play-pill svg{width:11px;height:11px;fill:#00e676;flex-shrink:0;}";
          (document.head || document.documentElement).appendChild(style);
        };

        window.__dpApplyTrailerFolderPoster = function() {
          if (window.__dpApplyingTrailerUi) return;
          var rawPath = window.location.pathname || "";
          var decPath = rawPath;
          try { decPath = decodeURIComponent(rawPath); } catch (e) {}
          decPath = decPath.split("\\\\").join("/");
          while (decPath.length > 1 && decPath.charAt(decPath.length - 1) === "/") {
            decPath = decPath.substring(0, decPath.length - 1);
          }
          if (decPath.toLowerCase().indexOf("/folder/") !== 0) return;

          var origRel = decPath.substring("/folder/".length);
          while (origRel.length > 0 && origRel.charAt(0) === "/") {
            origRel = origRel.substring(1);
          }
          var lowRel = origRel.toLowerCase();
          if (!origRel || lowRel === "movies" || lowRel === "series" || origRel.indexOf("/") === -1) return;

          window.__dpEnsureTrailerStyle();

          function stripQueryAndHash(s) {
            var q = s.indexOf("?");
            if (q !== -1) s = s.substring(0, q);
            var h = s.indexOf("#");
            if (h !== -1) s = s.substring(0, h);
            return s;
          }

          function hasVideoExt(s) {
            var clean = stripQueryAndHash(s).toLowerCase();
            var exts = [".mp4", ".mkv", ".avi", ".mov", ".webm", ".m4v"];
            for (var k = 0; k < exts.length; k++) {
              if (clean.length >= exts[k].length && clean.lastIndexOf(exts[k]) === clean.length - exts[k].length) {
                return true;
              }
            }
            return false;
          }

          function toLocalPosterPath(rawSrc) {
            if (!rawSrc) return "";
            try {
              var u = new URL(rawSrc, window.location.origin);
              if (u.pathname.toLowerCase() === "/api/poster") {
                return u.pathname + u.search;
              }
            } catch (e) {
              var idx = rawSrc.indexOf("/api/poster");
              if (idx !== -1) return rawSrc.substring(idx);
            }
            return "";
          }

          function isVideoThumbUrl(rawUrl) {
            if (!rawUrl) return false;
            var low = rawUrl.toLowerCase();
            if (low.indexOf("folder.jpg") !== -1 && low.indexOf("/api/poster") !== -1) return false;
            if (hasVideoExt(rawUrl)) return true;
            if (low.indexOf("/api/thumbnail") !== -1) {
              var decU = low;
              try { decU = decodeURIComponent(low); } catch (e) {}
              if (decU.indexOf("trailer") !== -1 ||
                  decU.indexOf(".mp4") !== -1 ||
                  decU.indexOf(".mkv") !== -1 ||
                  decU.indexOf(".avi") !== -1 ||
                  decU.indexOf(".mov") !== -1 ||
                  decU.indexOf(".webm") !== -1 ||
                  decU.indexOf(".m4v") !== -1) {
                return true;
              }
            }
            return false;
          }

          function isPlayOverlayElement(el) {
            if (!el || el.nodeType !== 1) return false;
            if (el.classList && (el.classList.contains("dp-trailer-bottom-bar") || el.classList.contains("dp-trailer-play-pill"))) {
              return false;
            }
            if (el.getAttribute("data-dp-moved-play") === "1") return false;
            var cs = window.getComputedStyle(el);
            if (cs.position !== "absolute" && cs.position !== "fixed") return false;
            if (cs.display === "none" || cs.visibility === "hidden") return false;

            var txt = (el.innerText || el.textContent || "").trim();
            var lowTxt = txt.toLowerCase();
            var meta = ((el.className && typeof el.className === "string" ? el.className : "") + " " + (el.id || "")).toLowerCase();
            var skipWords = ["close", "dismiss", "download", "cart", "mute", "volume", "fullscreen", "expand", "back", "ဒေါင်း", "ပိတ်", "နောက်"];
            for (var si = 0; si < skipWords.length; si++) {
              if (meta.indexOf(skipWords[si]) !== -1 || lowTxt.indexOf(skipWords[si]) !== -1) {
                return false;
              }
            }
            if (txt.indexOf("×") !== -1 || txt.indexOf("✖") !== -1 || txt.indexOf("✕") !== -1) {
              return false;
            }

            if (txt === "▶" || txt === "►" || txt === "▸" || txt === "▷" || lowTxt === "play" || lowTxt === "play trailer" || txt.indexOf("နမူနာ ဗီဒီယို") !== -1) {
              return true;
            }
            if (meta.indexOf("play") !== -1 && meta.indexOf("playlist") === -1 && meta.indexOf("display") === -1) {
              return true;
            }
            if (txt === "" && el.querySelector && el.querySelector("svg")) {
              return true;
            }
            return false;
          }

          function resolveFolderPosterUrl() {
            var targetSuffix = lowRel + "/folder.jpg";
            var firstFolderImg = "";
            var firstPosterImg = "";
            var imgs = document.querySelectorAll("img");
            for (var i = 0; i < imgs.length; i++) {
              var rawSrc = imgs[i].getAttribute("src") || "";
              var localP = toLocalPosterPath(rawSrc);
              if (!localP) continue;
              if (!firstPosterImg) firstPosterImg = localP;
              var decP = localP;
              try { decP = decodeURIComponent(localP); } catch (e) {}
              var decPLow = decP.split("\\\\").join("/").split("+").join(" ").toLowerCase();
              if (decPLow.indexOf(targetSuffix) !== -1) {
                return localP;
              }
              if (!firstFolderImg && decPLow.indexOf("folder.jpg") !== -1) {
                firstFolderImg = localP;
              }
            }
            if (firstFolderImg) return firstFolderImg;
            if (firstPosterImg) return firstPosterImg;
            return "/api/poster?path=" + encodeURIComponent(origRel + "/folder.jpg");
          }

          function setupVideoBottomPlayUi(v) {
            if (!v || !v.parentElement) return;
            var p = v.parentElement;
            var hostBox = null;

            if (p.classList && p.classList.contains("dp-video-wrap")) {
              hostBox = p;
            } else {
              var isDedicated = false;
              if (p !== document.body && p !== document.documentElement && p.tagName !== "FORM") {
                var pVideos = p.querySelectorAll("video").length;
                var pOther = p.querySelectorAll("h1,h2,h3,h4,p,table,ul,ol,form,article,section,header,footer,img").length;
                if (pVideos === 1 && pOther === 0) {
                  var vr = v.getBoundingClientRect();
                  var pr = p.getBoundingClientRect();
                  if (vr.width === 0 || vr.height === 0 || pr.width === 0 || pr.height === 0 ||
                      (Math.abs(pr.height - vr.height) <= 36 && Math.abs(pr.width - vr.width) <= 36)) {
                    isDedicated = true;
                  }
                }
              }

              if (isDedicated) {
                if (window.getComputedStyle(p).position === "static") {
                  p.style.position = "relative";
                }
                hostBox = p;
              } else {
                var vcs = window.getComputedStyle(v);
                var wrap = document.createElement("div");
                wrap.className = "dp-video-wrap";
                wrap.style.marginTop = vcs.marginTop;
                wrap.style.marginRight = vcs.marginRight;
                wrap.style.marginBottom = vcs.marginBottom;
                wrap.style.marginLeft = vcs.marginLeft;
                if (vcs.maxWidth && vcs.maxWidth !== "none") {
                  wrap.style.maxWidth = vcs.maxWidth;
                }
                if (vcs.alignSelf && vcs.alignSelf !== "auto") {
                  wrap.style.alignSelf = vcs.alignSelf;
                }
                p.insertBefore(wrap, v);
                wrap.appendChild(v);
                hostBox = wrap;
              }
            }

            // Hide any custom centered play overlay sitting inside the dedicated video box
            var hostKids = hostBox.children;
            var hostRect = hostBox.getBoundingClientRect();
            for (var hk = 0; hk < hostKids.length; hk++) {
              var kid = hostKids[hk];
              if (kid === v) continue;
              if (isPlayOverlayElement(kid)) {
                var kr = kid.getBoundingClientRect();
                var nearCenter = true;
                if (hostRect.width > 0 && hostRect.height > 0 && kr.width > 0 && kr.height > 0) {
                  var kcx = kr.left + kr.width / 2;
                  var kcy = kr.top + kr.height / 2;
                  var hcx = hostRect.left + hostRect.width / 2;
                  var hcy = hostRect.top + hostRect.height / 2;
                  nearCenter = Math.abs(kcx - hcx) <= hostRect.width * 0.35 && Math.abs(kcy - hcy) <= hostRect.height * 0.35;
                }
                if (nearCenter) {
                  kid.style.setProperty("display", "none", "important");
                  kid.setAttribute("data-dp-moved-play", "1");
                }
              }
            }

            var bar = hostBox.querySelector(":scope > .dp-trailer-bottom-bar");
            if (v.getAttribute("data-dp-trailer-ui") === "1") {
              if (bar) {
                var vStyle2 = window.getComputedStyle(v);
                bar.style.borderBottomLeftRadius = vStyle2.borderBottomLeftRadius || "0px";
                bar.style.borderBottomRightRadius = vStyle2.borderBottomRightRadius || "0px";
              }
              return;
            }
            v.setAttribute("data-dp-trailer-ui", "1");

            if (!v.style.cursor) {
              v.style.cursor = "pointer";
            }

            if (v.hasAttribute("controls")) {
              v.setAttribute("data-dp-had-controls", "1");
            }

            var shouldShowPosterBar = v.paused && v.currentTime === 0 && !v.hasAttribute("autoplay");
            if (shouldShowPosterBar && v.getAttribute("data-dp-had-controls") === "1") {
              v.removeAttribute("controls");
            }

            if (!bar) {
              bar = document.createElement("div");
              bar.className = "dp-trailer-bottom-bar";
              var vStyle = window.getComputedStyle(v);
              bar.style.borderBottomLeftRadius = vStyle.borderBottomLeftRadius || "0px";
              bar.style.borderBottomRightRadius = vStyle.borderBottomRightRadius || "0px";
              bar.innerHTML =
                '<span class="dp-trailer-play-pill">' +
                '<svg viewBox="0 0 24 24" aria-hidden="true"><polygon points="6,4 20,12 6,20"></polygon></svg>' +
                '<span>နမူနာ ဗီဒီယို ကြည့်မယ်</span>' +
                '</span>';
              bar.style.display = shouldShowPosterBar ? "flex" : "none";
              hostBox.appendChild(bar);
            }

            function startTrailerPlayback(evt) {
              if (window.__DP_IS_OFFLINE) {
                if (evt) {
                  evt.preventDefault();
                  evt.stopPropagation();
                }
                if (window.__dpShowToast) {
                  window.__dpShowToast("ဆိုင် Wi-Fi ချိတ်ဆက်ထားမှ နမူနာ ဗီဒီယို ကြည့်ရှုနိုင်ပါမည်");
                }
                return;
              }
              v.setAttribute("data-dp-started", "1");
              if (v.getAttribute("data-dp-had-controls") === "1" && !v.hasAttribute("controls")) {
                v.setAttribute("controls", "");
              }
              if (bar) {
                bar.style.display = "none";
              }
              var playPromise = v.play();
              if (playPromise && typeof playPromise.catch === "function") {
                playPromise.catch(function() {
                  if (v.paused && v.currentTime === 0) {
                    v.removeAttribute("data-dp-started");
                    if (v.getAttribute("data-dp-had-controls") === "1") {
                      v.removeAttribute("controls");
                    }
                    if (bar) {
                      bar.style.display = "flex";
                    }
                  }
                });
              }
            }

            bar.addEventListener("click", function(e) {
              e.preventDefault();
              e.stopPropagation();
              startTrailerPlayback(e);
            });

            v.addEventListener("click", function(e) {
              if (v.getAttribute("data-dp-started") !== "1") {
                e.preventDefault();
                e.stopPropagation();
                startTrailerPlayback(e);
                return;
              }
              if (v.paused) {
                var rect = v.getBoundingClientRect();
                if (rect.height <= 0 || e.clientY < rect.bottom - 52) {
                  var rp = v.play();
                  if (rp && typeof rp.catch === "function") {
                    rp.catch(function(){});
                  }
                }
              }
            });

            v.addEventListener("play", function() {
              v.setAttribute("data-dp-started", "1");
              if (v.getAttribute("data-dp-had-controls") === "1" && !v.hasAttribute("controls")) {
                v.setAttribute("controls", "");
              }
              if (bar) {
                bar.style.display = "none";
              }
            });

            v.addEventListener("error", function() {
              if (v.currentTime === 0) {
                v.removeAttribute("data-dp-started");
                if (v.getAttribute("data-dp-had-controls") === "1") {
                  v.removeAttribute("controls");
                }
                if (bar) {
                  bar.style.display = "flex";
                }
              }
            });
          }

          window.__dpApplyingTrailerUi = true;
          try {
            var posterUrl = resolveFolderPosterUrl();
            if (!posterUrl) return;

            var videos = document.querySelectorAll("video");
            for (var vIdx = 0; vIdx < videos.length; vIdx++) {
              var v = videos[vIdx];
              var curPoster = (v.getAttribute("poster") || "").trim();
              if (v.getAttribute("data-dp-poster-applied") !== posterUrl || curPoster !== posterUrl) {
                if (!curPoster || isVideoThumbUrl(curPoster)) {
                  v.setAttribute("poster", posterUrl);
                  v.setAttribute("data-dp-poster-applied", posterUrl);
                  if (!v.style.backgroundColor) {
                    v.style.backgroundColor = "#000";
                  }
                } else if (curPoster !== posterUrl && curPoster.toLowerCase().indexOf("folder.jpg") === -1) {
                  if (v.getAttribute("data-dp-poster-checked") !== curPoster) {
                    v.setAttribute("data-dp-poster-checked", curPoster);
                    (function(videoEl, testSrc, fbUrl) {
                      var probe = new Image();
                      probe.onerror = function() {
                        videoEl.setAttribute("poster", fbUrl);
                        videoEl.setAttribute("data-dp-poster-applied", fbUrl);
                        if (!videoEl.style.backgroundColor) {
                          videoEl.style.backgroundColor = "#000";
                        }
                      };
                      probe.src = testSrc;
                    })(v, curPoster, posterUrl);
                  }
                }
              }

              setupVideoBottomPlayUi(v);
            }

            var thumbImgs = document.querySelectorAll("img");
            for (var tIdx = 0; tIdx < thumbImgs.length; tIdx++) {
              var ti = thumbImgs[tIdx];
              var tSrc = ti.getAttribute("src") || "";
              if (isVideoThumbUrl(tSrc)) {
                if (ti.getAttribute("data-dp-img-fb") !== "1") {
                  ti.setAttribute("data-dp-img-fb", "1");
                  (function(imgEl, fbUrl) {
                    imgEl.addEventListener("error", function() {
                      if (imgEl.getAttribute("data-dp-img-swapped") !== "1") {
                        imgEl.setAttribute("data-dp-img-swapped", "1");
                        imgEl.setAttribute("src", fbUrl);
                      }
                    });
                    if (imgEl.complete && imgEl.naturalWidth === 0) {
                      imgEl.setAttribute("data-dp-img-swapped", "1");
                      imgEl.setAttribute("src", fbUrl);
                    }
                  })(ti, posterUrl);
                }

                // Also nudge any centered play icon overlay on a trailer <img> thumbnail card to bottom-left
                var ip = ti.parentElement;
                if (ip && ip !== document.body && ip.querySelectorAll("img").length === 1) {
                  var iKids = ip.children;
                  for (var ik = 0; ik < iKids.length; ik++) {
                    var ov = iKids[ik];
                    if (ov === ti) continue;
                    if (isPlayOverlayElement(ov)) {
                      ov.style.setProperty("top", "auto", "important");
                      ov.style.setProperty("bottom", "8px", "important");
                      ov.style.setProperty("left", "8px", "important");
                      ov.style.setProperty("right", "auto", "important");
                      ov.style.setProperty("transform", "none", "important");
                      ov.style.setProperty("width", "32px", "important");
                      ov.style.setProperty("height", "32px", "important");
                      ov.style.setProperty("font-size", "13px", "important");
                      ov.setAttribute("data-dp-moved-play", "1");
                    }
                  }
                }
              }
            }
          } finally {
            window.__dpApplyingTrailerUi = false;
          }
        };

        window.__dpApplyTrailerFolderPoster();
        setTimeout(window.__dpApplyTrailerFolderPoster, 200);
        setTimeout(window.__dpApplyTrailerFolderPoster, 600);

        if (!window.__dpOfflineObserverInstalled && document.body) {
          window.__dpOfflineObserverInstalled = true;
          var obs = new MutationObserver(function() {
            if (window.__applyDpOfflineLocks) {
              window.__applyDpOfflineLocks();
            }
            if (window.__dpApplyCombinedCartStorage) {
              window.__dpApplyCombinedCartStorage();
            }
            if (window.__dpApplyTrailerFolderPoster) {
              window.__dpApplyTrailerFolderPoster();
            }
          });
          obs.observe(document.body, { childList: true, subtree: true });
        }
      })();
    ''').catchError((_) {});
  }

  void _onConnectivityChanged() {
    if (!mounted) return;
    final isOnline = OfflineCacheService.instance.isOnline;

    _applyOfflineUiStateToWeb(!isOnline);

    if (isOnline) {
      _controller.runJavaScript('''
        (function() {
          if (document.body && document.body.innerText.indexOf("ဤစာမျက်နှာကို ဖုန်းထဲတွင် Cache မသိမ်းရသေးပါ") !== -1) {
            window.location.href = "/";
            return;
          }
          try {
            var localCart = JSON.parse(localStorage.getItem("dp_cart") || "[]");
            var devId = localStorage.getItem("dp_device_id") || "";
            if (localCart.length > 0) {
              fetch("/api/cart/add_batch?device_id=" + encodeURIComponent(devId), {
                method: "POST",
                headers: { "Content-Type": "application/json" },
                body: JSON.stringify({ paths: localCart })
              }).catch(function(){});
            }
          } catch(e) {}
        })();
      ''').catchError((_) {});
    }
  }

  Future<String> _getPersistentDeviceId() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      String? deviceId = prefs.getString('device_id')?.trim();

      final hiddenDir = Directory(_hiddenSystemDir);
      final hiddenFile = File(_deviceIdFilePath);
      final oldVisibleFile = File(_oldVisibleDeviceIdFilePath);
      final oldDotFile = File(_oldDeviceIdFilePath);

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
        if (await oldDotFile.exists()) {
          final oldContent = (await oldDotFile.readAsString()).trim();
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
          try { await noMedia.create(); } catch (_) {}
        }
        await hiddenFile.writeAsString(deviceId);
        if (await oldVisibleFile.exists()) {
          try { await oldVisibleFile.delete(); } catch (_) {}
        }
        if (await oldDotFile.exists()) {
          try { await oldDotFile.delete(); } catch (_) {}
        }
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
          if (!OfflineCacheService.instance.isOnline) return;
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
      ..addJavaScriptChannel(
        'DataPlusActivityBridge',
        onMessageReceived: (JavaScriptMessage message) {
          final raw = message.message.trim();
          if (raw.startsWith('trailer:')) {
            final payload = raw.substring(8);
            final sepIdx = payload.indexOf('|||');
            if (sepIdx != -1) {
              final srcUrl = payload.substring(0, sepIdx).trim();
              final pageUrl = payload.substring(sepIdx + 3).trim();
              OfflineCacheService.instance.reportPageUrl(pageUrl, trailerSrc: srcUrl);
            }
          } else if (raw.startsWith('page:')) {
            final pageUrl = raw.substring(5).trim();
            OfflineCacheService.instance.reportPageUrl(pageUrl);
          }
        },
      )
      ..addJavaScriptChannel(
        'DataPlusNavBridge',
        onMessageReceived: (JavaScriptMessage message) {
          if (!mounted) return;
          final msg = message.message.trim();
          if (msg.startsWith('cart:')) {
            final count = int.tryParse(msg.substring(5).trim()) ?? 0;
            widget.onCartCountChanged?.call(count < 0 ? 0 : count);
          } else if (msg == 'open_setting') {
            widget.onOpenSettingRequested?.call();
          }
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

            unawaited(OfflineCacheService.instance.reportPageUrl(url));
            await _sendStorageToWeb();

            final deviceId = await _getPersistentDeviceId();
            final savedName = await _getSavedUserName() ?? '';
            final isOfflineNow = !OfflineCacheService.instance.isOnline;

            await _controller.runJavaScript('''
              (function() {
                var devId = '$deviceId';
                var sName = '$savedName';
                var isOffline = $isOfflineNow;

                (function() {
                  var appVer = '$kAppVersion';
                  if (!appVer) return;
                  function injectHeaderVersion() {
                    if (document.getElementById('dpHeaderVersionBadge')) return;
                    var headerScope = document.querySelector('header, nav, .navbar, .topbar, .header') || document.body;
                    if (!headerScope) return;
                    var candidates = headerScope.querySelectorAll('a, span, div, h1, h2, h3, strong, b');
                    for (var i = 0; i < candidates.length; i++) {
                      var el = candidates[i];
                      if (el.children.length > 0) continue;
                      var txt = (el.textContent || '').trim();
                      if (txt === 'DATA PLUS' || txt === 'DATA_PLUS') {
                        var rect = el.getBoundingClientRect();
                        if (rect.top >= 0 && rect.top < 120) {
                          var badge = document.createElement('span');
                          badge.id = 'dpHeaderVersionBadge';
                          badge.textContent = 'v' + appVer;
                          badge.style.cssText = 'display:inline-flex;align-items:center;margin-left:6px;padding:1.5px 7px;border-radius:10px;background:rgba(56,189,248,0.16);border:1px solid rgba(56,189,248,0.45);color:#7dd3fc;font-size:10.5px;font-weight:700;letter-spacing:0.3px;vertical-align:middle;line-height:1.25;';
                          if (el.parentNode) {
                            el.parentNode.insertBefore(badge, el.nextSibling);
                          } else {
                            el.appendChild(badge);
                          }
                          if (!document.getElementById('dpHomeSettingGear') && window.DataPlusNavBridge) {
                            var gearBtn = document.createElement('button');
                            gearBtn.id = 'dpHomeSettingGear';
                            gearBtn.type = 'button';
                            gearBtn.title = 'SETTING';
                            gearBtn.setAttribute('aria-label', 'SETTING');
                            gearBtn.innerHTML = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3"></circle><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"></path></svg>';
                            gearBtn.style.cssText = 'display:inline-flex;align-items:center;justify-content:center;width:26px;height:26px;margin-left:6px;border-radius:3px;background:rgba(245,158,11,0.14);border:1px solid rgba(245,158,11,0.65);color:#fbbf24;cursor:pointer;vertical-align:middle;padding:0;flex-shrink:0;';
                            gearBtn.onclick = function(ev) {
                              ev.preventDefault();
                              ev.stopPropagation();
                              try { window.DataPlusNavBridge.postMessage('open_setting'); } catch(e) {}
                            };
                            if (badge.parentNode) {
                              badge.parentNode.insertBefore(gearBtn, badge.nextSibling);
                            }
                          }
                          break;
                        }
                      }
                    }
                  }
                  function injectCartSettingGear() {
                    if (document.getElementById('dpCartSettingGear') || !window.DataPlusNavBridge) return;
                    var btns = document.querySelectorAll('button, a');
                    for (var i = 0; i < btns.length; i++) {
                      var b = btns[i];
                      var t = (b.innerText || b.textContent || '').trim();
                      if (t.indexOf('တောင်းဆိုရန်') !== -1 && b.parentNode) {
                        var g = document.createElement('button');
                        g.id = 'dpCartSettingGear';
                        g.type = 'button';
                        g.title = 'SETTING';
                        g.setAttribute('aria-label', 'SETTING');
                        g.innerHTML = '<svg viewBox="0 0 24 24" width="15" height="15" fill="none" stroke="currentColor" stroke-width="2.1" stroke-linecap="round" stroke-linejoin="round"><circle cx="12" cy="12" r="3"></circle><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09A1.65 1.65 0 0 0 9 19.4a1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09A1.65 1.65 0 0 0 4.6 9a1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"></path></svg>';
                        g.style.cssText = 'display:inline-flex;align-items:center;justify-content:center;width:30px;height:30px;margin-right:4px;border-radius:2px;background:rgba(245,158,11,0.14);border:1px solid rgba(245,158,11,0.65);color:#fbbf24;cursor:pointer;padding:0;flex-shrink:0;';
                        g.onclick = function(ev) {
                          ev.preventDefault();
                          ev.stopPropagation();
                          try { window.DataPlusNavBridge.postMessage('open_setting'); } catch(e) {}
                        };
                        b.parentNode.insertBefore(g, b);
                        break;
                      }
                    }
                  }
                  injectHeaderVersion();
                  injectCartSettingGear();
                  setTimeout(function(){ injectHeaderVersion(); injectCartSettingGear(); }, 250);
                })();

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

                if (!window.__dpTrailerWatcherInstalled) {
                  window.__dpTrailerWatcherInstalled = true;
                  document.addEventListener('play', function(e) {
                    var el = e.target;
                    if (el && el.tagName === 'VIDEO' && window.DataPlusActivityBridge) {
                      var vSrc = el.currentSrc || el.getAttribute('src') || '';
                      if (!vSrc) {
                        var srcEl = el.querySelector('source');
                        if (srcEl) vSrc = srcEl.getAttribute('src') || '';
                      }
                      window.DataPlusActivityBridge.postMessage('trailer:' + vSrc + '|||' + window.location.href);
                    }
                  }, true);
                  document.addEventListener('ended', function(e) {
                    var el = e.target;
                    if (el && el.tagName === 'VIDEO' && window.DataPlusActivityBridge) {
                      window.DataPlusActivityBridge.postMessage('page:' + window.location.href);
                    }
                  }, true);
                }

                document.addEventListener('error', function(e) {
                  var el = e.target;
                  if (el && el.tagName === 'VIDEO' && isOffline) {
                    var msg = document.createElement('div');
                    msg.style.cssText = 'position:fixed;bottom:75px;left:50%;transform:translateX(-50%);background:#7c2d12;border:1px solid #fb923c;color:#fff;padding:10px 18px;border-radius:24px;font-size:12px;font-weight:bold;z-index:999999;white-space:nowrap;box-shadow:0 4px 16px rgba(0,0,0,0.8);';
                    msg.innerText = 'ဆိုင် Wi-Fi ချိတ်ဆက်ထားမှ နမူနာ ဗီဒီယို ကြည့်ရှုနိုင်ပါမည်';
                    document.body.appendChild(msg);
                    setTimeout(function() { if (msg.parentElement) msg.remove(); }, 3000);
                  }
                }, true);

                var origSetItem = localStorage.setItem;
                localStorage.setItem = function(key, val) {
                  if (window.__DP_IS_OFFLINE && (key === 'customer_name' || key === 'dp_user_name')) {
                    return;
                  }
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

            await _applyOfflineUiStateToWeb(isOfflineNow);
          },
        ),
      );

    if (_controller.platform is AndroidWebViewController) {
      final androidController = _controller.platform as AndroidWebViewController;
      androidController.setOnShowFileSelector((FileSelectorParams params) async {
        const channel = MethodChannel('com.dataplus/storage');
        final bool allowMultiple = params.mode == FileSelectorMode.openMultiple;
        try {
          final List<String>? pickedPaths = await channel.invokeListMethod<String>(
            'pickImages',
            <String, dynamic>{'allowMultiple': allowMultiple},
          );
          if (pickedPaths != null && pickedPaths.isNotEmpty) {
            final validUris = pickedPaths
                .where((p) => p.trim().isNotEmpty)
                .map((p) => Uri.file(p).toString())
                .toList();
            if (validUris.isNotEmpty) {
              return allowMultiple ? validUris : <String>[validUris.first];
            }
          }
          return [];
        } on MissingPluginException {
          try {
            final String? pickedPath = await channel.invokeMethod<String>('pickImage');
            if (pickedPath != null && pickedPath.isNotEmpty) {
              return [Uri.file(pickedPath).toString()];
            }
          } catch (_) {}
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
            content: Text('Offline ဖြစ်နေပါသည် — ဆိုင် Wi-Fi ချိတ်ဆက်ပြီးမှ ဒေါင်းလုဒ်ဆွဲနိုင်ပါမည်'),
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
      widget.onTabChangeRequested?.call(2);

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

      widget.onTabChangeRequested?.call(2);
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
      'combinedFree': _engine.combinedFreeBytes,
      'target': _engine.storageTarget,
    });
    try {
      await _controller.runJavaScript('''
        (function() {
          window.DP_DEVICE_STORAGE = $storageData;
          if (window.setAppStorageInfo) {
            window.setAppStorageInfo($storageData);
          }
          if (window.__dpApplyCombinedCartStorage) {
            window.__dpApplyCombinedCartStorage($storageData);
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

      final dir = Directory(_hiddenSystemDir);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final file = File(_userNameFilePath);
      await file.writeAsString(cleanName);
      final oldFile = File(_oldUserNameFilePath);
      if (await oldFile.exists()) {
        try { await oldFile.delete(); } catch (_) {}
      }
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

      final oldFile = File(_oldUserNameFilePath);
      if (await oldFile.exists()) {
        final name = (await oldFile.readAsString()).trim();
        if (name.isNotEmpty && name.toUpperCase() != 'GUEST') {
          await _saveUserNamePermanently(name);
          return name;
        }
      }
    } catch (_) {}
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !widget.isActiveTab,
      onPopInvokedWithResult: (bool didPop, Object? result) async {
        if (didPop || !widget.isActiveTab) return;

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
