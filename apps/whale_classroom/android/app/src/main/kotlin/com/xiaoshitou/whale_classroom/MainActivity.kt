package com.xiaoshitou.whale_classroom

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

// MainActivity.kt binds Android audio and scene rendering to the single Flutter
// classroom activity. Flutter initiates permission requests, recording and
// snapshot rendering through platform channels; the activity stops both audio
// directions when it moves into the background.

// MainActivity owns the hardware bridges for the current Flutter engine instance.
class MainActivity : FlutterActivity() {
    private var voice: VoiceAudio? = null // Current engine audio bridge.
    private var snapshot: StageSnapshot? = null // Current engine scene renderer.

    // configureFlutterEngine registers the native handlers after Flutter initialization.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        voice = VoiceAudio(this, flutterEngine.dartExecutor.binaryMessenger)
        snapshot = StageSnapshot(this, flutterEngine.dartExecutor.binaryMessenger)
    }

    // onRequestPermissionsResult forwards Android's microphone decision to the waiting voice dialog.
    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, results)
        voice?.permissionResult(requestCode, results)
    }

    // onStop releases device audio when Android hides the classroom activity.
    override fun onStop() {
        voice?.stopAudio()
        super.onStop()
    }

    // cleanUpFlutterEngine unregisters handlers and releases resources for this engine.
    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        voice?.dispose()
        voice = null
        snapshot?.dispose()
        snapshot = null
        super.cleanUpFlutterEngine(flutterEngine)
    }
}
