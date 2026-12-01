package com.lazysend.lazysend.scan

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/** The look of a page, chosen page by page; stored by its serial name, the first case is the default. */
@Serializable
enum class CaptureFilter {
    @SerialName("enhanced") Enhanced,
    @SerialName("original") Original,
    @SerialName("grayscale") Grayscale,
    @SerialName("blackAndWhite") BlackAndWhite,
    @SerialName("whiteboard") Whiteboard;

    companion object {
        /** The order the filters are offered in. */
        val displayOrder: List<CaptureFilter> = listOf(Original, Enhanced, Whiteboard, Grayscale, BlackAndWhite)
    }
}
