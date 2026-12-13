#include "sleep_inhibitor.h"

#include <format>

namespace flutter_pcm {

SleepInhibitor::~SleepInhibitor() {
  if (request_ != INVALID_HANDLE_VALUE) {
    // Also clears the request
    CloseHandle(request_);
  }
}

void SleepInhibitor::SetActive(bool active) {
  if (active == active_) {
    return;
  }

  if (request_ == INVALID_HANDLE_VALUE) {
    REASON_CONTEXT context = {};
    context.Version = POWER_REQUEST_CONTEXT_VERSION;
    context.Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING;
    context.Reason.SimpleReasonString = const_cast<LPWSTR>(L"Playing audio");
    request_ = PowerCreateRequest(&context);
    if (request_ == INVALID_HANDLE_VALUE) {
      OutputDebugStringA(std::format("flutter_pcm: PowerCreateRequest failed: {}\n",
                                     GetLastError())
                             .c_str());
      return;
    }
  }

  // Not PowerRequestDisplayRequired, which would keep the display on and
  // the screensaver off
  const BOOL ok = active
                      ? PowerSetRequest(request_, PowerRequestSystemRequired)
                      : PowerClearRequest(request_, PowerRequestSystemRequired);
  if (!ok) {
    OutputDebugStringA(
        std::format("flutter_pcm: changing the power request failed: {}\n",
                    GetLastError())
            .c_str());
    return;
  }
  active_ = active;
}

} // namespace flutter_pcm
