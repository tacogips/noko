// The scopes of each service and role, as in the Rust noko-google-auth
// product table. Pure.
package connector_google

import "core:slice"
import "core:strings"
import ocr_policy "../documentocr/policy"
import gcs "../gcsreader/spec"
import service_policy "../googleservice/policy"

Service :: enum u8 {
	Gmail,
	Docs,
	Sheets,
	Drive,
	Calendar,
	Google_Service,
	Document_OCR,
	Storage,
}

Access :: enum u8 {
	Reader,
	Writer,
	Draft,
	Sender,
	Threads,
	Message_Box,
	Deleter,
	Admin,
}

Need :: struct {
	service: Service,
	access:  Access,
}

@(private)
SCOPE_PREFIX :: "https://www.googleapis.com/auth/"
@(private)
MAIL_ALL :: "https://mail.google.com/"

@(private)
S_GMAIL_READ :: SCOPE_PREFIX + "gmail.readonly"
@(private)
S_GMAIL_COMPOSE :: SCOPE_PREFIX + "gmail.compose"
@(private)
S_GMAIL_SEND :: SCOPE_PREFIX + "gmail.send"
@(private)
S_GMAIL_MODIFY :: SCOPE_PREFIX + "gmail.modify"
@(private)
S_GMAIL_INSERT :: SCOPE_PREFIX + "gmail.insert"
@(private)
S_DOCS_READ :: SCOPE_PREFIX + "documents.readonly"
@(private)
S_DOCS :: SCOPE_PREFIX + "documents"
@(private)
S_SHEETS_READ :: SCOPE_PREFIX + "spreadsheets.readonly"
@(private)
S_SHEETS :: SCOPE_PREFIX + "spreadsheets"
@(private)
S_DRIVE_READ :: SCOPE_PREFIX + "drive.readonly"
@(private)
S_DRIVE_FILE :: SCOPE_PREFIX + "drive.file"
@(private)
S_EVENTS_READ :: SCOPE_PREFIX + "calendar.events.readonly"
@(private)
S_EVENTS :: SCOPE_PREFIX + "calendar.events"
@(private)
S_CALENDARS :: SCOPE_PREFIX + "calendar.calendarlist.readonly"
@(private)
S_FREEBUSY :: SCOPE_PREFIX + "calendar.freebusy"

@(private)
gmail_reader := [?]string{S_GMAIL_READ}
@(private)
gmail_draft := [?]string{S_GMAIL_READ, S_GMAIL_COMPOSE}
@(private)
gmail_sender := [?]string{S_GMAIL_READ, S_GMAIL_COMPOSE, S_GMAIL_SEND}
@(private)
gmail_threads := [?]string{S_GMAIL_READ, S_GMAIL_MODIFY, S_GMAIL_INSERT}
@(private)
gmail_box := [?]string{MAIL_ALL}
@(private)
docs_reader := [?]string{S_DOCS_READ}
@(private)
docs_writer := [?]string{S_DOCS}
@(private)
sheets_reader := [?]string{S_SHEETS_READ}
@(private)
sheets_writer := [?]string{S_SHEETS}
@(private)
drive_reader := [?]string{S_DRIVE_READ}
@(private)
drive_writer := [?]string{S_DRIVE_FILE}
@(private)
calendar_reader := [?]string{S_EVENTS_READ, S_CALENDARS, S_FREEBUSY}
@(private)
calendar_writer := [?]string{S_EVENTS, S_CALENDARS, S_FREEBUSY}

@(private)
SERVICE_NAMES := [Service]string {
	.Gmail    = "gmail",
	.Docs     = "docs",
	.Sheets   = "sheets",
	.Drive    = "drive",
	.Calendar = "calendar",
	.Google_Service = "google-service",
	.Document_OCR = "google-document-ocr",
	.Storage = "google-storage",
}

@(private)
ACCESS_NAMES := [Access]string {
	.Reader      = "reader",
	.Writer      = "writer",
	.Draft       = "draft",
	.Sender      = "sender",
	.Threads     = "threads",
	.Message_Box = "message-box",
	.Deleter = "deleter",
	.Admin = "admin",
}

@(private)
cloud_reader := [?]string{service_policy.READ_SCOPE}
@(private)
cloud_effect := [?]string{service_policy.WRITE_SCOPE}

@(private)
ocr_scope := [?]string{ocr_policy.CLOUD_SCOPE}
@(private)
storage_scope := [?]string{gcs.SCOPE}

// The scopes that Google is asked for. False for a pair without a row.
scopes_for :: proc(n: Need) -> ([]string, bool) {
	switch n.service {
	case .Gmail:
		#partial switch n.access {
		case .Reader:      return gmail_reader[:], true
		case .Draft:       return gmail_draft[:], true
		case .Sender:      return gmail_sender[:], true
		case .Threads:     return gmail_threads[:], true
		case .Message_Box: return gmail_box[:], true
		}
	case .Docs:
		#partial switch n.access {
		case .Reader: return docs_reader[:], true
		case .Writer: return docs_writer[:], true
		}
	case .Sheets:
		#partial switch n.access {
		case .Reader: return sheets_reader[:], true
		case .Writer: return sheets_writer[:], true
		}
	case .Drive:
		#partial switch n.access {
		case .Reader: return drive_reader[:], true
		case .Writer: return drive_writer[:], true
		}
	case .Document_OCR:
		if n.access == .Reader || n.access == .Writer || n.access == .Deleter {return ocr_scope[:], true}
	case .Storage:
		if n.access == .Reader {return storage_scope[:], true}
	case .Google_Service:
		#partial switch n.access {
		case .Reader: return cloud_reader[:], true
		case .Writer, .Deleter, .Admin: return cloud_effect[:], true
		}
	case .Calendar:
		#partial switch n.access {
		case .Reader: return calendar_reader[:], true
		case .Writer: return calendar_writer[:], true
		}
	}
	return nil, false
}

