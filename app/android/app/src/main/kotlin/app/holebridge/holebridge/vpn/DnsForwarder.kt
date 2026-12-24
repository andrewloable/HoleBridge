package app.holebridge.holebridge.vpn

import android.net.DnsResolver
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.SocketAddress
import java.util.concurrent.Executors
import kotlin.concurrent.thread

/**
 * Takes the DNS queries VPN mode does not answer itself on a UDP port of 127.0.0.1, hands each to
 * [resolve] and sends the answer back. The engine forwards to it (dnsUpstream, spec/ipc.md point 7).
 *
 * It lives as long as the process, like the engine, so it works with the app closed. A query that
 * [resolve] does not answer gets no reply: the engine then answers with a failure of its own.
 * Nothing here logs a name or a query.
 */
class DnsForwarder(private val resolve: (query: ByteArray, answer: (ByteArray) -> Unit) -> Unit) {
    private val socket = DatagramSocket(0, InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)))

    /** Where the engine sends the queries, as an entry of dnsUpstream. */
    val address = "127.0.0.1:${socket.localPort}"

    init {
        thread(isDaemon = true, name = "holebridge-dns") { while (true) serveOne() }
    }

    private fun serveOne() {
        try {
            val packet = DatagramPacket(ByteArray(MAX_QUERY), MAX_QUERY)
            socket.receive(packet)
            if (packet.length < HEADER) return
            val query = packet.data.copyOf(packet.length)
            val client = packet.socketAddress
            resolve(query) { answer -> reply(query, answer, client) }
        } catch (_: IOException) {
            Thread.sleep(100) // the socket failed: do not spin on it
        } catch (_: Exception) {
            // One query that fails must not end the thread.
        }
    }

    private fun reply(query: ByteArray, answer: ByteArray, client: SocketAddress) {
        if (answer.size < HEADER) return
        // The answer goes back under the id of the query, whatever id the resolver used.
        query.copyInto(answer, endIndex = 2)
        try {
            socket.send(DatagramPacket(answer, answer.size, client))
        } catch (_: IOException) {
            // The engine's wait for this query ends without an answer.
        }
    }

    companion object {
        private const val HEADER = 12
        private const val MAX_QUERY = 2048

        /**
         * The forwarder to the system's resolver. The app is left out of its own VPN, so a null network is the
         * network the device uses at that moment, with its DNS servers (IPv4 or IPv6) and its Private DNS.
         */
        val system: DnsForwarder by lazy {
            val executor = Executors.newSingleThreadExecutor { Thread(it, "holebridge-dns-answers") }
            DnsForwarder { query, answer ->
                DnsResolver.getInstance().rawQuery(
                    null,
                    query,
                    DnsResolver.FLAG_EMPTY,
                    executor,
                    null,
                    object : DnsResolver.Callback<ByteArray> {
                        override fun onAnswer(bytes: ByteArray, rcode: Int) = answer(bytes)

                        override fun onError(error: DnsResolver.DnsException) = Unit
                    },
                )
            }
        }
    }
}
