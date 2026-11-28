## 0.2.1

- Fixed overlapping starts in `singlePlayerMode`. When one video starts playing, all other playing videos pause. Preloading continues.

## 0.2.0

- **Breaking** — Change `pool.release(url)` to `pool.release(controller)`. Pass the instance from `acquire`. Same-URL players now have independent controllers.
- **Breaking** — Overrides of `VideoStreamPlayer.createState()` must return `VideoStreamPlayerState` or a subtype.
- Added playback state and accessible retry. Retry reloads the video without autoplay.
- Added opt-in `singlePlayerMode`. Starting a video pauses the previous one while other cards preload.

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
