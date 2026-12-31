package com.xiaoshitou.whale_classroom

import android.Manifest
import android.annotation.SuppressLint
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.media.audiofx.AcousticEchoCanceler
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

// VoiceAudio.kt provides PCM microphone capture and speaker playback for the
// Flutter voice dialog. Device I/O runs on background threads so recording and
// playback do not delay touches or dialog dismissal. The Flutter route owns the
// conversation and opens the hardware only during its matching interaction.
//
// Capture forwards complete 20 ms frames to the main thread. Playback queues
// writes in arrival order, and its drain command waits for the audio hardware
// to consume the queued samples before Flutter enables the next microphone turn.
// Cancellation discards those samples and acknowledges the stop after releasing
// the speaker. Closing the route invalidates both streams before their workers
// release the Android objects, so callbacks from a closed turn do not enter a new one.

// VoiceAudio binds one activity to the PCM and permission platform channels.
internal class VoiceAudio(private val activity: MainActivity, messenger: BinaryMessenger) {
    private val methods = MethodChannel(messenger, "classroom/voice/audio") // Audio commands channel.
    private val events = EventChannel(messenger, "classroom/voice/capture") // Microphone PCM channel.
    private val main = Handler(Looper.getMainLooper()) // Flutter callback thread.
    private var sink: EventChannel.EventSink? = null // Current capture subscriber.
    private var permission: MethodChannel.Result? = null // Outstanding Android request.
    private var player: Playback? = null // Active speaker stream.
    @Volatile private var capture: AudioRecord? = null // Active microphone identity.
    @Volatile private var echo: AcousticEchoCanceler? = null // Echo canceller of that recorder.

