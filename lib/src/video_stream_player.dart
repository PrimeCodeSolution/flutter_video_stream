import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';
import 'package:flutter/foundation.dart'; // for kIsWeb
import 'pool/controller_pool.dart';
import 'video_stream.dart';
import 'controller/video_stream_controller.dart';
import 'controller/feed_video_controller.dart';

/// The observable state of one [VideoStreamPlayer].
enum VideoStreamPlaybackStatus { loading, recovering, ready, playing, failed }

class VideoStreamPlaybackState {
  const VideoStreamPlaybackState(this.status, {this.error});

  final VideoStreamPlaybackStatus status;
  final Object? error;
}

/// The outcome of reloading a failed player.
enum VideoStreamRetryResult {
  /// The replacement is initialized. Call play to begin playback.
  ready,

  /// The replacement failed. The player's state contains the new error.
  failed,

  /// The source changed or the widget was disposed during recovery.
  superseded,

  /// The player is not currently failed.
  unavailable,
}

/// A widget that displays a video player with automatic caching and pooling.
///
/// [VideoStreamPlayer] integrates with the [VideoStream] singleton to provide
/// efficient video playback with features like:
/// - Automatic caching of video data
/// - Controller pooling for memory efficiency
/// - Smart preloading based on [priorityIndex]
/// - Web autoplay policy handling
///
/// ## Example
///
/// ```dart
/// VideoStreamPlayer(
///   url: 'https://example.com/video.mp4',
///   autoPlay: true,
///   looping: true,
///   fit: BoxFit.cover,
///   priorityIndex: 0, // Position in feed for preload priority
///   onInitialized: (controller) {
///     print('Video ready to play');
///   },
/// )
/// ```
///
/// ## Feed Usage
///
/// When using in a scrollable feed (like TikTok), set [priorityIndex] to enable
/// smart preloading of nearby videos:
///
/// ```dart
/// PageView.builder(
///   itemBuilder: (context, index) {
///     return VideoStreamPlayer(
///       url: videoUrls[index],
///       priorityIndex: index,
///     );
///   },
/// )
/// ```
class VideoStreamPlayer extends StatefulWidget {
  /// The URL of the video to play (MP4 or HLS).
  final String url;

  /// Optional HTTP headers for the video request.
  final Map<String, String>? headers;

  /// Whether to start playing automatically when initialized.
  ///
  /// On web, autoplay only works after the user has interacted with a video.
  /// The first video will show a play button overlay.
  final bool autoPlay;

  /// Whether to loop the video continuously.
  final bool looping;

  /// Whether to start with audio muted.
  final bool muted;

  /// How to fit the video within its bounds.
  final BoxFit fit;

  /// Widget to display while the video is loading.
  final Widget? placeholder;

  /// Builder for custom error display.
  final Widget Function(BuildContext, Object)? errorBuilder;

  /// Builder for custom error display with a player-scoped recovery action.
  ///
  /// Takes precedence over [errorBuilder] when both are supplied.
  final Widget Function(
    BuildContext context,
    Object error,
    Future<VideoStreamRetryResult> Function() retry,
  )? retryErrorBuilder;

  /// Whether to show the built-in playback overlay when manual Play is needed.
  ///
  /// Set this to false when providing Play and Pause in your own controls.
  final bool showPlaybackControls;

  /// Called when the video controller is initialized and ready.
  final void Function(VideoPlayerController)? onInitialized;

  /// Called when buffering state changes.
  final void Function(bool)? onBuffering;

  /// Called periodically with current position and total duration.
  final void Function(Duration, Duration)? onProgress;

  /// Called when the video finishes playing (not called when looping).
  final VoidCallback? onCompleted;

  /// The index of this video in a list/feed for preload prioritization.
  ///
  /// When set, the preload manager will automatically cache nearby videos.
  /// Lower indices have higher priority.
  final int? priorityIndex;

  /// Creates a video stream player widget.
  const VideoStreamPlayer({
    super.key,
    required this.url,
    this.headers,
    this.autoPlay = true,
    this.looping = true,
    this.muted = false,
    this.fit = BoxFit.contain,
    this.placeholder,
    this.errorBuilder,
    this.retryErrorBuilder,
    this.showPlaybackControls = true,
    this.onInitialized,
    this.onBuffering,
    this.onProgress,
    this.onCompleted,
    this.priorityIndex,
  });

  @override
  VideoStreamPlayerState createState() => VideoStreamPlayerState();
}

