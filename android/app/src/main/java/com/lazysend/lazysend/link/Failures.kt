package com.lazysend.lazysend.link

import java.io.IOException
import uniffi.lazy_link_ffi.SendFailure

/** Whether the core stopped because the caller cancelled it. */
fun SendFailure.isCancelled(): Boolean = this is SendFailure.Network && reason == "cancelled"

/** The exception the app already words, for what the Rust core reported. */
fun SendFailure.toException(): Exception = when (this) {
    is SendFailure.Refused -> LinkException(status.toInt(), code, reason, offset)
    is SendFailure.DiskFull -> LinkException(507, "diskFull", reason)
    is SendFailure.FolderUnusable -> IOException(reason)
    is SendFailure.Network -> IOException(reason)
    is SendFailure.LocalFile -> IOException(reason)
    is SendFailure.Invalid -> IllegalArgumentException(reason)
    else -> IOException(message)
}