// "calendar" (the reader role) or "gmail:sender".
need_parse :: proc(text: string) -> (Need, bool) {
	name, role := text, "reader"
	if colon := strings.index_byte(text, ':'); colon >= 0 {name, role = text[:colon], text[colon + 1:]}
	for service_name, service in SERVICE_NAMES {
		if service_name != name {continue}
		if (service == .Google_Service || is_policy_service(service)) && strings.index_byte(text, ':') < 0 {return {}, false}
		for access_name, access in ACCESS_NAMES {
			if access_name != role {continue}
			n := Need{service, access}
			if _, ok := scopes_for(n); ok {return n, true}
		}
	}
	return {}, false
}

// Writes "service:access" into buf; 32 bytes are always enough.
need_text :: proc(n: Need, buf: []u8) -> string {
	at := copy(buf, SERVICE_NAMES[n.service])
	at += copy(buf[at:], ":")
	at += copy(buf[at:], ACCESS_NAMES[n.access])
	return string(buf[:at])
}

has_scope :: proc(granted, scope: string) -> bool {
	rest := granted
	for rest != "" {
		end := strings.index_byte(rest, ' ')
		word := rest if end < 0 else rest[:end]
		if word == scope {return true}
		if end < 0 {break}
		rest = rest[end + 1:]
	}
	return false
}

// word is the scope or one of its supersets.
@(private)
satisfies :: proc(word, scope: string) -> bool {
	if word == scope {return true}
	switch scope {
	case S_GMAIL_READ, S_GMAIL_COMPOSE, S_GMAIL_SEND, S_GMAIL_INSERT:
		return word == S_GMAIL_MODIFY || word == MAIL_ALL
	case S_GMAIL_MODIFY:
		return word == MAIL_ALL
	case S_DOCS_READ:
		return word == S_DOCS
	case S_SHEETS_READ:
		return word == S_SHEETS
	case S_EVENTS_READ:
		return word == S_EVENTS
	}
	return false
}

// The requested scope is present or one of its supersets is.
@(private)
scope_held :: proc(granted, scope: string) -> bool {
	rest := granted
	for rest != "" {
		end := strings.index_byte(rest, ' ')
		word := rest if end < 0 else rest[:end]
		if word != "" && satisfies(word, scope) {return true}
		if end < 0 {break}
		rest = rest[end + 1:]
	}
	return false
}

// scope_held for every wanted scope, against a list instead of a text.
@(private)
all_held :: proc(held, wanted: []string) -> bool {
	for scope in wanted {
		found := false
		for word in held {
			if satisfies(word, scope) {
				found = true
				break
			}
		}
		if !found {return false}
	}
	return true
}

// What a token with these scopes can do. Permission to write stays the
// connector's own check.
allows :: proc(granted: string, n: Need) -> bool {
	if n.service == .Google_Service || is_policy_service(n.service) {return false}
	wanted, ok := scopes_for(n)
	if !ok {return false}
	for scope in wanted {
		if !scope_held(granted, scope) {return false}
	}
	return true
}

// The held scopes and those of the needs: sorted, without repeats, separated by
// spaces. The result is owned by the caller and has exactly its own size; false
// without memory, and never a shortened list.
union_scopes :: proc(held: string, needs: []Need, allocator := context.allocator) -> (string, bool) {
	words: [dynamic]string
	words.allocator = allocator
	defer delete(words)
	rest := held
	for rest != "" {
		end := strings.index_byte(rest, ' ')
		word := rest if end < 0 else rest[:end]
		if word != "" {
			if _, err := append(&words, word); err != nil {return "", false}
		}
		if end < 0 {break}
		rest = rest[end + 1:]
	}
	for need in needs {
		if is_policy_service(need.service) {return "", false}
		wanted, ok := scopes_for(need)
		if !ok {return "", false}
		for scope in wanted {
			if _, err := append(&words, scope); err != nil {return "", false}
		}
	}
	slice.sort(words[:])
	size := 0
	for word, i in words {
		if i > 0 && word == words[i - 1] {continue}
		size += len(word) + (size > 0 ? 1 : 0)
	}
	if size == 0 {return "", true}
	out, oerr := make([]u8, size, allocator)
	if oerr != nil {return "", false}
	at := 0
	for word, i in words {
		if i > 0 && word == words[i - 1] {continue}
		if at > 0 {
			out[at] = ' '
			at += 1
		}
		at += copy(out[at:], word)
	}
	return string(out), true
}

// Every pair, in the order of their texts.
@(private)
ALL_NEEDS := [17]Need {
	{.Calendar, .Reader},
	{.Calendar, .Writer},
	{.Docs, .Reader},
	{.Docs, .Writer},
	{.Drive, .Reader},
	{.Drive, .Writer},
	{.Gmail, .Draft},
	{.Gmail, .Message_Box},
	{.Gmail, .Reader},
	{.Gmail, .Sender},
	{.Gmail, .Threads},
	{.Google_Service, .Admin},
	{.Google_Service, .Deleter},
	{.Google_Service, .Reader},
	{.Google_Service, .Writer},
	{.Sheets, .Reader},
	{.Sheets, .Writer},
}
