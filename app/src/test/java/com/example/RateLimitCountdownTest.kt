package com.example

import com.example.ui.BookmarkViewModel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The rate-limit countdown is fed by `x-rate-limit-reset`, a response header. `resetTimeSeconds.toInt()`
 * wrapped anything above Int.MAX_VALUE to a negative or arbitrary number (an instantly-finished or
 * years-long countdown) and let `seconds * 1000` overflow inside the timer.
 */
class RateLimitCountdownTest {

    private val day = BookmarkViewModel.MAX_RATE_LIMIT_COUNTDOWN_SECONDS

    private fun clamp(seconds: Long) = BookmarkViewModel.rateLimitCountdownSeconds(seconds)

    @Test
    fun `a day is the ceiling`() {
        assertEquals(86_400, day)
    }

    @Test
    fun `ordinary resets pass through`() {
        assertEquals(0, clamp(0))
        assertEquals(1, clamp(1))
        assertEquals(900, clamp(900))
        assertEquals(day, clamp(day.toLong()))
    }

    @Test
    fun `values above a day are capped at a day`() {
        assertEquals(day, clamp(day + 1L))
        assertEquals(day, clamp(1_000_000L))
    }

    @Test
    fun `values that wrap under toInt are capped, not wrapped`() {
        // 2^32 + 5 narrows to 5 seconds; 2^31 narrows to Int.MIN_VALUE.
        assertEquals(day, clamp((1L shl 32) + 5))
        assertEquals(day, clamp(1L shl 31))
        assertEquals(day, clamp(Int.MAX_VALUE.toLong() + 1))
        assertEquals(day, clamp(Long.MAX_VALUE))
    }

    @Test
    fun `negative values clamp to zero`() {
        assertEquals(0, clamp(-1))
        assertEquals(0, clamp(Int.MIN_VALUE.toLong()))
        assertEquals(0, clamp(Long.MIN_VALUE))
    }

    @Test
    fun `the timer's millisecond conversion cannot overflow after clamping`() {
        listOf(Long.MIN_VALUE, -1L, 0L, 900L, Long.MAX_VALUE).forEach { raw ->
            val ms = clamp(raw) * 1000L
            assertTrue("$raw -> $ms", ms in 0..day * 1000L)
        }
    }
}
