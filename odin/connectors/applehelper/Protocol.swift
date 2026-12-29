import Darwin
import Foundation

let helperID = "com.tacogips.noko-apple.notifier"
let maxText = 4096
let maxItems = 100
let maxMetadata = 2 * 1024 * 1024
let maxAttachment = 25_165_824
let maxPCM = 320_000

final class Cancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false
    private var sources: [DispatchSourceSignal] = []

    init() {
        for number in [SIGINT, SIGTERM] {
            _ = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [weak self] in
                guard let self else { return }
                self.lock.lock()
                self.requested = true
                self.lock.unlock()
            }
            sources.append(source)
            source.resume()
        }
    }

    deinit { sources.forEach { $0.cancel() } }

    func check() throws {
        lock.lock()
        let stopped = requested
        lock.unlock()
        if stopped { throw Refusal.failed }
    }
}

enum Refusal: UInt8, Error {
    case permission = 1, unavailable, ambiguous, limit, changed, missing, failed
}

enum Operation: UInt8 {
    case attachments = 1, export, notifications, settings, dismiss, call, end, audio

    var writes: Bool {
        switch self {
        case .attachments, .notifications, .settings: return false
        case .export, .dismiss, .call, .end, .audio: return true
        }
    }
}

func validText(_ value: String, empty: Bool = false) -> Bool {
    (empty || !value.isEmpty) && value.utf8.count <= maxText && !value.utf8.contains(0)
}

func sameText(_ left: String, _ right: String) -> Bool {
    left.utf8.elementsEqual(right.utf8)
}

func validLeaf(_ value: String) -> Bool {
    validText(value) && value.utf8.count <= 255 && value != "." && value != ".." &&
        !value.hasPrefix(".noko-export-") &&
        !value.unicodeScalars.contains { "/\\:".unicodeScalars.contains($0) ||
            CharacterSet.controlCharacters.contains($0) }
}

func validTel(_ value: String) -> Bool {
    guard value.hasPrefix("tel:") else { return false }
    var digits = value.utf8.dropFirst(4)
    if digits.first == 43 { digits = digits.dropFirst() }
    return (1...15).contains(digits.count) && digits.allSatisfy { (48...57).contains($0) }
}

struct Input {
    let data: Data
    private(set) var offset = 0

    var atEnd: Bool { offset == data.count }

    mutating func take(_ length: Int) throws -> Data {
        guard (0...data.count - offset).contains(length) else { throw Refusal.failed }
        defer { offset += length }
        return data.subdata(in: offset..<offset + length)
    }

    mutating func number() throws -> Int {
        try take(4).reduce(0) { ($0 << 8) | Int($1) }
    }

    mutating func bytes(limit: Int) throws -> Data {
        let length = try number()
        guard length <= limit else { throw Refusal.limit }
        return try take(length)
    }

    mutating func text(empty: Bool = false) throws -> String {
        guard let value = String(data: try bytes(limit: maxText), encoding: .utf8),
              validText(value, empty: empty) else { throw Refusal.failed }
        return value
    }
}

extension Data {
    mutating func number(_ value: Int) {
        var big = UInt32(value).bigEndian
        Swift.withUnsafeBytes(of: &big) { append(contentsOf: $0) }
    }

    mutating func text(_ value: String) throws {
        guard validText(value, empty: true) else { throw Refusal.limit }
        number(value.utf8.count)
        append(contentsOf: value.utf8)
    }
}

struct Attachment: Codable, Equatable {
    let account: String
    let note: String
    let id: String
    let revision: String
    let filename: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        sameText(lhs.account, rhs.account) && sameText(lhs.note, rhs.note) &&
            sameText(lhs.id, rhs.id) && sameText(lhs.revision, rhs.revision) &&
            sameText(lhs.filename, rhs.filename)
    }

    var valid: Bool {
        [account, note, id, revision].allSatisfy { validText($0) } && validLeaf(filename)
    }

    func pack(into bytes: inout Data) throws {
        for value in [account, note, id, revision, filename] { try bytes.text(value) }
    }
}

struct Request {
    let header: Data
    let operation: Operation
    let home: String
    let selector: String
    let attachment: Attachment?
    let pcm: Data

