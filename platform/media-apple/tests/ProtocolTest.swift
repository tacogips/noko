import Foundation

@main
enum ProtocolTest {
    static func request() -> [UInt8] {
        var bytes = wireBytes(UInt64(Invocation.requestSize), width: 4) + Array("NMA1".utf8)
        bytes += [UInt8](repeating: 1, count: 16 + 6 * 32)
        bytes += wireBytes(50029, width: 8)
        for value: UInt64 in [1024, 2, 64, 90, 100] { bytes += wireBytes(value, width: 4) }
        bytes += [2]
        bytes += wireBytes(816, width: 4) + wireBytes(65536, width: 4)
        for value: Double in [0, 0, 2.5, 0, 0] { bytes += wireBytes(value.bitPattern, width: 8) }
        return bytes + wireBytes(0, width: 4) + wireBytes(3, width: 4)
    }

    static func main() async throws {
        let frame = request()
        let call = try Invocation(frame)
        precondition(call.stdoutCap == 816 && call.stderrCap == 65536 && call.inputSize == 50029)
        precondition(call.arguments == [
            "/usr/bin/ffmpeg", "-nostdin", "-hide_banner", "-nostats", "-protocol_whitelist", "file,pipe",
            "-format_whitelist", "wav,mp3,flac,ogg,mov,matroska,aac", "-i", "file:/input/media/input",
            "-vf", "fps=1/2.500000:round=up,scale=17:16:flags=area,format=gray",
            "-frames:v", "3", "-f", "rawvideo", "pipe:1",
        ])
        precondition((try? Invocation(Array(frame.dropLast()))) == nil)
        precondition((try? Invocation(frame + [0])) == nil)
        for offset in [3, 4, 249, 244, 253, 296, 300] {
            var mutated = frame
            mutated[offset] ^= 1
            precondition((try? Invocation(mutated)) == nil)
        }
        var evidence = Array("NMM1".utf8)
        for value: UInt64 in [1073741824, 200000, 100000, 64, 64] { evidence += wireBytes(value, width: 8) }
        try call.limits.verifyMeasurement(evidence)
        for i in 0..<5 {
            var mismatch = evidence
            mismatch[4 + i * 8 + 7] ^= 1
            precondition((try? call.limits.verifyMeasurement(mismatch)) == nil)
        }
        let normal = FakeGuest(fail: "")
        let passed = try await runGuest(normal, check: {}, recheckFiles: {})
        let normalSteps = await normal.steps
        precondition(passed == 0 && normalSteps == ["create", "start", "wait", "stop"])
        let failed = FakeGuest(fail: "start")
        let failure = try await runGuest(failed, check: {}, recheckFiles: {})
        let failureSteps = await failed.steps
        precondition(failure == UInt32.max && failureSteps == ["create", "start", "kill", "stop"])
        let wedged = FakeGuest(fail: "stop")
        let noStop = try? await runGuest(wedged, check: {}, recheckFiles: {})
        precondition(noStop == nil)
    }
}

private actor FakeGuest: GuestProcess {
    private(set) var steps: [String] = []
    let fail: String

    init(fail: String) { self.fail = fail }

    private func step(_ name: String) throws {
        steps.append(name)
        if fail == name { throw ProtocolError.io }
    }

    func create() async throws { try step("create") }
    func start() async throws { try step("start") }
    func wait() async throws -> UInt32 { try step("wait"); return 0 }
    func kill() async throws { try step("kill") }
    func stop() async throws { try step("stop") }
}
