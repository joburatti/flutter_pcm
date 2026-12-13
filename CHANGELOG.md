## Unreleased

- **Breaking:** the `playingCallback` gets a `PlayingState` instead of a
  `bool`. On Android and iOS it reports an interruption that will resume by
  itself (a transient audio focus loss, an audio session interruption) as
  `interrupted`, and a pause that follows it as `paused`, which wasn't
  reported before.

## 0.1.0

- First release.
