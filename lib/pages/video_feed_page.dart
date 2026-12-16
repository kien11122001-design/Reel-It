import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:video_player/video_player.dart';

import '../services/folder_videos.dart';
import '../services/collections_store.dart';
import '../services/likes_store.dart';
import '../services/playback_store.dart';
import '../services/sort_store.dart';
import '../services/video_library_service.dart';
import '../widgets/save_collection_sheet.dart';
import '../widgets/sort_order_sheet.dart';
import '../widgets/video_feed_item.dart';
import '../widgets/video_info_sheet.dart';
import 'settings_page.dart';

/// Vertical TikTok-style swipe feed for local videos with a 3-controller
/// sliding window (previous, current, next) to stay within Android decoder limits.
class VideoFeedPage extends StatefulWidget {
  const VideoFeedPage({
    super.key,
    required this.videos,
    required this.likesStore,
    this.playback,
    this.collectionsStore,
    this.initialIndex = 0,
    this.isActive = true,
    this.showBackButton = false,
    this.sortOrder,
    this.onSelectSortOrder,
    this.onShareVideo,
    this.onRenameVideo,
    this.onDeleteVideo,
    this.onOverlaysVisibilityChanged,
    this.includeHistory = false,
  });

  final List<AssetEntity> videos;
  final LikesStore likesStore;
  final PlaybackStore? playback;
  final CollectionsStore? collectionsStore;
  final int initialIndex;
  final bool isActive;
  final bool showBackButton;
  final VideoSortOrder? sortOrder;
  final Future<void> Function(VideoSortOrder order)? onSelectSortOrder;
  final Future<bool> Function(AssetEntity asset)? onShareVideo;
  final Future<bool> Function(AssetEntity asset, String newName)? onRenameVideo;
  final Future<bool> Function(AssetEntity asset)? onDeleteVideo;
  final ValueChanged<bool>? onOverlaysVisibilityChanged;
  final bool includeHistory;

  @override
  State<VideoFeedPage> createState() => _VideoFeedPageState();
}

class _PlayerRequest {
  VideoPlayerController? player;
}

