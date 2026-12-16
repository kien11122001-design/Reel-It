import 'dart:io';

import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Videos read straight from chosen folders, outside the media library.
/// Their id is "file:" followed by the full path.
class FolderVideos {
  static const _channel = MethodChannel(
    'com.example.tiktok_video_gallery/media_actions',
  );
  static const _key = 'scan_folders';

  /// Bumped when the folder list changes so the next resume reloads.
  static bool dirty = false;

  static bool isFile(String id) => id.startsWith('file:');
  static File file(String id) => File(id.substring(5));

  static Future<List<String>> folders() async =>
      (await SharedPreferences.getInstance()).getStringList(_key) ?? [];

  static Future<void> setFolders(List<String> folders) async {
    await (await SharedPreferences.getInstance()).setStringList(_key, folders);
    dirty = true;
  }

  static Future<bool> hasAccess() async =>
      await _channel.invokeMethod<bool>('hasAllFiles') ?? false;

  static Future<void> requestAccess() =>
      _channel.invokeMethod<void>('requestAllFiles');

  static Future<String?> pickFolder() =>
      _channel.invokeMethod<String>('pickFolder');

  static Future<List<Map<String, Object?>>> scan() async {
    final chosen = await folders();
    if (chosen.isEmpty) return const [];
    try {
      final rows = await _channel.invokeListMethod<Object?>('scanFolders', {
        'folders': chosen,
      });
      return [
        for (final row in rows ?? const [])
          Map<String, Object?>.from(row as Map),
      ];
    } on PlatformException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  static Future<Uint8List?> thumbnail(String id, int size) =>
      _channel.invokeMethod<Uint8List>('fileThumbnail', {
        'path': file(id).path,
        'size': size,
      });
}
