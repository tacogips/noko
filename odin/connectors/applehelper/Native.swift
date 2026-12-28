import AppKit
import ApplicationServices
import Darwin
import Foundation
import OSAKit
import Security
import UserNotifications

final class NativeEndpoint: Endpoint {
    let home: String
    let cancellation = Cancellation()
    private var preparedButton: AXUIElement?

    init(home: String) throws {
        self.home = home
    }

    private func notesAccess() throws {
        try cancellation.check()
        let target = NSAppleEventDescriptor(bundleIdentifier: "com.apple.Notes")
        guard let desc = target.aeDesc else { throw Refusal.unavailable }
        let answer = AEDeterminePermissionToAutomateTarget(desc, typeWildCard, typeWildCard, false)
        guard answer == noErr else {
            throw answer == -1743 || answer == -1744 ? Refusal.permission : Refusal.unavailable
        }
    }

    private func notes(_ source: String) throws -> Data {
        try notesAccess()
        guard let language = OSALanguage(forName: "JavaScript") else { throw Refusal.unavailable }
              let script = OSAScript(source: source, language: language)
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        try cancellation.check()
        guard error == nil, let text = result?.stringValue else { throw Refusal.unavailable }
        guard text.utf8.count <= maxMetadata else { throw Refusal.limit }
        return Data(text.utf8)
    }

    private func literal<T: Encodable>(_ value: T) throws -> String {
        let bytes = try JSONEncoder().encode(value)
        // JSON permits literal line/paragraph separators, which older JXA
        // engines treat as line breaks in a source string.
        return String(decoding: bytes, as: UTF8.self)
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static let membership = """
    const app = Application('com.apple.Notes');
    function uniqueNote(id) {
      const accounts = app.accounts();
      if (accounts.length > 100) return {code: 4};
      let note = null, account = '';
      const accountIDs = new Set();
      for (const entry of accounts) {
        const accountID = entry.id();
        if (typeof accountID !== 'string' || !accountID || accountIDs.has(accountID)) return {code: 3};
        accountIDs.add(accountID);
        const found = entry.notes.whose({id: id})();
        if (found.length > 1 || (found.length === 1 && note !== null)) return {code: 3};
        if (found.length === 1) { note = found[0]; account = accountID; }
      }
      if (note === null) return {code: 6};
      if (note.id() !== id) return {code: 5};
      if (note.passwordProtected() !== false) return {code: 1};
      return {code: 0, note, account};
    }
    function inventory(target, id) {
      const modification = target.note.modificationDate();
      if (!(modification instanceof Date) || !Number.isFinite(modification.getTime())) return {code: 5};
      const members = target.note.attachments();
      if (members.length > 100) return {code: 4};
      const rows = [];
      const seen = new Set();
      for (const member of members) {
        const item = member.id();
        if (typeof item !== 'string' || !item || seen.has(item)) return {code: 3};
        seen.add(item);
        if (member.container().id() !== id) return {code: 5};
        const updated = member.modificationDate();
        const name = member.name();
        if (!(updated instanceof Date) || !Number.isFinite(updated.getTime()) ||
            typeof name !== 'string' || name.length > 255) return {code: 5};
        rows.push({account:target.account, note:id, id:item,
                   revision:modification.toISOString() + '/' + updated.toISOString(), filename:name});
      }
      return {code: 0, rows, members};
    }
    """

    func attachments(note: String) throws -> [Attachment] {
        struct Result: Decodable { let code: UInt8; let rows: [Attachment]? }
        let data = try notes("""
        \(Self.membership)
        const id = \(literal(note));
        const target = uniqueNote(id);
        const result = target.code === 0 ? inventory(target, id) : target;
        JSON.stringify({code:result.code, rows:result.rows});
        """)
        let result = try JSONDecoder().decode(Result.self, from: data)
        guard result.code == 0, let rows = result.rows else {
            throw Refusal(rawValue: result.code) ?? .failed
        }
        return rows
    }

    func save(_ attachment: Attachment) throws -> Int {
        let cwd = FileManager.default.currentDirectoryPath
        let parent = home + "/.noko/apple/exports/"
        guard cwd.hasPrefix(parent) else { throw Refusal.permission }
        let leaf = cwd.dropFirst(parent.count)
        let prefix = ".noko-export-"
        guard leaf.hasPrefix(prefix), leaf.utf8.count == prefix.utf8.count + 32,
              leaf.dropFirst(prefix.count).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Refusal.permission
        }
        let destination = cwd + "/payload"
        let result = try notes("""
        \(Self.membership)
        const expected = \(literal(attachment));
        function save() {
          const target = uniqueNote(expected.note);
          if (target.code !== 0) return String(target.code);
          const result = inventory(target, expected.note);
          if (result.code !== 0) return String(result.code);
          const index = result.rows.findIndex(row =>
             Object.keys(expected).every(key => row[key] === expected[key]));
          if (index < 0) return '5';
          app.save(result.members[index], {in: Path(\(literal(destination)))});
          return '0';
        }
        save();
        """)
        guard result == Data([48]) else {
            throw UInt8(String(decoding: result, as: UTF8.self)).flatMap(Refusal.init(rawValue:)) ?? .failed
        }
        let fd = open("payload", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Refusal.failed }
        var info = stat()
        let valid = fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFREG &&
            info.st_nlink == 1 && info.st_uid == geteuid() && info.st_size >= 0
        let secured = valid && fchmod(fd, S_IRUSR | S_IWUSR) == 0
        let closed = close(fd) == 0
        guard secured, closed else { throw Refusal.failed }
        guard info.st_size <= maxAttachment else { throw Refusal.limit }
        return Int(info.st_size)
    }

