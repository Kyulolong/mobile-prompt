package com.teaminpact.mobileprompt.engine

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * One misheard phrase used to freeze the cursor until it left the query
 * window. Twin of testMisheardPhraseDoesNotFreezeTheCursor on iOS.
 */
class TailRetryTest {
    private val script = prepareScript(
        "오늘은 제가 직접 만든 앱을 소개해 드릴게요 글자를 일정한 속도로 미는 게 아니라 목소리를 듣고 따라옵니다",
        TokenNormalizer(EngineLang.KO),
    )
    private val base = AlignConfig(
        minQueryJamo = 6, accept = 0.45, forwardBase = 48, forwardPenalty = 0.15,
        backwardPenalty = 0.6, reseekAccept = 0.34, lostThreshold = 5,
    )
    private val tail = base.copy(tailQueryJamo = 24, tailAccept = 0.35)

    private fun push(cfg: AlignConfig, words: List<String>) =
        Aligner(script, cfg).also { it.seekToken(7) }.push(words, 1000.0)

    @Test
    fun misheardPhraseDoesNotFreezeTheCursor() {
        val heard = listOf("커피포트", "페퍼민트", "초코케이크", "푸드코트", "글자를", "일정한", "속도로")
        assertFalse(push(base, heard).moved)
        val r = push(tail, heard)
        assertTrue(r.moved)
        assertEquals(9, r.token) // 속도로
    }

    @Test
    fun unrelatedSpeechStillHolds() {
        val r = push(tail, listOf("커튼이", "무거운", "바다코끼리", "피아노", "냉장고", "우주선"))
        assertFalse(r.moved)
        assertEquals(7, r.token)
    }
}
