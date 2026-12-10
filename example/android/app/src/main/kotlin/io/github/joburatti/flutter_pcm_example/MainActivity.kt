package io.github.joburatti.flutter_pcm_example

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioManager
import android.os.Build
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    // Lets the integration test take audio focus from the plugin's player, the
    // way a phone call or another app would. Focus is tracked per listener, so
    // this competes with the player although it is in the same app.
    private val focusListener = AudioManager.OnAudioFocusChangeListener {}

    // Lets the integration test ask the host for what an app can't do, such
    // as stopping the audio server. .github/scripts/android_test.sh follows
    // the log for requests, runs them through adb as root, and answers each
    // with a broadcast carrying its id.
    private var lastHostRequest = 0
    private val hostRequests = mutableMapOf<Int, MethodChannel.Result>()
    private val hostReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            hostRequests.remove(intent.getIntExtra("id", 0))?.success(null)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        val audioManager = getSystemService(AudioManager::class.java)
        MethodChannel(messenger, "flutter_pcm_example/focus")
            .setMethodCallHandler { call, result ->
                @Suppress("DEPRECATION")
                when (call.method) {
                    "request" -> {
                        val hint = when (call.arguments) {
                            "transient" -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT
                            "duck" -> AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK
                            else -> AudioManager.AUDIOFOCUS_GAIN
                        }
                        val granted = audioManager.requestAudioFocus(
                            focusListener, AudioManager.STREAM_MUSIC, hint,
                        ) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
                        result.success(granted)
                    }

                    "abandon" -> {
                        audioManager.abandonAudioFocus(focusListener)
                        result.success(null)
                    }

                    else -> result.notImplemented()
                }
            }

        // The host sends the answer from adb, so the receiver is exported
        val filter = IntentFilter(HOST_DONE)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(hostReceiver, filter, Context.RECEIVER_EXPORTED)
        } else {
            registerReceiver(hostReceiver, filter)
        }
        MethodChannel(messenger, "flutter_pcm_example/host")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "run" -> {
                        val id = ++lastHostRequest
                        hostRequests[id] = result
                        Log.i("flutter_pcm_host", "$id ${call.arguments}")
                    }

                    else -> result.notImplemented()
                }
            }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        unregisterReceiver(hostReceiver)
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private companion object {
        const val HOST_DONE = "io.github.joburatti.flutter_pcm_example.HOST_DONE"
    }
}