/// Controls a single mounted [VideoStreamPlayer] via a [GlobalKey].
class VideoStreamPlayerState extends State<VideoStreamPlayer> {
  final _playback = ValueNotifier(const VideoStreamPlaybackState(
    VideoStreamPlaybackStatus.loading,
  ));
  // The default action disappears while the replacement is loading. Keep its
  // place in traversal unless the user moves focus to another control.
  final _recoveryFocus = FocusNode();
  final _actionFocus = FocusNode();

  late final ControllerPool _pool;
  VideoPlayerController? _controller;
  Completer<VideoStreamRetryResult>? _retry;
  int _generation = 0;
  bool _isBuffering = false;
  bool _playPending = false;
  bool _showManualControls = false;
  bool _waitForManualPlay = false;
  bool _loadingNewSource = false;
  Duration _lastPosition = Duration.zero;
  double? _lastVolume;

  /// Observe loading, recovery, playback readiness, and failure for this player.
  ValueListenable<VideoStreamPlaybackState> get playback => _playback;

  VideoStreamPlaybackStatus get _status => _playback.value.status;

  /// On web, autoplay only works after user has interacted with video.
  /// First video needs manual play, subsequent videos can autoplay.
  bool get _effectiveAutoPlay =>
      widget.autoPlay &&
      (!kIsWeb || VideoStreamController.instance.webUserHasInteracted);

  /// Reloads a failed video without requesting playback.
  ///
  /// Calls during recovery share one future. A successful retry returns
  /// [VideoStreamRetryResult.ready]. Call [play] from a fresh user gesture
  /// if the browser requires one.
  Future<VideoStreamRetryResult> retry() {
    final pending = _retry;
    if (pending != null) return pending.future;
    if (!mounted ||
        _loadingNewSource ||
        _status != VideoStreamPlaybackStatus.failed) {
      return Future.value(VideoStreamRetryResult.unavailable);
    }

    final attempt = _retry = Completer<VideoStreamRetryResult>();
    final generation = ++_generation;
    _showManualControls = true;
    _waitForManualPlay = true;
    unawaited(_load(generation, recovery: true).then((result) {
      if (!identical(_retry, attempt)) return;
      _retry = null;
      attempt.complete(result);
    }));
    return attempt.future;
  }

