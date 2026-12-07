package world.yemyat.slicepilot.cloud

import android.util.Log
import com.google.firebase.remoteconfig.FirebaseRemoteConfig
import com.google.firebase.remoteconfig.ktx.remoteConfigSettings
import world.yemyat.slicepilot.cloud.auth.CloudSessionClientId
import java.util.concurrent.atomic.AtomicLong

/**
 * Runtime remote switches backed by Firebase Remote Config (`slicepilot-bbfb5`) so Elegoo Cloud
 * identifiers (`clientId`, MQTT client prefix, Agora token source) can be updated server-side
 * without waiting for a Play Store release if Elegoo changes or restricts a client slot.
 *
 * Every parameter defaults to empty string and falls back to the compiled default whenever
 * Remote Config is uninitialized (e.g. unit tests), offline, or returns an unexpected value.
 */
object CloudRemoteConfig {
    private const val TAG = "CloudRemoteConfig"

    const val KEY_ELEGOO_CLIENT_ID = "elegoo_cloud_client_id"
    const val KEY_ELEGOO_MQTT_PREFIX = "elegoo_cloud_mqtt_prefix"
    const val KEY_ELEGOO_AGORA_SOURCE = "elegoo_cloud_agora_source"

    const val DEFAULT_MQTT_PREFIX = "elegooslicer_android_"
    const val DEFAULT_AGORA_SOURCE = "slicer"

    private const val FETCH_INTERVAL_RELEASE_SECONDS = 3600L
    private const val FETCH_INTERVAL_DEBUG_SECONDS = 60L
    private const val EMERGENCY_REFRESH_COOLDOWN_MS = 5 * 60 * 1000L

    private val SAFE_MQTT_PREFIX_REGEX = Regex("^[A-Za-z0-9_-]{1,48}$")
    private val SAFE_AGORA_SOURCE_REGEX = Regex("^[A-Za-z0-9_-]{1,32}$")

    @Volatile
    private var initialized = false
    private val lastEmergencyFetchMs = AtomicLong(0L)

    internal fun resolveClientId(
        remoteValue: String?,
        buildDefault: String,
    ): String = CloudSessionClientId.sanitizeClientId(remoteValue, buildDefault)

    internal fun resolveMqttPrefix(
        remoteValue: String?,
        defaultPrefix: String = DEFAULT_MQTT_PREFIX,
    ): String {
        val candidate = remoteValue?.trim().orEmpty()
        if (candidate.isNotEmpty() && SAFE_MQTT_PREFIX_REGEX.matches(candidate)) {
            return candidate
        }
        return defaultPrefix
    }

    internal fun resolveAgoraSource(
        remoteValue: String?,
        defaultSource: String = DEFAULT_AGORA_SOURCE,
    ): String {
        val candidate = remoteValue?.trim().orEmpty()
        if (candidate.isNotEmpty() && SAFE_AGORA_SOURCE_REGEX.matches(candidate)) {
            return candidate
        }
        return defaultSource
    }

    fun ensure(isDebug: Boolean) {
        if (initialized) return
        synchronized(this) {
            if (initialized) return
            runCatching {
                val rc = FirebaseRemoteConfig.getInstance()
                val settings =
                    remoteConfigSettings {
                        minimumFetchIntervalInSeconds =
                            if (isDebug) FETCH_INTERVAL_DEBUG_SECONDS else FETCH_INTERVAL_RELEASE_SECONDS
                    }
                rc.setConfigSettingsAsync(settings)
                rc.setDefaultsAsync(
                    mapOf(
                        KEY_ELEGOO_CLIENT_ID to "",
                        KEY_ELEGOO_MQTT_PREFIX to "",
                        KEY_ELEGOO_AGORA_SOURCE to "",
                    ),
                )
                rc.fetchAndActivate().addOnCompleteListener { task ->
                    if (!task.isSuccessful) {
                        Log.w(TAG, "fetchAndActivate failed: ${task.exception?.message}")
                    }
                }
            }.onFailure {
                Log.w(TAG, "Remote Config init skipped: ${it.message}")
            }
            initialized = true
        }
    }

    /**
     * Triggers a throttled non-blocking fetch (at most once every 5 minutes) when an auth failure
     * occurs so an emergency Remote Config change propagates without waiting the full fetch interval.
     */
    fun refreshSoon() {
        val now = System.currentTimeMillis()
        val prev = lastEmergencyFetchMs.get()
        if (now - prev < EMERGENCY_REFRESH_COOLDOWN_MS) return
        if (!lastEmergencyFetchMs.compareAndSet(prev, now)) return
        runCatching {
            FirebaseRemoteConfig
                .getInstance()
                .fetch(0L)
                .continueWithTask { fetchTask ->
                    if (fetchTask.isSuccessful) {
                        FirebaseRemoteConfig.getInstance().activate()
                    } else {
                        throw (fetchTask.exception ?: RuntimeException("remote config fetch failed"))
                    }
                }.addOnFailureListener { e ->
                    Log.w(TAG, "emergency refresh failed: ${e.message}")
                }
        }
    }

    fun rawElegooClientId(): String? = readRemoteString(KEY_ELEGOO_CLIENT_ID)

    fun elegooMqttPrefix(): String = resolveMqttPrefix(readRemoteString(KEY_ELEGOO_MQTT_PREFIX))

    fun elegooAgoraSource(): String = resolveAgoraSource(readRemoteString(KEY_ELEGOO_AGORA_SOURCE))

    private fun readRemoteString(key: String): String? =
        runCatching {
            FirebaseRemoteConfig.getInstance().getString(key).takeIf { it.isNotBlank() }
        }.getOrNull()
}
