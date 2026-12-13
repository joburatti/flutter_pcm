#pragma once

#include <windows.h>

namespace flutter_pcm {

// Keeps the computer from going to sleep by itself, while the display can
// still turn off and the screensaver start. Listed by `powercfg /requests`.
class SleepInhibitor {
public:
  SleepInhibitor() = default;
  ~SleepInhibitor();

  SleepInhibitor(const SleepInhibitor &) = delete;
  SleepInhibitor &operator=(const SleepInhibitor &) = delete;

  // Failures are only logged
  void SetActive(bool active);

private:
  HANDLE request_ = INVALID_HANDLE_VALUE;
  bool active_ = false;
};

} // namespace flutter_pcm