    // Keep callback-owned storage alive until the system has delivered it.
    // Cancellation stops follow-up work and the supervisor bounds a stuck API.
    func notificationValue<T: Sendable>(_ start: (@escaping @Sendable (T) -> Void) -> Void) throws -> T {
        let box = CallbackValue<T>()
        start { box.set($0) }
        let value = box.wait()
        try cancellation.check()
        return value
    }

    func settings() throws -> UInt8 {
        try cancellation.check()
        let center = UNUserNotificationCenter.current()
        return try notificationValue { done in
            center.getNotificationSettings { settings in
                done(UInt8(exactly: settings.authorizationStatus.rawValue) ?? 255)
            }
        }
    }

    func deliveries() throws -> [Delivery] {
        guard (2...4).contains(try settings()) else { throw Refusal.permission }
        let center = UNUserNotificationCenter.current()
        return try notificationValue { done in
            center.getDeliveredNotifications { notifications in
                // One sentinel exceeds the shared count limit without copying the entire list.
                done(notifications.prefix(maxItems + 1).map {
                    Delivery(owner: helperID, id: $0.request.identifier,
                             title: $0.request.content.title, body: $0.request.content.body)
                })
            }
        }
    }

    func remove(id: String) throws {
        guard (2...4).contains(try settings()) else { throw Refusal.permission }
        try cancellation.check()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
    }

