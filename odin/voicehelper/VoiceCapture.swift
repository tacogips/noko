import Darwin
import Foundation

struct VoiceDevice {
    let id: UInt32
    let uid: String
    let name: String
    let isDefault: Bool
}

enum VoiceFailure: String, Error {
    case arguments, inventory, selection, permission, processing, start, conversion
    case deviceLost, input, output, shutdown
}

struct CaptureCallbacks: Sendable {
    let isStopping: @Sendable () -> Bool
    let receive: @Sendable (UnsafeBufferPointer<Int16>) -> Void
    let fail: @Sendable (VoiceFailure) -> Void
}

let voiceByteLimit = 1_048_576

private enum Request {
    case devices
    case capture(uid: String?, processing: Bool)

    init(_ args: [String]) throws {
        if args == ["devices"] {
            self = .devices
            return
        }
        guard args.first == "capture", args.count <= 5, args.count % 2 == 1 else {
            throw VoiceFailure.arguments
        }
        var uid: String?
        var processing: Bool?
        for index in stride(from: 1, to: args.count, by: 2) {
            let value = args[index + 1]
            switch args[index] {
            case "--device" where uid == nil && !value.isEmpty && value.utf8.count <= 4096:
                uid = value
            case "--voice-processing" where processing == nil && (value == "true" || value == "false"):
                processing = value == "true"
            default:
                throw VoiceFailure.arguments
            }
        }
        self = .capture(uid: uid, processing: processing ?? false)
    }
}

private func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer,
                      progress: inout Int, mayWrite: (Int, Bool) -> Bool) throws -> Bool {
    guard let base = bytes.baseAddress else { return true }
    var offset = 0
    var blocked = false
    while offset < bytes.count {
        guard mayWrite(progress, blocked) else { return false }
        if blocked {
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let ready = Darwin.poll(&descriptor, 1, 25)
            if ready < 0 && errno != EINTR { throw VoiceFailure.output }
            if ready <= 0 { continue }
            if descriptor.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                throw VoiceFailure.output
            }
            blocked = false
            continue
        }
        let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
        if count > 0 {
            offset += count
            progress += count
        } else if count < 0 && errno == EINTR {
            continue
        } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
            blocked = true
        } else {
            throw VoiceFailure.output
        }
    }
    return true
}

// The owner controls admission and waits on changed. Callback threads can only
// request stop, report the first failure, or borrow stdout for one complete frame.
private final class CaptureSession: @unchecked Sendable {
    private enum Stop { case signal, inputEOF }
    private let changed = NSLock()
    private let stopped = DispatchSemaphore(value: 0)
    private let writer = NSLock()
    private var stop: Stop?
    private var failure: VoiceFailure?
    private var admitted = false

    var callbacks: CaptureCallbacks {
        CaptureCallbacks(isStopping: { self.isStopping() }, receive: { self.receive($0) },
                         fail: { self.fail($0) })
    }

    func isStopping() -> Bool {
        changed.lock()
        defer { changed.unlock() }
        return stop != nil || failure != nil
    }

    func fail(_ reason: VoiceFailure) {
        changed.lock()
        if failure == nil { failure = reason }
        changed.unlock()
        stopped.signal()
    }

    func requestStop(eof: Bool = false) {
        changed.lock()
        if stop == nil || !eof { stop = eof ? .inputEOF : .signal }
        changed.unlock()
        stopped.signal()
    }

    func waitForStop() -> Bool {
        if isStopping() { return true }
        _ = stopped.wait(timeout: .now() + .milliseconds(50))
        return isStopping()
    }

    func result() throws {
        changed.lock()
        defer { changed.unlock() }
        if let failure { throw failure }
    }

    private func mayWrite(progress: Int, blocked: Bool) -> Bool {
        changed.lock()
        defer { changed.unlock() }
        if failure != nil { return false }
        // Direct interactive EOF can finish a frame already on the wire if
        // the reader is keeping up. Never wait for space during shutdown.
        return stop == nil || (stop == .inputEOF && progress > 0 && !blocked)
    }

