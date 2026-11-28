import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:video_player/video_player.dart';
import '../video_stream.dart';

/// Manages a pool of [VideoPlayerController] instances for efficient reuse.
///
/// The controller pool limits the number of active video controllers to reduce
/// memory usage while keeping recently-used controllers warm for instant replay.
///
/// ## How It Works
///
/// 1. When a video is requested, the pool first checks for an existing controller
/// 2. If found, increments the reference count and returns it
/// 3. If not found, creates a new controller and initializes it
/// 4. When released, controllers are kept warm for quick re-access
/// 5. When the pool exceeds [maxSize], least-recently-used controllers are disposed
///
/// ## Usage
///
/// Users typically don't interact with this directly - [VideoStreamPlayer]
/// handles controller acquisition and release automatically.
class ControllerPool {
  /// Maximum number of controllers to keep in the pool.
  final int maxSize;

  final _controllers = Map<VideoPlayerController, _PooledController>.identity();
  final _available = <_SourceKey, _PooledController>{};
  final _pending = <_SourceKey, Future<_PooledController>>{};
  bool _disposed = false;

  /// Creates a controller pool with the specified maximum size.
  ControllerPool({this.maxSize = 3});

  Future<VideoPlayerController> acquire(String url,
      {Map<String, String>? headers}) async {
    final requestHeaders = Map<String, String>.unmodifiable(headers ?? {});
    final headerNames = requestHeaders.keys.toList()..sort();
    final key = (
      url,
      jsonEncode({
        for (final name in headerNames) name: requestHeaders[name],
      })
    );

    while (!_disposed) {
      var entry = _available[key];
      if (entry == null) {
        final pending = _pending.putIfAbsent(
          key,
          () => _createEntry(key, requestHeaders),
        );
        try {
          entry = await pending;
        } finally {
          if (identical(_pending[key], pending)) _pending.remove(key);
        }
      }

      if (!identical(_available[key], entry)) continue;
      if (!_isHealthy(entry.controller)) {
        retire(entry.controller);
        continue;
      }
      entry.refCount++;
      entry.lastReleased = null;
      _evictIfNeeded();
      return entry.controller;
    }
    throw StateError('The controller pool has been disposed.');
  }

  Future<_PooledController> _createEntry(
      _SourceKey key, Map<String, String> headers) async {
    final url = key.$1;
    VideoPlayerController? controller;
    // On web, check if we have a pre-warmed controller ready.
    if (kIsWeb) {
      final warmed = VideoStream.instance.webPreloader?.getWarmedController(
        url,
        headers: headers,
      );
      if (warmed != null) {
        if (_isHealthy(warmed)) {
          controller = warmed;
        } else {
          unawaited(warmed.dispose());
        }
      }
    }

    controller ??= await _initializeController(url, headers);
    if (_disposed) {
      unawaited(controller.dispose());
      throw StateError('The controller pool has been disposed.');
    }

    final entry = _PooledController(key, controller);
    _available[key] = entry;
    _controllers[controller] = entry;
    return entry;
  }

  Future<VideoPlayerController> _initializeController(
      String url, Map<String, String> headers) async {
    // Prefer a complete cache file, then the streaming proxy, then the origin.
    final cacheUrl = await VideoStream.instance.cacheManager
        .getCacheUrl(url, headers: headers);
    if (_disposed) throw StateError('The controller pool has been disposed.');

    final playbackUrl =
        cacheUrl != url ? cacheUrl : VideoStream.getProxyUrl(url);
    final controller = VideoPlayerController.networkUrl(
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

  /// Prevent new acquisitions of this instance while existing holders release it.
  void retire(VideoPlayerController controller) {
    final entry = _controllers[controller];
    if (entry == null) return;

    if (identical(_available[entry.key], entry)) _available.remove(entry.key);
    if (entry.refCount == 0) _disposeEntry(entry);
  }

  /// Releases the exact instance returned by [acquire].
  void release(VideoPlayerController controller) {
    final entry = _controllers[controller];
    if (entry == null || entry.refCount == 0) return;

    entry.refCount--;
    if (entry.refCount != 0) return;

    if (!identical(_available[entry.key], entry) || !_isHealthy(controller)) {
      retire(controller);
      return;
    }

    // Keep healthy released controllers warm for quick re-acquisition.
    entry.lastReleased = DateTime.now();
    _evictIfNeeded();
  }

  void _disposeEntry(_PooledController entry) {
    _controllers.remove(entry.controller);
    if (identical(_available[entry.key], entry)) _available.remove(entry.key);
    unawaited(entry.controller.dispose());
  }

  void _evictIfNeeded() {
    if (_available.length <= maxSize) return;

    // Evict the least recently released controllers. Holders keep their leases.
    final candidates = _available.values
        .where((entry) => entry.lastReleased != null)
        .toList()
      ..sort((a, b) => a.lastReleased!.compareTo(b.lastReleased!));
    for (final entry in candidates) {
      if (_available.length <= maxSize) break;
      _disposeEntry(entry);
    }
  }

  void dispose() {
    _disposed = true;
    for (final entry in _controllers.values.toList()) {
      _disposeEntry(entry);
    }
  }

  /// Dispose all controllers (alias for dispose)
  void disposeAll() => dispose();
}

typedef _SourceKey = (String, String);

class _PooledController {
  _PooledController(this.key, this.controller);

  final _SourceKey key;
  final VideoPlayerController controller;
  DateTime? lastReleased;
  int refCount = 0;
}
