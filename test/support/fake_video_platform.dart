import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

class FakeVideoPlatform extends VideoPlayerPlatform {
  final sources = <DataSource>[];
  final events = <int, StreamController<VideoEvent>>{};
  final disposed = <int>[];
  final paused = <int>[];
  final volumes = <int, double>{};
  final looping = <int, bool>{};
  final positions = <int, Duration>{};
  bool initializeAutomatically = true;
  bool failPlayCommand = false;
  bool failPlayEvent = false;
  int played = 0;

  @override
  Future<void> init() async {}

  @override
  Future<int> create(DataSource dataSource) async {
    sources.add(dataSource);
    final id = sources.length;
    events[id] = StreamController<VideoEvent>();
    if (initializeAutomatically) ready(id);
    return id;
  }

  void ready(int id) {
    events[id]!.add(VideoEvent(
      eventType: VideoEventType.initialized,
      size: const Size(320, 240),
      duration: const Duration(seconds: 10),
    ));
  }

  void fail(int id, String message) {
    events[id]!
        .addError(PlatformException(code: 'test_error', message: message));
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) => events[playerId]!.stream;

  @override
  Future<void> dispose(int playerId) async {
    disposed.add(playerId);
    await events[playerId]!.close();
  }

  @override
  Widget buildView(int playerId) => const SizedBox();

  @override
  Future<void> play(int playerId) async {
    played++;
    if (failPlayCommand) {
      throw PlatformException(code: 'play_failed', message: 'Command failed');
    }
    if (failPlayEvent) fail(playerId, 'Event failed');
  }

  @override
  Future<void> pause(int playerId) async {
    paused.add(playerId);
  }

  @override
  Future<void> setVolume(int playerId, double volume) async {
    volumes[playerId] = volume;
  }

  @override
  Future<void> setLooping(int playerId, bool shouldLoop) async {
    looping[playerId] = shouldLoop;
  }

  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}

  @override
  Future<void> seekTo(int playerId, Duration position) async {
    positions[playerId] = position;
  }

  @override
  Future<Duration> getPosition(int playerId) async =>
      positions[playerId] ?? Duration.zero;
}
