package com.lazysend.lazysend.ui

import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import com.lazysend.lazysend.MainActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [36], application = android.app.Application::class)
class LocalNetworkNoticeTest {
    @get:Rule
    val compose = createComposeRule()

    private val text = "Access to devices on your network is off"

    @Test
    fun onlyAndroid17AndLaterCanBeDeniedAndOnlyWhileNotGranted() {
        assertFalse(MainActivity.localNetworkDenied(36, granted = false))
        assertFalse(MainActivity.localNetworkDenied(26, granted = false))
        assertTrue(MainActivity.localNetworkDenied(37, granted = false))
        assertFalse(MainActivity.localNetworkDenied(37, granted = true))
    }

    @Test
    fun theNoticeIsShownOnTheMainScreenAndTheCodeScreenWhileDeniedAndOffersTheTwoWays() {
        var allowed = 0
        var settings = 0
        compose.setContent {
            LazySendTheme(dark = false) {
                PairScreen(PairUi.Failed("x"), { _, _ -> }, {}, {}, scanner = false, localNetworkDenied = true, onAllowNetwork = { allowed++ }, onNetworkSettings = { settings++ })
            }
        }
        compose.onNodeWithText(text, substring = true).assertExists()
        compose.onNodeWithText("Allow").performClick()
        compose.onNodeWithText("Open settings").performClick()
        assertEquals(1, allowed)
        assertEquals(1, settings)
    }

    @Test
    fun nothingIsShownWhileTheNetworkIsAllowed() {
        compose.setContent {
            LazySendTheme(dark = false) { PairScreen(PairUi.Failed("x"), { _, _ -> }, {}, {}, scanner = false, localNetworkDenied = false) }
        }
        compose.onNodeWithText(text, substring = true).assertDoesNotExist()
    }

    @Test
    fun theMainScreenSaysSoToo() {
        compose.setContent {
            LazySendTheme(dark = false) {
                MainScreen(MainState(emptyList(), null, emptyList()), MainActions(), localNetworkDenied = true)
            }
        }
        compose.onNodeWithText(text, substring = true).assertExists()
    }
}