  Future<void> _retryFromDefaultButton() async {
    final keepFocus = _actionFocus.hasPrimaryFocus;
    if (keepFocus) _recoveryFocus.requestFocus();

    final attempt = retry();
    final generation = _generation;
    await attempt;
    if (!keepFocus || !_isCurrent(generation)) return;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_isCurrent(generation) &&
          _recoveryFocus.hasPrimaryFocus &&
          _actionFocus.parent != null) {
        _actionFocus.requestFocus();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  /// Requests playback for this player. Observe [playback] for the outcome.
  ///
  /// Set [userInitiated] when calling directly from a user gesture.
  Future<void> play({bool userInitiated = false}) async {
    final controller = _controller;
    if (controller == null ||
        _status != VideoStreamPlaybackStatus.ready ||
        _playPending) {
      return;
    }

    final generation = _generation;
    _playPending = true;
    _waitForManualPlay = false;
    final global = VideoStreamController.instance;
    if (userInitiated && kIsWeb) global.markWebUserInteracted();
    if (widget.priorityIndex case final index?) {
      VideoStream.instance.preloadManager.notifyActive(index);
    }
    global.setActivePlayer(controller, widget.url, owner: this);

    try {
      // Issue the request in the gesture handler, without a timer or frame wait.
      await controller.play();
    } catch (error) {
      if (_ownsController(generation, controller)) _fail(error);
    } finally {
      if (_ownsController(generation, controller)) _playPending = false;
    }
  }

  /// Pauses playback for this player.
  Future<void> pause() async {
    final controller = _controller;
    if (controller == null) return;
    final generation = _generation;
    try {
      await controller.pause();
    } catch (error) {
      if (_ownsController(generation, controller)) _fail(error);
    }
  }

  @override
  void initState() {
    super.initState();
    _pool = VideoStream.instance.controllerPool;
    // Register this video with the manager.
    VideoStream.instance.preloadManager
        .register(widget.url, widget.priorityIndex);
    if (_effectiveAutoPlay && widget.priorityIndex != null) {
      VideoStream.instance.preloadManager.notifyActive(widget.priorityIndex!);
    }

    final generation = ++_generation;
    // Defer non-active video initialization to spread out feed loading.
    if (widget.autoPlay) {
      unawaited(_load(generation));
    } else {
      final delay = Duration(milliseconds: 100 * (widget.priorityIndex ?? 1));
      unawaited(Future<void>.delayed(delay, () => _load(generation)));
    }
  }

  @override
  void didUpdateWidget(VideoStreamPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final manager = VideoStream.instance.preloadManager;
    if (oldWidget.url != widget.url ||
        !mapEquals(oldWidget.headers, widget.headers)) {
      final generation = ++_generation;
      _loadingNewSource = true;
      _cancelRetry();
      _releaseController();
      _lastVolume = null;
      _waitForManualPlay = false;
      _showManualControls = false;
      if (oldWidget.url != widget.url) manager.unregister(oldWidget.url);
      manager.register(widget.url, widget.priorityIndex);
      // Observable state can also have listeners above this widget in the tree.
      scheduleMicrotask(() => unawaited(_load(generation)));
      return;
    }

    if (oldWidget.priorityIndex != widget.priorityIndex) {
      manager.unregister(widget.url);
      manager.register(widget.url, widget.priorityIndex);
    }

    // Defer play/pause to after the build phase to avoid updating listeners
    // during build.
    if (oldWidget.autoPlay != widget.autoPlay) {
      if (widget.autoPlay && !_effectiveAutoPlay) _showManualControls = true;
      final generation = _generation;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_isCurrent(generation)) return;
        if (_effectiveAutoPlay && !_waitForManualPlay) {
          unawaited(play());
        } else if (!widget.autoPlay) {
          unawaited(pause());
        }
      });
    }
  }

  bool _isCurrent(int generation) => mounted && generation == _generation;

  bool _ownsController(int generation, VideoPlayerController controller) =>
      _isCurrent(generation) && identical(_controller, controller);

  Future<VideoStreamRetryResult> _load(int generation,
      {bool recovery = false}) async {
    if (!_isCurrent(generation)) return VideoStreamRetryResult.superseded;
    final url = widget.url;
    final headers = widget.headers;
    _loadingNewSource = false;
    _setPlayback(recovery
        ? VideoStreamPlaybackStatus.recovering
        : VideoStreamPlaybackStatus.loading);

    try {
      final controller = await _pool.acquire(url, headers: headers);
      if (!_isCurrent(generation)) {
        _pool.release(controller);
        return VideoStreamRetryResult.superseded;
      }

      _controller = controller;
      VideoStream.controller
          .attachPlayer(controller, owner: this, play: play, pause: pause);
      _lastPosition = controller.value.position;
      controller.addListener(_onPlayerUpdate);
      await controller.setLooping(widget.looping);
      if (_ownsController(generation, controller)) {
        await controller.setVolume(_lastVolume ??
            (widget.muted || VideoStream.controller.isMuted ? 0.0 : 1.0));
      }
      if (!_isCurrent(generation)) return VideoStreamRetryResult.superseded;
      if (!identical(_controller, controller)) {
        return VideoStreamRetryResult.failed;
      }

      _showManualControls |= kIsWeb && widget.autoPlay && !_effectiveAutoPlay;
      _setPlayback(VideoStreamPlaybackStatus.ready);
      if (_effectiveAutoPlay && !_waitForManualPlay) unawaited(play());
      widget.onInitialized?.call(controller);
      return VideoStreamRetryResult.ready;
    } catch (error) {
      if (!_isCurrent(generation)) return VideoStreamRetryResult.superseded;
      if (_status != VideoStreamPlaybackStatus.failed) _fail(error);
      return VideoStreamRetryResult.failed;
    }
  }

  void _setPlayback(VideoStreamPlaybackStatus status, {Object? error}) {
    if (_status == status && _playback.value.error == error) return;
    setState(
        () => _playback.value = VideoStreamPlaybackState(status, error: error));
    final playing = _status == VideoStreamPlaybackStatus.playing;
    final controller = _controller;
    if (playing &&
        VideoStream.instance.config.singlePlayerMode &&
        controller != null) {
      VideoStream.controller.takePlayback(controller, widget.url, owner: this);
    }
    VideoStream.controller.updateActivePlayer(this, isPlaying: playing);
  }

  void _onPlayerUpdate() {
    final controller = _controller;
    if (controller == null || !mounted) return;

    final value = controller.value;
    if (value.hasError) {
      _fail(value.errorDescription!);
      return;
    }
    if (_status != VideoStreamPlaybackStatus.ready &&
        _status != VideoStreamPlaybackStatus.playing) {
      return;
    }

    if (controller is FeedVideoController &&
        controller.pausedForHandoff &&
        value.isPlaying) {
      unawaited(pause());
      return;
    }

    // VideoPlayerController.play() sets isPlaying optimistically. Use playback
    // progress as confirmation before offering Pause.
    final advancing = value.position > _lastPosition;
    _lastPosition = value.position;
    _lastVolume = value.volume;
    final playing = value.isPlaying &&
        (advancing || _status == VideoStreamPlaybackStatus.playing);
    _setPlayback(playing
        ? VideoStreamPlaybackStatus.playing
        : VideoStreamPlaybackStatus.ready);

    // Buffering state.
    if (value.isBuffering != _isBuffering) {
      _isBuffering = value.isBuffering;
      widget.onBuffering?.call(value.isBuffering);
    }

    // Progress and completion.
    widget.onProgress?.call(value.position, value.duration);
    if (value.position >= value.duration &&
        value.duration > Duration.zero &&
        !value.isPlaying &&
        !value.isLooping) {
      widget.onCompleted?.call();
    }
  }

  void _fail(Object error) {
    final controller = _controller;
    if (controller != null) _pool.retire(controller);
    _releaseController();
    _setPlayback(VideoStreamPlaybackStatus.failed, error: error);
  }

  void _releaseController() {
    final controller = _controller;
    _controller = null;
    _playPending = false;
    _isBuffering = false;
    if (controller != null) {
      VideoStream.controller.clearActivePlayer(this, controller);
      controller.removeListener(_onPlayerUpdate);
      _pool.release(controller);
    }
  }

  void _cancelRetry() {
    final attempt = _retry;
    _retry = null;
    attempt?.complete(VideoStreamRetryResult.superseded);
  }

  @override
  void dispose() {
    _generation++;
    _cancelRetry();
    VideoStream.instance.preloadManager.unregister(widget.url);
    _releaseController();
    _actionFocus.dispose();
    _recoveryFocus.dispose();
    _playback.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Focus(
        focusNode: _recoveryFocus,
        skipTraversal: true,
        includeSemantics: false,
        child: _buildContent(context),
      );

  Widget _buildContent(BuildContext context) {
    final error = _loadingNewSource ? null : _playback.value.error;
    if (error != null) {
      return widget.retryErrorBuilder?.call(context, error, retry) ??
          widget.errorBuilder?.call(context, error) ??
          Center(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.error, color: Colors.red),
                  Semantics(
                      liveRegion: true,
                      child: const Text("Couldn't load the video")),
                  TextButton(
                    focusNode: _actionFocus,
                    onPressed: _retryFromDefaultButton,
                    child: const Text('Retry video'),
                  ),
                ],
              ),
            ),
          );
    }

    final controller = _controller;
    if (controller == null ||
        _status == VideoStreamPlaybackStatus.loading ||
        _status == VideoStreamPlaybackStatus.recovering) {
      if (widget.placeholder case final placeholder?) return placeholder;
      if (_status == VideoStreamPlaybackStatus.recovering) {
        return Center(
          child: Semantics(
            liveRegion: true,
            child: const CircularProgressIndicator(
                semanticsLabel: 'Retrying video'),
          ),
        );
      }
      return const Center(child: CircularProgressIndicator());
    }

    final videoWidget = ClipRect(
      child: FittedBox(
        fit: widget.fit,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: controller.value.size.width,
          height: controller.value.size.height,
          child: VideoPlayer(controller),
        ),
      ),
    );

    final showControls = widget.showPlaybackControls && _showManualControls;
    final playing = _status == VideoStreamPlaybackStatus.playing;
    final announceReady = showControls && _waitForManualPlay && !playing;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Semantics(
          container: announceReady,
          liveRegion: announceReady,
          label: announceReady ? 'Video ready to play' : null,
          child: videoWidget,
        ),
        if (showControls)
          Positioned.fill(
            child: Align(
              alignment: playing ? Alignment.bottomCenter : Alignment.center,
              child: FilledButton(
                focusNode: _actionFocus,
                onPressed: playing ? pause : () => play(userInitiated: true),
                child: Text(playing ? 'Pause video' : 'Play video'),
              ),
            ),
          ),
      ],
    );
  }
}
