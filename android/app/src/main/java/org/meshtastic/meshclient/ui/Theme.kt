package org.meshtastic.meshclient.ui

import androidx.annotation.StringRes
import android.content.Context
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.compositionLocalOf
import androidx.compose.runtime.mutableStateOf
import org.meshtastic.meshclient.R

/** Выбор темы в приложении (Настройки → Внешний вид) */
enum class AppTheme(@StringRes val labelRes: Int) {
    System(R.string.theme_system),
    Light(R.string.theme_light),
    Dark(R.string.theme_dark),
}

/**
 * Хранилище темы: Compose-state (observable — чтение в composition
 * регистрирует подписку, как uiTick у сервиса) + персистентность в
 * SharedPreferences. Значение загружается один раз в MainActivity.
 */
object AppThemeStore {
    private const val PREFS = "appearance"
    private const val KEY_THEME = "theme"

    val theme = mutableStateOf(AppTheme.System)

    fun load(context: Context) {
        theme.value = runCatching {
            val name = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
                .getString(KEY_THEME, AppTheme.System.name)
            AppTheme.valueOf(name ?: AppTheme.System.name)
        }.getOrDefault(AppTheme.System)
    }

    fun set(context: Context, value: AppTheme) {
        theme.value = value
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY_THEME, value.name)
            .apply()
    }
}

/**
 * Эффективная тёмность темы: учитывает выбор в приложении (Настройки →
 * Внешний вид). Экраны, которым нужен сам факт темы (например, зашитый
 * фон чата), читают её вместо isSystemInDarkTheme — иначе фон расходится
 * с выбранной colorScheme (баг: «Светлая» в приложении, тёмный фон чата).
 */
val LocalDarkTheme = compositionLocalOf { false }

/**
 * Тема приложения (Material3): System — как системная (светлая/тёмная),
 * Light/Dark — принудительно. Выбор сохраняется и применяется мгновенно
 * (без пересоздания Activity).
 */
@Composable
fun MeshClientTheme(theme: AppTheme = AppTheme.System, content: @Composable () -> Unit) {
    val dark = when (theme) {
        AppTheme.System -> isSystemInDarkTheme()
        AppTheme.Light -> false
        AppTheme.Dark -> true
    }
    CompositionLocalProvider(LocalDarkTheme provides dark) {
        MaterialTheme(
            colorScheme = if (dark) darkColorScheme() else lightColorScheme(),
            content = content,
        )
    }
}
