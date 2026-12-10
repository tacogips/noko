use crate::{ArgumentDoc, SchemaEntry};
use noko_plugin_apple_gql::{OperationKind, TypeRef};

fn entry(
    kind: OperationKind,
    name: &str,
    description: &str,
    args: &[(&str, &str)],
    result: &str,
    destructive: bool,
) -> SchemaEntry {
    SchemaEntry {
        name: name.into(),
        kind,
        description: description.into(),
        arguments: args
            .iter()
            .map(|(name, ty)| ArgumentDoc {
                name: (*name).into(),
                ty: TypeRef::parse(ty).expect("static argument type"),
            })
            .collect(),
        return_type: TypeRef::parse(result).expect("static result type"),
        destructive,
    }
}

pub(crate) fn catalog() -> Vec<SchemaEntry> {
    use OperationKind::{Mutation as M, Query as Q};
    let page = &[("first", "Int"), ("after", "String")];
    let filtered = &[
        ("filter", "CalendarFilter"),
        ("first", "Int"),
        ("after", "String"),
    ];
    let id = &[("id", "ID!")];
    let input = &[("input", "JSON!")];
    let query = &[("query", "String!")];
    let mut entries = vec![
        entry(
            Q,
            "permissionsStatus",
            "List permission states.",
            &[],
            "JSON",
            false,
        ),
        entry(
            Q,
            "calendarSources",
            "List calendar sources.",
            &[],
            "JSON",
            false,
        ),
        entry(Q, "calendars", "List calendars.", &[], "JSON", false),
        entry(
            Q,
            "calendarEvents",
            "List calendar events.",
            filtered,
            "JSON",
            false,
        ),
        entry(Q, "reminders", "List reminders.", filtered, "JSON", false),
        entry(
            Q,
            "notesAccounts",
            "List notes accounts.",
            &[],
            "JSON",
            false,
        ),
        entry(
            Q,
            "notesFolders",
            "List notes folders.",
            &[("account", "ID")],
            "JSON",
            false,
        ),
        entry(
            Q,
            "notes",
            "List notes in a folder.",
            &[("folder", "ID"), ("first", "Int"), ("after", "String")],
            "JSON",
            false,
        ),
        entry(Q, "note", "Get a note.", id, "JSON", false),
        entry(Q, "searchNotes", "Search notes.", query, "JSON", false),
        entry(Q, "mailAccounts", "List mail accounts.", &[], "JSON", false),
        entry(
            Q,
            "mailboxes",
            "List mailboxes.",
            &[("account", "ID")],
            "JSON",
            false,
        ),
        entry(
            Q,
            "mailMessages",
            "List messages in a mailbox.",
            &[("mailbox", "ID!"), ("first", "Int"), ("after", "String")],
            "JSON",
            false,
        ),
        entry(Q, "mailMessage", "Get a mail message.", id, "JSON", false),
        entry(
            Q,
            "notifications",
            "List notifications.",
            page,
            "JSON",
            false,
        ),
        entry(
            Q,
            "notificationSettings",
            "Get notification settings.",
            &[],
            "JSON",
            false,
        ),
        entry(Q, "alarms", "List alarms.", &[], "JSON", false),
        entry(Q, "contacts", "Search contacts.", query, "JSON", false),
        entry(Q, "audioDevices", "List audio devices.", &[], "JSON", false),
        entry(
            M,
            "requestPermissions",
            "Request permission for domains.",
            &[("domains", "[String!]!")],
            "JSON",
            false,
        ),
        entry(
            M,
            "saveCalendarEvent",
            "Save a calendar event.",
            input,
            "JSON",
            false,
        ),
        entry(
            M,
            "removeCalendarEvent",
            "Remove a calendar event.",
            id,
            "Boolean",
            true,
        ),
        entry(M, "saveReminder", "Save a reminder.", input, "JSON", false),
        entry(
            M,
            "removeReminder",
            "Remove a reminder.",
            id,
            "Boolean",
            true,
        ),
        entry(M, "createNote", "Create a note.", input, "JSON", false),
        entry(M, "replaceNote", "Replace a note.", input, "JSON", true),
        entry(M, "moveNote", "Move a note.", input, "JSON", false),
        entry(M, "deleteNote", "Delete a note.", id, "Boolean", true),
        entry(
            M,
            "createNotesFolder",
            "Create a notes folder.",
            input,
            "JSON",
            false,
        ),
        entry(
            M,
            "deleteNotesFolder",
            "Delete a notes folder.",
            id,
            "Boolean",
            true,
        ),
        entry(
            M,
            "setMailRead",
            "Set a message read state.",
            input,
            "JSON",
            false,
        ),
        entry(
            M,
            "setMailFlagged",
            "Set a message flagged state.",
            input,
            "JSON",
            false,
        ),
        entry(
            M,
            "moveMailMessage",
            "Move a mail message.",
            input,
            "JSON",
            false,
        ),
        entry(
            M,
            "deleteMailMessage",
            "Delete a mail message.",
            input,
            "Boolean",
            true,
        ),
        entry(
            M,
            "postNotification",
            "Post a notification.",
            input,
            "JSON",
            false,
        ),
        entry(
            M,
            "dismissNotification",
            "Dismiss a notification.",
            id,
            "Boolean",
            true,
        ),
        entry(
            M,
            "dismissAllNotifications",
            "Dismiss all notifications.",
            &[],
            "Boolean",
            true,
        ),
        entry(M, "createAlarm", "Create an alarm.", input, "JSON", false),
        entry(M, "toggleAlarm", "Toggle an alarm.", input, "JSON", false),
        entry(M, "updateAlarm", "Update an alarm.", input, "JSON", false),
        entry(M, "deleteAlarm", "Delete an alarm.", id, "Boolean", true),
        entry(
            M,
            "placeCall",
            "Place a phone call.",
            &[("number", "String!")],
            "JSON",
            false,
        ),
    ];
    for (name, description) in [
        ("answerCall", "Answer a phone call."),
        ("declineCall", "Decline a phone call."),
        ("endCall", "End a phone call."),
        ("muteCall", "Mute a phone call."),
        ("unmuteCall", "Unmute a phone call."),
        ("holdCall", "Hold a phone call."),
        ("resumeCall", "Resume a phone call."),
    ] {
        entries.push(entry(M, name, description, &[], "JSON", false));
    }
    entries
}
