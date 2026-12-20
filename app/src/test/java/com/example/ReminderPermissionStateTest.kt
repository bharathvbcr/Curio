package com.example

import android.Manifest
import android.app.Application
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.example.notifications.ReminderScheduler
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
class ReminderPermissionStateTest {

    @Test
    @Config(sdk = [34])
    fun `api 33+ reflects POST_NOTIFICATIONS permission grant state`() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val scheduler = ReminderScheduler(app)

        assertFalse(scheduler.hasNotificationPermission())

        Shadows.shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        assertTrue(scheduler.hasNotificationPermission())
    }

    @Test
    @Config(sdk = [32])
    fun `pre-api-33 does not require runtime notification permission`() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        val scheduler = ReminderScheduler(app)

        assertTrue(scheduler.hasNotificationPermission())
    }

    @Test
    @Config(sdk = [34])
    fun `denial flag persists across scheduler instances and clears when reset`() {
        val context = ApplicationProvider.getApplicationContext<Context>()
        val first = ReminderScheduler(context)

        assertFalse(first.wasNotificationPermissionDenied())

        first.markNotificationPermissionDenied(true)
        assertTrue(ReminderScheduler(context).wasNotificationPermissionDenied())

        first.markNotificationPermissionDenied(false)
        assertFalse(ReminderScheduler(context).wasNotificationPermissionDenied())
    }
}
