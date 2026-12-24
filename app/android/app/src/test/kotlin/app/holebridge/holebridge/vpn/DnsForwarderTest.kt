package app.holebridge.holebridge.vpn

import org.junit.Assert.assertArrayEquals
import org.junit.Test
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress

class DnsForwarderTest {

    /** A query of [id]: a header and one byte that says what the fake resolver does with it. */
    private fun query(id: Int, what: Int) = ByteArray(13).also {
        it[0] = (id shr 8).toByte()
        it[1] = id.toByte()
        it[12] = what.toByte()
    }

    private fun ask(forwarder: DnsForwarder, vararg queries: ByteArray): ByteArray {
        val (host, port) = forwarder.address.split(':')
        DatagramSocket().use { socket ->
            socket.soTimeout = 5000
            for (q in queries) socket.send(DatagramPacket(q, q.size, InetAddress.getByName(host), port.toInt()))
            val packet = DatagramPacket(ByteArray(2048), 2048)
            socket.receive(packet)
            return packet.data.copyOf(packet.length)
        }
    }

    @Test
    fun anAnswerGoesBackUnderTheIdOfItsQuery() {
        // As the system's resolver may do, the answer has an id of its own (0).
        val forwarder = DnsForwarder { query, answer -> answer(ByteArray(12) + query[12]) }

        assertArrayEquals(query(0x1234, 7), ask(forwarder, query(0x1234, 7)))
    }

    @Test
    fun aQueryThatFailsOrGetsNoAnswerDoesNotStopTheNextOne() {
        val forwarder = DnsForwarder { query, answer ->
            when (query[12].toInt()) {
                1 -> throw IllegalStateException("no network")
                2 -> Unit
                3 -> answer(ByteArray(3))
                else -> answer(ByteArray(12) + query[12])
            }
        }

        val answer = ask(forwarder, byteArrayOf(1, 2), query(1, 1), query(2, 2), query(3, 3), query(4, 9))

        assertArrayEquals(query(4, 9), answer)
    }
}
