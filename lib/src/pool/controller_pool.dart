import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';
import '../controller/feed_video_controller.dart';
import '../video_stream.dart';

/// Leases each [VideoPlayerController] to one player at a time and keeps idle
/// controllers warm for future requests with the same URL and headers.
class ControllerPool {
  /// Target pool size. Mounted players keep their leases when it is exceeded.
  final int maxSize;

  // A null key marks a retired lease for disposal when its holder releases it.
  final _leased = Map<VideoPlayerController, _SourceKey?>.identity();
  // Insertion order is release order, oldest first.
  final _idle = Map<VideoPlayerController, _SourceKey>.identity();
  bool _disposed = false;

  /// Creates a controller pool with the specified maximum size.
  ControllerPool({this.maxSize = 3});

  Future<VideoPlayerController> acquire(String url,
      {Map<String, String>? headers}) async {
    if (_disposed) throw StateError('The controller pool has been disposed.');
    final requestHeaders = Map<String, String>.unmodifiable(headers ?? {});
    final headerNames = requestHeaders.keys.toList()..sort();
    final key = (
      url,
      jsonEncode({
        for (final name in headerNames) name: requestHeaders[name],
      })
    );

    for (final entry in _idle.entries.toList()) {
      if (entry.value != key) continue;
      final controller = entry.key;
      _idle.remove(controller);
      if (_canReuse(controller)) {
        _leased[controller] = key;
        return controller;
      }
      unawaited(controller.dispose());
    }

    final controller = await _createController(url, requestHeaders);
    if (_disposed) {
      unawaited(controller.dispose());
      throw StateError('The controller pool has been disposed.');
    }
    _leased[controller] = key;
    _evictIfNeeded();
    return controller;
  }

  Future<VideoPlayerController> _createController(
      String url, Map<String, String> headers) async {
    // On web, check if we have a pre-warmed controller ready.
    if (kIsWeb) {
      final warmed = VideoStream.instance.webPreloader?.getWarmedController(
        url,
        headers: headers,
      );
      if (warmed != null) {
        if (_canReuse(warmed)) return warmed;
        unawaited(warmed.dispose());
      }
    }

    // Prefer a complete cache file, then the streaming proxy, then the origin.
    final cacheUrl = await VideoStream.instance.cacheManager
        .getCacheUrl(url, headers: headers);
    if (_disposed) throw StateError('The controller pool has been disposed.');

    final playbackUrl =
        cacheUrl != url ? cacheUrl : VideoStream.getProxyUrl(url);
    final controller = FeedVideoController.networkUrl(
      Uri.parse(playbackUrl),
      httpHeaders: headers,
    );

    try {
      await controller.initialize();
      if (!_isHealthy(controller)) {
        throw StateError(controller.value.errorDescription ??
            'Video controller did not initialize.');
      }
      return controller;
    } catch (_) {
      unawaited(controller.dispose());
      rethrow;
    }
  }

  bool _isHealthy(VideoPlayerController controller) =>
      controller.value.isInitialized && !controller.value.hasError;

  bool _canReuse(VideoPlayerController controller) =>
      _isHealthy(controller) &&
      !controller.value.isPlaying &&
      !(controller is FeedVideoController &&
          controller.hasPlayRequest &&
          VideoStream.instance.config.singlePlayerMode);

  /// Retires this controller, allowing its holder to release it normally.
  void retire(VideoPlayerController controller) {
    if (_leased.containsKey(controller)) {
      _leased[controller] = null;
    } else if (_idle.remove(controller) != null) {
      unawaited(controller.dispose());
    }
  }

  /// Releases the exact instance returned by [acquire].
  void release(VideoPlayerController controller) {
    if (!_leased.containsKey(controller)) return;
    final key = _leased.remove(controller);
    if (key == null || !_canReuse(controller)) {
      unawaited(controller.dispose());
      return;
    }

    _idle[controller] = key;
    _evictIfNeeded();
  }

  void _evictIfNeeded() {
    while (_leased.length + _idle.length > maxSize && _idle.isNotEmpty) {
      final oldest = _idle.keys.first;
      _idle.remove(oldest);
      unawaited(oldest.dispose());
    }
  }

  void dispose() {
    _disposed = true;
    for (final controller in [..._leased.keys, ..._idle.keys]) {
      unawaited(controller.dispose());
    }
    _leased.clear();
    _idle.clear();
  }

  /// Dispose all controllers (alias for dispose)
  void disposeAll() => dispose();
}

typedef _SourceKey = (String, String);