    init(_ frame: Data) throws {
        var input = Input(data: frame)
        header = try input.take(28)
        guard header[0] == 1, let op = Operation(rawValue: header[1]),
              header[2] == 1, header[3] == 0, header[20] < 128,
              header[20..<28].contains(where: { $0 != 0 }) else { throw Refusal.failed }
        operation = op
        home = try input.text()
        guard home.hasPrefix("/"), !home.hasSuffix("/"),
              home.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ validLeaf(String($0)) }) else { throw Refusal.failed }
        let hasSelector = op != .notifications && op != .settings
        selector = try input.text(empty: !hasSelector)
        if !hasSelector && !selector.isEmpty { throw Refusal.failed }
        if (op == .call || op == .end) && !validTel(selector) { throw Refusal.failed }
        if op == .export {
            let claim = try Attachment(account: input.text(), note: input.text(), id: input.text(),
                                       revision: input.text(), filename: input.text())
            guard claim.valid, sameText(claim.note, selector) else { throw Refusal.failed }
            attachment = claim
        } else {
            attachment = nil
        }
        if op == .audio {
            pcm = try input.bytes(limit: maxPCM)
            guard !pcm.isEmpty, pcm.count.isMultiple(of: 2) else { throw Refusal.failed }
        } else {
            pcm = Data()
        }
        guard input.atEnd else { throw Refusal.failed }
    }

    func makeFrame(kind: UInt8, body: Data) -> Data {
        var reply = header
        reply[2] = kind
        reply.append(body)
        return reply
    }
}

func readExact(_ fd: Int32, _ size: Int) throws -> Data {
    var bytes = Data(count: size)
    try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
        var received = 0
        while received < size {
            let n = read(fd, buffer.baseAddress?.advanced(by: received), size - received)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Refusal.failed }
            received += n
        }
    }
    return bytes
}

func readFrame() throws -> Data {
    var prefix = Input(data: try readExact(STDIN_FILENO, 4))
    let length = try prefix.number()
    guard (28...maxMetadata).contains(length) else { throw Refusal.failed }
    return try readExact(STDIN_FILENO, length)
}

func endOfInput() throws {
    var byte: UInt8 = 0
    while true {
        let n = read(STDIN_FILENO, &byte, 1)
        if n < 0 && errno == EINTR { continue }
        guard n == 0 else { throw Refusal.failed }
        return
    }
}

func writeFrame(_ frame: Data) throws {
    guard frame.count <= maxMetadata else { throw Refusal.limit }
    var encoded = Data()
    encoded.number(frame.count)
    encoded.append(frame)
    try encoded.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
        var sent = 0
        while sent < buffer.count {
            let n = write(STDOUT_FILENO, buffer.baseAddress?.advanced(by: sent), buffer.count - sent)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Refusal.failed }
            sent += n
        }
    }
}

func ownNotifications(_ records: [Delivery]) throws -> [Delivery] {
    let own = records.filter { sameText($0.owner, helperID) }
    guard own.count <= maxItems else { throw Refusal.limit }
    var ids = Set<Data>()
    for row in own {
        guard validText(row.id), validText(row.title, empty: true), validText(row.body, empty: true) else {
            throw Refusal.limit
        }
        guard ids.insert(Data(row.id.utf8)).inserted else { throw Refusal.ambiguous }
    }
    return own
}

func selectedDevice(_ devices: [OutputDevice], _ selector: String) throws -> OutputDevice {
    func folded(_ text: String) -> [UInt8] { text.utf8.map { (65...90).contains($0) ? $0 + 32 : $0 } }
    let exact = devices.filter { sameText($0.name, selector) }
    let matches = exact.isEmpty ? devices.filter { folded($0.name) == folded(selector) } : exact
    guard !matches.isEmpty else { throw Refusal.missing }
    guard matches.count == 1 else { throw Refusal.ambiguous }
    let target = matches[0]
    guard target.supported, validText(target.uid), devices.filter({ sameText($0.uid, target.uid) }).count == 1 else {
        throw Refusal.unavailable
    }
    return target
}
