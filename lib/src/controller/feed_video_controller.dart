import 'package:video_player/video_player.dart';

/// Distinguishes a new play command from a late native playing event after
/// this controller has yielded playback to another card.
class FeedVideoController extends VideoPlayerController {
  FeedVideoController.networkUrl(super.url, {super.httpHeaders})
      : super.networkUrl();

  bool pausedForHandoff = false;

  // A native stop can arrive between an app's Play request and the first
  // position update. The request stays active until we send Pause.
  bool _playRequested = false;
  bool get hasPlayRequest => _playRequested;

  @override
  Future<void> play() {
    _playRequested = true;
    pausedForHandoff = false;
    return super.play();
  }

  @override
  Future<void> pause() {
    _playRequested = false;
    return super.pause();
  }
}
