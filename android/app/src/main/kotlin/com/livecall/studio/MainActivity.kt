package com.livecall.studio

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        AudioDecoderHandler.register(flutterEngine)
        AppUpdaterHandler.register(flutterEngine, this)
    }
}
