import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_stream/flutter_video_stream.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:video_player/video_player.dart' show VideoPlayerController;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'support/fake_video_platform.dart';

const _url = 'https://example.com/video.mp4';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeVideoPlatform platform;
  late Directory temp;
  final originalVideoPlatform = VideoPlayerPlatform.instance;
  final originalPathProvider = PathProviderPlatform.instance;

  Future<void> initializeStream({bool singlePlayerMode = false}) {
    return VideoStream.initialize(
      config: VideoStreamConfig(
        singlePlayerMode: singlePlayerMode,
        useIsolates: false,
        evictOnStartup: false,
        precache: false,
        pauseOnBackground: false,
        poolSize: 1,
      ),
    );
  }

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('video_retry_test');
    platform = FakeVideoPlatform();
    VideoPlayerPlatform.instance = platform;
    PathProviderPlatform.instance = _TempPathProvider(temp.path);
    await initializeStream();
  });

  tearDown(() async {
    await VideoStream.dispose();
    await Future<void>.delayed(Duration.zero);
    VideoStream.controller.reset();
    VideoPlayerPlatform.instance = originalVideoPlatform;
    PathProviderPlatform.instance = originalPathProvider;
    await temp.delete(recursive: true);
  });

  test(
    'simultaneous leases are exclusive and idle reuse matches headers',
    () async {
      final pool = VideoStream.instance.controllerPool;
      const headers = {'X-Video': 'a', 'X-Type': 'video'};
      const sameHeaders = {'X-Type': 'video', 'X-Video': 'a'};
      final controllers = await Future.wait([
        pool.acquire(_url, headers: headers),
        pool.acquire(_url, headers: sameHeaders),
      ]);
      expect(controllers.first, isNot(same(controllers.last)));

      pool.release(controllers.first);
      pool.release(controllers.last);
      final reused = await pool.acquire(_url, headers: headers);
      expect(reused, same(controllers.last));
      expect(platform.sources, hasLength(2));

      pool.release(reused);
      final other = await pool.acquire(_url, headers: {'X-Video': 'b'});
      expect(other, isNot(same(reused)));
      expect(platform.sources.last.httpHeaders, {'X-Video': 'b'});
      pool.release(other);
      await Future<void>.delayed(Duration.zero);
      expect(platform.disposed, hasLength(2));
    },
  );

  test('a late release disposes only the failed lease', () async {
    final pool = VideoStream.instance.controllerPool;
    final failed = await pool.acquire(_url);
    platform.fail(1, 'Playback failed');
    await Future<void>.delayed(Duration.zero);
    expect(failed.value.hasError, isTrue);
    pool.retire(failed);

    final surviving = await pool.acquire(_url);
    final replacement = await pool.acquire(_url);
    expect(replacement, isNot(same(surviving)));
    expect(platform.disposed, isEmpty);

    pool.release(failed);
    await Future<void>.delayed(Duration.zero);
    expect(platform.disposed, [1]);
    expect(surviving.value.isInitialized, isTrue);
    expect(replacement.value.isInitialized, isTrue);
    pool.release(surviving);
    pool.release(replacement);
  });

  testWidgets('retrying one mounted player leaves its peer playing',
      (tester) async {
    final a = GlobalKey<VideoStreamPlayerState>();
    final b = GlobalKey<VideoStreamPlayerState>();
    final aControllers = <VideoPlayerController>[];
    late VideoPlayerController bController;
    const headers = {'X-Video': 'shared'};
    Widget players({bool includeB = false}) => MaterialApp(
          home: Column(
            children: [
              Expanded(
                child: VideoStreamPlayer(
                  key: a,
                  url: _url,
                  headers: headers,
                  autoPlay: false,
                  muted: true,
                  looping: false,
                  onInitialized: aControllers.add,
                ),
              ),
              if (includeB)
                Expanded(
                  child: VideoStreamPlayer(
                    key: b,
                    url: _url,
                    headers: headers,
                    autoPlay: false,
                    onInitialized: (controller) => bController = controller,
                  ),
                ),
            ],
          ),
        );

    await tester.pumpWidget(players());
    await _pumpUntil(tester, () => aControllers.isNotEmpty);
    platform.failPlayCommand = true;
    await a.currentState!.play();
    expect(
      a.currentState!.playback.value.status,
      VideoStreamPlaybackStatus.failed,
    );
    final failedController = aControllers.single;

    platform.failPlayCommand = false;
    await tester.pumpWidget(players(includeB: true));
    await _pumpUntil(
      tester,
      () =>
          b.currentState!.playback.value.status ==
          VideoStreamPlaybackStatus.ready,
    );
    await b.currentState!.play();

    Future<void> advanceB(int milliseconds) async {
      final position = Duration(milliseconds: milliseconds);
      platform.positions[2] = position;
      await tester.pump(const Duration(milliseconds: 200));
      expect(bController.value.position, position);
      expect(
        b.currentState!.playback.value.status,
        VideoStreamPlaybackStatus.playing,
      );
      expect(bController.value.volume, 1);
      expect(bController.value.isLooping, isTrue);
    }

    await advanceB(200);
    platform.initializeAutomatically = false;
    final retry = a.currentState!.retry();
    expect(a.currentState!.retry(), same(retry));
    await advanceB(400);
    await _pumpUntil(tester, () => platform.sources.length == 3);
    expect(
      a.currentState!.playback.value.status,
      VideoStreamPlaybackStatus.recovering,
    );
    platform.ready(3);
    await tester.pump();
    expect(await retry, VideoStreamRetryResult.ready);
    final replacement = aControllers.last;
    expect(replacement, isNot(same(bController)));
    expect(replacement.value.isPlaying, isFalse);
    expect(replacement.value.isLooping, isFalse);
    expect(replacement.value.volume, 0);
    expect(platform.played, 2);
    await advanceB(600);

    VideoStream.instance.controllerPool.release(failedController);
    await a.currentState!.play();
    platform.positions[3] = const Duration(milliseconds: 200);
    await advanceB(800);
    expect(
      a.currentState!.playback.value.status,
      VideoStreamPlaybackStatus.playing,
    );
    await a.currentState!.pause();
    await advanceB(1000);
    expect(
      a.currentState!.playback.value.status,
      VideoStreamPlaybackStatus.ready,
    );
    expect(platform.disposed, [1]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'default error announces a short message and retains diagnostic details',
      (tester) async {
    const diagnostic = 'CoreMediaErrorDomain -12938, HTTP 404: File Not Found';
    final key = GlobalKey<VideoStreamPlayerState>();
    platform.initializeAutomatically = false;
    await tester.pumpWidget(_player(key));
    await _pumpUntil(tester, () => platform.sources.length == 1);
    platform.fail(1, diagnostic);
    await tester.pump();

    final error = key.currentState!.playback.value.error as PlatformException;
    expect(error.message, diagnostic);
    expect(
        tester
            .getSemantics(find.bySemanticsLabel("Couldn't load the video"))
            .flagsCollection
            .isLiveRegion,
        isTrue);
    expect(
        find.bySemanticsLabel(
            RegExp('CoreMediaErrorDomain|HTTP 404|PlatformException')),
        findsNothing);
    final button =
        tester.getSemantics(find.widgetWithText(TextButton, 'Retry video'));
    expect(button.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  group('single-player mode', () {
    setUp(() async {
      await VideoStream.dispose();
      await initializeStream(singlePlayerMode: true);
    });

    const nextUrl = 'https://example.com/next.mp4';
    final global = VideoStream.controller;
    late GlobalKey<VideoStreamPlayerState> nextCard;
    late VideoPlayerController rawA;
    late VideoPlayerController rawB;
    late int aId;
    late int bId;

    Future<void> startFirstCard(WidgetTester tester) async {
      final firstCard = GlobalKey<VideoStreamPlayerState>();
      nextCard = GlobalKey<VideoStreamPlayerState>();
      await tester.pumpWidget(MaterialApp(
        home: Column(children: [
          Expanded(
              child: VideoStreamPlayer(
            key: firstCard,
            url: _url,
            autoPlay: false,
            onInitialized: (controller) => rawA = controller,
          )),
          Expanded(
              child: VideoStreamPlayer(
            key: nextCard,
            url: nextUrl,
            priorityIndex: 2,
            autoPlay: false,
            onInitialized: (controller) => rawB = controller,
          )),
        ]),
      ));
      await _pumpUntil(
          tester,
          () =>
              firstCard.currentState!.playback.value.status ==
                  VideoStreamPlaybackStatus.ready &&
              nextCard.currentState!.playback.value.status ==
                  VideoStreamPlaybackStatus.ready);
      aId = platform.sources.indexWhere((source) => source.uri == _url) + 1;
      bId = platform.sources.indexWhere((source) => source.uri == nextUrl) + 1;
      await firstCard.currentState!.play();
      platform.positions[aId] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));
      expect(global.activeUrl, _url);
    }

    testWidgets(
        'legacy Play starts the selected card while Pause and mute follow playback',
        (tester) async {
      await startFirstCard(tester);
      global.setActiveController(rawB, nextUrl);
      global.play();
      await tester.pump();
      expect(rawA.value.isPlaying, isTrue);
      expect(rawB.value.isPlaying, isTrue);
      expect(global.activeUrl, _url);
      expect(global.isPaused, isFalse);

      global.mute();
      expect(rawA.value.volume, 0);
      expect(rawB.value.volume, 1);
      global.pause();
      await tester.pump();
      expect(rawA.value.isPlaying, isFalse);
      expect(rawB.value.isPlaying, isTrue);

      platform.paused.clear();
      platform.positions[bId] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));
      expect(platform.paused, isEmpty);
      expect(global.activeUrl, nextUrl);
      expect(rawB.value.volume, 0);
      global.pause();
      expect(rawB.value.isPlaying, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
        'a pending legacy selection survives removal of the playing card',
        (tester) async {
      await startFirstCard(tester);
      global.setActiveController(rawB, nextUrl);
      platform.fail(aId, 'Current video failed');
      await tester.pump();
      expect(global.activeUrl, nextUrl);
      global.play();
      await tester.pump();
      expect(rawB.value.isPlaying, isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
        'a transient native stop and resume cannot reclaim a completed handoff',
        (tester) async {
      await startFirstCard(tester);
      await nextCard.currentState!.play();
      platform.events[aId]!.add(VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
      await tester.pump();
      expect(rawA.value.isPlaying, isFalse);
      platform.positions[bId] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));
      expect(global.activeUrl, nextUrl);

      platform.events[aId]!.add(VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true));
      platform.positions[aId] = const Duration(milliseconds: 600);
      await tester.pump(const Duration(milliseconds: 200));
      expect(global.activeUrl, nextUrl);
      expect(rawB.value.isPlaying, isTrue);
      expect(rawA.value.isPlaying, isFalse);

      // The same controller can reclaim playback after a fresh app request.
      await rawA.play();
      expect(global.activeUrl, nextUrl);
      platform.positions[aId] = const Duration(milliseconds: 800);
      await tester.pump(const Duration(milliseconds: 200));
      expect(global.activeUrl, _url);
      expect(rawA.value.isPlaying, isTrue);
      expect(rawB.value.isPlaying, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets(
        'overlapping starts pause every competitor and preserve preloading',
        (tester) async {
      const names = [
        'first',
        'overlap',
        'interrupted',
        'winner',
        'idle',
        'loading'
      ];
      final controllers = <String, VideoPlayerController>{};
      final keys = {
        for (final name in names) name: GlobalKey<VideoStreamPlayerState>()
      };
      String url(String name) => 'https://example.com/$name.mp4';
      int id(String name) =>
          platform.sources.indexWhere((source) => source.uri == url(name)) + 1;

      platform.initializeAutomatically = false;
      await tester.pumpWidget(MaterialApp(
        home: Column(children: [
          for (final name in names)
            Expanded(
                child: VideoStreamPlayer(
              key: keys[name],
              url: url(name),
              autoPlay: false,
              onInitialized: (controller) => controllers[name] = controller,
            )),
        ]),
      ));
      await _pumpUntil(tester, () => platform.sources.length == names.length);
      for (final name in names.where((name) => name != 'loading')) {
        platform.ready(id(name));
      }
      await _pumpUntil(tester, () => controllers.length == names.length - 1);

      await keys['first']!.currentState!.play();
      platform.positions[id('first')] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));
      await controllers['overlap']!.play();
      await controllers['interrupted']!.play();
      platform.events[id('interrupted')]!.add(VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
      await tester.pump();
      expect(controllers['interrupted']!.value.isPlaying, isFalse);
      await keys['winner']!.currentState!.play();
      expect(global.activeUrl, url('first'));
      expect(controllers['first']!.value.isPlaying, isTrue);
      expect(controllers['overlap']!.value.isPlaying, isTrue);
      platform.paused.clear();

      platform.positions[id('winner')] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));
      expect(global.activeUrl, url('winner'));
      expect(platform.paused,
          unorderedEquals([id('first'), id('overlap'), id('interrupted')]));
      expect(controllers['first']!.value.isPlaying, isFalse);
      expect(controllers['overlap']!.value.isPlaying, isFalse);
      expect(controllers['winner']!.value.isPlaying, isTrue);

      // A late backend event on the unconfirmed player cannot reclaim playback.
      for (final name in ['overlap', 'interrupted']) {
        platform.events[id(name)]!.add(VideoEvent(
            eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true));
      }
      await tester.pump();
      expect(controllers['overlap']!.value.isPlaying, isFalse);
      expect(controllers['interrupted']!.value.isPlaying, isFalse);
      expect(keys['idle']!.currentState!.playback.value.status,
          VideoStreamPlaybackStatus.ready);
      expect(keys['loading']!.currentState!.playback.value.status,
          VideoStreamPlaybackStatus.loading);
      platform.ready(id('loading'));
      await _pumpUntil(tester, () => controllers.containsKey('loading'));
      expect(controllers['loading']!.value.isPlaying, isFalse);
      expect(global.activeUrl, url('winner'));
      expect(platform.disposed, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    test('a controller with an interrupted Play cannot become a preload',
        () async {
      final pool = VideoStream.instance.controllerPool;
      final interrupted = await pool.acquire(_url);
      await interrupted.play();
      platform.events[1]!.add(VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
      await Future<void>.delayed(Duration.zero);
      expect(interrupted.value.isPlaying, isFalse);

      pool.release(interrupted);
      final preload = await pool.acquire(_url);
      expect(preload, isNot(same(interrupted)));
      expect(preload.value.isPlaying, isFalse);
      expect(platform.disposed, contains(1));
      pool.release(preload);
    });

    testWidgets('hands off on progress while other cards load and retry',
        (tester) async {
      final a = GlobalKey<VideoStreamPlayerState>();
      final b = GlobalKey<VideoStreamPlayerState>();
      const otherUrl = 'https://example.com/other.mp4';
      late VideoPlayerController rawA;
      late VideoPlayerController rawB;
      Widget feed({bool mountB = false}) => MaterialApp(
              home: Column(children: [
            Expanded(
                child: VideoStreamPlayer(
              key: a,
              url: _url,
              autoPlay: false,
              onInitialized: (c) => rawA = c,
            )),
            if (mountB)
              Expanded(
                  child: VideoStreamPlayer(
                key: b,
                url: otherUrl,
                autoPlay: false,
                onInitialized: (c) => rawB = c,
              )),
          ]));

      await tester.pumpWidget(feed());
      await _pumpUntil(
          tester,
          () =>
              a.currentState!.playback.value.status ==
              VideoStreamPlaybackStatus.ready);
      await a.currentState!.play();
      platform.positions[1] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));

      await tester.pumpWidget(feed(mountB: true));
      await _pumpUntil(
          tester,
          () =>
              b.currentState!.playback.value.status ==
              VideoStreamPlaybackStatus.ready);
      expect(rawA.value.isPlaying, isTrue);
      platform.failPlayCommand = true;
      await b.currentState!.play();
      expect(b.currentState!.playback.value.status,
          VideoStreamPlaybackStatus.failed);
      expect(VideoStream.controller.activeUrl, _url);
      platform.failPlayCommand = false;
      final retry = b.currentState!.retry();
      await _pumpUntil(
          tester,
          () =>
              b.currentState!.playback.value.status ==
              VideoStreamPlaybackStatus.ready);
      expect(await retry, VideoStreamRetryResult.ready);
      expect(rawA.value.isPlaying, isTrue);

      // Direct controller commands participate in the same handoff.
      await rawB.play();
      expect(rawA.value.isPlaying, isTrue);
      platform.positions[3] = const Duration(milliseconds: 200);
      await tester.pump(const Duration(milliseconds: 200));
      expect(rawA.value.isPlaying, isFalse);
      expect(rawA.value.isInitialized, isTrue);
      expect(rawB.value.isPlaying, isTrue);
      expect(VideoStream.controller.activeUrl, otherUrl);
      expect(a.currentState!.playback.value.status,
          VideoStreamPlaybackStatus.ready);

      await a.currentState!.play();
      platform.positions[1] = const Duration(milliseconds: 500);
      await tester.pump(const Duration(milliseconds: 300));
      expect(rawB.value.isPlaying, isFalse);
      expect(rawA.value.isPlaying, isTrue);
      expect(VideoStream.controller.activeUrl, _url);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  testWidgets('event failure exposes Retry and Play semantics actions',
      (tester) async {
    final semantics = tester.ensureSemantics();
    final key = GlobalKey<VideoStreamPlayerState>();
    platform.failPlayEvent = true;
    final statuses = <VideoStreamPlaybackStatus>[];
    await tester.pumpWidget(_player(key, autoPlay: true, muted: true));
    final state = key.currentState!;
    state.playback.addListener(() => statuses.add(state.playback.value.status));
    await _pumpUntil(tester,
        () => state.playback.value.status == VideoStreamPlaybackStatus.failed);

    expect(state.playback.value.error, 'Event failed');
    expect(statuses, isNot(contains(VideoStreamPlaybackStatus.playing)));
    expect(VideoStream.controller.hasActiveVideo, isFalse);
    expect(VideoStream.controller.isPaused, isTrue);
    expect(find.text('Pause video'), findsNothing);
    expect(
        find.ancestor(
          of: find.text("Couldn't load the video"),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.liveRegion == true,
          ),
        ),
        findsOneWidget);

    platform.failPlayEvent = false;
    _tapSemantics(tester, 'Retry video');
    expect(state.playback.value.status, VideoStreamPlaybackStatus.recovering);
    expect(state.playback.value.error, isNull);
    await _pumpUntil(tester,
        () => state.playback.value.status == VideoStreamPlaybackStatus.ready);
    expect(platform.sources, hasLength(2));
    expect(platform.played, 1);
    expect(platform.disposed, contains(1));
    expect(platform.sources.last.httpHeaders, {'X-Video': 'retry'});
    expect(platform.volumes[2], 0);
    expect(platform.looping[2], isTrue);

    _tapSemantics(tester, 'Play video');
    await tester.pump();
    expect(platform.played, 2);
    expect(state.playback.value.status, VideoStreamPlaybackStatus.ready);
    expect(find.text('Pause video'), findsNothing);
    platform.positions[2] = const Duration(milliseconds: 300);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(state.playback.value.status, VideoStreamPlaybackStatus.playing);
    expect(VideoStream.controller.isPaused, isFalse);
    _tapSemantics(tester, 'Pause video');
    await tester.pump();
    expect(state.playback.value.status, VideoStreamPlaybackStatus.ready);
    expect(find.text('Play video'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    semantics.dispose();
  });

  testWidgets(
      'custom error UI can recover after repeated initialization failure',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    platform.initializeAutomatically = false;
    Future<VideoStreamRetryResult>? fromBuilder;
    await tester.pumpWidget(_player(
      key,
      retryErrorBuilder: (_, error, retry) => TextButton(
        onPressed: () => fromBuilder = retry(),
        child: Text('Try again: ${(error as PlatformException).message}'),
      ),
      errorBuilder: (_, __) => const Text('Legacy error UI'),
    ));
    final state = key.currentState!;
    await _pumpUntil(tester, () => platform.sources.length == 1);
    platform.fail(1, 'Initial failure');
    await tester.pump();
    expect(find.text('Legacy error UI'), findsNothing);
    await tester.tap(find.text('Try again: Initial failure'));
    final first = fromBuilder!;
    expect(state.retry(), same(first));
    expect(state.playback.value.status, VideoStreamPlaybackStatus.recovering);
    expect(state.playback.value.error, isNull);

    await _pumpUntil(tester, () => platform.sources.length == 2);
    platform.fail(2, 'Retry failed');
    await tester.pump();
    expect(await first, VideoStreamRetryResult.failed);
    expect(find.text('Try again: Retry failed'), findsOneWidget);

    await tester.tap(find.text('Try again: Retry failed'));
    final second = fromBuilder!;
    await _pumpUntil(tester, () => platform.sources.length == 3);
    platform.ready(3);
    await tester.pump();
    expect(await second, VideoStreamRetryResult.ready);
    expect(await state.retry(), VideoStreamRetryResult.unavailable);
    expect(platform.played, 0);
    expect(platform.disposed, containsAll([1, 2]));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final commandFails in [false, true]) {
    final failure = commandFails ? 'command rejection' : 'error event';
    testWidgets('legacy first-play $failure clears the global registration',
        (tester) async {
      final key = GlobalKey<VideoStreamPlayerState>();
      final global = VideoStream.controller;
      await tester.pumpWidget(_player(
        key,
        onInitialized: (controller) =>
            global.setActiveController(controller, _url),
      ));
      await _pumpUntil(tester, () => global.hasActiveVideo);
      expect(global.activeUrl, _url);
      platform.failPlayCommand = commandFails;
      platform.failPlayEvent = !commandFails;
      global.play();
      await tester.pump();
      expect(key.currentState!.playback.value.status,
          VideoStreamPlaybackStatus.failed);
      expect(global.hasActiveVideo, isFalse);
      expect(global.activeUrl, isNull);
      expect(find.text('Retry video'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('late legacy cleanup preserves a replacement with the same URL',
      (tester) async {
    final global = VideoStream.controller;
    final oldKey = GlobalKey<VideoStreamPlayerState>();
    final initialized = <VideoPlayerController>[];
    void register(VideoPlayerController controller) {
      initialized.add(controller);
      global.setActiveController(controller, _url);
    }

    Widget players({required bool includeReplacement}) => MaterialApp(
          home: Row(children: [
            Expanded(
                child: VideoStreamPlayer(
              key: oldKey,
              url: _url,
              autoPlay: false,
              headers: const {'X-Video': 'old'},
              onInitialized: register,
            )),
            if (includeReplacement)
              Expanded(
                  child: VideoStreamPlayer(
                url: _url,
                autoPlay: false,
                onInitialized: register,
              )),
          ]),
        );
    await tester.pumpWidget(players(includeReplacement: false));
    await _pumpUntil(tester, () => global.hasActiveVideo);
    await tester.pumpWidget(players(includeReplacement: true));
    await _pumpUntil(tester, () => initialized.length == 2);
    final replacement = initialized.last;

    platform.fail(1, 'Old video failed');
    await tester.pump();
    expect(oldKey.currentState!.playback.value.status,
        VideoStreamPlaybackStatus.failed);
    expect(global.hasActiveVideo, isTrue);
    expect(global.activeUrl, _url);
    global.mute();
    global.play();
    await tester.pump();
    expect(replacement.value.isPlaying, isTrue);
    expect(platform.volumes[2], 0.0);
    global.pause();
    global.unmute();
    await tester.pump();
    expect(replacement.value.isPlaying, isFalse);
    expect(platform.volumes[2], 1.0);

    // Re-register through the legacy API and release a healthy controller.
    global.setActiveController(replacement, _url);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(global.hasActiveVideo, isFalse);
    expect(global.activeUrl, isNull);
  });

  testWidgets('a thrown play command preserves the existing errorBuilder',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    platform.failPlayCommand = true;
    await tester.pumpWidget(_player(
      key,
      autoPlay: true,
      errorBuilder: (_, error) => Text((error as PlatformException).message!),
    ));
    final state = key.currentState!;
    await _pumpUntil(tester,
        () => state.playback.value.status == VideoStreamPlaybackStatus.failed);
    expect(find.text('Command failed'), findsOneWidget);
    expect(VideoStream.controller.hasActiveVideo, isFalse);
    platform.failPlayCommand = false;
    final retry = state.retry();
    await _pumpUntil(tester,
        () => state.playback.value.status == VideoStreamPlaybackStatus.ready);
    expect(await retry, VideoStreamRetryResult.ready);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('keyboard retry restores the next action and announces recovery',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    platform.initializeAutomatically = false;
    await tester.pumpWidget(_player(key));
    await _pumpUntil(tester, () => platform.sources.length == 1);
    platform.fail(1, 'Initial failure');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    bool focused(String label) =>
        Focus.of(tester.element(find.text(label))).hasPrimaryFocus;
    bool announced(Pattern label) => tester
        .getSemantics(find.bySemanticsLabel(label))
        .flagsCollection
        .isLiveRegion;
    expect(focused('Retry video'), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _pumpUntil(tester, () => platform.sources.length == 2);
    expect(announced('Retrying video'), isTrue);
    platform.fail(2, 'Still unavailable');
    await tester.pump();
    await tester.pump();
    expect(announced("Couldn't load the video"), isTrue);
    expect(focused('Retry video'), isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _pumpUntil(tester, () => platform.sources.length == 3);
    platform.ready(3);
    await tester.pump();
    await tester.pump();
    expect(announced('Video ready to play'), isTrue);
    expect(focused('Play video'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(platform.played, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('keyboard retry leaves focus with the user during recovery',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    platform.initializeAutomatically = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: Column(children: [
      Expanded(child: VideoStreamPlayer(key: key, url: _url)),
      TextButton(onPressed: () {}, child: const Text('Outside')),
    ]))));
    await _pumpUntil(tester, () => platform.sources.length == 1);
    platform.fail(1, 'Initial failure');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _pumpUntil(tester, () => platform.sources.length == 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final outside = Focus.of(tester.element(find.text('Outside')));
    expect(outside.hasPrimaryFocus, isTrue);
    platform.ready(2);
    await tester.pump();
    await tester.pump();
    expect(outside.hasPrimaryFocus, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('recovered video sizes its overlay in an unbounded column',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
      child: Column(children: [
        const SizedBox(height: 80),
        SizedBox(
            width: 320,
            child: VideoStreamPlayer(key: key, url: _url, autoPlay: false)),
        TextButton(
            onPressed: () => key.currentState!.play(),
            child: const Text('External play')),
      ]),
    ))));
    await _pumpUntil(
        tester,
        () =>
            key.currentState!.playback.value.status ==
            VideoStreamPlaybackStatus.ready);
    final original = tester.getRect(find.byKey(key));
    platform.failPlayCommand = true;
    await tester.tap(find.text('External play'));
    await tester.pump();
    await tester.tap(find.text('Retry video'));
    await _pumpUntil(
        tester,
        () =>
            key.currentState!.playback.value.status ==
            VideoStreamPlaybackStatus.ready);
    expect(tester.takeException(), isNull);
    final bounds = tester.getRect(find.byKey(key));
    expect(bounds, original);
    expect(bounds.size, const Size(320, 240));
    final button =
        tester.getRect(find.widgetWithText(FilledButton, 'Play video'));
    expect(bounds.contains(button.topLeft), isTrue);
    expect(bounds.contains(button.bottomRight), isTrue);
    final external =
        tester.getRect(find.widgetWithText(TextButton, 'External play'));
    expect(external.top, greaterThanOrEqualTo(bounds.bottom));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('source change and disposal supersede older retry results',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    final initialized = <String>[];
    Widget player(String url) => _player(
          key,
          url: url,
          onInitialized: (controller) => initialized.add(controller.dataSource),
        );
    platform.initializeAutomatically = false;
    await tester.pumpWidget(player(_url));
    final state = key.currentState!;
    await _pumpUntil(tester, () => platform.sources.length == 1);
    platform.fail(1, 'Initial failure');
    await tester.pump();
    final first = state.retry();
    await _pumpUntil(tester, () => platform.sources.length == 2);

    const other = 'https://example.com/other.mp4';
    await tester.pumpWidget(player(other));
    expect(await first, VideoStreamRetryResult.superseded);
    await _pumpUntil(tester, () => platform.sources.length == 3);
    platform.ready(3);
    await tester.pump();
    expect(initialized, [other]);

    platform.ready(2);
    await _pumpUntil(tester, () => platform.disposed.contains(2));
    expect(initialized, [other]);
    expect(state.playback.value.status, VideoStreamPlaybackStatus.ready);
    expect(platform.disposed, contains(2));

    platform.fail(3, 'Other source failed');
    await tester.pump();
    final second = state.retry();
    await _pumpUntil(tester, () => platform.sources.length == 4);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(await second, VideoStreamRetryResult.superseded);
    platform.ready(4);
    await tester.pump();
    expect(initialized, [other]);
    expect(tester.takeException(), isNull);
  });
}

Widget _player(
  GlobalKey<VideoStreamPlayerState> key, {
  String url = _url,
  bool autoPlay = false,
  bool muted = false,
  void Function(VideoPlayerController)? onInitialized,
  Widget Function(BuildContext, Object)? errorBuilder,
  Widget Function(
          BuildContext, Object, Future<VideoStreamRetryResult> Function())?
      retryErrorBuilder,
}) =>
    MaterialApp(
      home: Scaffold(
        body: VideoStreamPlayer(
          key: key,
          url: url,
          autoPlay: autoPlay,
          looping: true,
          muted: muted,
          headers: const {'X-Video': 'retry'},
          errorBuilder: errorBuilder,
          retryErrorBuilder: retryErrorBuilder,
          onInitialized: onInitialized,
        ),
      ),
    );

Future<void> _pumpUntil(WidgetTester tester, bool Function() done) async {
  // Let the real filesystem cache lookup finish before delivering fake events.
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.pump(const Duration(milliseconds: 10));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
  }
  await tester.pump();
  expect(done(), isTrue);
}

void _tapSemantics(WidgetTester tester, String label) {
  final node = tester.getSemantics(find.ancestor(
    of: find.text(label),
    matching: find.byWidgetPredicate((widget) => widget is ButtonStyleButton),
  ));
  expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
  node.owner!.performAction(node.id, SemanticsAction.tap);
}

class _TempPathProvider extends PathProviderPlatform {
  _TempPathProvider(this.path);

  final String path;

  @override
  Future<String> getTemporaryPath() async => path;
}
