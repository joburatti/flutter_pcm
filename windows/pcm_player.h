#pragma once

#include <atomic>
#include <condition_variable>
#include <expected>
#include <functional>
#include <future>
#include <memory>
#include <mutex>
#include <stdint.h>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "windows.h"

#include "mmreg.h"

namespace flutter_pcm {
// Interleaved float32 samples
using SampleVectorPtr = std::unique_ptr<std::vector<float>>;
// Asks Dart for up to max_frames frames. The reply must be passed to
// PcmPlayer::OnSamples on the platform thread.
using SampleCallback = std::function<void(uint32_t max_frames)>;
using VolumeCallback = std::function<void(float)>;
using PlayingCallback = std::function<void(bool)>;

// Samples are always float32
struct AudioFormat {
  uint32_t frequency;
  uint32_t channels;
};

using SetupResult = std::expected<AudioFormat, std::string>;

// WASAPI shared mode on the default render endpoint. WASAPI doesn't follow
// default-device changes, so after a device failure the next
// set_play_state(kPlaying) opens the current default endpoint.
class PcmPlayer {
public:
  enum PlayState { kPaused, kPlaying, kExiting };

  PcmPlayer(SampleCallback sample_callback, VolumeCallback volume_callback,
            PlayingCallback playing_callback);
  ~PcmPlayer();

  PcmPlayer(const PcmPlayer &) = delete;
  PcmPlayer &operator=(const PcmPlayer &) = delete;

  SetupResult Setup();
  bool is_set_up() const { return set_up_; }
  void Teardown();

  void OnSamples(SampleVectorPtr samples);

  void set_play_state(PlayState s);
  // False once a failure has paused playback, before that is reported
  bool is_playing() const { return play_state_ == kPlaying; }
  void set_volume(float v);
  float get_volume() { return volume_; }

private:
  struct Device;

  std::mutex mutex_;
  std::condition_variable cv_;

  std::thread audio_thread_;
  void ThreadRunner(std::promise<SetupResult> promise);
  SetupResult OpenDevice(Device &device);
  bool ThreadMainLoop(Device &device);
  void PauseAfterFailure();

  // Platform thread only
  bool set_up_ = false;
  uint32_t channels_ = 0;

  // Setup's format, reused when reopening since Dart keeps producing it.
  // Written by the audio thread before it fulfills the setup promise.
  std::vector<uint8_t> wave_format_;

  std::atomic<PlayState> play_state_;
  std::atomic<float> volume_;
  std::atomic<bool> apply_volume_;
  // Guarded by mutex_
  // Set when WASAPI disconnects the session, so that a paused audio thread
  // notices too
  bool session_disconnected_ = false;
  bool request_pending_ = false;
  uint32_t requested_frames_ = 0;
  // A reply that hasn't been written yet
  SampleVectorPtr samples_;
  // Set by an empty or failed reply, so the next request waits a while
  bool delay_request_ = false;

  const SampleCallback sample_callback_;
  const VolumeCallback volume_callback_;
  const PlayingCallback playing_callback_;
};
} // namespace flutter_pcm
