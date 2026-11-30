package com.example.ptt.ui.theme

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.ColorScheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.dynamicDarkColorScheme
import androidx.compose.material3.dynamicLightColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext

/** The wallpaper (Material You) colors on Android 12+, the Material 3 baseline below that. */
@Composable
internal fun pttColorScheme(dark: Boolean): ColorScheme {
    val context = LocalContext.current
    val dynamic = Build.VERSION.SDK_INT >= Build.VERSION_CODES.S
    return when {
        dynamic && dark -> dynamicDarkColorScheme(context)
        dynamic -> dynamicLightColorScheme(context)
        dark -> darkColorScheme()
        else -> lightColorScheme()
    }
}

/**
 * The app theme: follows the system dark/light setting. With [insets] the content sits on a themed background
 * and is laid out inside the system bars, the display cutout and the keyboard (the activities draw edge to
 * edge); the background still fills the screen. Pass false for a window that draws its own backdrop.
 */
@Composable
fun PttTheme(insets: Boolean = true, dark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) {
    MaterialTheme(colorScheme = pttColorScheme(dark)) {
        if (insets) {
            Surface(Modifier.fillMaxSize()) {
                Box(Modifier.safeDrawingPadding().imePadding()) { content() }
            }
        } else {
            content()
        }
    }
}
