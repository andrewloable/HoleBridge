package app.holebridge.holebridge.scanner

import com.google.zxing.BinaryBitmap
import com.google.zxing.DecodeHintType
import com.google.zxing.PlanarYUVLuminanceSource
import com.google.zxing.common.HybridBinarizer
import com.google.zxing.qrcode.QRCodeReader

/** Reads the QR code in the brightness plane of a camera frame. Use it from one thread. */
class QrDecoder {
    private val reader = QRCodeReader()
    private val hints = mapOf(DecodeHintType.TRY_HARDER to true)

    /** The text of the code in [luma], whose rows are [stride] bytes apart, or null when none can be read. */
    fun decode(luma: ByteArray, stride: Int, width: Int, height: Int): String? {
        val source = PlanarYUVLuminanceSource(luma, stride, height, 0, 0, width, height, false)
        return try {
            reader.decode(BinaryBitmap(HybridBinarizer(source)), hints).text
        } catch (_: Exception) {
            // ReaderException: no code, or one too blurred to read. ZXing can also index past a grid it misjudged. The
            // next frame is another try, so neither may end the app.
            null
        } finally {
            reader.reset()
        }
    }
}
