import 'dart:convert';
import 'dart:io';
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

  /// Resolves the persistent device_id from SharedPreferences or
  /// /storage/emulated/0/Download/.Dataplus/device_id.txt (hidden system folder)
  /// so it survives app data/cache clears and stays protected from accidental deletion.
  Future<String> getDeviceId() async {
    if (_cachedDeviceId != null && _cachedDeviceId!.isNotEmpty) {
      return _cachedDeviceId!;
    }

    String? deviceId;
    try {
      final prefs = await SharedPreferences.getInstance();
      deviceId = prefs.getString('device_id')?.trim();
    } catch (_) {}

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
      if (deviceId == null || deviceId.isEmpty) {
        if (await oldVisibleFile.exists()) {
          final content = (await oldVisibleFile.readAsString()).trim();
          if (content.isNotEmpty) deviceId = content;
        }
      }
      if (deviceId == null || deviceId.isEmpty) {
        if (await legacyDotFile.exists()) {
          final content = (await legacyDotFile.readAsString()).trim();
          if (content.isNotEmpty) deviceId = content;
        }
      }
    } catch (_) {}

    if (deviceId == null || deviceId.isEmpty) {
      final rand = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
      deviceId = 'dp_${rand}_${DateTime.now().millisecond}';
    }

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('device_id', deviceId);
    } catch (_) {}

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

    _cachedDeviceId = deviceId;
    return deviceId;
  }

  Future<Uint8List> getDeviceKeyBytes() async {
    if (_cachedKeyBytes != null && _cachedKeyBytes!.isNotEmpty) {
      return _cachedKeyBytes!;
    }
    final devId = await getDeviceId();
    final digest = sha256.convert(utf8.encode('$baseSecret::$devId'));
    _cachedKeyBytes = Uint8List.fromList(digest.bytes);
    return _cachedKeyBytes!;
  }
}
