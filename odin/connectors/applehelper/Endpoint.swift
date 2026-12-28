import Foundation

struct Delivery: Codable {
    let owner: String
    let id: String
    let title: String
    let body: String
}

struct OutputDevice: Codable, Equatable {
    let id: UInt32
    let name: String
    let uid: String
    let supported: Bool

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && sameText(lhs.name, rhs.name) &&
            sameText(lhs.uid, rhs.uid) && lhs.supported == rhs.supported
    }
}

struct EndTarget: Equatable {
    let identity: String
    let pid: Int32

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.pid == rhs.pid && sameText(lhs.identity, rhs.identity)
    }
}

struct CallButton {
    let process: String
    let role: String
    let title: String
    let enabled: Bool
    let uri: String
    let identity: String
    let pid: Int32
}

func selectedEndButton(_ buttons: [CallButton], uri: String) throws -> Int {
    let choices = buttons.indices.filter { index in
        let button = buttons[index]
        return button.process == "com.apple.FaceTime" && button.role == "AXButton" && button.enabled &&
            (button.title == "End" || button.title == "終了") && sameText(button.uri, uri)
    }
    guard !choices.isEmpty else { throw Refusal.missing }
    guard choices.count == 1 else { throw Refusal.ambiguous }
    let index = choices[0]
    guard validText(buttons[index].identity), buttons[index].pid > 0 else { throw Refusal.unavailable }
    return index
}

protocol Endpoint: AnyObject {
    init(home: String) throws
    func attachments(note: String) throws -> [Attachment]
    func save(_ attachment: Attachment) throws -> Int
    func settings() throws -> UInt8
    func deliveries() throws -> [Delivery]
    func remove(id: String) throws
    func callHandler(uri: String) throws -> String
    func call(uri: String, handler: String) throws
    func endTarget(uri: String) throws -> EndTarget
    func end(uri: String, target: EndTarget) throws
    func devices() throws -> [OutputDevice]
    func play(_ pcm: Data, device: OutputDevice) throws
    func prepared(_ operation: Operation) throws
    func replied(_ request: Request) throws
}

extension Endpoint {
    func prepared(_ operation: Operation) throws {}
    func replied(_ request: Request) throws {}
}

enum Prepared {
    case attachment(Attachment), delivery(String), call(String), end(EndTarget), audio(OutputDevice)

    var identity: String {
        switch self {
        case let .attachment(a): return a.id
        case let .delivery(id): return id
        case let .call(handler): return handler
        case let .end(target): return target.identity
        case let .audio(device): return device.uid
        }
    }
}

func selectedAttachments(_ endpoint: Endpoint, note: String) throws -> [Attachment] {
    let rows = try endpoint.attachments(note: note)
    guard rows.count <= maxItems else { throw Refusal.limit }
    var ids = Set<Data>()
    for row in rows {
        guard row.valid, sameText(row.note, note) else { throw Refusal.changed }
        guard let first = rows.first, sameText(first.account, row.account) else { throw Refusal.changed }
        guard ids.insert(Data(row.id.utf8)).inserted else { throw Refusal.ambiguous }
    }
    return rows
}

func readResult(_ request: Request, _ endpoint: Endpoint) throws -> Data {
    var data = Data()
    switch request.operation {
    case .attachments:
        let rows = try selectedAttachments(endpoint, note: request.selector)
        data.number(rows.count)
        for row in rows { try row.pack(into: &data) }
    case .notifications:
        let rows = try ownNotifications(endpoint.deliveries())
        data.number(rows.count)
        for row in rows {
            try data.text(row.id)
            try data.text(row.title)
            try data.text(row.body)
        }
    case .settings:
        let status = try endpoint.settings()
        guard status <= 4 else { throw Refusal.unavailable }
        data.append(status)
    default:
        throw Refusal.failed
    }
    return data
}

func prepare(_ request: Request, _ endpoint: Endpoint) throws -> Prepared {
    let selector = request.selector
    switch request.operation {
    case .export:
        guard let attachment = request.attachment,
              try selectedAttachments(endpoint, note: selector).contains(attachment) else { throw Refusal.changed }
        return .attachment(attachment)
    case .dismiss:
        guard try ownNotifications(endpoint.deliveries()).contains(where: { sameText($0.id, selector) }) else {
            throw Refusal.missing
        }
        return .delivery(selector)
    case .call: return try .call(endpoint.callHandler(uri: selector))
    case .end: return try .end(endpoint.endTarget(uri: selector))
    case .audio: return try .audio(selectedDevice(endpoint.devices(), selector))
    default: throw Refusal.failed
    }
}

func commit(_ prepared: Prepared, _ request: Request, _ endpoint: Endpoint) throws -> Data {
    let selector = request.selector
    var data = Data()
    switch prepared {
    case let .attachment(attachment):
        guard try selectedAttachments(endpoint, note: selector).contains(attachment) else { throw Refusal.changed }
        let size = try endpoint.save(attachment)
        guard (0...maxAttachment).contains(size) else { throw Refusal.limit }
        guard try selectedAttachments(endpoint, note: selector).contains(attachment) else { throw Refusal.changed }
        data.number(size)
    case let .delivery(id):
        guard try ownNotifications(endpoint.deliveries()).contains(where: { sameText($0.id, id) }) else {
            throw Refusal.changed
        }
        try endpoint.remove(id: id)
        guard try !ownNotifications(endpoint.deliveries()).contains(where: { sameText($0.id, id) }) else {
            throw Refusal.failed
        }
    case let .call(handler):
        guard try sameText(endpoint.callHandler(uri: selector), handler) else { throw Refusal.changed }
        try endpoint.call(uri: selector, handler: handler)
    case let .end(target): try endpoint.end(uri: selector, target: target)
    case let .audio(device):
        guard try selectedDevice(endpoint.devices(), selector) == device else { throw Refusal.changed }
        try endpoint.play(request.pcm, device: device)
        try data.text(device.uid)
        data.number(request.pcm.count / 2)
    }
    return data
}
