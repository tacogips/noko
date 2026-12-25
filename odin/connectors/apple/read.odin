// One operation from a checked request to the rendered data.
package connector_apple

import "base:runtime"
import "core:encoding/json"
import "core:mem"
import "core:strings"

@(private)
Reply :: struct($T: typeid) {
	ok:     bool,
	reason: string,
	number: i64,
	value:  T,
}

@(private)
Page_Reply :: struct($T: typeid) {
	items: []T,
	more:  bool,
}

@(private)
Event :: struct {
	id, title, start, end: string,
	all_day:               bool,
}

@(private)
Reminder :: struct {
	id, title: string,
	completed: bool,
	due:       Maybe(string),
}

@(private)
Named :: struct {
	id, name: string,
}

@(private)
Note :: struct {
	id, name:          string,
	modification_date: Maybe(string) `json:"modificationDate"`,
}

@(private)
Note_Body :: struct {
	id, name, body: string,
}

@(private)
Note_Hit :: struct {
	id, name, snippet: string,
}

@(private)
Mailbox :: struct {
	id, name, account: string,
}

@(private)
Subject :: struct {
	id, subject: string,
}

@(private)
Message_Source :: struct {
	id, subject, source: string,
}

@(private)
Message :: struct {
	id, subject, body: string,
}

@(private)
Codes :: struct {
	calendar, reminders, contacts, microphone: i64,
	accessibility:                             bool,
}

@(private)
Permission_Entry :: struct {
	domain, state: string,
}

@(private)
Page :: struct($T: typeid) {
	items:       []T,
	next_cursor: Maybe(string),
}

// Latches any failed allocation, so that a half-built value is never used.
// lifetime: lives on the stack of read and outlives its allocator.
@(private = "file")
Watched :: struct {
	backing: mem.Allocator,
	failed:  bool,
}

@(private = "file")
watched_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	w := (^Watched)(data)
	out, err := w.backing.procedure(w.backing.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if err != nil {w.failed = true}
	}
	return out, err
}

@(private = "file")
permission_failure :: proc(op: Operation, state: i64) -> Failure {
	f := Failure{status = .Permission}
	#partial switch op {
	case .Calendar_Sources, .Calendar_List, .Calendar_Events:
		switch state {
		case 0: f.message = "noko may not read this yet. Run: noko apple permissions request --domain calendar"
		case 4: f.message = "Only adding is allowed. Run: noko apple permissions request --domain calendar"
		case: f.message = "Allow full access in System Settings, Privacy & Security, Calendars."
		}
	case .Reminders_List:
		switch state {
		case 0: f.message = "noko may not read this yet. Run: noko apple permissions request --domain reminders"
		case 4: f.message = "Only adding is allowed. Run: noko apple permissions request --domain reminders"
		case: f.message = "Allow full access in System Settings, Privacy & Security, Reminders."
		}
	case .Mail_Accounts, .Mail_Mailboxes, .Mail_Messages, .Mail_Get:
		f.message = "Allow control of Mail in System Settings, Privacy & Security, Automation."
	case:
		f.message = "Allow control of Notes in System Settings, Privacy & Security, Automation."
	}
	return f
}

// The number of an Apple Event error.
@(private = "file")
event_failure :: proc(op: Operation, number: i64) -> Failure {
	switch number {
	case -1743, -1744: return permission_failure(op, -1)
	case -1728, -1719: return failure(.Not_Found)
	case -600, -609, -10810, -10827: return failure(.App)
	case -1712: return failure(.Event_Timeout)
	}
	return failure(.Native)
}

