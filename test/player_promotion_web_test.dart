@TestOn('browser')
library;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_stream/flutter_video_stream.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'support/fake_video_platform.dart';

void main() {
  testWidgets('promoting a preloaded card respects web gestures and controls',
      (tester) async {
    final original = VideoPlayerPlatform.instance;
    final platform = FakeVideoPlatform();
    VideoPlayerPlatform.instance = platform;
    await VideoStream.initialize(
        config: const VideoStreamConfig(precache: false, precacheWeb: false));
    addTearDown(() async {
      await VideoStream.dispose();
      VideoPlayerPlatform.instance = original;
    });

    const url = 'https://example.com/video.mp4';
    final key = GlobalKey<VideoStreamPlayerState>();
    Widget card({required bool autoPlay, bool controls = true}) => MaterialApp(
          home: VideoStreamPlayer(
            key: key,
            url: url,
            autoPlay: autoPlay,
            showPlaybackControls: controls,
          ),
        );
    await tester.pumpWidget(card(autoPlay: false));
    await tester.pump(const Duration(milliseconds: 120));
    await tester.pump();
    final state = key.currentState!;
    expect(state.playback.value.status, VideoStreamPlaybackStatus.ready);
    expect(find.text('Play video'), findsNothing);

    await tester.pumpWidget(card(autoPlay: true));
    expect(find.text('Play video'), findsOneWidget);
    expect(platform.played, 0);

    await tester.pumpWidget(card(autoPlay: false, controls: false));
    await tester.pumpWidget(card(autoPlay: true, controls: false));
    expect(find.text('Play video'), findsNothing);
    expect(platform.played, 0);

    await tester.pumpWidget(card(autoPlay: true));
    await tester.tap(find.text('Play video'));
    platform.positions[1] = const Duration(milliseconds: 200);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(state.playback.value.status, VideoStreamPlaybackStatus.playing);
    expect(platform.played, 1);

    await tester.pumpWidget(card(autoPlay: false));
    expect(state.playback.value.status, VideoStreamPlaybackStatus.ready);
    await tester.pumpWidget(card(autoPlay: true, controls: false));
    expect(platform.played, 2);
    platform.positions[1] = const Duration(milliseconds: 400);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(state.playback.value.status, VideoStreamPlaybackStatus.playing);
    expect(find.text('Pause video'), findsNothing);
    expect(key.currentState, same(state));
    expect(platform.sources, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
