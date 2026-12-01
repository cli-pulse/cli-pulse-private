package com.clipulse.android.ui.settings

import android.app.Activity
import androidx.lifecycle.ViewModel
import com.android.billingclient.api.ProductDetails
import com.clipulse.android.billing.BillingManager
import com.clipulse.android.billing.SubscriptionState
import dagger.hilt.android.lifecycle.HiltViewModel
import kotlinx.coroutines.flow.StateFlow
import javax.inject.Inject

@HiltViewModel
class SubscriptionViewModel @Inject constructor(
    private val billingManager: BillingManager,
) : ViewModel() {

    val state: StateFlow<SubscriptionState> = billingManager.state

    // No billingManager.connect() here (1.64): nothing can be bought on Android
    // (SubscriptionScreen shows only the "not available" card), yet opening this
    // screen connected to Play Billing and queried four products and the
    // purchases each time, in demo mode too. The library stays (#471); see
    // SubscriptionScreen for what this screen shows.

    fun purchase(activity: Activity, productDetails: ProductDetails) {
        billingManager.purchase(activity, productDetails)
    }

    fun restore() {
        billingManager.restorePurchases()
    }

    // v1.20.1 C3: DO NOT call billingManager.disconnect() in onCleared(): the
    // BillingManager is an @Singleton at app scope, and the billing client is
    // managed at process lifetime (the OS releases it on process death).
}
