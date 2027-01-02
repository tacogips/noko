import Darwin
import Foundation
import Security

let hostID = "com.tacogips.noko"

func checkedPeer() -> Bool {
    let parent = getppid()
    guard parent > 1, CommandLine.arguments.count == 1,
          ProcessInfo.processInfo.environment.keys.allSatisfy({ $0 == "__CF_USER_TEXT_ENCODING" }),
          Bundle.main.bundleIdentifier == helperID else { return false }
    var input = stat()
    var output = stat()
    guard fstat(STDIN_FILENO, &input) == 0, fstat(STDOUT_FILENO, &output) == 0,
          input.st_mode & S_IFMT == S_IFIFO, output.st_mode & S_IFMT == S_IFIFO else { return false }
    var code: SecCode?
    let attrs = [kSecGuestAttributePid as String: NSNumber(value: parent)] as CFDictionary
    guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return false }
    var requirement: SecRequirement?
    #if FIXTURE
    let text = "identifier \"\(hostID)\" and cdhash H\"\(fixtureHostHash)\""
    #else
    var myself: SecCode?
    var ownImage: SecStaticCode?
    var info: CFDictionary?
    guard SecCodeCopySelf([], &myself) == errSecSuccess, let myself,
          SecCodeCopyStaticCode(myself, [], &ownImage) == errSecSuccess, let ownImage,
          SecCodeCopySigningInformation(ownImage, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
          !team.isEmpty, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
        return false
    }
    let text = "anchor apple generic and identifier \"\(hostID)\" and certificate leaf[subject.OU] = \"\(team)\""
    #endif
    guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
          let requirement else { return false }
    return SecCodeCheckValidity(code, [], requirement) == errSecSuccess && getppid() == parent
}

func serve() throws {
    guard checkedPeer() else { throw Refusal.permission }
    let request = try Request(readFrame())
    #if FIXTURE
    let endpoint = try FixtureEndpoint(home: request.home)
    #else
    let endpoint = try NativeEndpoint(home: request.home)
    #endif
    do {
        let result: Data
        if request.operation.writes {
            let target = try prepare(request, endpoint)
            var prepared = Data()
            try prepared.text(request.selector)
            try prepared.text(target.identity)
            try endpoint.prepared(request.operation)
            try writeFrame(request.makeFrame(kind: 2, body: prepared))
            guard try readFrame() == request.makeFrame(kind: 3, body: prepared) else { throw Refusal.failed }
            try endOfInput()
            result = try commit(target, request, endpoint)
        } else {
            try endOfInput()
            result = try readResult(request, endpoint)
        }
        try endpoint.replied(request)
        try terminalFrame(request, kind: 4, result: result)
    } catch let refusal as Refusal {
        if refusal == .failed { throw refusal }
        try terminalFrame(request, kind: 5, result: Data([refusal.rawValue]))
    }
}

func terminalFrame(_ request: Request, kind: UInt8, result: Data) throws {
    var body = Data()
    try body.text(request.selector)
    body.append(result)
    try writeFrame(request.makeFrame(kind: kind, body: body))
}

do {
    #if FIXTURE
    try fixtureProcessEntry()
    #endif
    _ = signal(SIGPIPE, SIG_IGN)
    try serve()
} catch {
    exit(6)
}