// Runs the script of the request once and decodes its reply.
@(private = "file")
exchange :: proc(sys: ^System, r: ^Request, body: string, $T: typeid, allocator: mem.Allocator) -> (value: T, f: Failure) {
	script := strings.builder_make(allocator)
	whole := write_input(&script, r)
	for part in ([3]string{SCRIPT_HEAD, body, SCRIPT_TAIL}) {
		whole = strings.write_string(&script, part) == len(part) && whole
	}
	if !whole {return value, failure(.Memory)}
	output := make([dynamic]u8, allocator)
	row := COMMANDS[r.op]
	switch sys.run(sys.ctx, strings.to_string(script), {row.timeout, row.output}, &output) {
	case .Ok:
	case .Failed: return value, failure(.Native)
	case .Launch: return value, failure(.App)
	case .Timeout: return value, failure(.Timeout)
	case .Too_Large: return value, failure(.Too_Large)
	case .Memory: return value, failure(.Memory)
	case .Unsupported: return value, failure(.Platform)
	}
	reply: Reply(T)
	if err := json.unmarshal(output[:], &reply, allocator = allocator); err != nil {
		code, is_syntax := err.(json.Error)
		return value, failure(.Memory if is_syntax && code == .Out_Of_Memory else .Native)
	}
	if reply.ok {return reply.value, {status = .Ok}}
	switch reply.reason {
	case "permission":
		when MUTANT == "denied_as_empty" {return value, {status = .Ok}}
		return value, permission_failure(r.op, reply.number)
	case "changed": return value, failure(.Changed)
	case "too_large": return value, failure(.Too_Large)
	case "not_found": return value, failure(.Not_Found)
	case "timeout": return value, failure(.Timeout)
	case "event": return value, event_failure(r.op, reply.number)
	}
	return value, failure(.Native)
}

@(private = "file")
encode :: proc(value: $T, allocator: mem.Allocator) -> ([]u8, Failure) {
	data, err := json.marshal(value, allocator = allocator)
	if err != nil {
		_, memory := err.(runtime.Allocator_Error)
		return nil, failure(.Memory if memory else .Native)
	}
	return data, {status = .Ok}
}

@(private = "file")
plain :: proc(sys: ^System, r: ^Request, body: string, $T: typeid, allocator: mem.Allocator) -> ([]u8, Failure) {
	value, f := exchange(sys, r, body, T, allocator)
	if f.status != .Ok {return nil, f}
	return encode(value, allocator)
}

@(private = "file")
paged :: proc(sys: ^System, r: ^Request, body: string, $T: typeid, allocator: mem.Allocator) -> ([]u8, Failure) {
	reply, f := exchange(sys, r, body, Page_Reply(T), allocator)
	if f.status != .Ok {return nil, f}
	if len(reply.items) > r.first {return nil, failure(.Native)}
	page := Page(T){items = reply.items}
	if reply.more && len(reply.items) > 0 {
		next := r.offset + len(reply.items)
		if next > MAX_OFFSET {return nil, failure(.Too_Large)}
		cursor, ok := cursor_write(r, next, allocator)
		if !ok {return nil, failure(.Memory)}
		page.next_cursor = cursor
	}
	return encode(page, allocator)
}

@(private = "file")
state_name :: proc(code: i64, full: bool) -> string {
	switch code {
	case 0: return "undetermined"
	case 1, 2: return "denied"
	case 3: return "granted"
	case 4: return "granted" if full else "write_only"
	}
	return "unavailable"
}

@(private = "file")
permission_status :: proc(sys: ^System, r: ^Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	codes, f := exchange(sys, r, PERMISSIONS_STATUS, Codes, allocator)
	if f.status != .Ok {return nil, f}
	disk := "undetermined"
	switch sys.probe(sys.ctx) {
	case .Undetermined:
	case .Granted: disk = "granted"
	case .Denied: disk = "denied"
	}
	entries := [8]Permission_Entry {
		{"calendar", state_name(codes.calendar, false)},
		{"reminders", state_name(codes.reminders, false)},
		{"contacts", state_name(codes.contacts, true)},
		{"automation", "undetermined"},
		{"accessibility", "granted" if codes.accessibility else "denied"},
		{"full_disk_access", disk},
		{"notifications", "undetermined"},
		{"microphone", state_name(codes.microphone, true)},
	}
	Statuses :: struct {
		permissions: []Permission_Entry,
	}
	return encode(Statuses{entries[:]}, allocator)
}

