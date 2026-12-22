package world.yemyat.slicepilot

import android.app.Activity
import android.app.LocaleManager
import android.content.Context
import android.content.res.Configuration
import android.os.Build
import android.os.LocaleList
import java.util.Locale

/**
 * The in-app language choice (Home -> Settings). `null` means "follow the system".
 *
 * Android 13+ has per-app languages built in: [LocaleManager] stores the choice, shows it in the
 * system's App languages page too (the list comes from `generateLocaleConfig`), and recreates the
 * activity. Android 9-12 has no such thing, so the choice lives in `slicer_prefs` and is applied by
 * hand: [wrap] in `MainActivity.attachBaseContext` and in [AppStrings].
 */
object AppLanguage {
    /** The languages the app ships (`localeFilters` in build.gradle.kts), each in its own name. */
    val supported: List<Pair<String, String>> =
        listOf(
            "en" to "English",
            "de" to "Deutsch",
            "fr" to "Français",
            "es" to "Español",
            "it" to "Italiano",
            "ru" to "Русский",
        )

    private const val PREF = "app_language"

    /** The process default before any [wrap] changed it, so "System default" can restore it (API < 33). */
    private val systemDefault: Locale = Locale.getDefault()

    private fun prefs(context: Context) = context.getSharedPreferences("slicer_prefs", Context.MODE_PRIVATE)

    fun current(context: Context): String? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            context
                .getSystemService(LocaleManager::class.java)
                .applicationLocales
                .takeIf { !it.isEmpty }
                ?.get(0)
                ?.language
        } else {
            prefs(context).getString(PREF, null)
        }

    fun set(
        activity: Activity,
        tag: String?,
    ) {
        if (tag == current(activity)) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            // The system persists it and recreates the activity in the new language.
            activity.getSystemService(LocaleManager::class.java).applicationLocales =
                if (tag == null) LocaleList.getEmptyLocaleList() else LocaleList.forLanguageTags(tag)
            return
        }
        prefs(activity).edit().apply { if (tag == null) remove(PREF) else putString(PREF, tag) }.commit()
        if (tag == null) Locale.setDefault(systemDefault)
        AppStrings.reset(activity.applicationContext)
        activity.recreate()
    }

    /** A [Context] that resolves resources in the chosen language. A no-op on Android 13+. */
    fun wrap(base: Context): Context {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) return base
        val tag = prefs(base).getString(PREF, null) ?: return base
        val locale = Locale.forLanguageTag(tag)
        Locale.setDefault(locale) // String.format decimals follow the app language too
        val config = Configuration(base.resources.configuration)
        config.setLocales(LocaleList(locale))
        return base.createConfigurationContext(config)
    }
}
