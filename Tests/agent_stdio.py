"""Exercise the production Canvas stdio framer with synthetic JSON-RPC only."""
from pathlib import Path
from tempfile import TemporaryDirectory
import subprocess

root = Path(__file__).resolve().parents[1]
source = (root / 'Mac/AgentHost.swift').read_text()
framer = source[source.index('private struct AgentStdioFramer {'):
                source.index('// Only Mac-configured executables')]
cases = r'''
private func read(_ parts: [Data]) -> [Data] {
  var framer = AgentStdioFramer(), lines = [Data]()
  for part in parts {
    if !framer.consume(part, emit: { lines.append(Data($0)) }) { break }
  }
  return lines
}

private func checkBoundaries() {
  let lines = ["", "{\"id\":1,\"result\":{\"text\":\"星🎈\\n\"}}\r",
               "not JSON", "{\"id\":2,\"result\":{}}", ""]
  let data = Data((lines.joined(separator:"\n") + "\nunfinished").utf8)
  let expected = lines.map { Data($0.utf8) }
  // All fixed chunk sizes, including split UTF-8, CRLF, multiple lines in
  // a single read, nonzero Data indices, empty/malformed lines and EOF.
  let padded = Data([65]) + data
  for size in 1...data.count {
    let parts = stride(from:1,to:padded.count,by:size).map {
      padded[$0..<min($0+size,padded.count)]
    }
    let output = read(parts + [Data()])
    precondition(output == expected)
    let messages = output.compactMap { try? JSONDecoder().decode(AppServerMessage.self, from:$0) }
    precondition(messages.count == 2)
  }
  precondition(read([Data("{\"id\":1,\"result\":{}}".utf8),Data()]).isEmpty)
}

private func checkLimit() {
  let limit = 64 * 1024 * 1024
  do {
    var framer = AgentStdioFramer()
    precondition(framer.consume(Data(repeating:65,count:limit-1)) { _ in preconditionFailure() })
    var called = false
    precondition(framer.consume(Data([10])) {
      precondition($0.count == limit-1)
      called = true
    })
    precondition(called)
  }
  do {
    var framer = AgentStdioFramer()
    precondition(framer.consume(Data(repeating:65,count:limit)) { _ in preconditionFailure() })
    precondition(!framer.consume(Data([10])) { _ in preconditionFailure("oversized frame emitted") })
  }
  do {
    // Preserve the legacy size check before emitting any frame from a read.
    var framer = AgentStdioFramer()
    var oversized = Data(repeating:65,count:limit+1)
    oversized[0] = 10
    precondition(!framer.consume(oversized) { _ in preconditionFailure("oversized read emitted") })
  }
}

private func checkLongFrame() {
  let size = 16 * 1024 * 1024
  let chunk = Data(repeating:65,count:8192)
  var framer = AgentStdioFramer(), ids = [Int]()
  let start = ContinuousClock.now
  precondition(framer.consume(Data("{\"id\":1,\"result\":{\"text\":\"".utf8)) { _ in preconditionFailure() })
  for _ in 0..<(size/chunk.count) {
    precondition(framer.consume(chunk) { _ in preconditionFailure("partial line emitted") })
  }
  let tail = Data("\"}}\n{\"id\":2,\"result\":{}}\n".utf8)
  precondition(framer.consume(tail) { line in
    guard case .response(let reply) = try! JSONDecoder().decode(AppServerMessage.self, from:line),
          case .int(let id) = reply.id else { preconditionFailure("not a response") }
    if id == 1 {
      guard case .object(let fields)? = reply.result, case .string(let text)? = fields["text"]
        else { preconditionFailure("missing payload") }
      precondition(text.utf8.count == size && text.utf8.allSatisfy { $0 == 65 })
    }
    ids.append(id)
  })
  precondition(ids == [1,2])
  // A broad regression threshold: the old repeated scan takes tens of
  // seconds for this input, while an incremental scan has ample headroom.
  let elapsed = start.duration(to:.now)
  precondition(elapsed < .seconds(10), "long-frame scan regressed: \(elapsed)")
  print("verified 16 MiB in 8 KiB chunks in", elapsed)
}

checkBoundaries()
checkLimit()
checkLongFrame()
print("verified Canvas stdio framing, JSON-RPC, EOF and 64 MiB limit")
'''
with TemporaryDirectory() as folder:
    swift = Path(folder) / 'main.swift'
    binary = Path(folder) / 'framing'
    swift.write_text('import Foundation\n' + framer + cases)
    subprocess.run(['swiftc', '-O', str(root / 'Mac/Agmente/JSONRPC.swift'), str(swift),
                    '-o', str(binary)], check=True, timeout=90)
    subprocess.run([str(binary)], check=True, timeout=30)
