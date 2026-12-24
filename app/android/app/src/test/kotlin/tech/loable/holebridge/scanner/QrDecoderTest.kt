package tech.loable.holebridge.scanner

import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Reads the codes of spec/vectors/qr.json, which are the ones the host prints. */
class QrDecoderTest {
    private val decoder = QrDecoder()

    /** A code of the vectors: its text and its modules, "1" for dark. */
    private class Code(val text: String, val modules: List<String>)

    private fun codes(): List<Code> {
        val json = File("../../../spec/vectors/qr.json").readText()
        val case = Regex("\"text\": \"([^\"]*)\",\\s*\"version\": \\d+,\\s*\"mask\": \\d+,\\s*\"modules\": \\[([^]]*)]")
        return case.findAll(json).map { m ->
            Code(m.groupValues[1], Regex("[01]+").findAll(m.groupValues[2]).map { it.value }.toList())
        }.toList()
    }

    /** A frame with [code] at [scale] pixels per module, off centre on a grey wall, in rows of [stride] bytes. */
    private fun frame(code: Code, scale: Int, width: Int, height: Int, stride: Int): ByteArray {
        val luma = ByteArray(stride * (height - 1) + width) { 0x60 } // the last row of a camera plane is not padded
        val size = code.modules.size
        for (y in 0 until (size + 8) * scale) for (x in 0 until (size + 8) * scale) {
            val dark = code.modules.getOrNull(y / scale - 4)?.getOrNull(x / scale - 4) == '1'
            luma[(y + 11) * stride + x + 23] = if (dark) 0x20 else 0xE0.toByte()
        }
        return luma
    }

    @Test
    fun readsEveryCodeOfTheVectors() {
        val codes = codes()
        assertEquals(true, codes.any { it.text.startsWith("https://holebridge.loable.tech/k#") })
        for (code in codes) {
            val scale = 3
            val width = (code.modules.size + 8) * scale + 60
            val height = width - 20
            for (stride in listOf(width, width + 32)) {
                assertEquals(code.text, decoder.decode(frame(code, scale, width, height, stride), stride, width, height))
            }
        }
    }

    @Test
    fun aFrameWithNoCodeOrADamagedOneGivesNull() {
        assertNull(decoder.decode(ByteArray(640 * 480), 640, 640, 480))
        val code = codes().last()
        val width = (code.modules.size + 8) * 3 + 60
        val broken = Code(code.text, code.modules.mapIndexed { y, row -> if (y in 9..22) "0".repeat(row.length) else row })
        assertNull(decoder.decode(frame(broken, 3, width, width, width), width, width, width))
    }
}
