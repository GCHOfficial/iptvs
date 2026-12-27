package com.gchofficial.iptvs

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class PlaylistPickerTest {
    private val bytes = ByteArray(200_000) { (it % 251).toByte() }

    @Test
    fun `a file at the limit is copied whole`() {
        val out = ByteArrayOutputStream()
        copyCapped(ByteArrayInputStream(bytes), out, bytes.size.toLong())
        assertArrayEquals(bytes, out.toByteArray())
    }

    @Test
    fun `a file over the limit is refused without writing past it`() {
        val out = ByteArrayOutputStream()
        val limit = bytes.size - 1L
        assertThrows(PlaylistTooLargeException::class.java) {
            copyCapped(ByteArrayInputStream(bytes), out, limit)
        }
        assertTrue(out.size() <= limit)
    }

    @Test
    fun `the television placeholder does not count as a picker`() {
        assertTrue(isStubPicker("com.android.tv.frameworkpackagestubs"))
        assertFalse(isStubPicker("com.google.android.documentsui"))
    }
}
