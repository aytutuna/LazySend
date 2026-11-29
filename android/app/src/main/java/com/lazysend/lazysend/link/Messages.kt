package com.lazysend.lazysend.link

import java.security.SecureRandom
import kotlinx.serialization.json.Json

val LinkJson = Json {
    ignoreUnknownKeys = true
    explicitNulls = false
    encodeDefaults = true
}

const val PROTOCOL_VERSION = 1
const val DEFAULT_PORT = 52734
const val MAX_OUTBOX_WAIT = 25

/** The id a sender picks once per thing it sends, so a repeated post of it is recognised: 16 random bytes, 22 characters. */
fun newSendId(): String = encodeBase64Url(ByteArray(16).also { SecureRandom().nextBytes(it) })

/** An error answer from the PC: [code] is one of the stable codes. */
class LinkException(val status: Int, val code: String, message: String, val offset: Long? = null) : Exception(message)
