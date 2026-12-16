import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter/services.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:sqflite/sqflite.dart';

import 'catalog_source.dart';
import 'folder_videos.dart';
import 'sort_store.dart';
import 'video_index.dart';

/// Handles Android video permission requests and local-only video discovery.
class VideoLibraryService {
  static const MethodChannel _mediaActionsChannel = MethodChannel(
    'com.example.tiktok_video_gallery/media_actions',
  );

  static const PermissionRequestOption _videoPermissionOption =
      PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.video,
          mediaLocation: false,
        ),
      );

  final Map<String, int> _fileSizeCache = <String, int>{};

  Future<PermissionState> currentPermission() =>
      PhotoManager.getPermissionState(requestOption: _videoPermissionOption);

  Future<PermissionState> requestVideoPermission() {
    return PhotoManager.requestPermissionExtend(
      requestOption: _videoPermissionOption,
    );
  }

  Future<void> openAppSettings() {
    return PhotoManager.openSetting();
  }

  /// Returns `true` if the app can delete media without per-file OS prompts.
  Future<bool> canManageMedia() async {
    try {
      final result = await _mediaActionsChannel.invokeMethod<bool>(
        'canManageMedia',
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Opens the Android Media Management permission screen (Android 12+).
  Future<bool> requestManageMedia() async {
    try {
      final result = await _mediaActionsChannel.invokeMethod<bool>(
        'requestManageMedia',
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Shares [asset] via Android's native share sheet (WhatsApp, Discord, Bluetooth, etc.).
  Future<bool> shareVideo(AssetEntity asset) async {
    try {
      final result = await _mediaActionsChannel.invokeMethod<bool>(
        'shareVideo',
        <String, Object?>{'id': asset.id, 'title': asset.title},
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  Future<bool> shareVideos(Set<String> ids) async {
    if (ids.isEmpty) return false;
    return await _mediaActionsChannel.invokeMethod<bool>('shareVideos', {
          'ids': ids.toList(),
        }) ??
        false;
  }

  /// Request one system approval per batch. Stop on cancellation or error,
  /// and only reconcile the IDs that Android reported as deleted.
  Future<Set<String>> deleteVideos(Set<String> ids) async {
    final deleted = <String>{};
    for (final id in ids.where(FolderVideos.isFile)) {
      if (await deleteVideo(id)) deleted.add(id);
    }
    final requested = ids.where((id) => !FolderVideos.isFile(id)).toList();
    for (var i = 0; i < requested.length; i += 500) {
      final batch = requested.sublist(i, min(i + 500, requested.length));
      try {
        final removed = await PhotoManager.editor.deleteWithIds(batch);
        final confirmed = removed.toSet().intersection(batch.toSet());
        deleted.addAll(confirmed);
        if (confirmed.length != batch.length) break;
      } on PlatformException catch (error) {
        debugPrint('Batch delete stopped: $error');
        break;
      }
    }
    deleted.forEach(_fileSizeCache.remove);
    return deleted;
  }

  /// Renames [asset] on the device while preserving its file extension if omitted.
  Future<bool> renameVideo(AssetEntity asset, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return false;

    var finalName = trimmed;
    final currentTitle = asset.title ?? '';
    final dotIndex = currentTitle.lastIndexOf('.');
    if (dotIndex > 0) {
      final ext = currentTitle.substring(dotIndex);
      if (!trimmed.toLowerCase().endsWith(ext.toLowerCase())) {
        finalName = '$trimmed$ext';
      }
    }

    if (FolderVideos.isFile(asset.id)) {
      if (finalName.contains('/')) return false;
      final file = FolderVideos.file(asset.id);
      final target = '${file.parent.path}/$finalName';
      try {
        if (await File(target).exists()) return false;
        await file.rename(target);
        return true;
      } on FileSystemException {
        return false;
      }
    }

    try {
      final result = await _mediaActionsChannel.invokeMethod<bool>(
        'renameVideo',
        <String, Object?>{'id': asset.id, 'newName': finalName},
      );
      return result ?? false;
    } on MissingPluginException {
      return false;
    }
  }

  /// Reloads the latest metadata for [assetId] from the device.
  Future<AssetEntity?> refreshAsset(String assetId) {
    return AssetEntity.fromId(assetId);
  }

  static Future<void> setKeepScreenOn(bool enabled) async {
    try {
      await _mediaActionsChannel.invokeMethod<void>('setKeepScreenOn', enabled);
    } on MissingPluginException {
      return;
    } on PlatformException catch (error) {
      debugPrint('Could not change screen timeout: $error');
    }
  }

  /// Extracts a scaled JPEG frame for [assetId] at [positionMs] without
  /// interrupting the active video player.
  static Future<Uint8List?> getVideoFrame(
    String assetId,
    int positionMs,
    int session,
  ) async {
    try {
      return await _mediaActionsChannel.invokeMethod<Uint8List>(
        'getVideoFrame',
        <String, Object?>{
          'id': assetId,
          'positionMs': positionMs,
          'session': session,
        },
      );
    } on MissingPluginException {
      return null;
    }
  }

  static Future<void> endFrameSession(int session) async {
    try {
      await _mediaActionsChannel.invokeMethod<void>('endFrameSession', session);
    } on MissingPluginException {
      return;
    }
  }

  Future<List<AssetEntity>> loadCatalog(
    VideoSortOrder order,
    void Function(List<AssetEntity>) publish, {
    Database? database,
  }) async {
    final source = CatalogSource();
    final videos = <AssetEntity>[];
    final elapsed = Stopwatch()..start();
    var published = 0;
    try {
      await for (final rows in source.pages(order, database: database)) {
        for (final row in rows) {
          final video = catalogAsset(row);
          _fileSizeCache[video.id] = row['bytes'] as int;
          videos.add(video);
        }
        // Avoid copying the whole growing list on every fast cursor read.
        if (order != VideoSortOrder.random &&
            (published == 0 ||
                videos.length >= published * 2 ||
                elapsed.elapsedMilliseconds >= 200)) {
          publish(List.unmodifiable(videos));
          published = videos.length;
          elapsed.reset();
        }
      }
    } on DatabaseException {
      return loadCatalog(order, publish);
    } on PlatformException {
      return _fallbackCatalog(order, publish);
    } on MissingPluginException {
      return _fallbackCatalog(order, publish);
    }
    for (final row in await FolderVideos.scan()) {
      final video = catalogAsset(row);
      _fileSizeCache[video.id] = row['bytes'] as int;
      videos.add(video);
    }
    // Apply exact case folding and date tie breaks once the scan completes.
    return sortVideos(videos, order);
  }

  Future<List<AssetEntity>> _fallbackCatalog(
    VideoSortOrder order,
    void Function(List<AssetEntity>) publish,
  ) async {
    final size = order == VideoSortOrder.size;
    final videos = await loadAllVideos(
      largestFirst: size,
      onFirstPage: size || order == VideoSortOrder.date ? publish : null,
    );
    return size ? videos : sortVideos(videos, order);
  }

  /// Publish the first screen while the rest of the catalog is loading.
  Future<List<AssetEntity>> loadAllVideos({
    bool largestFirst = false,
    void Function(List<AssetEntity>)? onFirstPage,
  }) async {
    final filter = largestFirst
        ? (CustomFilter.sql(
            where: '',
            orderBy: [
              OrderByItem.desc(CustomColumns.android.size),
              OrderByItem.desc(CustomColumns.android.dateTaken),
              OrderByItem.desc(CustomColumns.android.id),
            ],
          )..needTitle = true)
        : FilterOptionGroup(
            videoOption: const FilterOption(needTitle: true),
            orders: const [
              OrderOption(type: OrderOptionType.createDate, asc: false),
            ],
          );
    const batchSize = 512;
    var start = 0;
    var size = onFirstPage == null ? batchSize : 60;
    final byId = <String, AssetEntity>{};
    while (true) {
      final page = await PhotoManager.getAssetListRange(
        type: RequestType.video,
        filterOption: filter,
        start: start,
        end: start + size,
      );
      for (final video in page) {
        byId[video.id] = video;
      }
      if (page.length < size) break;
      if (start == 0) onFirstPage?.call(page);
      start += size;
      size = batchSize;
    }
    return byId.values.toList(growable: false);
  }

  /// Returns a new list of [videos] ordered according to [sortOrder].
  Future<List<AssetEntity>> sortVideos(
    List<AssetEntity> videos,
    VideoSortOrder sortOrder, {
    Random? random,
  }) async {
    if (videos.length <= 1) {
      return List<AssetEntity>.of(videos, growable: false);
    }

    final sorted = List<AssetEntity>.of(videos);
    switch (sortOrder) {
      case VideoSortOrder.history:
        break;
      case VideoSortOrder.date:
        sorted.sort((a, b) {
          final byDate = (b.createDateSecond ?? 0).compareTo(
            a.createDateSecond ?? 0,
          );
          if (byDate != 0) return byDate;
          return normalizedTitle(a).compareTo(normalizedTitle(b));
        });
      case VideoSortOrder.name:
        sorted.sort((a, b) {
          final byName = normalizedTitle(a).compareTo(normalizedTitle(b));
          if (byName != 0) return byName;
          return (b.createDateSecond ?? 0).compareTo(a.createDateSecond ?? 0);
        });
      case VideoSortOrder.size:
        await _populateFileSizes(sorted);
        sorted.sort((a, b) {
          final sizeA = _fileSizeCache[a.id] ?? 0;
          final sizeB = _fileSizeCache[b.id] ?? 0;
          final bySize = sizeB.compareTo(sizeA);
          if (bySize != 0) return bySize;
          return (b.createDateSecond ?? 0).compareTo(a.createDateSecond ?? 0);
        });
      case VideoSortOrder.random:
        sorted.shuffle(random ?? Random());
    }

    return List<AssetEntity>.unmodifiable(sorted);
  }

  Future<void> _populateFileSizes(List<AssetEntity> videos) async {
    final uncached = videos
        .where((v) => !_fileSizeCache.containsKey(v.id))
        .toList(growable: false);
    if (uncached.isEmpty) return;

    try {
      final sizes = await _mediaActionsChannel.invokeMapMethod<String, int>(
        'videoSizes',
      );
      if (sizes != null) {
        _fileSizeCache.addAll(sizes);
        return;
      }
    } on PlatformException {
      // Some providers reject bulk queries. Fall back to individual sizes.
    } on MissingPluginException {
      // Alternate platform implementations can still supply individual sizes.
    }
    const batchSize = 32;
    for (var i = 0; i < uncached.length; i += batchSize) {
      final end = min(i + batchSize, uncached.length);
      final batch = uncached.sublist(i, end);
      final sizes = await Future.wait(batch.map((asset) => asset.fileSize));
      for (var j = 0; j < batch.length; j++) {
        _fileSizeCache[batch[j].id] = sizes[j];
      }
    }
  }

  /// Permanently deletes a local video by [assetId] from the device.
  /// Returns `true` if the OS confirmed deletion.
  Future<bool> deleteVideo(String assetId) async {
    if (FolderVideos.isFile(assetId)) {
      try {
        await FolderVideos.file(assetId).delete();
        _fileSizeCache.remove(assetId);
        return true;
      } on FileSystemException {
        return false;
      }
    }
    var deleted = false;
    try {
      deleted =
          await _mediaActionsChannel.invokeMethod<bool>(
            'deleteVideo',
            <String, Object?>{'id': assetId},
          ) ??
          false;
    } on MissingPluginException {
      deleted = false;
    }

    if (!deleted) {
      final deletedIds = await PhotoManager.editor.deleteWithIds([assetId]);
      deleted = deletedIds.contains(assetId);
    }

    if (deleted) {
      _fileSizeCache.remove(assetId);
    }
    return deleted;
  }
}