    private func checkInterruptedFrame(_ written: Int) throws {
        changed.lock()
        defer { changed.unlock() }
        if written > 0 && stop == .inputEOF && failure == nil { throw VoiceFailure.output }
    }

    func header() throws -> Bool {
        let header = Array("{\"protocol\":1,\"sampleRate\":16000,\"channels\":1,\"format\":\"s16le\"}\n".utf8)
        var written = 0
        let complete = try header.withUnsafeBytes {
            try writeAll(STDOUT_FILENO, $0, progress: &written, mayWrite: mayWrite)
        }
        if !complete { try checkInterruptedFrame(written) }
        changed.lock()
        defer { changed.unlock() }
        admitted = complete && stop == nil && failure == nil
        return admitted
    }

    private func receive(_ samples: UnsafeBufferPointer<Int16>) {
        changed.lock()
        let accepting = admitted && stop == nil && failure == nil
        changed.unlock()
        guard accepting else { return }

        guard samples.count > 0, samples.count <= voiceByteLimit / MemoryLayout<Int16>.stride,
              samples.baseAddress != nil else {
            fail(.conversion)
            return
        }
        guard writer.try() else {
            fail(.conversion)
            return
        }
        defer { writer.unlock() }
        do {
            // The staged executable targets little-endian Darwin arm64.
            let pcm = UnsafeRawBufferPointer(samples)
            var length = UInt32(pcm.count).littleEndian
            var written = 0
            let prefix = try withUnsafeBytes(of: &length) {
                try writeAll(STDOUT_FILENO, $0, progress: &written, mayWrite: mayWrite)
            }
            var complete = false
            if prefix {
                complete = try writeAll(STDOUT_FILENO, pcm, progress: &written, mayWrite: mayWrite)
            }
            if !complete { try checkInterruptedFrame(written) }
        } catch {
            fail(.output)
        }
    }
}

private final class StopSources {
    private let signalQueue = DispatchQueue(label: "noko.voice.signals")
    private let inputQueue = DispatchQueue(label: "noko.voice.stdin")
    private var signals: [DispatchSourceSignal] = []
    private var input: DispatchSourceRead?
    private var inputFlags: Int32?

    init(_ session: CaptureSession) {
        for number in [SIGTERM, SIGINT] {
            let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
            let registered = DispatchSemaphore(value: 0)
            source.setRegistrationHandler { registered.signal() }
            source.setEventHandler { session.requestStop() }
            source.resume()
            registered.wait()
            signal(number, SIG_IGN)
            signals.append(source)
        }

        // The CLI deliberately uses /dev/null. A directly supplied input pipe
        // is a lifetime signal only; its bytes never carry commands.
        var info = stat()
        guard fstat(STDIN_FILENO, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFIFO) || isatty(STDIN_FILENO) == 1 else { return }
        let flags = fcntl(STDIN_FILENO, F_GETFL)
        guard flags >= 0, fcntl(STDIN_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else {
            session.fail(.input)
            return
        }
        inputFlags = flags
        let source = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: inputQueue)
        source.setEventHandler { [weak self] in
            guard !session.isStopping() else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            let count = buffer.withUnsafeMutableBytes { Darwin.read(STDIN_FILENO, $0.baseAddress, $0.count) }
            if count == 0 {
                session.requestStop(eof: true)
                self?.input?.cancel()
            } else if count < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
                session.fail(.input)
                self?.input?.cancel()
            }
        }
        input = source
        source.resume()
    }

    func finish() throws {
        input?.cancel()
        inputQueue.sync {}
        for source in signals { source.cancel() }
        signalQueue.sync {}
        if let inputFlags, fcntl(STDIN_FILENO, F_SETFL, inputFlags) != 0 {
            throw VoiceFailure.shutdown
        }
    }
}