class _VideoFeedPageState extends State<VideoFeedPage>
    with WidgetsBindingObserver {
  late final PageController _pageController;
  final Map<String, VideoPlayerController> _controllers = {};
  final Map<String, _PlayerRequest> _initializing = {};
  String? _resumeId;
  Duration _resumePosition = Duration.zero;
  bool _foreground = true;
  int _direction = 1;
  final _failed = <String>{};

  String? get _currentId =>
      widget.videos.isEmpty ? null : widget.videos[_currentIndex].id;
  bool _zoomed = false;
  bool _userPaused = false;
  bool _boosting = false;
  bool _playingBeforeBoost = false;
  VideoPlayerController? _visiblePlayer;
  String? _visibleId;
  Duration _lastValidPosition = Duration.zero;
  Timer? _checkpoint;
  bool _started = false;
  double get _speed => widget.playback?.speed ?? 1;

  bool _keepingScreenOn = false;

  late int _currentIndex;
  bool _isMuted = false;
  bool _hideOverlays = false;
  bool _modalOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _currentIndex = widget.videos.isEmpty
        ? 0
        : widget.initialIndex.clamp(0, widget.videos.length - 1);
    widget.playback?.addListener(_preferencesChanged);
    _restoreOnOpen();
    _pageController = PageController(
      initialPage: _currentIndex,
      keepPage: false,
    );
    if (widget.videos.isNotEmpty) {
      _syncControllersAround(_currentIndex);
    }
  }

  bool _opened = false;

  void _restoreOnOpen() {
    if (_opened || !widget.isActive || widget.videos.isEmpty) return;
    _opened = true;
    final store = widget.playback;
    if (store == null || !store.continueWatching) return;
    if (!widget.showBackButton && store.latest != null) {
      final index = widget.videos.indexWhere((v) => v.id == store.latest);
      if (index >= 0) _currentIndex = index;
    }
    _resumeId = _currentId;
    _resumePosition = store.position(_currentId!);
  }

  void _preferencesChanged() {
    if (_boosting && !_playingBeforeBoost) _visiblePlayer?.pause();
    _boosting = false;
    for (final controller in _controllers.values) {
      if (controller.value.playbackSpeed != _speed) {
        controller.setPlaybackSpeed(_speed);
      }
    }
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant VideoFeedPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.videos == widget.videos &&
        oldWidget.isActive == widget.isActive &&
        oldWidget.sortOrder == widget.sortOrder) {
      return;
    }
    final oldId = oldWidget.videos.isEmpty
        ? null
        : oldWidget.videos[_currentIndex].id;
    final oldIndex = _currentIndex;
    if (widget.videos.isEmpty) {
      _currentIndex = 0;
    } else if (_currentIndex >= widget.videos.length ||
        widget.videos[_currentIndex].id != oldId) {
      final retained = widget.videos.indexWhere((v) => v.id == oldId);
      _currentIndex = retained >= 0
          ? retained
          : oldIndex.clamp(0, widget.videos.length - 1);
    }
    _restoreOnOpen();
    if (oldIndex != _currentIndex) _zoomed = false;
    if (oldId != _currentId) {
      _resetBoost(oldId);
      _userPaused = false;
      _zoomed = false;
    }
    if (oldIndex != _currentIndex && _pageController.hasClients) {
      _pageController.jumpToPage(_currentIndex);
    } else if (oldWidget.videos.isEmpty && widget.videos.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _pageController.hasClients) {
          _pageController.jumpToPage(_currentIndex);
        }
      });
    }
    if (!widget.isActive || widget.videos.isEmpty) {
      _releasePlayers(oldId);
      if (_hideOverlays) {
        _hideOverlays = false;
        unawaited(_systemBars(false));
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && widget.isActive) {
            widget.onOverlaysVisibilityChanged?.call(false);
          }
        });
      }
    } else {
      if (oldId != _currentId) _controllers[oldId]?.pause();
      _syncControllersAround(_currentIndex);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) {
      _releasePlayers(_currentId);
      if (mounted) setState(() {});
    } else if (widget.isActive) {
      if (_hideOverlays) unawaited(_systemBars(true));
      _syncControllersAround(_currentIndex);
    }
  }

  void _releasePlayers(String? id) {
    final player = _controllers[id];
    if (player != null) {
      _resumeId = id;
      _resumePosition = player.value.position;
    }
    _disposeAllControllers();
  }

  @override
  void dispose() {
    if (_hideOverlays) unawaited(_systemBars(false));
    WidgetsBinding.instance.removeObserver(this);
    widget.playback?.removeListener(_preferencesChanged);
    _pageController.dispose();
    _disposeAllControllers();
    super.dispose();
  }

  void _watchPlayback(VideoPlayerController? player) {
    if (identical(_visiblePlayer, player)) return;
    _savePosition();
    _checkpoint?.cancel();
    _started = false;
    _visibleId = player == null ? null : _currentId;
    _visiblePlayer?.removeListener(_onPlayerChanged);
    _visiblePlayer = player;
    player?.addListener(_onPlayerChanged);
    _onPlayerChanged();
  }

  void _savePosition({bool started = false}) {
    final id = _visibleId;
    final player = _visiblePlayer;
    if (id == null || player == null || !_started || player.value.hasError) {
      return;
    }
    unawaited(
      widget.playback?.record(id, player.value.position, started: started),
    );
  }

  void _onPlayerChanged() {
    final player = _visiblePlayer;
    if (player != null && player.value.hasError) {
      final id = _visibleId!;
      // A decoder error resets the controller's position to zero.
      if (_started) {
        _resumeId = id;
        _resumePosition = _lastValidPosition;
      }
      _watchPlayback(null);
      _controllers.remove(id);
      unawaited(player.dispose());
      setState(() {
        _boosting = false;
        _failed.add(id);
      });
      return;
    }
    if (player != null) _lastValidPosition = player.value.position;
    final playing = player?.value.isPlaying ?? false;
    if (playing && !_started && widget.playback != null) {
      _started = true;
      _savePosition(started: true);
      _checkpoint = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _savePosition(),
      );
    }
    if (playing == _keepingScreenOn) return;
    if (!playing) _savePosition();
    _keepingScreenOn = playing;
    unawaited(VideoLibraryService.setKeepScreenOn(playing));
  }

  Future<void> _systemBars(bool fullscreen) async {
    try {
      await const MethodChannel(
        'com.example.tiktok_video_gallery/media_actions',
      ).invokeMethod<void>('fullscreen', fullscreen);
    } on MissingPluginException {
      // Widget tests and non-Android hosts.
    } on PlatformException catch (e) {
      debugPrint('Could not change fullscreen: $e');
    }
  }

  void _toggleFullscreen() {
    if (!widget.isActive || _modalOpen) return;
    setState(() => _hideOverlays = !_hideOverlays);
    unawaited(_systemBars(_hideOverlays));
    widget.onOverlaysVisibilityChanged?.call(_hideOverlays);
  }

  void _disposeAllControllers() {
    _boosting = false;
    _zoomed = false;
    _watchPlayback(null);
    for (final controller in _controllers.values) {
      controller.dispose();
    }
    _controllers.clear();
    _failed.clear();
    for (final request in _initializing.values) {
      request.player?.dispose();
    }
    _initializing.clear();
  }

  void _onPageChanged(int index) {
    if (index >= widget.videos.length || index == _currentIndex) return;
    _resetBoost(_currentId);
    _controllers[_currentId]?.pause();
    _userPaused = false;
    _direction = index < _currentIndex ? -1 : 1;
    _currentIndex = index;
    _syncControllersAround(index);
    setState(() {});
  }

  void _syncControllersAround(int center) {
    if (!widget.isActive || !_foreground || widget.videos.isEmpty) return;
    final current = widget.videos[center];
    final neighbors = [
      for (final i in [center + _direction, center - _direction])
        if (i >= 0 && i < widget.videos.length) widget.videos[i],
    ];
    final keep = {current.id, for (final asset in neighbors) asset.id};
    if (_visibleId != current.id) _watchPlayback(null);
    _failed.retainAll(keep);
    for (final id
        in _initializing.keys.where((id) => !keep.contains(id)).toList()) {
      _initializing.remove(id)?.player?.dispose();
    }
    for (final id
        in _controllers.keys.where((id) => !keep.contains(id)).toList()) {
      _controllers.remove(id)?.dispose();
    }
    final player = _controllers[current.id];
    _watchPlayback(player);
    if (_failed.contains(current.id)) return;
    if (player == null) {
      _prepare(current);
      return;
    }
    if (!_userPaused && !_modalOpen && !player.value.isPlaying) {
      player.play();
    }
    for (final asset in neighbors) {
      if (_controllers.containsKey(asset.id) || _failed.contains(asset.id)) {
        continue;
      }
      _prepare(asset);
      break;
    }
  }

  Future<void> _prepare(AssetEntity asset) async {
    final id = asset.id;
    if (_controllers.containsKey(id) || _initializing.containsKey(id)) return;
    final request = _PlayerRequest();
    _initializing[id] = request;
    bool wanted() => mounted && identical(_initializing[id], request);
    try {
      // MediaStore video IDs can be played without a file lookup or copy.
      if (int.tryParse(id) != null) {
        final uri = Uri.parse('content://media/external/video/media/$id');
        final direct = VideoPlayerController.contentUri(uri);
        request.player = direct;
        try {
          await direct.initialize();
        } catch (_) {
          if (!wanted()) return;
          request.player = null;
          unawaited(direct.dispose());
        }
      }
      if (!wanted()) return;
      if (request.player == null) {
        final file = FolderVideos.isFile(id)
            ? FolderVideos.file(id)
            : await asset.file;
        if (!wanted()) return;
        if (file == null) throw StateError('Video unavailable');
        final fallback = VideoPlayerController.file(file);
        request.player = fallback;
        await fallback.initialize();
      }
      if (!wanted()) return;
      final player = request.player!;
      await player.setLooping(true);
      await player.setVolume(_isMuted ? 0 : 1);
      if (!wanted()) return;
      if (_speed != 1) await player.setPlaybackSpeed(_speed);
      if (_resumeId == id && id == _currentId && wanted()) {
        if (_resumePosition > Duration.zero &&
            _resumePosition < player.value.duration) {
          await player.seekTo(_resumePosition);
        }
        if (wanted()) _resumeId = null;
      }
      if (!wanted()) return;
      _controllers[id] = player;
      request.player = null;
      setState(() {});
    } catch (error) {
      if (!wanted()) return;
      setState(() => _failed.add(id));
      debugPrint('Could not prepare video $id: $error');
    } finally {
      if (wanted()) {
        _initializing.remove(id);
        request.player?.dispose();
        _syncControllersAround(_currentIndex);
      }
    }
  }

  void _resetBoost(String? id) {
    if (!_boosting) return;
    _boosting = false;
    _controllers[id]?.setPlaybackSpeed(_speed);
  }

  Future<void> _setBoost(String id, bool enabled) async {
    final player = _controllers[id];
    if (player == null || id != _currentId || enabled == _boosting) return;
    if (enabled && !(widget.playback?.adaptiveBoost ?? true)) return;
    if (enabled) _playingBeforeBoost = player.value.isPlaying;
    setState(() => _boosting = enabled);
    if (enabled) {
      final rate = _speed >= 2 ? _speed + 1 : 2.0;
      try {
        await player.setPlaybackSpeed(rate);
        if (mounted &&
            _boosting &&
            player == _visiblePlayer &&
            !player.value.isPlaying) {
          await player.play();
        }
      } on PlatformException catch (error) {
        debugPrint('Could not boost speed: $error');
        if (mounted && player == _visiblePlayer && _boosting) {
          await _setBoost(id, false);
        }
      }
    } else {
      if (!_playingBeforeBoost) await player.pause();
      if (player != _visiblePlayer || _boosting) return;
      await player.setPlaybackSpeed(_speed);
    }
  }

  void _togglePlayPause(AssetEntity asset) {
    final controller = _controllers[asset.id];
    if (controller == null || !controller.value.isInitialized) return;

    if (asset.id != _currentId) return;
    if (_userPaused) {
      _userPaused = false;
      if (widget.isActive) {
        controller.play();
      }
    } else {
      _userPaused = true;
      controller.pause();
    }
    setState(() {});
  }

  void _toggleMute() {
    setState(() => _isMuted = !_isMuted);
    for (final controller in _controllers.values) {
      if (controller.value.isInitialized) {
        controller.setVolume(_isMuted ? 0 : 1);
      }
    }
  }

  Future<void> _shareVideo(AssetEntity asset) async {
    final onShare = widget.onShareVideo;
    if (onShare == null) return;
    final ok = await onShare(asset);
    if (!ok && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Could not share video.')));
    }
  }

  Future<void> _openSaveSheet(AssetEntity asset) async {
    final store = widget.collectionsStore;
    if (store == null) return;
    _modalOpen = true;
    await showSaveToCollectionSheet(context, store, asset);
    _modalOpen = false;
    if (mounted) _syncControllersAround(_currentIndex);
  }

  Future<void> _openInfoSheet(AssetEntity asset) async {
    _modalOpen = true;
    await showVideoInfoSheet(
      context,
      asset,
      onRenameVideo: widget.onRenameVideo,
    );
    _modalOpen = false;
    if (mounted) {
      // A system write prompt may have recreated the player behind the sheet.
      _syncControllersAround(_currentIndex);
    }
  }

  Future<void> _confirmAndDelete(AssetEntity asset) async {
    final onDelete = widget.onDeleteVideo;
    if (onDelete == null) return;

    _modalOpen = true;

    var deleted = false;
    try {
      final current = _controllers[_currentId];
      if (current != null && current.value.isPlaying) await current.pause();
      if (!mounted) return;
      final confirmed = await confirmDeleteVideo(context, asset);
      if (!mounted || !confirmed) return;
      deleted = await onDelete(asset);
    } on PlatformException catch (error) {
      debugPrint('Could not delete video: $error');
    } finally {
      _modalOpen = false;
      // Android consent may have disposed and replaced the original player.
      if (mounted && (!deleted || _currentId != asset.id)) {
        _syncControllersAround(_currentIndex);
      }
    }
    if (!mounted) return;

    if (!deleted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Could not delete video.')));
      return;
    }

    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Video deleted.')));

    if (widget.showBackButton && widget.videos.isEmpty) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _showSortSheet() async {
    final onSelect = widget.onSelectSortOrder;
    if (onSelect == null) return;
    final order = widget.sortOrder ?? VideoSortOrder.date;
    final selected = await showSortOrderSheet(
      context,
      order,
      includeHistory: widget.includeHistory,
    );
    if (mounted && selected != null && selected != order) {
      await onSelect(selected);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.videos.isEmpty) {
      if (widget.playback?.hidden.isNotEmpty == true &&
          !widget.showBackButton) {
        return const Center(
          child: Text('No videos to show. Check hidden folders in Settings.'),
        );
      }
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text(
            'No videos found on this phone yet.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.white70, fontSize: 16),
          ),
        ),
      );
    }

    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.likesStore,
        if (widget.collectionsStore != null) widget.collectionsStore!,
      ]),
      builder: (context, _) {
        return Stack(
          children: [
            PageView.builder(
              controller: _pageController,
              physics: _zoomed ? const NeverScrollableScrollPhysics() : null,
              scrollDirection: Axis.vertical,
              itemCount: widget.videos.length,
              onPageChanged: _onPageChanged,
              itemBuilder: (context, index) {
                final asset = widget.videos[index];
                return VideoFeedItem(
                  key: ValueKey(asset.id),
                  asset: asset,
                  controller: _controllers[asset.id],
                  edgeSeek: widget.playback?.edgeSeek ?? true,
                  boosting: index == _currentIndex && _boosting,
                  onBoost: (enabled) => _setBoost(asset.id, enabled),
                  onZoomChanged: (zoomed) {
                    if (asset.id == _currentId) {
                      setState(() => _zoomed = zoomed);
                    }
                  },
                  onRetry: !_failed.contains(asset.id)
                      ? null
                      : () {
                          setState(() => _failed.remove(asset.id));
                          _syncControllersAround(_currentIndex);
                        },
                  isLiked: widget.likesStore.isLiked(asset.id),
                  isSaved:
                      widget.collectionsStore?.isSavedInAnyCollection(
                        asset.id,
                      ) ??
                      false,
                  isPaused: index == _currentIndex && _userPaused,
                  hideOverlays: _hideOverlays,
                  onTogglePlayPause: () => _togglePlayPause(asset),
                  onToggleFullscreen: _toggleFullscreen,
                  seekSeconds: widget.playback?.seekSeconds ?? 10,
                  onToggleLike: () => widget.likesStore.toggleLike(asset.id),
                  onDoubleTapLike: () => widget.likesStore.like(asset.id),
                  onSave: widget.collectionsStore != null
                      ? () => _openSaveSheet(asset)
                      : null,
                  onShare: widget.onShareVideo != null
                      ? () => _shareVideo(asset)
                      : null,
                  onInfo: () => _openInfoSheet(asset),
                  onDelete: widget.onDeleteVideo != null
                      ? () => _confirmAndDelete(asset)
                      : null,
                );
              },
            ),
            if (widget.showBackButton)
              Positioned(
                top: MediaQuery.of(context).padding.top + 8,
                left: 12,
                child: IgnorePointer(
                  ignoring: _hideOverlays,
                  child: AnimatedOpacity(
                    opacity: _hideOverlays ? 0.0 : 1.0,
                    duration: const Duration(milliseconds: 250),
                    child: IconButton(
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black45,
                      ),
                      icon: const Icon(Icons.arrow_back, color: Colors.white),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ),
                ),
              ),
            Positioned(
              top: MediaQuery.of(context).padding.top + 8,
              left: widget.showBackButton ? 64 : 12,
              child: IgnorePointer(
                ignoring: _hideOverlays,
                child: AnimatedOpacity(
                  opacity: _hideOverlays ? 0.0 : 1.0,
                  duration: const Duration(milliseconds: 250),
                  child: IconButton(
                    tooltip: _isMuted ? 'Unmute' : 'Mute',
                    style: IconButton.styleFrom(
                      backgroundColor: Colors.black45,
                    ),
                    icon: Icon(
                      _isMuted
                          ? Icons.volume_off_rounded
                          : Icons.volume_up_rounded,
                      color: Colors.white,
                    ),
                    onPressed: _toggleMute,
                  ),
                ),
              ),
            ),
            if (widget.playback != null && !_boosting)
              Positioned(
                top: MediaQuery.paddingOf(context).top + 8,
                left: widget.showBackButton ? 116 : 64,
                child: IgnorePointer(
                  ignoring: _hideOverlays,
                  child: AnimatedOpacity(
                    opacity: _hideOverlays ? 0 : 1,
                    duration: const Duration(milliseconds: 250),
                    child: TextButton(
                      style: TextButton.styleFrom(
                        backgroundColor: Colors.black45,
                        foregroundColor: Colors.white,
                      ),
                      onPressed: () async {
                        _modalOpen = true;
                        final speed = await chooseSpeed(context, _speed);
                        if (!mounted) return;
                        _modalOpen = false;
                        if (speed != null) {
                          await widget.playback!.setSpeed(speed);
                        }
                        if (!mounted) return;
                        _syncControllersAround(_currentIndex);
                      },
                      child: Text(speedLabel(_speed)),
                    ),
                  ),
                ),
              ),
            if (widget.onSelectSortOrder != null)
              Positioned(
                top: MediaQuery.of(context).padding.top + 8,
                right: 12,
                child: IgnorePointer(
                  ignoring: _hideOverlays,
                  child: AnimatedOpacity(
                    opacity: _hideOverlays ? 0.0 : 1.0,
                    duration: const Duration(milliseconds: 250),
                    child: IconButton(
                      tooltip:
                          'Sort: ${(widget.sortOrder ?? VideoSortOrder.date).label}',
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black45,
                      ),
                      icon: Icon(
                        widget.sortOrder == VideoSortOrder.random
                            ? Icons.shuffle_rounded
                            : Icons.sort_rounded,
                        color: Colors.white,
                      ),
                      onPressed: _showSortSheet,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
