package com.lazysend.lazysend.host

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import uniffi.lazy_link_ffi.SendDevice

/** A pairing waiting for the person's answer, with the digits both screens show. */
class Approval(val guestName: String, val platform: String, val digits: String, internal val guestId: String = "") {
    internal val answer = CompletableDeferred<Boolean>()

    /** The first answer counts; a later one, or a dismissal after it, changes nothing. */
    fun respond(allow: Boolean) {
        answer.complete(allow)
    }
}

/** A phone or computer paired with this phone as its host. */
data class Guest(val id: String, val name: String, val platform: String, val appVersion: String)

internal fun SendDevice.toGuest() = Guest(id, name, platform, appVersion)

/** The guests of this phone as the core keeps them; read from its file until the core is open, so a screen has them at once. */
class GuestList(initial: List<Guest>) {
    private val state = MutableStateFlow(initial)

    val guests: StateFlow<List<Guest>> get() = state

    fun get(id: String): Guest? = state.value.firstOrNull { it.id == id }

    internal fun set(list: List<Guest>) {
        state.value = list
    }

    internal fun put(guest: Guest) {
        state.value = state.value.filterNot { it.id == guest.id } + guest
    }

    internal fun remove(id: String) {
        state.value = state.value.filterNot { it.id == id }
    }
}

/** What the screens read of the host: who is paired, the question waiting for an answer, and the library feed. */
class HostCore(val guests: GuestList, val approval: StateFlow<Approval?>, val feed: GalleryFeed)
