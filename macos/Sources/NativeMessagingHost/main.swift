import Foundation

/// Browser native-messaging helper for Chrome-family browsers and Firefox. It reads one length-prefixed
/// JSON message from the extension and writes one reply; `Handoff` decides what the reply is.

func write(_ reply: Reply) {
  guard let data = try? JSONEncoder().encode(reply) else { return }
  var length = UInt32(data.count).littleEndian
  FileHandle.standardOutput.write(Data(bytes: &length, count: 4))
  FileHandle.standardOutput.write(data)
}

func fail(_ message: String) -> Never {
  write(Reply(ok: false, message: message, handoff: nil))
  exit(0)
}

let input = FileHandle.standardInput
let header = input.readData(ofLength: 4)
guard header.count == 4 else { exit(1) }
let length = Int(UInt32(littleEndian: header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
guard length > 0, length <= Handoff.maxMessageBytes else { fail("The message is too large.") }
let body = input.readData(ofLength: length)
guard body.count == length, let message = try? JSONDecoder().decode(Message.self, from: body) else {
  fail("The message could not be read.")
}
write(
  Handoff.reply(
    to: message, dryRun: ProcessInfo.processInfo.environment["JOBHUNTER_HOST_DRY_RUN"] == "1"))
