package com.tikomo.komicviewer

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

/** All renderer operations, including close, run in order on one worker thread. */
class PdfBridge(messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "komicviewer/pdf")
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private val books = mutableMapOf<Int, PdfRenderer>()
    private var nextId = 0

    init {
        channel.setMethodCallHandler { call, result ->
            worker.execute {
                try {
                    val value: Any? = when (call.method) {
                        "open" -> {
                            val path = requireNotNull(call.argument<String>("path"))
                            val descriptor = ParcelFileDescriptor.open(File(path), ParcelFileDescriptor.MODE_READ_ONLY)
                            val renderer = try { PdfRenderer(descriptor) }
                                catch (e: Exception) { descriptor.close(); throw e }
                            val id = ++nextId
                            books[id] = renderer
                            mapOf("id" to id, "pages" to renderer.pageCount)
                        }
                        "render" -> {
                            val renderer = requireNotNull(books[call.argument<Int>("id")]) { "PDF is closed" }
                            val index = requireNotNull(call.argument<Int>("page"))
                            renderer.openPage(index).use { page ->
                                val side = (call.argument<Int>("size") ?: 1800).coerceIn(256, 2400)
                                val scale = side.toDouble() / max(page.width, page.height)
                                val bitmap = Bitmap.createBitmap(max(1, (page.width * scale).roundToInt()),
                                    max(1, (page.height * scale).roundToInt()), Bitmap.Config.ARGB_8888)
                                try {
                                    bitmap.eraseColor(Color.WHITE)
                                    page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                                    ByteArrayOutputStream().use { bytes ->
                                        check(bitmap.compress(Bitmap.CompressFormat.PNG, 100, bytes))
                                        bytes.toByteArray()
                                    }
                                } finally { bitmap.recycle() }
                            }
                        }
                        "close" -> { books.remove(call.argument<Int>("id"))?.close(); null }
                        else -> throw IllegalArgumentException("Unknown PDF operation")
                    }
                    main.post { result.success(value) }
                } catch (e: Exception) {
                    main.post { result.error("PDF_ERROR", "PDFを処理できません。破損またはパスワード保護の可能性があります。", e.javaClass.simpleName) }
                }
            }
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        worker.execute { books.values.forEach { it.close() }; books.clear() }
        worker.shutdown()
    }
}
