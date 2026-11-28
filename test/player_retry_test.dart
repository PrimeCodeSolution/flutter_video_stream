import 'dart:async';
import 'dart:io';
import 'dart:ui' show SemanticsAction;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_stream/flutter_video_stream.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

const _url = 'https://example.com/video.mp4';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _VideoPlatform platform;
  late Directory temp;
  final originalVideoPlatform = VideoPlayerPlatform.instance;
  final originalPathProvider = PathProviderPlatform.instance;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('video_retry_test');
    platform = _VideoPlatform();
    VideoPlayerPlatform.instance = platform;
    PathProviderPlatform.instance = _TempPathProvider(temp.path);
    await VideoStream.initialize(
      config: const VideoStreamConfig(
        useIsolates: false,
        evictOnStartup: false,
        precache: false,
        pauseOnBackground: false,
        poolSize: 1,
      ),
    );
  });

  tearDown(() async {
    await VideoStream.dispose();
    await Future<void>.delayed(Duration.zero);
    VideoStream.controller.reset();
    VideoPlayerPlatform.instance = originalVideoPlatform;
    PathProviderPlatform.instance = originalPathProvider;
    await temp.delete(recursive: true);
  });

  test('reacquiring a failed source gives a fresh controller', () async {
    final pool = VideoStream.instance.controllerPool;
    final old = await pool.acquire(_url);
    final second = await pool.acquire(_url);
    expect(second, same(old));

    platform.fail(1, 'Playback failed');
    await Future<void>.delayed(Duration.zero);
    expect(old.value.hasError, isTrue);

    final replacement = await pool.acquire(_url);
    expect(replacement, isNot(same(old)));
    expect(replacement.value.isInitialized, isTrue);

    pool.release(old);
    await Future<void>.delayed(Duration.zero);
    expect(platform.disposed, isEmpty);
    pool.release(second);
    await Future<void>.delayed(Duration.zero);
    expect(platform.disposed, [1]);

    final another = await pool.acquire('https://example.com/another.mp4');
    pool.release(another);
    pool.release(old);
    await Future<void>.delayed(Duration.zero);
    expect(await pool.acquire(_url), same(replacement));
    expect(platform.disposed, [1, 3]);
    pool.release(replacement);
    pool.release(replacement);
  });

  test('concurrent acquisitions share an instance only for matching headers',
      () async {
    final pool = VideoStream.instance.controllerPool;
    final controllers = await Future.wait([
      pool.acquire(_url, headers: {'X-Video': 'a', 'X-Type': 'video'}),
      pool.acquire(_url, headers: {'X-Type': 'video', 'X-Video': 'a'}),
      pool.acquire(_url, headers: {'X-Video': 'b'}),
    ]);
    expect(controllers[0], same(controllers[1]));
    expect(controllers[2], isNot(same(controllers[0])));
    expect(platform.sources, hasLength(2));
    for (final controller in controllers) {
      pool.release(controller);
    }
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
          of: find.text('Error: Event failed'),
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

  testWidgets('source change and disposal supersede older retry results',
      (tester) async {
    final key = GlobalKey<VideoStreamPlayerState>();
    final initialized = <String>[];
    Widget player(String url) => _player(
          key,
          url: url,
          onReady: initialized.add,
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
  void Function(String)? onReady,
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
          onInitialized: (controller) => onReady?.call(controller.dataSource),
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

class _VideoPlatform extends VideoPlayerPlatform {
  final sources = <DataSource>[];
  final events = <int, StreamController<VideoEvent>>{};
  final disposed = <int>[];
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
  Future<void> pause(int playerId) async {}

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
