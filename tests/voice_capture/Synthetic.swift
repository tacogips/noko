// Offline replacement for Native.swift. The common entry point owns protocol
// output and stop handling. This endpoint makes only private file observations.
import Darwin
import Darwin.crt_externs
import Foundation

private func runtimeEnvironmentKind() -> String {
    guard let entries = _NSGetEnviron().pointee, let first = entries[0] else { return "empty" }
    // CoreFoundation can add its text encoding entry before main. Check the
    // raw vector so a duplicate key cannot disappear into a dictionary.
    guard entries[1] == nil, let entry = String(validatingCString: first),
          entry.range(of: #"\A__CF_USER_TEXT_ENCODING=0x[0-9A-Fa-f]{1,16}:0x[0-9A-Fa-f]{1,16}:0x[0-9A-Fa-f]{1,16}\z"#,
                      options: .regularExpression) != nil else { return "unexpected" }
    return "corefoundation"
}

private struct Scenario: Decodable, Sendable {
    enum Mode: String, Decodable, Sendable {
        case hold, permission, processing, start
        case stallInventory = "stall-inventory"
        case stallStart = "stall-start"
        case deviceLoss = "device-loss"
        case silenceTail = "silence-tail"
    }

    struct Row: Decodable, Sendable {
        let id: UInt32
        let uid: String
        let name: String
        let isDefault: Bool
    }

    struct Run: Decodable, Sendable {
        let value: Int16
        let count: Int
    }

    let rows: [Row]
    let frames: [[Run]]
    let mode: Mode
    let pauseAfter: Int?
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    let directory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()

    func record(_ words: String) {
        lock.lock()
        defer { lock.unlock() }
        let url = directory.appendingPathComponent("voice-events")
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { fatalError("could not open fixture observations") }
        let bytes = Array((words + "\n").utf8)
        let complete = bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
        let closed = Darwin.close(fd)
        guard complete, closed == 0 else { fatalError("could not record fixture observation") }
    }

    var released: Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent("voice-release").path)
    }
}

final class CaptureEndpoint {
    private let log = EventLog()
    private let worker = DispatchQueue(label: "noko.voice.synthetic")
    private let stopWorker = DispatchSemaphore(value: 0)
    private var scenario: Scenario?
    private var callbacks: CaptureCallbacks?

    init() {
        // Darwin's launch stack places the original envp immediately after
        // argv's terminating NULL. CoreFoundation's additions to environ
        // cannot populate an originally empty launch vector.
        let launch = CommandLine.unsafeArgv[Int(CommandLine.argc) + 1] == nil ? "empty" : "present"
        log.record("process \(getpid()) \(getpgrp()) \(launch) \(runtimeEnvironmentKind())")
    }

    func devices() throws -> [VoiceDevice] {
        log.record("inventory")
        let url = log.directory.appendingPathComponent("noko-synthetic-fixture.json")
        let plan = try JSONDecoder().decode(Scenario.self, from: Data(contentsOf: url))
        scenario = plan
        if plan.mode == .stallInventory {
            // Longer than the consumer budget, including time to clean up.
            // This upper bound also covers loss of the test driver.
            _ = stopWorker.wait(timeout: .now() + .seconds(25))
            throw VoiceFailure.inventory
        }
        return plan.rows.map {
            VoiceDevice(id: $0.id, uid: $0.uid, name: $0.name, isDefault: $0.isDefault)
        }
    }

    func start(device: VoiceDevice, voiceProcessing: Bool, callbacks: CaptureCallbacks) throws {
        guard let scenario else { throw VoiceFailure.start }
        self.callbacks = callbacks
        log.record("start \(device.id) \(voiceProcessing)")
        switch scenario.mode {
        case .permission: throw VoiceFailure.permission
        case .processing: throw VoiceFailure.processing
        case .start: throw VoiceFailure.start
        case .stallStart:
            let deadline = DispatchTime.now() + .seconds(25)
            while !callbacks.isStopping() {
                if DispatchTime.now() >= deadline { throw VoiceFailure.start }
                Thread.sleep(forTimeInterval: 0.01)
            }
            log.record("startup-cancelled")
        default: break
        }
    }

    func check() throws {}

    func activate() {
        guard let plan = scenario, let callbacks else { fatalError("missing fixture setup") }
        log.record("activate")
        worker.async { [log, stopWorker] in
            defer { log.record("worker-end") }
            let deadline = DispatchTime.now() + .seconds(25)
            for (index, frame) in plan.frames.enumerated() {
                if plan.pauseAfter == index {
                    log.record("paused")
                    while !log.released {
                        if stopWorker.wait(timeout: .now() + .milliseconds(10)) == .success { return }
                        if DispatchTime.now() >= deadline {
                            callbacks.fail(.start)
                            return
                        }
                    }
                }
                guard !callbacks.isStopping() else { return }
                let samples = frame.flatMap { Array(repeating: $0.value, count: $0.count) }
                log.record("begin \(index) \(samples.count)")
                samples.withUnsafeBufferPointer { callbacks.receive($0) }
                log.record("end \(index)")
            }
            if plan.mode == .deviceLoss {
                log.record("device-loss")
                callbacks.fail(.deviceLost)
                return
            }
            if plan.mode == .silenceTail {
                let silence = [Int16](repeating: 0, count: 173)
                silence.withUnsafeBufferPointer { callbacks.receive($0) }
                log.record("tail")
                while stopWorker.wait(timeout: .now() + .milliseconds(10)) == .timedOut {
                    guard !callbacks.isStopping() else { return }
                    if DispatchTime.now() >= deadline {
                        callbacks.fail(.start)
                        return
                    }
                    silence.withUnsafeBufferPointer { callbacks.receive($0) }
                }
                return
            }
            log.record("holding")
            if stopWorker.wait(timeout: deadline) == .timedOut { callbacks.fail(.start) }
        }
    }

    func stop() throws {
        log.record("stop")
        stopWorker.signal()
        worker.sync {}
        callbacks = nil
        scenario = nil
        log.record("joined")
    }
}
