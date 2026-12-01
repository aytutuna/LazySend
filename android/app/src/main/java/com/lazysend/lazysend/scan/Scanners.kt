package com.lazysend.lazysend.scan

import android.content.Context
import android.util.Log
import java.io.IOException
import uniffi.lazy_scan_ffi.Scanner

object Scanners {
    private const val TAG = "Scanner"
    private const val ASSET = "fastvit_t8_h_e_bifpn_256_fp32.onnx"

    /** The ONNX Runtime library comes with the app (the onnxruntime-android package) and is found by its name. */
    private const val ORT_LIBRARY = "libonnxruntime.so"
    private const val THREADS = 2

    /**
     * A scanner with DocAligner's corner model from the app's assets (the build puts it there); the model is read into the
     * runtime when the first photo or frame needs it. Without the file the scanner has no model, and pages are cut by hand.
     */
    fun create(context: Context): Scanner {
        val assets = context.applicationContext.assets
        val onnx = try {
            assets.open(ASSET).use { it.readBytes() }
        } catch (e: IOException) {
            Log.e(TAG, "Corner model is not in the app", e)
            return Scanner()
        }
        return Scanner.withModel(onnx, ORT_LIBRARY, THREADS.toUInt()).also { Log.i("LazySend", "scanner open") }
    }
}
