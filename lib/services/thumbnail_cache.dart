import 'dart:typed_data';

import 'package:photo_manager/photo_manager.dart';

import 'folder_videos.dart';

typedef _Key = (String, int?, int);

/// LRU budget applies to encoded thumbnails. Flutter manages decoded images.
class ThumbnailCache {
  ThumbnailCache({this.maxBytes = 16 * 1024 * 1024});
  static final shared = ThumbnailCache();

  final int maxBytes;
  final _entries = <_Key, Uint8List>{};
  final _pending = <_Key, Future<Uint8List?>>{};
  int _bytes = 0;

  Uint8List? peek(AssetEntity asset, int size) =>
      _entries[(asset.id, asset.modifiedDateSecond, size)];

  Future<Uint8List?> load(AssetEntity asset, int size) {
    final key = (asset.id, asset.modifiedDateSecond, size);
    final hit = _entries.remove(key);
    if (hit != null) {
      _entries[key] = hit;
      return Future.value(hit);
    }
    return _pending.putIfAbsent(
      key,
      () => _fetch(asset, size, key).whenComplete(() {
        _pending.remove(key);
      }),
    );
  }

  Future<Uint8List?> _fetch(AssetEntity asset, int size, _Key key) async {
    final bytes = FolderVideos.isFile(asset.id)
        ? await FolderVideos.thumbnail(asset.id, size)
        : await asset.thumbnailDataWithSize(ThumbnailSize.square(size));
    if (bytes == null || bytes.isEmpty || bytes.length > maxBytes) return bytes;
    while (_bytes + bytes.length > maxBytes) {
      _bytes -= _entries.remove(_entries.keys.first)!.length;
    }
    _entries[key] = bytes;
    _bytes += bytes.length;
    return bytes;
  }
}
