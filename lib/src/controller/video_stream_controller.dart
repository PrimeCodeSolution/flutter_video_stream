import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:video_player/video_player.dart';

import 'feed_video_controller.dart';

/// Singleton controller for the currently active video.
/// Abstracts away video_player internals from consuming apps.
class VideoStreamController extends ChangeNotifier {
  VideoStreamController._();
  static final VideoStreamController instance = VideoStreamController._();

  VideoPlayerController? _activeController;
  String? _activeUrl;
  // The last player to show progress owns controls through transient stops.
  VideoPlayerController? _playingController;
  // A legacy registration can select a different card for the next Play.
  ({VideoPlayerController controller, String? url})? _nextPlay;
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
  /// In single-player mode, selecting another mounted card targets the next
  /// [play]. Other commands stay with the current card until playback advances.
  /// Pass null for both arguments to clear the current registration.
  void setActiveController(VideoPlayerController? controller, String? url) {
    _nextPlay = null;
    if (controller != null &&
        _playingController != null &&
        identical(_activeController, _playingController) &&
        _mountedPlayers.containsKey(controller)) {
      if (!identical(controller, _playingController)) {
        _nextPlay = (controller: controller, url: url);
      }
      return;
    }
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
    if (!identical(previous, controller)) {
      _nextPlay = null;
      // An already paused owner can still receive a late native resume.
      if (previous is FeedVideoController) previous.pausedForHandoff = true;
    }
    if (!identical(_activeOwner, owner)) {
      setActivePlayer(controller, url, owner: owner);
    }
    // Snapshot before notifying listeners. A pause callback can detach a
    // player or issue a fresh Play request on a previously idle one.
    final competitors = _mountedPlayers.keys
        .where((other) =>
            !identical(other, controller) &&
            (other.value.isPlaying ||
                (other is FeedVideoController && other.hasPlayRequest)))
        .toList();
    for (final other in competitors) {
      if (!identical(_playingController, controller)) break;
      final player = _mountedPlayers[other];
      if (player == null) continue;
      if (other is FeedVideoController) other.pausedForHandoff = true;
      player.pause();
    }
  }

  @internal
  void updateActivePlayer(Object owner, {required bool isPlaying}) {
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
    if (identical(_nextPlay?.controller, controller)) _nextPlay = null;
    if (identical(_playingController, controller)) _playingController = null;
    if (identical(_activeController, controller) &&
        (_activeOwner == null || identical(_activeOwner, owner))) {
      setActiveController(_nextPlay?.controller, _nextPlay?.url);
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

  /// Plays the selected video, or resumes the active video.
  void play() {
    _isPaused = false;
    final controller = _nextPlay?.controller ?? _activeController;
    _nextPlay = null;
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
    _playingController = null;
    _nextPlay = null;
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
