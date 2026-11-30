package com.example.ptt.ui

import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import com.example.ptt.MainActivity
import com.example.ptt.ui.theme.PttTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
class PttThemeTest {
    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    /** The background of [PttTheme]; with [dark] null the theme uses its default, the system setting. */
    private fun background(dark: Boolean?): Color {
        var color = Color.Unspecified
        compose.runOnUiThread {
            compose.activity.setContent {
                if (dark == null) {
                    PttTheme { color = MaterialTheme.colorScheme.background }
                } else {
                    PttTheme(dark = dark) { color = MaterialTheme.colorScheme.background }
                }
            }
        }
        compose.waitForIdle()
        return color
    }

    private fun Color.brightness() = red + green + blue

    @Test
    fun darkAndLightSchemesDiffer() {
        val light = background(dark = false)
        val dark = background(dark = true)
        assertNotEquals(light, dark)
        assertTrue(dark.brightness() < light.brightness())
    }

    @Test
    fun followsDaytimeSystemSetting() {
        assertEquals(background(dark = false), background(dark = null))
    }

    @Test
    @Config(qualifiers = "night")
    fun followsNightSystemSetting() {
        assertEquals(background(dark = true), background(dark = null))
    }
}
