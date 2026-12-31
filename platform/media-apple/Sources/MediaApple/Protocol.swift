// The helper accepts this protocol exclusively on its inherited descriptors.
import Foundation

enum ProtocolError: Error {
    case malformed, mismatch, overflow, cancelled, io
}

struct WireReader {
    private(set) var remaining: ArraySlice<UInt8>

    init(_ bytes: [UInt8]) {
        remaining = bytes[...]
    }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, count <= remaining.count else { throw ProtocolError.malformed }
        let value = Array(remaining.prefix(count))
        remaining = remaining.dropFirst(count)
        return value
    }

    mutating func integer(_ width: Int) throws -> UInt64 {
        guard width > 0, width <= 8 else { throw ProtocolError.malformed }
        return try bytes(width).reduce(0) { ($0 << 8) | UInt64($1) }
    }
}

func wireBytes(_ value: UInt64, width: Int) -> [UInt8] {
    (0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

struct Limits: Equatable {
    let memoryMiB, cpus, pids, timeoutSeconds: UInt64

    var memoryBytes: UInt64 { memoryMiB * 1_048_576 }

    init(read: inout WireReader) throws {
        memoryMiB = try read.integer(4)
        cpus = try read.integer(4)
        pids = try read.integer(4)
        timeoutSeconds = try read.integer(4)
        guard (64...8192).contains(memoryMiB), (1...8).contains(cpus),
            (16...256).contains(pids), (1...3600).contains(timeoutSeconds)
        else { throw ProtocolError.malformed }
    }

    func verifyMeasurement(_ record: [UInt8]) throws {
        var read = WireReader(record)
        guard try read.bytes(4) == Array("NMM1".utf8) else { throw ProtocolError.malformed }
        let memory = try read.integer(8)
        let quota = try read.integer(8)
        let period = try read.integer(8)
        let soft = try read.integer(8)
        let hard = try read.integer(8)
        guard read.remaining.isEmpty, memory == memoryBytes,
            (1...1_000_000).contains(period), quota == period * cpus,
            soft == pids, hard == pids else { throw ProtocolError.mismatch }
    }
}

enum Operation: UInt64 {
    case probe = 1, gray, frame, silence, cut, measure
    case ffmpegVersion, ffprobeVersion, filters, encoders, demuxers, protocols
}

struct Invocation {
    static let sentinel = Array("noko-media-apple-1\n".utf8)
    static let requestSize = 297
    static let controlCap = 16_384
    static let headCap = 65_536
    let nonce: [UInt8]
    let hashes: [[UInt8]] // CLI, helper, kernel, init, root, input
    let inputSize: UInt64
    let limits: Limits
    let milliseconds: UInt64
    let operation: Operation
    let stdoutCap, stderrCap: Int
    let arguments: [String]

    // Load one exact frame. Every operation has a fixed list of applicable
    // operands. No command or path can cross the wire.
    init(_ frame: [UInt8]) throws {
        var read = WireReader(frame)
        guard try read.integer(4) == Self.requestSize, frame.count == Self.requestSize + 4,
            try read.bytes(4) == Array("NMA1".utf8) else { throw ProtocolError.malformed }
        nonce = try read.bytes(16)
        hashes = try (0..<6).map { _ in try read.bytes(32) }
        guard nonce.contains(where: { $0 != 0 }),
            hashes.allSatisfy({ $0.contains(where: { $0 != 0 }) }) else { throw ProtocolError.malformed }
        inputSize = try read.integer(8)
        limits = try Limits(read: &read)
        milliseconds = try read.integer(4)
        guard (1...64 * 1024 * 1024).contains(inputSize),
            (1...limits.timeoutSeconds * 1000).contains(milliseconds),
            let op = Operation(rawValue: try read.integer(1)) else { throw ProtocolError.malformed }
        operation = op
        let out = try read.integer(4), err = try read.integer(4)
        let at = Double(bitPattern: try read.integer(8))
        let duration = Double(bitPattern: try read.integer(8))
        let interval = Double(bitPattern: try read.integer(8))
        let noise = Double(bitPattern: try read.integer(8))
        let silence = Double(bitPattern: try read.integer(8))
        let width = try read.integer(4), samples = try read.integer(4)
        guard read.remaining.isEmpty else { throw ProtocolError.malformed }
        guard (op == .frame || op == .cut) ? (0...14_400).contains(at) : at == 0,
            op == .cut ? (duration > 0 && duration <= 14_400 - at) : duration == 0,
            op == .gray ? ((1...600).contains(interval) && (1...10_000).contains(samples)) : (interval == 0 && samples == 0),
            op == .frame ? (2...7680).contains(width) : width == 0,
            op == .silence ? ((-100...0).contains(noise) && (0.05...10).contains(silence)) : (noise == 0 && silence == 0)
        else { throw ProtocolError.malformed }

        let ffmpeg = "/usr/bin/ffmpeg", ffprobe = "/usr/bin/ffprobe"
        let input = "file:/input/media/input"
        let permissions = ["-protocol_whitelist", "file,pipe", "-format_whitelist", "wav,mp3,flac,ogg,mov,matroska,aac"]
        let common = [ffmpeg, "-nostdin", "-hide_banner", "-nostats"] + permissions
        let ffmpegInput = ["-i", input]
        let captured = ["pipe:1"]
        let number: (Double) -> String = { String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), $0) }
        var errLimit = Self.headCap
        switch op {
        case .probe:
            arguments = [ffprobe] + permissions + [input, "-v", "error", "-show_streams", "-show_format", "-of", "json"]
            stdoutCap = Self.headCap
        case .gray:
            let filter = "fps=1/\(number(interval)):round=up,scale=17:16:flags=area,format=gray"
            arguments = common + ffmpegInput + ["-vf", filter, "-frames:v", String(samples), "-f", "rawvideo"] + captured
            stdoutCap = Int(samples) * 17 * 16
        case .frame:
            arguments = common + ["-ss", number(at)] + ffmpegInput +
                ["-vf", "scale=\(width):-2", "-frames:v", "1", "-f", "image2pipe", "-vcodec", "mjpeg"] + captured
            stdoutCap = 10_000_000
        case .silence:
            let filter = "silencedetect=noise=\(number(noise))dB:d=\(number(silence))"
            arguments = common + ffmpegInput + ["-af", filter, "-f", "null"] + captured
            stdoutCap = 0
            errLimit = 4 * 1024 * 1024
        case .cut:
            arguments = common + ["-ss", number(at), "-t", number(duration)] + ffmpegInput +
                ["-vn", "-codec:a", "libmp3lame", "-b:a", "48k", "-f", "mp3"] + captured
            stdoutCap = min(25_000_000, Int((duration * 6000).rounded(.up)) + Self.headCap)
        case .measure:
            arguments = ["/usr/bin/noko-media-measure"]
            stdoutCap = 44
            errLimit = 0
        case .ffmpegVersion, .ffprobeVersion:
            arguments = [op == .ffmpegVersion ? ffmpeg : ffprobe, "-version"]
            stdoutCap = 256 * 1024
        case .filters, .encoders, .demuxers, .protocols:
            let flag: String
            switch op {
            case .filters: flag = "-filters"
            case .encoders: flag = "-encoders"
            case .demuxers: flag = "-demuxers"
            case .protocols: flag = "-protocols"
            default: throw ProtocolError.malformed
            }
            arguments = [ffmpeg, "-hide_banner", flag]
            stdoutCap = 256 * 1024
        }
        stderrCap = errLimit
        guard out == stdoutCap, err == stderrCap else { throw ProtocolError.mismatch }
        if op.rawValue >= Operation.measure.rawValue && inputSize != Self.sentinel.count {
            throw ProtocolError.mismatch
        }
    }
}

