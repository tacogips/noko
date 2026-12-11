import Foundation
import UserNotifications

func respond(_ ok: Bool, result: Any? = nil, code: String? = nil, message: String? = nil) {
    var response: [String: Any] = ["protocolVersion": 1, "ok": ok]
    if let result = result { response["result"] = result }
    if let code = code { response["error"] = ["code": code, "message": message ?? code] }
    if let data = try? JSONSerialization.data(withJSONObject: response, options: [.sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    }
}

let input = FileHandle.standardInput.readDataToEndOfFile()
guard let request = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any],
      let version = request["protocolVersion"] as? Int,
      let operation = request["operation"] as? String else {
    respond(false, code: "INVALID_REQUEST")
    exit(0)
}
guard version == 1 else {
    respond(false, code: "UNSUPPORTED_PROTOCOL")
    exit(0)
}
let operations = ["post", "list", "dismiss", "dismissAll", "settings"]
guard operations.contains(operation) else {
    respond(false, code: "UNSUPPORTED_OPERATION")
    exit(0)
}
let nested = request["arguments"] as? [String: Any] ?? [:]
if CommandLine.arguments.contains("--protocol-check") || (request["dryRun"] as? Bool == true) || (nested["dryRun"] as? Bool == true) {
    respond(true, result: ["operation": operation, "dryRun": true])
    exit(0)
}
let args = request.merging(nested) { _, new in new }
let center = UNUserNotificationCenter.current()
let done = DispatchSemaphore(value: 0)
switch operation {
case "post":
    guard let title = args["title"] as? String, let body = args["body"] as? String else {
        respond(false, code: "INVALID_ARGUMENT", message: "title and body are required")
        break
    }
    let content = UNMutableNotificationContent()
    content.title = title
    content.body = body
    let id = args["id"] as? String ?? UUID().uuidString
    center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { error in
        if let error = error { respond(false, code: "NOTIFICATION_FAILED", message: error.localizedDescription) }
        else { respond(true, result: ["id": id]) }
        done.signal()
    }
    done.wait()
case "list":
    center.getDeliveredNotifications { notifications in
        let values = notifications.map { ["id": $0.request.identifier, "title": $0.request.content.title, "body": $0.request.content.body] }
        respond(true, result: values)
        done.signal()
    }
    done.wait()
case "dismiss":
    guard let id = args["id"] as? String else {
        respond(false, code: "INVALID_ARGUMENT", message: "id is required")
        break
    }
    center.removeDeliveredNotifications(withIdentifiers: [id])
    center.removePendingNotificationRequests(withIdentifiers: [id])
    respond(true, result: ["id": id])
case "dismissAll":
    center.removeAllDeliveredNotifications()
    center.removeAllPendingNotificationRequests()
    respond(true, result: [:])
case "settings":
    center.getNotificationSettings { settings in
        respond(true, result: ["authorizationStatus": settings.authorizationStatus.rawValue])
        done.signal()
    }
    done.wait()
default:
    respond(false, code: "UNSUPPORTED_OPERATION")
}
