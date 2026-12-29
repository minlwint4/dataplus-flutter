import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Manages the phone's persistent device_id and derives the 32-byte SHA-256 key
/// used to scramble/unscramble the first 4 KB (4096 bytes) of DATA PLUS videos.
/// Video decryption is performed natively in Kotlin (XorFileDataSource + ExoPlayer).
class DpStreamProxy {
  static final DpStreamProxy _instance = DpStreamProxy._internal();
  factory DpStreamProxy() => _instance;
  DpStreamProxy._internal();

  static const int headerSize = 4096;
  static const String baseSecret = 'DP_MEDIA_LOCK_2026_KEY_#9481@X7!';

  String? _cachedDeviceId;
  Uint8List? _cachedKeyBytes;
  Future<String>? _pendingDeviceId;
  bool _deviceIdReadBlocked = false;

  String _generateFreshDeviceId() {
    final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    int suffix;
    try {
      suffix = Random.secure().nextInt(0x100000);
    } catch (_) {
      suffix = Random().nextInt(0x100000);
    }
    return 'dp_${ts}_${suffix.toRadixString(36)}';
  }

  /// Writes text atomically via a `.tmp` file + rename so crashes never leave
  /// a 0-byte `device_id.txt`.
  Future<bool> _writeTextAtomic(File target, String content) async {
    final tmp = File('${target.path}.tmp');
    try {
      await tmp.writeAsString(content, flush: true);
      if (await target.exists()) {
        try {
          await target.delete();
        } catch (_) {}
      }
      await tmp.rename(target.path);
      return true;
    } catch (_) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      try {
        await target.writeAsString(content, flush: true);
        return true;
      } catch (_) {
        return false;
      }
    }
  }

  /// Resolves the persistent device_id from SharedPreferences or
  /// /storage/emulated/0/Download/.Dataplus/device_id.txt (hidden system folder)
  /// so it survives app data/cache clears and stays protected from accidental deletion.
  /// Coalesces concurrent calls and never overwrites an existing unreadable file.
  Future<String> getDeviceId() async {
    if (_cachedDeviceId != null && _cachedDeviceId!.isNotEmpty) {
      return _cachedDeviceId!;
    }
    final inFlight = _pendingDeviceId;
    if (inFlight != null) {
      return inFlight;
    }

    final future = _resolveDeviceIdOnce();
    _pendingDeviceId = future;
    try {
      return await future;
    } finally {
      _pendingDeviceId = null;
    }
  }

  Future<String> _resolveDeviceIdOnce() async {
    _deviceIdReadBlocked = false;
    String? deviceId;
    String? prefsId;

    try {
      final prefs = await SharedPreferences.getInstance();
      final pVal = prefs.getString('device_id')?.trim();
      if (pVal != null && pVal.isNotEmpty) {
        prefsId = pVal;
        deviceId = pVal;
      }
    } catch (_) {}

    final hiddenDir = Directory('/storage/emulated/0/Download/.Dataplus');
    final hiddenFile = File('${hiddenDir.path}/device_id.txt');
    final oldVisibleFile = File('/storage/emulated/0/Download/DataPlus/device_id.txt');
    final legacyDotFile = File('/storage/emulated/0/Download/.Dataplus/.device_id');

    String? existingHiddenContent;
    bool hiddenExists = false;
    bool readBlocked = false;

    try {
      hiddenExists = await hiddenFile.exists();
      if (hiddenExists) {
        final content = (await hiddenFile.readAsString()).trim();
        if (content.isNotEmpty) {
          existingHiddenContent = content;
          deviceId ??= content;
        }
      }
    } catch (_) {
      readBlocked = true;
    }

    if (deviceId == null || deviceId.isEmpty) {
      for (final fallbackFile in [oldVisibleFile, legacyDotFile]) {
        try {
          if (await fallbackFile.exists()) {
            final content = (await fallbackFile.readAsString()).trim();
            if (content.isNotEmpty) {
              deviceId = content;
              break;
            }
          }
        } catch (_) {
          readBlocked = true;
        }
      }
    }

    // Never generate and persist a brand-new ID if SharedPreferences is empty
    // while an existing device_id file could not be read (e.g. storage permission not granted yet).
    if ((deviceId == null || deviceId.isEmpty) && readBlocked) {
      _deviceIdReadBlocked = true;
      return '';
    }

    if (deviceId == null || deviceId.isEmpty) {
      deviceId = _generateFreshDeviceId();
    }

    if (prefsId != deviceId) {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('device_id', deviceId);
      } catch (_) {}
    }

    // Sync hidden backup file only if unreadable flag is clear and content actually differs.
    if (!readBlocked && existingHiddenContent != deviceId) {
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
        final wrote = await _writeTextAtomic(hiddenFile, deviceId);
        if (wrote) {
          existingHiddenContent = deviceId;
        }
      } catch (_) {}
    }

    // Only delete legacy ID files after hidden backup matches the resolved deviceId.
    if (existingHiddenContent == deviceId) {
      for (final oldFile in [oldVisibleFile, legacyDotFile]) {
        try {
          if (await oldFile.exists()) {
            await oldFile.delete();
          }
        } catch (_) {}
      }
    }

    _cachedDeviceId = deviceId;
    return deviceId;
  }

  Future<Uint8List> getDeviceKeyBytes() async {
    if (_cachedKeyBytes != null && _cachedKeyBytes!.isNotEmpty && !_deviceIdReadBlocked) {
      return _cachedKeyBytes!;
    }
    final devId = await getDeviceId();
    if (_deviceIdReadBlocked || devId.isEmpty) {
      throw StateError(
        'device_id ဖတ်မရသေးပါ — Storage permission စစ်ဆေးပြီး App ကို ပြန်ဖွင့်ပေးပါ',
      );
    }
    final digest = sha256.convert(utf8.encode('$baseSecret::$devId'));
    _cachedKeyBytes = Uint8List.fromList(digest.bytes);
    return _cachedKeyBytes!;
  }
}