// The lifecycle is shared by the linked helper and the synthetic VM test.
protocol GuestProcess: Sendable {
    func create() async throws
    func start() async throws
    func wait() async throws -> UInt32
    func kill() async throws
    func stop() async throws
}

func runGuest(
    _ guest: some GuestProcess,
    check: @escaping @Sendable () throws -> Void,
    recheckFiles: @Sendable () throws -> Void
) async throws -> UInt32 {
    let result: (UInt32, Bool)
    do {
        try check()
        try recheckFiles()
        try await guest.create()
        try check()
        try recheckFiles()
        try await guest.start()
        result = try await withThrowingTaskGroup(of: UInt32.self) { group in
            group.addTask { try await guest.wait() }
            group.addTask {
                while !Task.isCancelled {
                    try check()
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw ProtocolError.cancelled
            }
            do {
                guard let exit = try await group.next() else { throw ProtocolError.io }
                group.cancelAll()
                return (exit, false)
            } catch {
                group.cancelAll()
                try? await guest.kill()
                try await guest.stop()
                return (UInt32.max, true)
            }
        }
    } catch {
        // A VM may exist even when create or start fails. A failed stop
        // escapes to the caller so it cannot produce terminal evidence.
        try? await guest.kill()
        try await guest.stop()
        return UInt32.max
    }
    if !result.1 { try await guest.stop() }
    return result.0
}
