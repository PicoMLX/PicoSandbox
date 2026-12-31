// Run inside the Linux guest in /opt/tools/fil. Fil's own HTTP and WebSocket
// handlers check Host and Origin. Only the VM's Unix socket accepts requests.
import { createServer } from 'node:http'
import { lstat, unlink } from 'node:fs/promises'
import { resolve } from 'node:path'
import { openFil, servePages } from './server/local/app.js'

process.umask(0o077)
const socket = process.env.FIL_SOCKET
const origin = 'http://127.0.0.1:' + process.env.PORT
const stale = await lstat(socket).catch(error => {
  if (error.code !== 'ENOENT') throw error
})
if (stale) {
  if (!stale.isSocket()) throw new Error('Invalid Fil socket')
  await unlink(socket)
}
const fil = await openFil({ origin, dir: process.env.FIL_DATA, env: null })
const pages = servePages(resolve('dist'))
const server = createServer((request, response) =>
  fil.handle(request, response, () => pages(request, response)))
server.on('upgrade', (request, socket, head) => {
  if (!fil.upgrade(request, socket, head)) socket.destroy()
})
server.listen(socket)

let closing = false
async function stop() {
  if (closing) return
  closing = true
  server.close()
  server.closeAllConnections()
  await fil.close()
  process.exit(0)
}
process.on('SIGTERM', stop)
process.on('SIGINT', stop)
