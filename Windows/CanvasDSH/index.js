import { createServer, createConnection } from 'node:net'
import { mkdirSync, lstatSync, chmodSync, unlinkSync, writeFileSync, readFileSync } from 'node:fs'
import { join } from 'node:path'
import { randomBytes } from 'node:crypto'
import { homedir } from 'node:os'

export const inject = ['sessionController']
const id = /^(?:session-)?[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i
export function apply(ctx) {
  ctx.effect(() => {
    const windows = process.platform === 'win32'
    const home = process.env.DSH_HOME || join(homedir(), '.dsh')
    const dir = join(home, 'sharkode')
    mkdirSync(dir, { recursive:true, mode:0o700 })
    const st = lstatSync(dir)
    if (!st.isDirectory() || (!windows && (st.uid !== process.getuid() || (st.mode & 0o077)))) throw Error('Unsafe Canvas directory')
    const key = windows ? randomBytes(32).toString('hex') : ''
    const info = join(dir, 'canvas.pipe')
    const path = windows ? '\\\\.\\pipe\\sharkode-' + key : join(dir, 'canvas.sock')
    if (Buffer.byteLength(path) > 102) throw Error('Canvas socket path too long')
    const server = createServer(socket => {
      let line = ''
      socket.on('error', () => socket.destroy())
      socket.setTimeout(10000, () => socket.destroy())
      socket.setEncoding('utf8')
      socket.on('data', async chunk => {
        line += chunk
        if (line.length > 80000) return socket.destroy()
        if (!line.includes('\n')) return
        socket.pause()
        try {
          const q = JSON.parse(line)
          if (q.op === 'ping') return socket.end('ready\n')
          if (q.op !== 'send' || typeof q.sessionId !== 'string' || !id.test(q.sessionId) ||
              typeof q.requestId !== 'string' || !id.test(q.requestId) ||
              typeof q.text !== 'string' || !q.text.trim() || Buffer.byteLength(q.text)>12000)
            return socket.end('invalid\n')
          const result = await ctx.sessionController.prompt({
            sessionId:q.sessionId, requestId:q.requestId, mode:'queue',
            content:[{type:'text',text:q.text}]
          }, AbortSignal.timeout(8000))
          socket.end(result?.accepted === true ? 'accepted\n' : 'unknown\n')
        } catch (error) {
          socket.end('unknown\n')
        }
      })
    })
    let closed = false
    let retried = false
    server.on('listening', () => {
      try {
        if (windows) writeFileSync(info,key,{mode:0o600})
        else chmodSync(path,0o600)
      } catch { server.close() }
    })
    server.on('error', error => {
      if (windows || closed || retried || error.code !== 'EADDRINUSE') return
      retried = true
      // Recover a stale socket after an unclean shutdown, never displace a live owner.
      const probe = createConnection(path, () => probe.destroy())
      probe.on('error', reason => {
        if (closed || reason.code !== 'ECONNREFUSED') return
        try {
          const old = lstatSync(path)
          if (!old.isSocket() || old.uid !== process.getuid()) return
          unlinkSync(path)
          server.listen(path)
        } catch {}
      })
    })
    server.listen(path)
    return () => {
      closed = true
      server.close()
      if (windows) {
        try { if (readFileSync(info,'utf8') === key) unlinkSync(info) } catch {}
      }
    }
  })
}
