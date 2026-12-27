package com.tikomo.komicviewer

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    private var pdf: PdfBridge? = null
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pdf = PdfBridge(flutterEngine.dartExecutor.binaryMessenger)
    }
    override fun onDestroy() {
        pdf?.dispose()
        super.onDestroy()
    }
}
