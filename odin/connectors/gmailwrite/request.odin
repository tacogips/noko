// Drafts and sending for `noko gmail` (docs/migration/noko-gmail-write.md).
// This file is the closed set of commands and their argument parser. It is
// pure.
package connector_gmailwrite

import "core:mem"
import "core:unicode/utf8"
import gmail "../gmail"

SEND_SCOPE :: "https://www.googleapis.com/auth/gmail.send"
MAX_MESSAGE :: 25 * 1024 * 1024
MAX_JSON_MIME :: 5 * 1024 * 1024 // more goes through an upload
MAX_MAIL_FILE :: 36 * 1024 * 1024
MAX_RAW_ANSWER :: 32 * 1024 * 1024 // Rust's response limit
MAX_ANSWER :: 1 << 20
MAX_HEADERS :: 256 * 1024 // answer of the reply read
MAX_LINE :: 900 // one unfolded piece of a header
MAX_RECIPIENTS :: 500 // to and cc together, Gmail's own limit
MAX_ATTACHMENTS :: 100 // file and JSON together
MAX_ATTACH_ARGS :: 20
MAX_PATH_BYTES :: 1023

Operation :: enum u8 {
	None,
	Drafts_List,
	Draft_Get,
	Draft_Create,
	Draft_Update,
	Draft_Delete,
	Draft_Reply,
	Draft_Forward,
	Send_Message,
	Send_Reply,
	Send_Forward,
	Send_Draft,
}

// The strings borrow from the arguments.
Request :: struct {
	op:                                             Operation,
	account, id, message, thread, mail, q, after:   string,
	attach:                                         [MAX_ATTACH_ARGS]string,
	attach_n:                                       int,
	first:                                          int,
	has_q, as_attachment, allow_send:               bool,
}

@(private)
Flag :: enum u8 {
	Account,
	Id,
	Message,
	Thread,
	Mail,
	Attach,
	Q,
	After,
	First,
	As_Attachment,
	Allow_Send,
}

@(private)
Flags :: bit_set[Flag]

@(private)
Row :: struct {
	words:             [2]string,
	op:                Operation,
	allowed, required: Flags, // --account is always allowed
}

@(private)
ROWS := [?]Row {
	{{"drafts", "list"}, .Drafts_List, {.First, .After, .Q}, {}},
	{{"draft", "get"}, .Draft_Get, {.Id}, {.Id}},
	{{"draft", "create"}, .Draft_Create, {.Mail, .Thread, .Attach}, {.Mail}},
	{{"draft", "update"}, .Draft_Update, {.Id, .Mail, .Thread, .Attach}, {.Id, .Mail}},
	{{"draft", "delete"}, .Draft_Delete, {.Id}, {.Id}},
	{{"draft", "reply"}, .Draft_Reply, {.Message, .Mail, .Attach}, {.Message, .Mail}},
	{{"draft", "forward"}, .Draft_Forward, {.Message, .Mail, .As_Attachment, .Attach}, {.Message, .Mail}},
	// --allow-send is not required here: its absence is a denial, not bad input.
	{{"send", "message"}, .Send_Message, {.Mail, .Thread, .Attach, .Allow_Send}, {.Mail}},
	{{"send", "reply"}, .Send_Reply, {.Message, .Mail, .Attach, .Allow_Send}, {.Message, .Mail}},
	{{"send", "forward"}, .Send_Forward, {.Message, .Mail, .As_Attachment, .Attach, .Allow_Send}, {.Message, .Mail}},
	{{"send", "draft"}, .Send_Draft, {.Id, .Allow_Send}, {.Id}},
}

// True when the words name a draft or send command.
names :: proc(args: []string) -> bool {
	return len(args) > 0 && (args[0] == "draft" || args[0] == "drafts" || args[0] == "send")
}

sends :: proc(op: Operation) -> bool {
	switch op {
	case .Send_Message, .Send_Reply, .Send_Forward, .Send_Draft:
		return true
	case .None, .Drafts_List, .Draft_Get, .Draft_Create, .Draft_Update, .Draft_Delete, .Draft_Reply, .Draft_Forward:
		return false
	}
	return false
}

// Whether an accepted request of op changed something at Gmail.
mutates :: proc(op: Operation) -> bool {
	switch op {
	case .Draft_Create, .Draft_Update, .Draft_Delete, .Draft_Reply, .Draft_Forward, .Send_Message, .Send_Reply, .Send_Forward, .Send_Draft:
		return true
	case .None, .Drafts_List, .Draft_Get:
		return false
	}
	return false
}

