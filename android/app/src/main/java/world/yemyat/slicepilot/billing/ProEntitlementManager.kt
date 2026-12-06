package world.yemyat.slicepilot.billing

import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import world.yemyat.slicepilot.tracking.EventNotifier

enum class ProAccessMode {
    /** Pro tools are unlocked for free with a one-tap Early Access claim (no Play Billing yet). */
    EARLY_ACCESS_FREE,

    /** Live paid subscription / one-time unlock via RevenueCat + Google Play Billing. */
    REVENUECAT_LIVE,
}

data class ProState(
    val isPro: Boolean = false,
    val isEarlyAccess: Boolean = false,
    val mode: ProAccessMode = ProAccessMode.EARLY_ACCESS_FREE,
)

/**
 * Single source of truth for SlicePilot Pro entitlements.
 *
 * Today this runs in [ProAccessMode.EARLY_ACCESS_FREE] so users get 3D Text Engraving & Embossing
 * free after claiming Early Access on the custom paywall (while tracking demand via analytics).
 * When RevenueCat goes live, swap in a RevenueCat-backed implementation behind this same contract
 * without changing any paywall trigger sites or feature gates.
 */
interface ProEntitlementManager {
    val state: StateFlow<ProState>

    /** Refresh entitlement state (no-op in Early Access; syncs CustomerInfo under RevenueCat). */
    fun refresh()

    /** Claim Early Access free unlock and record conversion analytics. */
    fun claimEarlyAccess(
        trigger: String,
        stampCount: Int = 0,
    )

    /** Reset local Early Access claim (useful for QA / debug testing). */
    fun resetEarlyAccess()
}

class EarlyAccessProEntitlementManager(
    private val prefs: SharedPreferences,
) : ProEntitlementManager {
    private val _state = MutableStateFlow(readState())
    override val state: StateFlow<ProState> = _state.asStateFlow()

    override fun refresh() {
        _state.value = readState()
    }

    override fun claimEarlyAccess(
        trigger: String,
        stampCount: Int,
    ) {
        if (!_state.value.isPro) {
            prefs
                .edit()
                .putBoolean(KEY_EARLY_ACCESS_CLAIMED, true)
                .putLong(KEY_EARLY_ACCESS_CLAIMED_AT, System.currentTimeMillis())
                .apply()
            _state.value = readState()
            EventNotifier.trackEvent(
                "pro_early_access_claimed",
                mapOf(
                    "trigger" to trigger,
                    "stamp_count" to stampCount.toString(),
                ),
            )
        }
    }

    override fun resetEarlyAccess() {
        prefs
            .edit()
            .remove(KEY_EARLY_ACCESS_CLAIMED)
            .remove(KEY_EARLY_ACCESS_CLAIMED_AT)
            .apply()
        _state.value = readState()
    }

    private fun readState(): ProState {
        val claimed = prefs.getBoolean(KEY_EARLY_ACCESS_CLAIMED, false)
        return ProState(
            isPro = claimed,
            isEarlyAccess = claimed,
            mode = ProAccessMode.EARLY_ACCESS_FREE,
        )
    }

    companion object {
        internal const val KEY_EARLY_ACCESS_CLAIMED = "pro_early_access_claimed"
        internal const val KEY_EARLY_ACCESS_CLAIMED_AT = "pro_early_access_claimed_at"
    }
}