@(private = "file")
permission_request :: proc(sys: ^System, r: ^Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	eventkit := r.domain == "calendar" || r.domain == "reminders"
	code, f := exchange(sys, r, REQUEST_EVENTKIT if eventkit else REQUEST_AUTOMATION, i64, allocator)
	// A refused Apple Event is the answer to the question, not a failure.
	if f.status == .Permission {
		code, f = 2, {status = .Ok}
	}
	if f.status != .Ok {return nil, f}
	return encode(Permission_Entry{r.domain, state_name(code, false)}, allocator)
}

@(private = "file")
dispatch :: proc(sys: ^System, r: ^Request, allocator: mem.Allocator) -> ([]u8, Failure) {
	switch r.op {
	case .Permissions_Status: return permission_status(sys, r, allocator)
	case .Permissions_Request: return permission_request(sys, r, allocator)
	case .Calendar_Sources: return plain(sys, r, CALENDAR_SOURCES, []string, allocator)
	case .Calendar_List: return plain(sys, r, CALENDAR_LIST, []string, allocator)
	case .Calendar_Events: return paged(sys, r, CALENDAR_EVENTS, Event, allocator)
	case .Reminders_List: return paged(sys, r, REMINDERS_LIST, Reminder, allocator)
	case .Notes_Accounts: return plain(sys, r, NOTES_ACCOUNTS, []Named, allocator)
	case .Notes_Folders: return plain(sys, r, NOTES_FOLDERS, []Named, allocator)
	case .Notes_List: return paged(sys, r, NOTES_LIST, Note, allocator)
	case .Notes_Get:
		note, f := exchange(sys, r, NOTES_GET, Note_Body, allocator)
		if f.status != .Ok {return nil, f}
		if len(note.body) > MAX_CONTENT {return nil, failure(.Too_Large)}
		return encode(note, allocator)
	case .Notes_Search: return paged(sys, r, NOTES_SEARCH, Note_Hit, allocator)
	case .Mail_Accounts: return plain(sys, r, MAIL_ACCOUNTS, []Named, allocator)
	case .Mail_Mailboxes: return plain(sys, r, MAIL_MAILBOXES, []Mailbox, allocator)
	case .Mail_Messages: return paged(sys, r, MAIL_MESSAGES, Subject, allocator)
	case .Mail_Get:
		raw, f := exchange(sys, r, MAIL_GET, Message_Source, allocator)
		if f.status != .Ok {return nil, f}
		body, st := mail_body(raw.source, sys.decode, allocator)
		if st != .Ok {return nil, failure(st)}
		return encode(Message{raw.id, raw.subject, body}, allocator)
	}
	return nil, failure(.Native)
}

// Runs one operation and appends its success line to out. out is untouched on
// failure, so a failure never follows half a result. allocator holds the
// working memory and is released by the caller as a whole.
@(private)
read :: proc(sys: ^System, r: ^Request, out: ^strings.Builder, allocator: mem.Allocator) -> Failure {
	watched := Watched{backing = allocator}
	data, f := dispatch(sys, r, {watched_proc, &watched})
	if watched.failed {return failure(.Memory)}
	if f.status != .Ok {return f}
	private := r.op != .Permissions_Status && r.op != .Permissions_Request
	head := `{"ok":true,"untrusted":true,"notice":"` + NOTICE + `","data":` if private else `{"ok":true,"data":`
	tail := "}\n"
	if reserve(&out.buf, len(out.buf) + len(head) + len(data) + len(tail)) != nil {return failure(.Memory)}
	strings.write_string(out, head)
	strings.write_bytes(out, data)
	strings.write_string(out, tail)
	return {status = .Ok}
}
