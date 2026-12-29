package org.meshtastic.meshclient.ui

import android.app.Activity
import android.content.Context
import android.content.res.Configuration
import java.util.Locale

/**
 * Выбор языка UI (0.16.0 §3; дизайн — docs/analysis/12-localization-design-0.16.0.md).
 * Зеркало macOS L10n.Preference (UserDefaults "appLanguage" ↔ SharedPreferences
 * "app_language"). Выбор: "" (системный — язык устройства; ru→ru, en→en,
 * прочие→ru — ru дефолт продукта, текущее поведение сохранено) / "ru" / "en".
 *
 * Применение: обёртка контекста с выбранной локалью в
 * MainActivity.attachBaseContext (createConfigurationContext) + recreate()
 * при смене (строки Compose резолвятся из ресурсов контекста). Без новой
 * зависимости (appcompat ради setApplicationLocales не тащим); minSdk 26 —
 * ручная обёртка работает на всех версиях (per-app locales API 33+ не
 * используется).
 */
object LanguageStore {
    private const val PREFS = "app_language"
    private const val KEY_LANGUAGE = "language"

    /** Текущий выбор: "" (системный) / "ru" / "en". */
    fun get(context: Context): String =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            .getString(KEY_LANGUAGE, "") ?: ""

    /** Сохранить выбор; применится после recreate() (вызывает UI-слой). */
    fun set(context: Context, language: String) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
            .putString(KEY_LANGUAGE, language)
            .apply()
    }

    /** Разрешённый язык: "ru"/"en" ("" — язык устройства; прочие→ru). */
    fun resolved(context: Context): String {
        val pref = get(context)
        if (pref == "ru" || pref == "en") return pref
        val primary = Locale.getDefault().language.lowercase()
        return if (primary == "en") "en" else "ru"
    }

    /** Обёртка контекста с выбранной локалью (MainActivity.attachBaseContext;
     *  "" (системный) — базовый контекст как есть). */
    fun wrap(base: Context): Context {
        val pref = get(base)
        if (pref.isEmpty()) return base
        val config = Configuration(base.resources.configuration)
        // setLocale deprecated с API 24, но для одной локали из существующей
        // конфигурации остаётся штатным путём (minSdk 26 — работает везде)
        @Suppress("DEPRECATION")
        config.locale = Locale(pref)
        return base.createConfigurationContext(config)
    }

    /** Пересоздать activity после смены языка (no-op без activity). */
    fun recreate(context: Context) {
        (context as? Activity)?.recreate()
    }
}