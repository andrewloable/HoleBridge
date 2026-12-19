// Runs index.js as a bare process, the way the desktop host does, and checks the IPC channel on its stdin and stdout.
// Each frame is a 4-byte big-endian length and its bytes. The engine answers each frame it is sent with one frame: a
// frame that is no request gets an HB-IPC-DESYNC error event, and a status request gets its reply. So stdout must
// carry exactly those frames, in order, and nothing else, which also shows that no log line reaches stdout. Run with
// node (npm test does): bare has no child_process to spawn it.
'use strict'

const { spawn } = require('node:child_process')
const path = require('node:path')

const root = path.join(__dirname, '..')
const bare = path.join(root, 'node_modules', '.bin', 'bare')

function frame(bytes) {
  const head = Buffer.alloc(4)
  head.writeUInt32BE(bytes.length, 0)
  return Buffer.concat([head, Buffer.from(bytes)])
}

// The input: three frames the engine cannot decode, and a valid status request for a host that is not connected (type 3,
// id 7, host 'x'). The big frame starts with the bytes of a reply, so it fails to decode too; it is longer than one read.
const big = Array.from({ length: 70000 }, (_, i) => i % 251)
const input = Buffer.concat([frame([1, 2, 3]), frame([]), frame([3, 7, 1, 120]), frame(big)])

// Writes split the stream in places that cut a length prefix and a frame body.
const cuts = [0, 2, 3, 10, 4106, 34106, input.length]

// What the engine answers, in order. An error event is type 106 with id 0; the reply to id 7 is type 0 with that id and
// ok false, and HB-USAGE (the host is not connected).
const expected = [
  (f) => f[0] === 0x6a && f[1] === 0x00 && f.includes('HB-IPC-DESYNC'),
  (f) => f[0] === 0x6a && f[1] === 0x00 && f.includes('HB-IPC-DESYNC'),
  (f) => f[0] === 0x00 && f[1] === 0x07 && f[2] === 0x00 && f.includes('HB-USAGE'),
  (f) => f[0] === 0x6a && f[1] === 0x00 && f.includes('HB-IPC-DESYNC')
]

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

async function main() {
  // The bare script starts the runtime as its own child, so the child runs in its own process group and the group is
  // killed as a whole.
  const child = spawn(bare, [path.join(root, 'index.js')], {
    cwd: root,
    detached: true,
    stdio: ['pipe', 'pipe', 'pipe']
  })
  const frames = []
  let pending = Buffer.alloc(0)
  let stderr = ''
  let full = null
  const complete = new Promise((resolve) => {
    full = resolve
  })
  child.stdout.on('data', (chunk) => {
    pending = Buffer.concat([pending, chunk])
    while (pending.length >= 4 && pending.length >= 4 + pending.readUInt32BE(0)) {
      const size = pending.readUInt32BE(0)
      frames.push(pending.subarray(4, 4 + size))
      pending = pending.subarray(4 + size)
    }
    if (frames.length >= expected.length) full()
  })
  child.stderr.on('data', (chunk) => {
    stderr += chunk
  })

  let timer = null
  const deadline = new Promise((_, reject) => {
    timer = setTimeout(() => {
      reject(new Error(`timed out: ${frames.length} of ${expected.length} replies; stderr: ${stderr}`))
    }, 10000)
  })
  try {
    for (let i = 1; i < cuts.length; i++) {
      child.stdin.write(input.subarray(cuts[i - 1], cuts[i]))
      await sleep(20)
    }
    await Promise.race([complete, deadline])
    // Any stray byte, or any extra frame, on stdout would show up after the replies.
    await sleep(200)
    if (frames.length !== expected.length || pending.length !== 0) {
      throw new Error(`stdout carries ${frames.length} frames and ${pending.length} stray bytes, want ${expected.length} frames`)
    }
    expected.forEach((want, i) => {
      if (!want(frames[i])) throw new Error(`reply ${i} is not the one the engine owes: ${frames[i].toString('hex')}`)
    })
  } finally {
    clearTimeout(timer)
    try {
      process.kill(-child.pid, 'SIGKILL')
    } catch {
      // The group already exited, so there is nothing left to stop.
    }
  }
  console.log(`ok desktop IPC: ${input.length} bytes in, ${frames.length} replies out over stdin and stdout`)
}

main().catch((err) => {
  console.error(err.message)
  process.exit(1)
})
