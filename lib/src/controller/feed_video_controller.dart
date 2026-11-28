import 'package:video_player/video_player.dart';

/// Distinguishes a new play command from a late native playing event after
/// this controller has yielded playback to another card.
class FeedVideoController extends VideoPlayerController {
  FeedVideoController.networkUrl(super.url, {super.httpHeaders})
      : super.networkUrl();

  bool pausedForHandoff = false;

  @override
  Future<void> play() {
    pausedForHandoff = false;
    return super.play();
  }
}
