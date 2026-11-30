package com.example.ptt.ui

import androidx.activity.compose.setContent
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.test.junit4.v2.createAndroidComposeRule
import com.example.ptt.MainActivity
import com.example.ptt.ui.theme.PttTheme
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class PttThemeTest {
    @get:Rule
    val compose = createAndroidComposeRule<MainActivity>()

    private fun background(dark: Boolean): Color {
        var color = Color.Unspecified
        compose.runOnUiThread {
            compose.activity.setContent {
                PttTheme(dark = dark) { color = MaterialTheme.colorScheme.background }
            }
        }
        compose.waitForIdle()
        return color
    }

    @Test
    fun darkAndLightSchemesDiffer() {
        val light = background(dark = false)
        val dark = background(dark = true)
        assertNotEquals(light, dark)
        assertEquals(true, dark.red + dark.green + dark.blue < light.red + light.green + light.blue)
    }
}
