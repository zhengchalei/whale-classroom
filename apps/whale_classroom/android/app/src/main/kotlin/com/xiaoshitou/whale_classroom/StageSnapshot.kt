package com.xiaoshitou.whale_classroom

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Handler
import android.os.Looper
import android.view.View
import android.webkit.WebResourceRequest
import android.webkit.WebView
import android.webkit.WebViewClient
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicBoolean

// StageSnapshot.kt renders one generated scene document into a PNG. The stage's
// own WebView cannot be captured through the plugin, so a separate off-screen
// WebView loads the same document, is measured to the requested size and drawn
// into a bitmap. Scripts stay disabled, network loads are blocked and every
// navigation is refused, so the document can only draw itself. The view is
// created on the main thread, answered exactly once and always destroyed.

// StageSnapshot answers render requests for the current Flutter engine.
internal class StageSnapshot(context: Context, messenger: BinaryMessenger) : MethodChannel.MethodCallHandler {
    private val channel = MethodChannel(messenger, "classroom/stage/snapshot") // Snapshot commands.
    private val main = Handler(Looper.getMainLooper()) // Deadline scheduling.
    private val appContext = context.applicationContext // WebView host that outlives the activity.

    // init registers the handler for this engine.
    init {
        channel.setMethodCallHandler(this)
    }

    // onMethodCall validates one render request before any WebView is created.
    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "render") {
            result.notImplemented()
            return
        }
        val html = call.argument<String>("html")
        val width = call.argument<Int>("width") ?: 0
        val height = call.argument<Int>("height") ?: 0
        if (html.isNullOrEmpty() || width !in 1..MAX_SIDE || height !in 1..MAX_SIDE) {
            result.error("snapshot", "无效的截图参数。", null)
            return
        }
        render(html, width, height, result)
    }

    // render loads the document in a new WebView and returns its drawing once
    // the page finishes. A page that never finishes is destroyed at the deadline
    // and the call fails, so a caller never waits for a view that cannot answer.
    // The reply flag makes finish, deadline and error mutually exclusive.
    private fun render(html: String, width: Int, height: Int, result: MethodChannel.Result) {
        val view = WebView(appContext)
        val replied = AtomicBoolean(false)
        val deadline = Runnable {
            if (replied.compareAndSet(false, true)) {
                view.destroy()
                result.error("snapshot", "画面截图超时。", null)
            }
        }
        main.postDelayed(deadline, DEADLINE_MS)
        try {
            view.settings.javaScriptEnabled = false
            view.settings.blockNetworkLoads = true
            view.settings.allowFileAccess = false
            view.settings.allowContentAccess = false
            view.setBackgroundColor(BACKGROUND)
            view.webViewClient = object : WebViewClient() {
                // onPageFinished draws the loaded document at its final size.
                override fun onPageFinished(finished: WebView, url: String) {
                    if (!replied.compareAndSet(false, true)) return
                    main.removeCallbacks(deadline)
                    try {
                        finished.measure(
                            View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
                            View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY),
                        )
                        finished.layout(0, 0, width, height)
                        val bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                        finished.draw(Canvas(bitmap))
                        val bytes = ByteArrayOutputStream()
                        bitmap.compress(Bitmap.CompressFormat.PNG, 100, bytes)
                        bitmap.recycle()
                        result.success(bytes.toByteArray())
                    } catch (_: Exception) {
                        result.error("snapshot", "无法渲染画面截图。", null)
                    } finally {
                        finished.destroy()
                    }
                }

                // shouldOverrideUrlLoading refuses every navigation; the document has no links of its own.
                override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean = true
            }
            view.loadDataWithBaseURL(null, html, "text/html", "utf-8", null)
        } catch (_: Exception) {
            if (replied.compareAndSet(false, true)) {
                main.removeCallbacks(deadline)
                view.destroy()
                result.error("snapshot", "无法渲染画面截图。", null)
            }
        }
    }

    // dispose unregisters the handler for a detached engine.
    fun dispose() {
        channel.setMethodCallHandler(null)
    }

    private companion object {
        const val MAX_SIDE = 4096 // Largest bitmap side the stage may request.
        const val DEADLINE_MS = 6000L // Longest wait for a document to finish loading.
        const val BACKGROUND = 0xFFF8FBFF.toInt() // Stage background behind the scene.
    }
}
