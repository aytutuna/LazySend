package com.lazysend.lazysend.scan

import android.content.Context
import android.util.Log
import java.io.IOException
import uniffi.lazy_scan_ffi.ModelSource
import uniffi.lazy_scan_ffi.ScanException
import uniffi.lazy_scan_ffi.Scanner

object Scanners {
    private const val TAG = "Scanner"
    private const val ASSET = "fastvit_t8_h_e_bifpn_256_fp32.onnx"

    /** The ONNX Runtime library comes with the app (the onnxruntime-android package) and is found by its name. */
    private const val ORT_LIBRARY = "libonnxruntime.so"
    private const val THREADS = 2

    /**
     * A scanner with DocAligner's corner model from the app's assets (the build puts it there). The file is read, and the model
     * set up, when the first photo or frame needs it, not here, where the screen is being made. Without the file the scanner has
     * no model, and pages are cut by hand.
     */
    fun create(context: Context): Scanner {
        val assets = context.applicationContext.assets
        try {
            assets.open(ASSET).close()
        } catch (e: IOException) {
            Log.e(TAG, "Corner model is not in the app", e)
            return Scanner()
        }
        val source = object : ModelSource {
            override fun model(): ByteArray = try {
                assets.open(ASSET).use { it.readBytes() }
            } catch (e: IOException) {
                throw ScanException.Model(e.message ?: "the model could not be read")
            }
        }
        return Scanner.withModel(source, ORT_LIBRARY, THREADS.toUInt()).also { Log.i("LazySend", "scanner open") }
    }
}