    func callHandler(uri: String) throws -> String {
        try cancellation.check()
        guard validTel(uri), let url = URL(string: uri),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: url),
              Bundle(url: handler)?.bundleIdentifier == "com.apple.FaceTime" else { throw Refusal.unavailable }
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let signer = "anchor apple and identifier \"com.apple.FaceTime\"" as CFString
        guard SecStaticCodeCreateWithPath(handler as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signer, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) ==
                errSecSuccess else { throw Refusal.unavailable }
        return handler.path
    }

    func call(uri: String, handler: String) throws {
        guard try sameText(callHandler(uri: uri), handler), let url = URL(string: uri) else { throw Refusal.changed }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        let accepted: Bool = try notificationValue { done in
            NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: handler),
                                    configuration: configuration) { application, error in
                done(application != nil && error == nil)
            }
        }
        guard accepted else { throw Refusal.failed }
    }

    private func ax(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
        var answer: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, key as CFString, &answer)
        if status == .attributeUnsupported || status == .noValue { return nil }
        guard status == .success else { throw Refusal.unavailable }
        return answer
    }

    private func faceTime() throws -> pid_t {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.FaceTime")
        guard !running.isEmpty else { throw Refusal.missing }
        guard running.count == 1 else { throw Refusal.ambiguous }
        let pid = running[0].processIdentifier
        let attrs = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString("anchor apple and identifier \"com.apple.FaceTime\"" as CFString,
                                             [], &requirement) == errSecSuccess, let requirement,
              SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { throw Refusal.unavailable }
        return pid
    }

    private func findEnd(uri: String) throws -> (EndTarget, AXUIElement) {
        try cancellation.check()
        guard AXIsProcessTrusted() else { throw Refusal.permission }
        let pid = try faceTime()
        let app = AXUIElementCreateApplication(pid)
        let number = String(uri.dropFirst(4))
        let windows = try ax(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        var count = 1
        var matches: [(CallButton, AXUIElement)] = []
        var matchingWindows = 0
        for window in windows {
            var buttons: [(role: String, title: String, enabled: Bool, id: String, element: AXUIElement)] = []
            var destinations = 0
            func visit(_ element: AXUIElement, depth: Int) throws {
                count += 1
                guard count <= 500, depth <= 6 else { throw Refusal.limit }
                try cancellation.check()
                guard let role = try ax(element, kAXRoleAttribute) as? String else { throw Refusal.unavailable }
                if role == kAXStaticTextRole {
                    let value = try ax(element, kAXValueAttribute) as? String ?? ""
                    if sameText(value, number) || sameText(value, uri) { destinations += 1 }
                }
                if role == kAXButtonRole {
                    let title = try ax(element, kAXTitleAttribute) as? String ?? ""
                    let enabled = try ax(element, kAXEnabledAttribute) as? Bool ?? false
                    let id = try ax(element, kAXIdentifierAttribute) as? String ?? ""
                    buttons.append((role, title, enabled, id, element))
                }
                let children = try ax(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
                guard children.count <= 500 - count else { throw Refusal.limit }
                for child in children { try visit(child, depth: depth + 1) }
            }
            try visit(window, depth: 1)
            if destinations == 0 { continue }
            matchingWindows += 1
            guard matchingWindows == 1, destinations == 1 else { throw Refusal.ambiguous }
            let windowID = try ax(window, kAXIdentifierAttribute) as? String ?? ""
            for button in buttons {
                let identity = validText(windowID) && validText(button.id) ?
                    String(windowID.utf8.count) + ":" + windowID + button.id : ""
                matches.append((CallButton(process: "com.apple.FaceTime", role: button.role,
                                           title: button.title, enabled: button.enabled,
                                           uri: uri, identity: identity, pid: pid), button.element))
            }
        }
        let index = try selectedEndButton(matches.map { $0.0 }, uri: uri)
        let (choice, element) = matches[index]
        return (EndTarget(identity: choice.identity, pid: choice.pid), element)
    }

    func endTarget(uri: String) throws -> EndTarget {
        let (target, button) = try findEnd(uri: uri)
        preparedButton = button
        return target
    }

    func end(uri: String, target: EndTarget) throws {
        let (current, button) = try findEnd(uri: uri)
        guard let preparedButton, CFEqual(preparedButton, button), current == target else { throw Refusal.changed }
        try cancellation.check()
        guard AXUIElementPerformAction(button, kAXPressAction as CFString) == .success else { throw Refusal.failed }
    }

    func devices() throws -> [OutputDevice] {
        try cancellation.check()
        return try nativeDevices()
    }

    func play(_ pcm: Data, device: OutputDevice) throws {
        try nativePlayback(pcm, device: device, cancellation: cancellation)
    }
}

private final class CallbackValue<T: Sendable>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: T?

    func set(_ value: T) {
        lock.lock()
        self.value = value
        lock.unlock()
        semaphore.signal()
    }

    func wait() -> T {
        // AppKit completion handlers can run on the main run loop.
        while semaphore.wait(timeout: .now()) != .success {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        lock.lock()
        defer { lock.unlock() }
        return value!
    }
}
