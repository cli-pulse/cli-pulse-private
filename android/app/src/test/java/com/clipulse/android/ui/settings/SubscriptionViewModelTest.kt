package com.clipulse.android.ui.settings

import com.clipulse.android.billing.BillingManager
import io.mockk.mockk
import io.mockk.verify
import org.junit.Test

/**
 * Nothing can be bought on Android, so opening Settings › Subscription must not connect to
 * Google Play Billing (it used to connect and query the products and purchases every time,
 * in demo mode too).
 */
class SubscriptionViewModelTest {

    @Test
    fun `opening the subscription screen does not connect to Play Billing`() {
        val billing = mockk<BillingManager>(relaxed = true)

        SubscriptionViewModel(billing)

        verify(exactly = 0) { billing.connect() }
        verify(exactly = 0) { billing.restorePurchases() }
    }
}
