// A HyperDHT testnet for tool/run_vpn_e2e.sh: three nodes on the address given, so that a host on this machine and
// an app on an Android emulator (which reaches this machine through that address) share one DHT. Once the nodes are
// up it prints one line, {"bootstrap":["HOST:PORT"]}, and runs until it gets SIGTERM or SIGINT.
//
// Usage: node tool/vpn_e2e_testnet.js <IPv4 address of this machine>
// It loads the engine's pinned hyperdht (npm ci in app/engine first).
const path = require('path')
const createTestnet = require(path.join(__dirname, '..', 'engine', 'node_modules', 'hyperdht', 'testnet.js'))

async function main() {
  const host = process.argv[2]
  if (!/^\d{1,3}(\.\d{1,3}){3}$/.test(host || '')) {
    console.error('usage: node tool/vpn_e2e_testnet.js <IPv4 address of this machine>')
    process.exit(2)
  }
  const testnet = await createTestnet(3, { host })
  console.log(JSON.stringify({ bootstrap: testnet.bootstrap.map((b) => `${b.host}:${b.port}`) }))
  const stop = () => testnet.destroy().finally(() => process.exit(0))
  process.once('SIGTERM', stop)
  process.once('SIGINT', stop)
}

main().catch((err) => {
  console.error(`vpn_e2e_testnet: ${err.message}`)
  process.exit(1)
})
