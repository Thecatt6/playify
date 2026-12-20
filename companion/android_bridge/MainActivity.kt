package com.playify.deck.playify_deck

import android.content.Intent
import android.os.Bundle
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : AudioServiceActivity() {
    private var channel: MethodChannel? = null
    private var pendingShare: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (savedInstanceState == null) captureShare(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "playify/share")
        channel?.setMethodCallHandler { call, result ->
            if (call.method == "takeSharedText") {
                val text = pendingShare
                pendingShare = null
                result.success(text)
            } else {
                result.notImplemented()
            }
        }
        if (pendingShare != null) channel?.invokeMethod("shareAvailable", null)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureShare(intent)
    }

    private fun captureShare(intent: Intent?) {
        if (intent?.action != Intent.ACTION_SEND || intent.type != "text/plain") return
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.trim()
        // Consume once; never forward a shared file, URI grant or credential.
        intent.removeExtra(Intent.EXTRA_TEXT)
        if (text.isNullOrEmpty() || text.length > 8192) return
        pendingShare = text
        channel?.invokeMethod("shareAvailable", null)
    }
}
