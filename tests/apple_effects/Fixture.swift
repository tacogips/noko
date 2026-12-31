import Darwin
import Foundation

// The read-only launch tests opt in with a precreated file in the helper's
// private working directory. Entry is observable before peer or frame checks.
func fixtureProcessEntry() throws {
    let fd = open("fixture/child.entry", O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return }
    guard fd >= 0 else { throw Refusal.failed }
    let bytes = Array("\(getpid())\n".utf8)
    let count = bytes.withUnsafeBytes { buffer in
        var offset = 0
        guard let start = buffer.baseAddress else { return offset }
        while offset < buffer.count {
            let written = write(fd, start.advanced(by: offset), buffer.count - offset)
            if written < 0 && errno == EINTR { continue }
            if written <= 0 { break }
            offset += written
        }
        return offset
    }
    let closed = close(fd)
    guard count == bytes.count, closed == 0 else { throw Refusal.failed }
}

final class FixtureEndpoint: Endpoint {
    struct Store: Codable {
        var attachments: [Attachment]
        var notifications: [Delivery]
        var authorization: UInt8
        var devices: [OutputDevice]
        var buttons: [Button]
    }

    struct Button: Codable {
        let process: String
        let role: String
        let title: String
        let enabled: Bool
        let uri: String
        let stable: String
    }

    let root: URL
    private var storeURL: URL { root.appendingPathComponent("state.json") }

    init(home: String) throws {
        root = URL(fileURLWithPath: home).appendingPathComponent("fixture")
        try mark("launch \(getpid())")
    }

    private func control(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path)
    }

    private func mark(_ event: String) throws {
        let log = root.appendingPathComponent("events").path
        let fd = open(log, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Refusal.failed }
        let bytes = Array((event + "\n").utf8)
        let wrote = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let closed = close(fd)
        guard wrote == bytes.count, closed == 0 else { throw Refusal.failed }
    }

    private func store() throws -> Store {
        try JSONDecoder().decode(Store.self, from: Data(contentsOf: storeURL))
    }

    func attachments(note: String) throws -> [Attachment] {
        try mark("notes read")
        return try store().attachments.filter { sameText($0.note, note) }
    }

    func save(_ attachment: Attachment) throws -> Int {
        try mark("attachment save")
        let bytes = try Data(contentsOf: root.appendingPathComponent("attachment.bin"))
        let fd = open("payload", O_WRONLY | O_EXCL | O_CREAT | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Refusal.failed }
        var actual = bytes
        if control("short") { actual = Data(actual.dropLast()) }
        let success = actual.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let n = write(fd, buffer.baseAddress?.advanced(by: sent), buffer.count - sent)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
        let closed = close(fd) == 0
        guard success, closed else { throw Refusal.failed }
        return bytes.count
    }

    func settings() throws -> UInt8 {
        try mark("settings read")
        return try store().authorization
    }

    func deliveries() throws -> [Delivery] {
        try mark("notifications read")
        let current = try store()
        guard (2...4).contains(current.authorization) else { throw Refusal.permission }
        return current.notifications
    }

    func remove(id: String) throws {
        try mark("dismiss attempt")
        var current = try store()
        current.notifications.removeAll { sameText($0.owner, helperID) && sameText($0.id, id) }
        try JSONEncoder().encode(current).write(to: storeURL, options: .atomic)
    }

    func callHandler(uri: String) throws -> String {
        try mark("call resolve")
        guard !control("bad-handler") else { throw Refusal.unavailable }
        return "fixture.FaceTime"
    }

    func call(uri: String, handler: String) throws {
        try mark("call attempt")
    }

    func endTarget(uri: String) throws -> EndTarget {
        try mark("end resolve")
        let buttons = try store().buttons.map {
            CallButton(process: $0.process, role: $0.role, title: $0.title, enabled: $0.enabled,
                       uri: $0.uri, identity: $0.stable, pid: 1)
        }
        let selected = buttons[try selectedEndButton(buttons, uri: uri)]
        return EndTarget(identity: selected.identity, pid: selected.pid)
    }

    func end(uri: String, target: EndTarget) throws {
        guard try endTarget(uri: uri) == target else { throw Refusal.changed }
        try mark("end attempt")
    }

    func devices() throws -> [OutputDevice] {
        try mark("devices read")
        return try store().devices
    }

    func play(_ pcm: Data, device: OutputDevice) throws {
        try mark("audio start")
        defer { try? mark("audio teardown") }
        try pcm.write(to: root.appendingPathComponent("pcm.bin"), options: .atomic)
        try Data(device.uid.utf8).write(to: root.appendingPathComponent("uid"), options: .atomic)
        if control("hold-audio") {
            let cancellation = Cancellation()
            try mark("audio running")
            while true {
                try cancellation.check()
                usleep(2000)
            }
        }
    }

    func prepared(_ operation: Operation) throws {
        try mark("prepared")
        if control("hold-prepare") {
            while !control("release") { usleep(1000) }
        }
    }

    private func spawnGroupMember() throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Refusal.failed }
        defer { posix_spawn_file_actions_destroy(&actions) }
        for fd in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            let flags = fd == STDIN_FILENO ? O_RDONLY : O_WRONLY
            guard posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", flags, 0) == 0 else {
                throw Refusal.failed
            }
        }
        let program = "/bin/sleep"
        var pid: pid_t = 0
        let result = program.withCString { name in
            "60".withCString { seconds in
                var arguments = [UnsafeMutablePointer(mutating: name), UnsafeMutablePointer(mutating: seconds), nil]
                var environment: [UnsafeMutablePointer<CChar>?] = [nil]
                // With no spawn attributes the descendant inherits the
                // supervised helper's group.
                return posix_spawn(&pid, name, &actions, nil, &arguments, &environment)
            }
        }
        guard result == 0 else { throw Refusal.failed }
        guard getpgid(pid) == getpgrp() else {
            _ = kill(pid, SIGKILL)
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
            throw Refusal.failed
        }
        return pid
    }

    func replied(_ request: Request) throws {
        if control("lost-reply") { exit(7) }
        if control("malformed") {
            FileHandle.standardOutput.write(Data([0, 0, 0, 28, 1, 2, 3, 4]))
            exit(0)
        }
        if control("wrong-selector") || control("trailing-frame") {
            var body = Data()
            try body.text(control("wrong-selector") ? "other-target" : request.selector)
            body.append(2)
            let response = request.makeFrame(kind: 4, body: body)
            try writeFrame(response)
            if control("trailing-frame") { try writeFrame(response) }
            exit(0)
        }
        if control("excess") {
            var length = Data()
            length.number(maxMetadata + 1)
            FileHandle.standardOutput.write(length)
            exit(0)
        }
        if control("stalled") {
            if control("descendant") {
                try mark("descendant \(spawnGroupMember())")
            }
            try mark("stalled")
            while true { usleep(1000) }
        }
        if control("hold-notification-read") &&
            (request.operation == .notifications || request.operation == .settings) {
            // serve has accepted the request and encoded a successful result.
            let parent = getppid()
            try mark("notification read ready")
            while !control("release-notification-read") {
                guard parent > 1, getppid() == parent else { throw Refusal.failed }
                usleep(1000)
            }
            try mark("notification read released")
        }
    }
}
