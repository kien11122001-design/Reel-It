import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite/sqflite.dart';

import 'pages/album_videos_page.dart';
import 'pages/home_page.dart';
import 'pages/permission_gate_page.dart';
import 'pages/saved_library_page.dart';
import 'pages/settings_page.dart';
import 'pages/video_feed_page.dart';
import 'services/catalog_source.dart';
import 'services/collections_store.dart';
import 'services/folder_videos.dart';
import 'services/library_database.dart';
import 'services/likes_store.dart';
import 'services/playback_store.dart';
import 'services/sort_store.dart';
import 'services/video_index.dart';
import 'services/video_library_service.dart';
import 'widgets/video_selection.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const OfflineVideoApp());
}

class OfflineVideoApp extends StatelessWidget {
  const OfflineVideoApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Reel gallery',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: Colors.black,
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF2C55),
          surface: Colors.black,
        ),
      ),
      home: const HomeShell(),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> with WidgetsBindingObserver {
  static const String _manageMediaPromptedKey = 'prompted_manage_media';

  final VideoLibraryService _libraryService = VideoLibraryService();
  final LikesStore _likesStore = LikesStore();
  final CollectionsStore _collectionsStore = CollectionsStore();
  final _playback = PlaybackStore();
  late final _batch = BatchActions(
    share: _libraryService.shareVideos,
    delete: _deleteSelected,
  );
  final SortStore _sortStore = SortStore();
  final _feedSort = SortStore(storageKey: 'feed_sort_order');
  final _visible = ValueNotifier<List<AssetEntity>>(const []);
  final _saved = ValueNotifier<List<AssetEntity>>(const []);
  final _feed = ValueNotifier<List<AssetEntity>>(const []);
  int _feedRequest = 0;
  final GlobalKey<NavigatorState> _homeNavKey = GlobalKey<NavigatorState>();
  final GlobalKey<NavigatorState> _savedNavKey = GlobalKey<NavigatorState>();
  final ValueNotifier<int> _tabIndexNotifier = ValueNotifier<int>(0);
  final _catalog = ValueNotifier<List<AssetEntity>>(const []);

  Database? _database;
  bool _fullAccess = false;
  Future<void>? _initialLibraryLoad;
  int _sortRequest = 0;
  int _tabIndex = 0;
  bool _hideBottomBar = false;
  bool _loading = true;
  bool _catalogComplete = false;
  bool _catalogFailed = false;
  bool _hasPermission = false;
  bool _permanentlyDenied = false;
  List<AssetEntity> get _videos => _catalog.value;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _catalog.addListener(_syncVisibility);
    _playback.addListener(_syncVisibility);
    _collectionsStore.visibleInSaved = (id) =>
        VideoIndex(_saved.value)[id] != null;
    _initApp();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _database?.close();
    _playback.dispose();
    _likesStore.dispose();
    _collectionsStore.dispose();
    _sortStore.dispose();
    _tabIndexNotifier.dispose();
    _visible.dispose();
    _saved.dispose();
    _feed.dispose();
    _feedSort.dispose();
    _catalog.dispose();
    super.dispose();
  }

  Future<void> _initApp() async {
    try {
      final db = _database ?? await openLibraryDatabase();
      if (!mounted) {
        await db.close();
        return;
      }
      _database = db;
      await Future.wait([
        _likesStore.load(database: db),
        _collectionsStore.load(database: db),
        _sortStore.load(),
        _feedSort.load(),
        _playback.load(db),
      ]);
    } catch (error) {
      debugPrint('Could not open the library: $error');
      if (mounted) {
        setState(() {
          _loading = false;
          _catalogFailed = true;
        });
      }
      return;
    }
    if (mounted) await _requestAndLoadVideos();
  }

  Future<void> _requestAndLoadVideos() async {
    setState(() {
      _loading = true;
      _catalogFailed = false;
      _catalogComplete = false;
    });

    final permission = await _libraryService.requestVideoPermission();
    if (!mounted) return;
    await _loadWithPermission(permission);
  }

  Future<void> _loadWithPermission(PermissionState permission) async {
    if (!permission.hasAccess) {
      setState(() {
        _hasPermission = false;
        _permanentlyDenied = permission == PermissionState.denied;
        _loading = false;
      });
      return;
    }

    _fullAccess = permission.isAuth;
    try {
      await (_initialLibraryLoad = _loadCatalog());
    } on PlatformException {
      if (mounted) {
        setState(() {
          _loading = false;
          _catalogFailed = true;
        });
      }
      return;
    }
    if (mounted) await _maybePromptManageMedia();
  }

  void _syncVisibility() {
    _saved.value = _playback.visibleVideos(_videos, saved: true);
    final visible = _playback.visibleVideos(_videos);
    if (visible == _visible.value) return;
    _visible.value = visible;
    unawaited(_refreshFeed());
  }

  Future<void> _refreshFeed({bool changedOrder = false}) async {
    final request = ++_feedRequest;
    final videos = _visible.value;
    final order = _feedSort.sortOrder;
    if (order == _sortStore.sortOrder && order != VideoSortOrder.random) {
      _feed.value = videos;
      return;
    }
    // Reconcile first so a hidden or deleted item cannot stay on screen
    // while a size query runs. Preserve shuffle order on catalog changes.
    final byId = {for (final asset in videos) asset.id: asset};
    final kept = [
      for (final asset in _feed.value)
        if (byId.remove(asset.id) case final AssetEntity updated) updated,
    ];
    if (order == VideoSortOrder.random && !changedOrder) {
      _feed.value = [...kept, ...(byId.values.toList()..shuffle())];
      return;
    }
    if (!changedOrder && kept.length != _feed.value.length) _feed.value = kept;
    final sorted = await _libraryService.sortVideos(videos, order);
    if (mounted && request == _feedRequest) _feed.value = sorted;
  }

  Future<void> _selectFeedSort(VideoSortOrder order) async {
    await _feedSort.setSortOrder(order);
    if (mounted) await _refreshFeed(changedOrder: true);
  }

  void _publishCatalog(List<AssetEntity> videos) {
    if (!mounted) return;
    setState(() {
      _hasPermission = true;
      _permanentlyDenied = false;
      _catalog.value = videos;
      _loading = false;
    });
  }

  Future<void> _loadCatalog() async {
    final sortedVideos = await _libraryService.loadCatalog(
      _sortStore.sortOrder,
      _publishCatalog,
      database: _fullAccess ? _database : null,
    );
    _catalogComplete = true;
    _publishCatalog(sortedVideos);
  }

  bool _refreshing = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final atPermissionGate = !_loading && !_catalogFailed && !_hasPermission;
    if (state == AppLifecycleState.resumed &&
        (_catalogComplete || atPermissionGate) &&
        !_refreshing) {
      _refreshOnResume();
    }
  }

  Future<void> _refreshOnResume() async {
    _refreshing = true;
    final version = _catalog.value;
    final order = _sortStore.sortOrder;
    try {
      final permission = await _libraryService.currentPermission();
      if (!mounted) return;
      if (!_catalogComplete) {
        // Returning from Settings must not trigger another permission prompt.
        if (!_loading && !_hasPermission && permission.hasAccess) {
          setState(() => _loading = true);
          await _loadWithPermission(permission);
        }
        return;
      }
      if (!permission.hasAccess) {
        _catalogComplete = false;
        _catalog.value = const [];
        setState(() => _hasPermission = false);
        return;
      }
      final hasFolders = (await FolderVideos.folders()).isNotEmpty;
      if (!hasFolders &&
          !FolderVideos.dirty &&
          _fullAccess &&
          permission.isAuth &&
          !await CatalogSource.hasChanges(_database!)) {
        return;
      }
      FolderVideos.dirty = false;
      _fullAccess = permission.isAuth;
      final updated = await _libraryService.loadCatalog(
        order,
        (_) {},
        database: _fullAccess ? _database : null,
      );
      // A local rename, delete or sort may have completed during the scan.
      if (!mounted ||
          version != _catalog.value ||
          order != _sortStore.sortOrder) {
        return;
      }
      if (order == VideoSortOrder.random) {
        final byId = {for (final asset in updated) asset.id: asset};
        final retained = [
          for (final asset in _videos)
            if (byId.remove(asset.id) case final AssetEntity video) video,
        ];
        _publishCatalog([...retained, ...byId.values]);
      } else {
        _publishCatalog(updated);
      }
    } catch (error) {
      debugPrint('Could not refresh the library: $error');
    } finally {
      _refreshing = false;
    }
  }

  Future<void> _maybePromptManageMedia() async {
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getBool(_manageMediaPromptedKey) == true) return;
    await prefs.setBool(_manageMediaPromptedKey, true);

    final canManage = await _libraryService.canManageMedia();
    if (canManage || !mounted) return;

    final shouldOpen = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.grey.shade900,
        title: const Text(
          'Quick Video Management?',
          style: TextStyle(color: Colors.white),
        ),
        content: const Text(
          'Want to delete or rename videos without Android asking for confirmation every single time? Allow this once in settings and you\'re all set.',
          style: TextStyle(color: Colors.white70),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Maybe Later'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            style: TextButton.styleFrom(
              foregroundColor: const Color(0xFFFF2C55),
            ),
            child: const Text('Allow'),
          ),
        ],
      ),
    );

    if (shouldOpen == true) {
      await _libraryService.requestManageMedia();
    }
  }

  Future<void> _selectSortOrder(VideoSortOrder order) async {
    final request = ++_sortRequest;
    await _initialLibraryLoad;
    if (!mounted || request != _sortRequest) return;
    await _sortStore.setSortOrder(order);
    final sortedVideos = await _libraryService.sortVideos(_videos, order);
    if (!mounted || request != _sortRequest) return;

    setState(() {
      _catalog.value = sortedVideos;
    });
  }

  Future<bool> _renameVideo(AssetEntity asset, String newName) async {
    await _initialLibraryLoad;
    final renamed = await _libraryService.renameVideo(asset, newName);
    if (!renamed || !mounted) return false;

    final AssetEntity? updated;
    if (FolderVideos.isFile(asset.id)) {
      updated = await _moveFolderVideo(asset, newName.trim());
    } else {
      updated = await _libraryService.refreshAsset(asset.id);
    }
    if (!mounted) return true;

    if (updated != null) {
      // The plugin can omit the path on older Android versions after a rename.
      final renamedAsset = updated.copyWith(relativePath: asset.relativePath);
      final replaced = _videos
          .map(
            (v) => v.id == asset.id || v.id == updated!.id ? renamedAsset : v,
          )
          .toList(growable: false);
      final sorted = _sortStore.sortOrder == VideoSortOrder.name
          ? await _libraryService.sortVideos(replaced, VideoSortOrder.name)
          : replaced;
      if (!mounted) return true;
      setState(() => _catalog.value = sorted);
    }
    return true;
  }

  // A folder video's id is its path, so carry likes and history across.
  Future<AssetEntity> _moveFolderVideo(AssetEntity asset, String name) async {
    final old = asset.title ?? '';
    final dot = old.lastIndexOf('.');
    final ext = dot > 0 ? old.substring(dot) : '';
    final title = name.toLowerCase().endsWith(ext.toLowerCase())
        ? name
        : '$name$ext';
    final id = 'file:${FolderVideos.file(asset.id).parent.path}/$title';
    final db = _database!;
    for (final table in ['likes', 'members', 'history']) {
      await db.update(
        table,
        {'id': id},
        where: 'id = ?',
        whereArgs: [asset.id],
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    final moved = catalogAsset({
      'id': id,
      'title': title,
      'created': asset.createDateSecond,
      'modified': asset.modifiedDateSecond,
      'duration': asset.duration,
      'width': asset.width,
      'height': asset.height,
      'folder': asset.relativePath,
      'mime': asset.mimeType,
    });
    // Publish the new id before the stores notify their listeners.
    _catalog.value = [
      for (final v in _videos) v.id == asset.id ? moved : v,
    ];
    await _likesStore.load(database: db);
    await _collectionsStore.load(database: db);
    await _playback.load(db);
    return moved;
  }

  Future<bool> _deleteVideo(AssetEntity asset) async {
    await _initialLibraryLoad;
    final deleted = await _libraryService.deleteVideo(asset.id);
    if (!deleted || !mounted) return false;

    await _removeDeleted({asset.id});
    return true;
  }

  Future<Set<String>> _deleteSelected(Set<String> ids) async {
    await _initialLibraryLoad;
    if (!mounted) return {};
    final present = ids.intersection(_videos.map((v) => v.id).toSet());
    final removed = await _libraryService.deleteVideos(present);
    if (mounted && removed.isNotEmpty) await _removeDeleted(removed);
    return removed;
  }

  Future<void> _removeDeleted(Set<String> ids) async {
    await Future.wait([
      _likesStore.removeMany(ids),
      _collectionsStore.removeVideosEverywhere(ids),
      _playback.forget(ids),
    ]);
    if (mounted) {
      _publishCatalog(
        _videos.where((v) => !ids.contains(v.id)).toList(growable: false),
      );
    }
  }

  void _openHistory() {
    _homeNavKey.currentState!.push(
      MaterialPageRoute<void>(
        builder: (_) => ValueListenableBuilder(
          valueListenable: _visible,
          builder: (_, videos, _) => AlbumVideosPage(
            title: 'Watch history',
            isHistory: true,
            isLikedAlbum: false,
            allVideos: videos,
            playback: _playback,
            batch: _batch,
            likesStore: _likesStore,
            collectionsStore: _collectionsStore,
            sortVideos: _libraryService.sortVideos,
            activeTabListenable: _tabIndexNotifier,
            tabIndex: 0,
            onOverlaysVisibilityChanged: _handleOverlaysVisibilityChanged,
            onShareVideo: _libraryService.shareVideo,
            onRenameVideo: _renameVideo,
            onDeleteVideo: _deleteVideo,
          ),
        ),
      ),
    );
  }

  void _onSelectTab(int index) {
    final leaving = _tabIndex == 0
        ? _homeNavKey.currentState
        : _tabIndex == 2
        ? _savedNavKey.currentState
        : null;
    // Pop nested viewers and local selection history, retaining the root grid.
    leaving?.popUntil(
      (route) => route.isFirst && !route.willHandlePopInternally,
    );
    if (index == _tabIndex) return;

    setState(() {
      _tabIndex = index;
      _tabIndexNotifier.value = index;
      _hideBottomBar = false;
    });
  }

  void _handleOverlaysVisibilityChanged(bool hidden) {
    if (_hideBottomBar != hidden && mounted) {
      setState(() => _hideBottomBar = hidden);
    }
  }

  Future<void> _handlePopInvoked(bool didPop, Object? _) async {
    if (didPop) return;

    final nav = _tabIndex == 0
        ? _homeNavKey.currentState
        : (_tabIndex == 2 ? _savedNavKey.currentState : null);
    if (nav != null && nav.canPop()) {
      nav.pop();
      return;
    }

    if (_tabIndex != 0) {
      _onSelectTab(0);
      return;
    }

    await SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        backgroundColor: Colors.black,
        body: Center(
          child: CircularProgressIndicator(color: Color(0xFFFF2C55)),
        ),
      );
    }

    if (_catalogFailed) {
      return Scaffold(
        body: Center(
          child: TextButton(
            onPressed: _initApp,
            child: const Text(
              'Could not load the video library. Tap to retry.',
            ),
          ),
        ),
      );
    }

    if (!_hasPermission) {
      return PermissionGatePage(
        isPermanentlyDenied: _permanentlyDenied,
        onRequestPermission: _requestAndLoadVideos,
        onOpenSettings: _libraryService.openAppSettings,
      );
    }

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: _handlePopInvoked,
      child: Scaffold(
        backgroundColor: Colors.black,
        extendBody: true,
        body: IndexedStack(
          index: _tabIndex,
          children: [
            Navigator(
              key: _homeNavKey,
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                builder: (_) => ValueListenableBuilder<List<AssetEntity>>(
                  valueListenable: _visible,
                  builder: (_, videos, _) => HomePage(
                    sortVideos: _libraryService.sortVideos,
                    playback: _playback,
                    batch: _batch,
                    onHistory: _openHistory,
                    onSettings: () => _homeNavKey.currentState!.push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            SettingsPage(store: _playback, catalog: _catalog),
                      ),
                    ),
                    loadingMore: !_catalogComplete,
                    videos: videos,
                    likesStore: _likesStore,
                    collectionsStore: _collectionsStore,
                    sortOrder: _sortStore.sortOrder,
                    onSelectSortOrder: _selectSortOrder,
                    activeTabListenable: _tabIndexNotifier,
                    tabIndex: 0,
                    onOverlaysVisibilityChanged:
                        _handleOverlaysVisibilityChanged,
                    onShareVideo: _libraryService.shareVideo,
                    onRenameVideo: _renameVideo,
                    onDeleteVideo: _deleteVideo,
                  ),
                ),
              ),
            ),
            TickerMode(
              enabled: _tabIndex == 1,
              child: ValueListenableBuilder(
                valueListenable: _feed,
                builder: (_, videos, _) => VideoFeedPage(
                  playback: _playback,
                  videos: videos,
                  likesStore: _likesStore,
                  collectionsStore: _collectionsStore,
                  isActive: _tabIndex == 1,
                  sortOrder: _feedSort.sortOrder,
                  onSelectSortOrder: _selectFeedSort,
                  onOverlaysVisibilityChanged: _handleOverlaysVisibilityChanged,
                  onShareVideo: _libraryService.shareVideo,
                  onRenameVideo: _renameVideo,
                  onDeleteVideo: _deleteVideo,
                ),
              ),
            ),
            Navigator(
              key: _savedNavKey,
              onGenerateRoute: (_) => MaterialPageRoute<void>(
                builder: (_) => ValueListenableBuilder<List<AssetEntity>>(
                  valueListenable: _saved,
                  builder: (_, videos, _) => !_catalogComplete
                      ? const Center(child: CircularProgressIndicator())
                      : SavedLibraryPage(
                          allVideos: videos,
                          playback: _playback,
                          batch: _batch,
                          catalog: _saved,
                          likesStore: _likesStore,
                          collectionsStore: _collectionsStore,
                          sortVideos: _libraryService.sortVideos,
                          activeTabListenable: _tabIndexNotifier,
                          tabIndex: 2,
                          onOverlaysVisibilityChanged:
                              _handleOverlaysVisibilityChanged,
                          onShareVideo: _libraryService.shareVideo,
                          onRenameVideo: _renameVideo,
                          onDeleteVideo: _deleteVideo,
                        ),
                ),
              ),
            ),
          ],
        ),
        bottomNavigationBar: IgnorePointer(
          ignoring: _hideBottomBar,
          child: AnimatedOpacity(
            opacity: _hideBottomBar ? 0.0 : 1.0,
            duration: const Duration(milliseconds: 250),
            child: BottomNavigationBar(
              currentIndex: _tabIndex,
              onTap: _onSelectTab,
              backgroundColor: Colors.black,
              selectedItemColor: Colors.white,
              unselectedItemColor: Colors.white54,
              type: BottomNavigationBarType.fixed,
              items: const [
                BottomNavigationBarItem(
                  icon: Icon(Icons.home_outlined),
                  activeIcon: Icon(Icons.home_rounded),
                  label: 'Home',
                ),
                BottomNavigationBarItem(
                  icon: _TikTokFeedIcon(active: false),
                  activeIcon: _TikTokFeedIcon(active: true),
                  label: 'Feed',
                ),
                BottomNavigationBarItem(
                  icon: Icon(Icons.bookmark_outline_rounded),
                  activeIcon: Icon(Icons.bookmark_rounded),
                  label: 'Saved',
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TikTokFeedIcon extends StatelessWidget {
  const _TikTokFeedIcon({required this.active});

  final bool active;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 28,
      height: 24,
      child: Stack(
        alignment: Alignment.center,
        children: [
          if (active) ...[
            const Positioned(
              left: 3,
              top: 1,
              child: Icon(
                Icons.music_note_rounded,
                size: 22,
                color: Color(0xFF25F4EE),
              ),
            ),
            const Positioned(
              right: 3,
              bottom: 1,
              child: Icon(
                Icons.music_note_rounded,
                size: 22,
                color: Color(0xFFFE2C55),
              ),
            ),
          ],
          Icon(
            Icons.music_note_rounded,
            size: 22,
            color: active ? Colors.white : Colors.white54,
          ),
        ],
      ),
    );
  }
}