private func inventory(_ endpoint: CaptureEndpoint) throws {
    let entries = try endpoint.devices()
    // Bound the unescaped text before letting JSONSerialization expand it.
    var remaining = voiceByteLimit - 3
    for entry in entries {
        let size = entry.uid.utf8.count
        guard remaining >= 35, size <= remaining - 35 else { throw VoiceFailure.inventory }
        remaining -= size + 35
        let nameSize = entry.name.utf8.count
        guard nameSize <= remaining else { throw VoiceFailure.inventory }
        remaining -= nameSize
    }
    let rows = entries.map { ["uid": $0.uid, "name": $0.name, "default": $0.isDefault] as [String: Any] }
    var data = try JSONSerialization.data(withJSONObject: rows)
    guard data.count < voiceByteLimit else { throw VoiceFailure.inventory }
    data.append(10)
    var written = 0
    _ = try data.withUnsafeBytes { try writeAll(STDOUT_FILENO, $0, progress: &written) { _, _ in true } }
}

private func capture(_ endpoint: CaptureEndpoint, uid: String?, processing: Bool) throws {
    let session = CaptureSession()
    let sources = StopSources(session)
    var attemptedStart = false
    do {
        if !session.isStopping() {
            let available = try endpoint.devices()
            let selected = available.first { device in
                if let uid { return uid.utf8.elementsEqual(device.uid.utf8) }
                return device.isDefault
            }
            if !session.isStopping() {
                guard let selected else { throw VoiceFailure.selection }
                attemptedStart = true
                try endpoint.start(device: selected, voiceProcessing: processing, callbacks: session.callbacks)
                if !session.isStopping() {
                    try endpoint.check()
                    if try session.header() {
                        endpoint.activate()
                        while !session.waitForStop() { try endpoint.check() }
                    }
                }
            }
        }
    } catch {
        session.fail(error as? VoiceFailure ?? .start)
    }
    if !session.isStopping() { session.requestStop() }
    if attemptedStart {
        do { try endpoint.stop() } catch { session.fail(error as? VoiceFailure ?? .shutdown) }
    }
    do { try sources.finish() } catch { session.fail(.shutdown) }
    try session.result()
}

@main
struct VoiceCapture {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        var failure: VoiceFailure?
        var outputFlags: Int32?
        do {
            let request = try Request(Array(CommandLine.arguments.dropFirst()))
            let flags = fcntl(STDOUT_FILENO, F_GETFL)
            guard flags >= 0, fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw VoiceFailure.output
            }
            outputFlags = flags
            let endpoint = CaptureEndpoint()
            switch request {
            case .devices:
                do { try inventory(endpoint) } catch { throw error as? VoiceFailure ?? .inventory }
            case .capture(let uid, let processing):
                try capture(endpoint, uid: uid, processing: processing)
            }
        } catch {
            failure = error as? VoiceFailure ?? .start
        }
        if let outputFlags, fcntl(STDOUT_FILENO, F_SETFL, outputFlags) != 0, failure == nil {
            failure = .shutdown
        }
        if Darwin.close(STDOUT_FILENO) != 0, failure == nil { failure = .shutdown }
        if let failure {
            // A diagnostic must not prevent exit if its reader stopped draining.
            let flags = fcntl(STDERR_FILENO, F_GETFL)
            if flags >= 0, fcntl(STDERR_FILENO, F_SETFL, flags | O_NONBLOCK) == 0 {
                let message = Array("{\"error\":\"\(failure.rawValue)\"}\n".utf8)
                var written = 0
                _ = try? message.withUnsafeBytes {
                    try writeAll(STDERR_FILENO, $0, progress: &written) { _, blocked in !blocked }
                }
                _ = fcntl(STDERR_FILENO, F_SETFL, flags)
            }
            exit(1)
        }
    }
}
