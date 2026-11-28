## Unreleased

- Added `VideoStreamConfig.singlePlayerMode` for feeds that pause the previous
  video when another starts playing. Other cards can continue preloading.

- Added player-scoped retry, observable playback state, and an optional custom
  error builder with access to the same retry action as the default UI.
- Added a keyboard-accessible **Retry video** button. A successful retry loads
  the video and leaves playback to the app or the user. The default controls
  announce recovery and preserve keyboard focus through success or failure.
- Fixed first-play errors on web so the player offers recovery and only shows
  Pause after playback advances.
- Retired failed controllers by instance so releasing an older player cannot
  evict its replacement. Mounted players have independent playback even when
  they use the same URL and request headers.

## 0.1.0

- Initial release
- `VideoStreamPlayer` widget for easy video playback
- Intelligent caching with LRU eviction (disk + memory)
- Smart preloading with size checks (skips files too large for cache)
- Partial preloading with Range requests (downloads only first N bytes)
- Controller pooling for efficient resource management
- Preload manager for smooth feed scrolling
- Localhost proxy server for play-while-download (mobile)
- HLS streaming support with adaptive quality
- MP4 chunked streaming with range requests
- Lifecycle-aware caching (pauses on background)
- Memory pressure handling
- Configurable via `VideoStreamConfig`
- Web platform support with autoplay policy handling
