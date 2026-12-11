use crate::PermissionDomain;

pub(crate) fn status_script() -> &'static str {
    r#"ObjC.import('EventKit'); ObjC.import('Contacts'); ObjC.import('AVFoundation'); ObjC.import('ApplicationServices');
JSON.stringify({calendar: Number($.EKEventStore.authorizationStatusForEntityType(0)), reminders: Number($.EKEventStore.authorizationStatusForEntityType(1)), contacts: Number($.CNContactStore.authorizationStatusForEntityType(0)), microphone: Number($.AVCaptureDevice.authorizationStatusForMediaType($.AVMediaTypeAudio)), accessibility: Boolean($.AXIsProcessTrusted())});"#
}

pub(crate) fn request_script(domain: &PermissionDomain) -> Option<&'static str> {
    match domain.0.as_str() {
        "calendar" | "calendars" => Some(
            r#"ObjC.import('EventKit'); let store = $.EKEventStore.alloc.init; let done = false; let cb = ObjC.block('void', ['bool', 'id'], function(){ done = true; }); if (store.respondsToSelector('requestFullAccessToEventsWithCompletion:')) { store.requestFullAccessToEventsWithCompletion(cb); } else { store.requestAccessToEntityTypeCompletion(0, cb); } for (let i=0; i<1200 && !done; i++) delay(0.1); if (!done) throw Error('timeout');"#,
        ),
        "reminders" => Some(
            r#"ObjC.import('EventKit'); let store = $.EKEventStore.alloc.init; let done = false; let cb = ObjC.block('void', ['bool', 'id'], function(){ done = true; }); if (store.respondsToSelector('requestFullAccessToRemindersWithCompletion:')) { store.requestFullAccessToRemindersWithCompletion(cb); } else { store.requestAccessToEntityTypeCompletion(1, cb); } for (let i=0; i<1200 && !done; i++) delay(0.1); if (!done) throw Error('timeout');"#,
        ),
        "contacts" => Some(
            r#"ObjC.import('Contacts'); let done = false; let cb = ObjC.block('void', ['bool', 'id'], function(){ done = true; }); $.CNContactStore.alloc.init.requestAccessForEntityTypeCompletionHandler(0, cb); for (let i=0; i<1200 && !done; i++) delay(0.1); if (!done) throw Error('timeout');"#,
        ),
        "microphone" => Some(
            r#"ObjC.import('AVFoundation'); let done = false; let cb = ObjC.block('void', ['bool'], function(){ done = true; }); $.AVCaptureDevice.requestAccessForMediaTypeCompletionHandler($.AVMediaTypeAudio, cb); for (let i=0; i<1200 && !done; i++) delay(0.1); if (!done) throw Error('timeout');"#,
        ),
        "accessibility" => Some(
            r#"ObjC.import('ApplicationServices'); $.AXIsProcessTrustedWithOptions($.NSDictionary.dictionaryWithObjectForKey($.kCFBooleanTrue, $.kAXTrustedCheckOptionPrompt));"#,
        ),
        "automation" | "automation:notes" => Some("Application('Notes').name();"),
        "automation:mail" => Some("Application('Mail').name();"),
        "automation:clock" => Some("Application('Clock').name();"),
        "automation:system-events" => Some("Application('System Events').name();"),
        "full_disk_access" | "full-disk-access" => Some(
            r#"Application.currentApplication().includeStandardAdditions = true; Application.currentApplication().doShellScript('/usr/bin/open x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles');"#,
        ),
        _ => None,
    }
}
