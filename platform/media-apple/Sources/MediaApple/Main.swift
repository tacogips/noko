import Darwin
import Foundation

enum Control {
    static let evidence: Int32 = 5

    static func frame(
        _ invocation: Invocation, phase: UInt8, payload: [UInt8] = [], deadline: ContinuousClock.Instant
    ) throws {
        let body = [phase] + invocation.nonce + payload
        guard body.count <= Invocation.controlCap else { throw ProtocolError.overflow }
        let bytes = wireBytes(UInt64(body.count), width: 4) + body
        try bytes.withUnsafeBytes { try write(evidence, $0, deadline: deadline) }
    }

    static func nonblocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { throw ProtocolError.io }
    }

    static func write(
        _ fd: Int32, _ bytes: UnsafeRawBufferPointer, deadline: ContinuousClock.Instant, watchingParent: Bool = false
    ) throws {
        var offset = 0
        while offset < bytes.count {
            guard ContinuousClock.now < deadline else { throw ProtocolError.cancelled }
            if watchingParent { try check(deadline) }
            let count = Darwin.write(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN {
                    var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&event, 1, 20)
                    if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                    guard ready > 0, event.revents == Int16(POLLOUT) else { throw ProtocolError.io }
                    continue
                }
            }
            guard count > 0 else { throw ProtocolError.io }
            offset += count
        }
    }

    static func readExact(_ count: Int, until deadline: ContinuousClock.Instant) throws -> [UInt8] {
        guard (0...Invocation.controlCap).contains(count) else { throw ProtocolError.malformed }
        var output = [UInt8](repeating: 0, count: count)
        var at = 0
        while at < count {
            guard ContinuousClock.now < deadline else { throw ProtocolError.cancelled }
            var event = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let ready = poll(&event, 1, 20)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            guard ready > 0, event.revents & Int16(POLLERR | POLLNVAL) == 0 else { throw ProtocolError.io }
            let n = output.withUnsafeMutableBytes {
                Darwin.read(STDIN_FILENO, $0.baseAddress?.advanced(by: at), count - at)
            }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw ProtocolError.cancelled }
            at += n
        }
        return output
    }

    static func check(_ deadline: ContinuousClock.Instant) throws {
        guard ContinuousClock.now < deadline else { throw ProtocolError.cancelled }
        var event = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        let ready = poll(&event, 1, 0)
        if ready < 0 && errno == EINTR { return }
        // Once the exact request or authorization is consumed, any byte or
        // EOF is a stop. Odin holds the pipe open through normal teardown.
        guard ready == 0 else { throw ProtocolError.cancelled }
    }
}

@main
enum Main {
    static func main() async {
        _ = signal(SIGPIPE, SIG_IGN)
        guard CommandLine.arguments.count == 1 else { exit(1) }
        do {
            try Control.nonblocking(STDOUT_FILENO)
            try Control.nonblocking(STDERR_FILENO)
            try Control.nonblocking(Control.evidence)
            let start = ContinuousClock.now
            let handshake = start.advanced(by: .seconds(10))
            let header = try Control.readExact(4, until: handshake)
            var length = WireReader(header)
            guard try length.integer(4) == Invocation.requestSize else { throw ProtocolError.malformed }
            let request = try Invocation(header + Control.readExact(Invocation.requestSize, until: handshake))
            let deadline = start.advanced(by: .milliseconds(Int64(request.milliseconds)))
            let copies = try LocalCopies(request: request, deadline: deadline)
            let guest = try NativeGuest(request, copies: copies, deadline: deadline)
            try Control.frame(request, phase: 1, payload: request.hashes.flatMap { $0 } + guest.settings,
                              deadline: deadline)
            guard try Control.readExact(17, until: deadline) == [1] + request.nonce else {
                throw ProtocolError.mismatch
            }
            var guestExit = try await runGuest(guest, check: {
                try Control.check(deadline)
                guard guest.stdout.healthy && guest.stderr.healthy else { throw ProtocolError.overflow }
            }, recheckFiles: {
                try copies.checkReservation(request)
                try copies.recheck()
            })
            if !guest.stdout.healthy || !guest.stderr.healthy { guestExit = UInt32.max }
            guard close(STDOUT_FILENO) == 0, close(STDERR_FILENO) == 0 else { throw ProtocolError.io }
            let teardown = deadline.advanced(by: .seconds(5))
            try Control.frame(request, phase: 2, payload: wireBytes(UInt64(guestExit), width: 4), deadline: teardown)
            try Control.frame(request, phase: 3, deadline: teardown)
            guard close(Control.evidence) == 0, close(3) == 0, close(4) == 0 else { throw ProtocolError.io }
        } catch {
            exit(1)
        }
    }
}