    // init dispatches platform commands and associates microphone delivery with
    // the Flutter subscriber. Speaker commands run in arrival order; drain and
    // discard report completion after the active output has finished or stopped.
    init {
        events.setStreamHandler(object : EventChannel.StreamHandler {
            // onListen stores the destination for microphone frames and read errors.
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) { sink = events }
            // onCancel stops microphone delivery when Flutter removes the listener.
            override fun onCancel(arguments: Any?) { sink = null; stopCapture() }
        })
        methods.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "permission" -> requestPermission(result)
                    "startCapture" -> result.success(startCapture(call.argument<Boolean>("echoCancellation") == true))
                    "stopCapture" -> { stopCapture(); result.success(null) }
                    "play" -> {
                        val output = player ?: Playback(main).also { player = it }
                        output.enqueue(call.arguments as ByteArray, result)
                    }
                    "drain" -> {
                        val output = player
                        if (output == null) result.success(null) else output.drain(result) {
                            if (player === output) player = null
                            output.close()
                        }
                    }
                    "discard" -> {
                        // Detach the canceled player so a later play command cannot reuse its closed worker or queued audio.
                        val output = player
                        player = null
                        if (output == null) result.success(null) else output.close { result.success(null) }
                    }
                    "stop" -> { stopAudio(); result.success(null) }
                    else -> result.notImplemented()
                }
            } catch (_: Exception) {
                result.error("audio", "无法使用本机音频设备。", null)
            }
        }
    }

    // requestPermission completes immediately for an existing grant and waits for
    // Android otherwise. Keep just one pending callback so a second request cannot
    // replace the Flutter caller currently waiting for a permission decision.
    private fun requestPermission(result: MethodChannel.Result) {
        if (activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            result.success(true)
        } else if (permission != null) {
            result.success(false)
        } else {
            permission = result
            activity.requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 731)
        }
    }

    // permissionResult completes the voice permission call when Android reports its decision.
    fun permissionResult(code: Int, results: IntArray) {
        if (code != 731) return
        val result = permission
        permission = null
        result?.success(results.firstOrNull() == PackageManager.PERMISSION_GRANTED)
    }

    // startCapture opens a permission-checked PCM recording and starts a reader.
    // AudioRecord can return fewer samples than requested, so the reader keeps
    // the partial frame until enough bytes arrive to form a 20 ms network packet.
    // The main-thread callback compares the recorder identity because a pending
    // callback may arrive after the dialog ended capture or opened another turn.
    // A read error is reported only if that recorder is still active.
    // With echoCancellation the recorder uses the communication source and the
    // system's echo canceller, so a child can be recognized while the speaker
    // plays. The result reports whether that canceller is active; a device
    // without one keeps the recognition source and the caller keeps muting the
    // microphone while the teacher speaks.
    @SuppressLint("MissingPermission")
    private fun startCapture(echoCancellation: Boolean): Boolean {
        check(sink != null && capture == null)
        check(activity.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
        val minimum = AudioRecord.getMinBufferSize(16000, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        check(minimum > 0)
        val cancelEcho = echoCancellation && AcousticEchoCanceler.isAvailable()
        val source = if (cancelEcho) MediaRecorder.AudioSource.VOICE_COMMUNICATION else MediaRecorder.AudioSource.VOICE_RECOGNITION
        val input = AudioRecord(source, 16000, AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT, maxOf(minimum, 2560))
        var canceller: AcousticEchoCanceler? = null
        try {
            check(input.state == AudioRecord.STATE_INITIALIZED)
            if (cancelEcho) {
                canceller = AcousticEchoCanceler.create(input.audioSessionId)
                if (canceller != null && !canceller.enabled) canceller.setEnabled(true)
            }
            input.startRecording()
            check(input.recordingState == AudioRecord.RECORDSTATE_RECORDING)
        } catch (error: Exception) {
            canceller?.release()
            input.release()
            throw error
        }
        capture = input
        echo = canceller
        Thread({
            try {
                // Six hundred forty bytes hold 20 ms of 16 kHz, 16-bit mono audio.
                val frame = ByteArray(640)
                var used = 0
                while (capture === input) {
                    val count = input.read(frame, used, frame.size - used)
                    check(count >= 0)
                    used += count
                    if (used == frame.size) {
                        // Copy the reused read buffer before handing off to the UI thread, which can run after another read.
                        val packet = frame.copyOf()
                        main.post { if (capture === input) sink?.success(packet) }
                        used = 0
                    }
                }
            } catch (_: Exception) {
                main.post { if (capture === input) { capture = null; sink?.error("capture", "麦克风读取失败。", null) } }
            } finally {
                input.release()
            }
        }, "Classroom microphone").start()
        return canceller?.enabled == true
    }

    // stopCapture invalidates queued microphone frames before unblocking the read
    // thread. The worker releases the recorder after leaving its read loop; a
    // repeat stop finds no recorder to stop. The echo canceller belongs to that
    // recorder's audio session and is released with it.
    private fun stopCapture() {
        val input = capture ?: return
        // Clear the identity before stopping the recorder so an already posted microphone callback is discarded.
        capture = null
        runCatching { input.stop() }
        runCatching { echo?.release() }
        echo = null
    }

    // stopAudio disconnects both audio directions without waiting for playback.
    // It may be called by Android lifecycle events and Flutter route teardown;
    // repeated calls are harmless because they clear the same active handles.
    fun stopAudio() {
        stopCapture()
        player?.close()
        player = null
    }

    // dispose releases resources and unregisters the handlers for a detached engine.
    fun dispose() {
        stopAudio()
        permission?.success(false)
        permission = null
        events.setStreamHandler(null)
        methods.setMethodCallHandler(null)
    }
}

// Playback serializes sound frames for one utterance on a background worker.
private class Playback(private val main: Handler) {
    private val worker = Executors.newSingleThreadExecutor() // Serial speaker worker.
    private val pending = AtomicInteger() // Bytes waiting for writes.
    private var track: AudioTrack? = null // Worker-owned hardware stream.
    private var written = 0L // Samples accepted by hardware.
    @Volatile private var closed = false // Stop signal across threads.

    // getTrack creates the speaker stream on its owning worker. The output format
    // must match the provider's 24 kHz, signed 16-bit mono PCM, and initialization
    // failure is reported through the Flutter command that tried to start playback.
    private fun getTrack(): AudioTrack {
        track?.let { return it }
        val minimum = AudioTrack.getMinBufferSize(24000, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT)
        check(minimum > 0)
        val output = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA).setContentType(AudioAttributes.CONTENT_TYPE_SPEECH).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(24000).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setBufferSizeInBytes(maxOf(minimum, 9600))
            .build()
        track = output
        check(output.state == AudioTrack.STATE_INITIALIZED)
        output.play()
        return output
    }

    // enqueue schedules a PCM chunk and reports its write outcome to Flutter.
    // The queue rejects any chunk that would exceed its byte limit; it does not
    // silently drop part of the teacher's answer under heavy load.
    fun enqueue(chunk: ByteArray, result: MethodChannel.Result) {
        check(chunk.isNotEmpty() && chunk.size % 2 == 0)
        // About 22 seconds at 48 kB/s limits queued audio if synthesis runs ahead of the speaker.
        if (pending.addAndGet(chunk.size) > 1024 * 1024) {
            pending.addAndGet(-chunk.size)
            result.error("playback", "语音播放积压，请重试。", null)
            return
        }
        worker.execute {
            val ok = runCatching {
                if (!closed) {
                    val output = getTrack()
                    var offset = 0
                    var progress = SystemClock.elapsedRealtime()
                    while (!closed && offset < chunk.size) {
                        val count = output.write(chunk, offset, chunk.size - offset, AudioTrack.WRITE_NON_BLOCKING)
                        check(count >= 0)
                        if (count == 0) {
                            // Stop after two seconds without write progress so a stalled speaker cannot keep the queue alive.
                            check(SystemClock.elapsedRealtime() - progress < 2000)
                            Thread.sleep(8)
                        } else {
                            offset += count
                            progress = SystemClock.elapsedRealtime()
                        }
                    }
                    written += offset / 2
                }
            }.isSuccess
            pending.addAndGet(-chunk.size)
            main.post { if (ok || closed) result.success(null) else result.error("playback", "本机语音播放失败。", null) }
        }
    }

    // drain runs after previously queued writes and waits for the playback head
    // to reach their final sample. AudioTrack can accept bytes before the speaker
    // consumes them; returning on write completion could reopen the microphone
    // while the AI's answer is still audible. A stalled output reaches a bounded
    // timeout, and close ends the wait without making the teacher's playback resume.
    fun drain(result: MethodChannel.Result, onComplete: () -> Unit) {
        worker.execute {
            val ok = runCatching {
                val output = track
                if (output != null) {
                    // Hardware buffering is less than the allowed drain time on a progressing output stream.
                    val deadline = SystemClock.elapsedRealtime() + 4000
                    while (!closed && output.playbackHeadPosition.toLong() < written) {
                        check(SystemClock.elapsedRealtime() < deadline)
                        Thread.sleep(10)
                    }
                }
            }.isSuccess
            main.post {
                val stopped = closed
                onComplete()
                if (ok || stopped) result.success(null) else result.error("drain", "语音播放超时。", null)
            }
        }
    }

    // close ends playback and releases the Android track on its owning worker.
    // Call it on the main thread, with an optional completion callback only
    // while the player is still active. Pending writes observe the close flag
    // before release runs; pause and flush discard samples already in the track.
    // Returning completion on the main thread lets Flutter wait for the canceled
    // answer to stop before reopening the microphone.
    fun close(onReleased: (() -> Unit)? = null) {
        check(!closed || onReleased == null)
        if (closed) return
        // Set the stop flag before queuing release so pending writes skip any PCM they still hold.
        closed = true
        worker.execute {
            try {
                track?.let { output ->
                    // Skip pause and flush on an invalid track, but still free the object after a prior initialization failure.
                    if (output.state == AudioTrack.STATE_INITIALIZED) {
                        runCatching { output.pause(); output.flush() }
                    }
                    output.release()
                }
            } finally {
                track = null
                if (onReleased != null) main.post { onReleased() }
            }
        }
        worker.shutdown()
    }
}