// The id in the registry row.
operation_id :: proc(op: Operation) -> string {
	switch op {
	case .None:          return ""
	case .Drafts_List:   return "drafts_list"
	case .Draft_Get:     return "draft_get"
	case .Draft_Create:  return "draft_create"
	case .Draft_Update:  return "draft_update"
	case .Draft_Delete:  return "draft_delete"
	case .Draft_Reply:   return "draft_reply"
	case .Draft_Forward: return "draft_forward"
	case .Send_Message:  return "send_message"
	case .Send_Reply:    return "send_reply"
	case .Send_Forward:  return "send_forward"
	case .Send_Draft:    return "send_draft"
	}
	return ""
}

// The file names of --mail and --attach: 1 to 1023 bytes of UTF-8 without
// control bytes. "-" is stdin and is an ordinary value here.
@(private)
valid_path :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > MAX_PATH_BYTES || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 0x20 || c == 0x7f {return false}
	}
	return true
}

// An id of a draft, message or thread. "send" is refused so that no draft path
// can end in /send.
@(private)
valid_target_id :: proc(s: string) -> bool {
	return gmail.valid_id(s) && s != "send"
}

@(private)
flag_of :: proc(word: string) -> (Flag, bool) {
	switch word {
	case "--account":       return .Account, true
	case "--id":            return .Id, true
	case "--message":       return .Message, true
	case "--thread":        return .Thread, true
	case "--mail":          return .Mail, true
	case "--attach":        return .Attach, true
	case "--q":             return .Q, true
	case "--after":         return .After, true
	case "--first":         return .First, true
	case "--as-attachment": return .As_Attachment, true
	case "--allow-send":    return .Allow_Send, true
	}
	return .Account, false
}

// parse reads the words after `gmail`. It opens nothing. The account is only
// stored; the host checks its form.
parse :: proc(args: []string, default_account: string) -> (Request, gmail.Status) {
	if !names(args) || len(args) < 2 {return {}, .Missing}
	at := -1
	for row, i in ROWS {
		if args[0] == row.words[0] && args[1] == row.words[1] {
			at = i
			break
		}
	}
	if at < 0 {return {}, .Missing}
	row := ROWS[at]
	req := Request{op = row.op, account = default_account, first = gmail.DEFAULT_FIRST}
	seen: Flags
	i := 2
	for i < len(args) {
		flag, known := flag_of(args[i])
		if !known {return {}, .Invalid}
		if flag != .Account && flag not_in row.allowed {return {}, .Invalid}
		if flag != .Attach && flag in seen {return {}, .Invalid}
		seen += {flag}
		if flag == .As_Attachment {
			req.as_attachment = true
			i += 1
			continue
		}
		if flag == .Allow_Send {
			req.allow_send = true
			i += 1
			continue
		}
		if i + 1 >= len(args) {return {}, .Invalid}
		value := args[i + 1]
		i += 2
		#partial switch flag {
		case .Account:
			req.account = value
		case .Id:
			if !valid_target_id(value) {return {}, .Invalid}
			req.id = value
		case .Message:
			if !valid_target_id(value) {return {}, .Invalid}
			req.message = value
		case .Thread:
			if !valid_target_id(value) {return {}, .Invalid}
			req.thread = value
		case .Mail:
			if !valid_path(value) {return {}, .Invalid}
			req.mail = value
		case .Attach:
			if !valid_path(value) || req.attach_n >= MAX_ATTACH_ARGS {return {}, .Invalid}
			req.attach[req.attach_n] = value
			req.attach_n += 1
		case .Q:
			if !gmail.valid_text(value) {return {}, .Invalid}
			req.q, req.has_q = value, true
		case .After:
			if !gmail.valid_text(value) {return {}, .Invalid}
			req.after = value
		case .First:
			n, ok := gmail.parse_first(value)
			if !ok {return {}, .Invalid}
			req.first = n
		}
	}
	if seen & row.required != row.required {return {}, .Invalid}
	return req, .Ok
}

// The target of drafts list, with the field mask of what it prints.
@(private)
drafts_target :: proc(req: Request, allocator: mem.Allocator) -> (target: string, st: gmail.Status) {
	return gmail.list_page_target("drafts", req.first, req.after, req.q, req.has_q, "drafts(id,message(id,threadId)),nextPageToken,resultSizeEstimate", allocator)
}
