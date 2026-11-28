import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:video_player/video_player.dart';

/// Singleton controller for the currently active video.
/// Abstracts away video_player internals from consuming apps.
class VideoStreamController extends ChangeNotifier {
  VideoStreamController._();
  static final VideoStreamController instance = VideoStreamController._();

  VideoPlayerController? _activeController;
  String? _activeUrl;
  // Global controls can target a new card before its Play request succeeds.
  VideoPlayerController? _playingController;
  Object? _activeOwner;
  // Legacy callers can activate any controller previously passed to onInitialized.
  final _mountedPlayers = Map<VideoPlayerController,
      ({Object owner, VoidCallback play, VoidCallback pause})>.identity();
  bool _activeIsPlaying = false;

  // State
  bool _isPaused = false;
  bool _isMuted = false;

  /// Whether user has interacted with video on web (enables autoplay).
  /// Browser autoplay policy requires one user interaction per page load.
  bool _webUserHasInteracted = false;

  // Getters
  bool get isPaused =>
      _activeController == null ||
      (_activeOwner == null ? _isPaused : !_activeIsPlaying);
  bool get isMuted => _isMuted;

  /// Whether the user has interacted with video on web.
  /// After first interaction, autoplay is allowed for subsequent videos.
  bool get webUserHasInteracted => _webUserHasInteracted;

  /// Mark that user has interacted with video on web.
  /// Called when user taps play button on first video.
  void markWebUserInteracted() {
    _webUserHasInteracted = true;
    notifyListeners();
  }

  bool get hasActiveVideo => _activeController != null;
  String? get activeUrl => _activeUrl;

  /// Registers a controller for global playback and volume commands.
  /// Pass null for both arguments to clear the current registration.
  void setActiveController(VideoPlayerController? controller, String? url) {
    _activeOwner = null;
    _activeController = controller;
    _activeUrl = url;

    // Apply current state to new controller
    if (controller != null) {
      controller.setVolume(_isMuted ? 0.0 : 1.0);
      if (_isPaused) {
        controller.pause();
      }
    }

    _notifyAfterFrame();
  }

  /// Routes global commands for a mounted controller through its player.
  @internal
  void attachPlayer(
    VideoPlayerController controller, {
    required Object owner,
    required VoidCallback play,
    required VoidCallback pause,
  }) {
    _mountedPlayers[controller] = (owner: owner, play: play, pause: pause);
  }

  @internal
  void setActivePlayer(VideoPlayerController controller, String url,
      {required Object owner}) {
    if (_isMuted && controller.value.volume != 0) controller.setVolume(0);
    // Keep global controls on the playing card during a pending handoff.
    if (_playingController != null &&
        !identical(_playingController, controller)) {
      return;
    }
    _activeController = controller;
    _activeUrl = url;
    _activeOwner = owner;
    _activeIsPlaying = false;
    _notifyAfterFrame();
  }

  /// Transfers exclusive playback on the first observed progress, including
  /// playback started directly through an onInitialized controller.
  @internal
  void takePlayback(VideoPlayerController controller, String url,
      {required Object owner}) {
    final previous = _playingController;
    _playingController = controller;
    if (!identical(_activeOwner, owner)) {
      setActivePlayer(controller, url, owner: owner);
    }
    if (previous != null &&
        !identical(previous, controller) &&
        previous.value.isPlaying) {
      _mountedPlayers[previous]?.pause();
    }
  }

  @internal
  void updateActivePlayer(Object owner, {required bool isPlaying}) {
    if (!isPlaying &&
        identical(_mountedPlayers[_playingController]?.owner, owner)) {
      _playingController = null;
    }
    if (!identical(_activeOwner, owner) || _activeIsPlaying == isPlaying) {
      return;
    }
    _activeIsPlaying = isPlaying;
    _notifyAfterFrame();
  }

  @internal
  void clearActivePlayer(Object owner, VideoPlayerController controller) {
    if (!identical(_mountedPlayers[controller]?.owner, owner)) return;
    _mountedPlayers.remove(controller);
    if (identical(_playingController, controller)) _playingController = null;
    if (identical(_activeController, controller) &&
        (_activeOwner == null || identical(_activeOwner, owner))) {
      setActiveController(null, null);
    }
  }

  void _notifyAfterFrame() {
    // Defer notification to avoid calling during build phase.
    SchedulerBinding.instance.addPostFrameCallback((_) {
      notifyListeners();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  /// Pause the currently active video.
  void pause() {
    _isPaused = true;
    final controller = _activeController;
    if (controller != null) {
      final pause = _mountedPlayers[controller]?.pause ?? controller.pause;
      pause();
    }
    notifyListeners();
  }

  /// Resume playback of the currently active video.
  void play() {
    _isPaused = false;
    final controller = _activeController;
    if (controller != null) {
      final play = _mountedPlayers[controller]?.play ?? controller.play;
      play();
    }
    notifyListeners();
  }

  /// Toggle between play and pause.
  void togglePlayPause() {
    if (isPaused) {
      play();
    } else {
      pause();
    }
  }

  /// Mute the currently active video.
  void mute() {
    _isMuted = true;
    _activeController?.setVolume(0.0);
    notifyListeners();
  }

  /// Unmute the currently active video.
  void unmute() {
    _isMuted = false;
    _activeController?.setVolume(1.0);
    notifyListeners();
  }

  /// Toggle between muted and unmuted.
  void toggleMute() {
    if (_isMuted) {
      unmute();
    } else {
      mute();
    }
  }

  /// Reset state (e.g., when disposing).
  void reset() {
    _activeController = null;
    _activeUrl = null;
    _activeOwner = null;
    _activeIsPlaying = false;
    _isPaused = false;
    _isMuted = false;
    // Note: _webUserHasInteracted is NOT reset here - it persists for the session
    // Only a page reload resets it (new singleton instance)
    notifyListeners();
  }
}
