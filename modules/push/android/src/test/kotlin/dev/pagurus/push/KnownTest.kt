package dev.pagurus.push

import org.junit.Assert.assertEquals
import org.junit.Test

class KnownTest {
    private fun sub(n: Int) = Subscription("https://push/$n", "p", "a", "v", "d")
    private val one = Known(sub(1), null)

    @Test fun theSameIsNoChange() = assertEquals(one, one.changed(sub(1)))

    @Test fun thePageHearsOfTheOneItKnew() {
        val changed = one.changed(sub(2)).changed(sub(3))
        assertEquals(Known(sub(3), sub(1)), changed)
        assertEquals(Known(sub(3), null), changed.told(sub(3)))
    }

    @Test fun changedWhileThePageWasTold() = assertEquals(Known(sub(3), sub(2)), one.changed(sub(2)).changed(sub(3)).told(sub(2)))

    @Test fun backToTheFirst() = assertEquals(Known(sub(1), sub(2)), one.changed(sub(2)).changed(sub(1)))

    @Test fun ended() {
        assertEquals(Known(null, sub(1)), one.changed(null))
        assertEquals(Known(null, null), one.changed(null).told(null))
        assertEquals(Known(sub(2), sub(1)), one.changed(null).changed(sub(2)).told(null))
    }
}
