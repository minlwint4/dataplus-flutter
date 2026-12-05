import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class WatchProgress {
  final int posMs;
  final int durMs;
  final int updatedAt;

  const WatchProgress({
    required this.posMs,
    required this.durMs,
    required this.updatedAt,
  });

  double get ratio {
    if (durMs <= 0) return 0.0;
    return (posMs / durMs).clamp(0.0, 1.0);
  }

  bool get isCompleted {
    if (durMs <= 0) return false;
    final remainingMs = durMs - posMs;
    if (ratio >= 0.95) return true;
    if (durMs > 120000 && remainingMs <= 15000) return true;
    return false;
  }

  bool get hasResumePoint {
    return !isCompleted && posMs > 2000 && durMs > 10000 && posMs < (durMs - 5000);
  }

  Map<String, dynamic> toJson() => {
        'posMs': posMs,
        'durMs': durMs,
        'updatedAt': updatedAt,
      };

  factory WatchProgress.fromJson(Map<String, dynamic> map) {
    return WatchProgress(
      posMs: (map['posMs'] is num) ? (map['posMs'] as num).toInt() : 0,
      durMs: (map['durMs'] is num) ? (map['durMs'] as num).toInt() : 0,
      updatedAt: (map['updatedAt'] is num) ? (map['updatedAt'] as num).toInt() : 0,
    );
  }
}

/// Persists video playback progress to Download/.Dataplus/watch_history.json
/// (and mirrors to SharedPreferences) so resume positions survive app restarts.
class WatchHistoryService extends ChangeNotifier {
  static final WatchHistoryService _instance = WatchHistoryService._internal();
  factory WatchHistoryService() => _instance;
  WatchHistoryService._internal();

  static const String _hiddenDir = '/storage/emulated/0/Download/.Dataplus';
  static const String _historyFilePath = '$_hiddenDir/watch_history.json';
  static const String _prefsKey = 'dp_watch_history_v1';

  final Map<String, WatchProgress> _entries = {};
  bool _initialized = false;
  DateTime _lastDiskWrite = DateTime.fromMillisecondsSinceEpoch(0);
  bool _isSaving = false;

  String _normalizeKey(String fileNameOrPath) {
    final name = fileNameOrPath.replaceAll('\\', '/').split('/').last;
    return name.trim().toLowerCase();
  }

  Future<void> init() async {
    if (_initialized) return;
    _initialized = true;

    String? rawJson;
    try {
      final file = File(_historyFilePath);
      if (await file.exists()) {
        rawJson = await file.readAsString();
      }
    } catch (_) {}

    if (rawJson == null || rawJson.trim().isEmpty) {
      try {
        final prefs = await SharedPreferences.getInstance();
        rawJson = prefs.getString(_prefsKey);
      } catch (_) {}
    }

    if (rawJson != null && rawJson.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(rawJson);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v is Map) {
              _entries[k.toString().toLowerCase()] =
                  WatchProgress.fromJson(Map<String, dynamic>.from(v));
            }
          });
        }
      } catch (_) {}
    }

    notifyListeners();
  }

  WatchProgress? getProgress(String fileNameOrPath) {
    return _entries[_normalizeKey(fileNameOrPath)];
  }

  void updateProgress(
    String fileNameOrPath,
    Duration position,
    Duration duration, {
    bool flushNow = false,
  }) {
    if (duration.inMilliseconds <= 0) return;
    final key = _normalizeKey(fileNameOrPath);
    if (key.isEmpty) return;

    final clampedPos = position.inMilliseconds.clamp(0, duration.inMilliseconds);
    _entries[key] = WatchProgress(
      posMs: clampedPos,
      durMs: duration.inMilliseconds,
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );

    final now = DateTime.now();
    if (flushNow || now.difference(_lastDiskWrite) >= const Duration(seconds: 3)) {
      _lastDiskWrite = now;
      _saveToDiskAsync();
      notifyListeners();
    }
  }

  void markCompleted(String fileNameOrPath, Duration duration) {
    if (duration.inMilliseconds <= 0) return;
    updateProgress(fileNameOrPath, duration, duration, flushNow: true);
  }

  void flushSync() {
    try {
      final payload = _encodePayload();
      final dir = Directory(_hiddenDir);
      if (!dir.existsSync()) {
        dir.createSync(recursive: true);
      }
      File(_historyFilePath).writeAsStringSync(payload);
    } catch (_) {}
    _saveToPrefsAsync();
    notifyListeners();
  }

  void removeByFileName(String fileNameOrPath) {
    final key = _normalizeKey(fileNameOrPath);
    if (_entries.remove(key) != null) {
      _saveToDiskAsync();
      notifyListeners();
    }
  }

  String _encodePayload() {
    final Map<String, dynamic> map = {};
    _entries.forEach((k, v) {
      map[k] = v.toJson();
    });
    return jsonEncode(map);
  }

  Future<void> _saveToDiskAsync() async {
    if (_isSaving) return;
    _isSaving = true;
    try {
      final payload = _encodePayload();
      try {
        final dir = Directory(_hiddenDir);
        if (!await dir.exists()) {
          await dir.create(recursive: true);
        }
        await File(_historyFilePath).writeAsString(payload);
      } catch (_) {}
      await _saveToPrefsAsync(payload);
    } finally {
      _isSaving = false;
    }
  }

  Future<void> _saveToPrefsAsync([String? preEncoded]) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_prefsKey, preEncoded ?? _encodePayload());
    } catch (_) {}
  }
}
