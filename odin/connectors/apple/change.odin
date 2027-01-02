// The operations that change something, and Clock's alarms.
package connector_apple

import "core:mem"
import "core:unicode/utf8"

// The operations whose failure says whether something may have changed (W3).
@(private)
changes :: proc(op: Operation) -> bool {
	return COMMANDS[op].effect != .Read && op != .Permissions_Request
}

// The result holds no text of an app.
@(private)
NO_APP_TEXT :: bit_set[Operation] {
	.Permissions_Status,
	.Permissions_Request,
	.Calendar_Delete,
	.Reminders_Delete,
	.Notes_Move,
	.Notes_Delete,
	.Notes_Delete_Folder,
	.Mail_Set_Read,
	.Mail_Set_Flagged,
	.Mail_Move,
	.Mail_Delete,
	.Notifications_Post,
	.Alarms_Delete,
	.Attachments_Export,
	.Notifications_Settings,
	.Notifications_Dismiss,
	.Phone_Call,
	.Phone_End,
}

@(private)
MAYBE_CHANGED :: "The change may have been made. Look before you repeat it."
@(private)
MAYBE_AFTER_DIALOG :: "No answer in time. If macOS shows a permission dialog, answer it. The change may have been made: look before you repeat it."

@(private)
Alarm :: struct {
	label, time: string,
	enabled:     bool,
}

@(private)
not_sent :: proc(f: Failure) -> Failure {
	out := f
	out.untouched = true
	return out
}

// Reads --body-file before any process starts. The text is allocated with
// allocator and lives as long as the request.
@(private)
load_body :: proc(sys: ^System, r: ^Request, allocator: mem.Allocator) -> Failure {
	path, given := r.body_file.?
	if !given {return {status = .Ok}}
	bytes := make([dynamic]u8, allocator)
	switch sys.load(sys.ctx, path, MAX_BODY, &bytes) {
	case .Ok:
	case .Too_Large: return {status = .Too_Large, message = "The body is larger than 1 MiB.", untouched = true}
	case .Memory: return not_sent(failure(.Memory))
	case .Unsupported: return not_sent(failure(.Platform))
	case .Failed, .Launch, .Timeout, .Setup: return {status = .Usage, message = "The body file cannot be read."}
	}
	text := string(bytes[:])
	if !utf8.valid_string(text) {return {status = .Usage, message = "The body file is not UTF-8."}}
	r.body = text
	return {status = .Ok}
}

// A script without a row of its own answers true; anything else is no proof.
@(private = "file")
done :: proc(sys: ^System, r: ^Request, body: string, allocator: mem.Allocator) -> ([]u8, Failure) {
	data, f := plain(sys, r, body, bool, allocator)
	if f.status == .Ok && string(data) != "true" {return nil, failure(.Native)}
	return data, f
}

@(private)
change :: proc(sys: ^System, r: ^Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	#partial switch r.op {
	case .Calendar_Create: return plain(sys, r, CALENDAR_CREATE, Event, allocator)
	case .Calendar_Update: return plain(sys, r, CALENDAR_UPDATE, Event, allocator)
	case .Calendar_Delete: return done(sys, r, CALENDAR_DELETE, allocator)
	case .Reminders_Create: return plain(sys, r, REMINDERS_CREATE, Reminder, allocator)
	case .Reminders_Update: return plain(sys, r, REMINDERS_UPDATE, Reminder, allocator)
	case .Reminders_Delete: return done(sys, r, REMINDERS_DELETE, allocator)
	case .Notes_Create: return plain(sys, r, NOTES_CREATE, Named, allocator)
	case .Notes_Replace: return plain(sys, r, NOTES_REPLACE, Named, allocator)
	case .Notes_Move: return done(sys, r, NOTES_MOVE, allocator)
	case .Notes_Delete: return done(sys, r, NOTES_DELETE, allocator)
	case .Notes_Create_Folder: return plain(sys, r, NOTES_CREATE_FOLDER, Named, allocator)
	case .Notes_Delete_Folder: return done(sys, r, NOTES_DELETE_FOLDER, allocator)
	case .Mail_Set_Read: return done(sys, r, MAIL_SET_READ, allocator)
	case .Mail_Set_Flagged: return done(sys, r, MAIL_SET_FLAGGED, allocator)
	case .Mail_Move: return done(sys, r, MAIL_MOVE, allocator)
	case .Mail_Delete: return done(sys, r, MAIL_DELETE, allocator)
	case .Notifications_Post: return done(sys, r, NOTIFICATIONS_POST, allocator)
	case .Alarms_List: return plain(sys, r, ALARMS_LIST, []Alarm, allocator)
	case .Alarms_Create: return plain(sys, r, ALARMS_CREATE, Alarm, allocator)
	case .Alarms_Update: return plain(sys, r, ALARMS_UPDATE, Alarm, allocator)
	case .Alarms_Toggle: return plain(sys, r, ALARMS_TOGGLE, Alarm, allocator)
	case .Alarms_Delete: return done(sys, r, ALARMS_DELETE, allocator)
	}
	return nil, not_sent(failure(.Native))
}
