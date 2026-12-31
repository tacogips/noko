package resend_spec

import "core:strings"
import "core:unicode/utf8"

Mode :: enum u8 {Invalid, Execute, Plan, Apply, Status, Login, Account_Status, Logout, Help}

Selection :: struct {
	id: ID,
	mode: Mode,
	account, grant, target, attachment, after, before: string,
	input, output, headers, body, read_grant, create_grant, headers_grant, body_grant: string,
	policy, subject, download_origin, key_file, env_name, key, intent, confirm, read_account: string,
	state_account, state_grant: string,
	role: Role,
	limit: int,
	paid, use_store: bool,
}

Flag :: enum {
	Account, Grant, Target, Email, Attachment, After, Before, Limit, Input, Output, Headers, Body,
	Read, Create, Headers_Read, Body_Read, Policy, Subject, Origin, Key_File, Env, Key,
	Plan, Apply, Status, Confirm, Role, Paid, Store, Read_Account, State_Account, State_Grant,
}

@(private, rodata)
flags := [?]string{
	"--account", "--grant", "--id", "--email-id", "--attachment-id", "--after", "--before", "--limit",
	"--input", "--output", "--headers", "--body", "--read-grant", "--create-grant",
	"--headers-grant", "--body-grant", "--policy", "--subject", "--download-origin", "--key-file",
	"--env-name", "--idempotency-key", "--plan", "--apply", "--status", "--confirm", "--role",
	"--paid-send", "--use-store", "--read-account", "--state-account", "--state-grant",
}

parse :: proc(args: []string) -> (Selection, bool) {
	s := Selection{mode = .Execute}
	if len(args) == 0 || len(args) == 1 && help_flag(args[0]) {return {mode = .Help}, true}
	start := 1
	if args[0] == "auth" {
		if len(args) < 2 {return {}, false}
		start = 2
		switch args[1] {
		case "login": s.mode = .Login
		case "status": s.mode = .Account_Status
		case "logout": s.mode = .Logout
		case: return {}, false
		}
	} else {
		// Longest match permits historical spaced aliases without broadening grants.
		for id in ID {
			row := get(id)
			if row.name == "" {continue}
			if args[0] == row.name || args[0] == row.alias {s.id = id; break}
			remaining := row.alias
			for i in 0..<min(3, len(args)) {
				piece, tail, more := split_once(remaining, ' ')
				if args[i] != piece {break}
				if !more {s.id, start = id, i + 1; break}
				remaining = tail
			}
			if s.id != .Invalid {break}
		}
		if s.id == .Invalid {return {}, false}
	}
	if len(args) == start + 1 && help_flag(args[start]) {s.mode = .Help; return s, true}

	values: [Flag]string
	seen: bit_set[Flag]
	for i := start; i < len(args); i += 1 {
		found := false
		for name, index in flags {
			flag := Flag(index)
			if args[i] != name {continue}
			if flag in seen {return {}, false}
			seen += {flag}
			found = true
			if flag != .Plan && flag != .Paid && flag != .Store {
				i += 1
				if i >= len(args) || !plain(args[i], 4096) || strings.has_prefix(args[i], "--") {return {}, false}
				values[flag] = args[i]
			}
			break
		}
		if !found {return {}, false}
	}

	s.account = values[.Account]
	if !alias(s.account) {return {}, false}
	if s.mode != .Execute {
		if s.mode != .Login {return s, seen == {.Account}}
		required: bit_set[Flag] = {.Account, .Role, .Subject, .Policy}
		if seen & required != required || seen &~ (required + {.Origin, .Key_File, .Env, .Store}) != {} ||
					!plain(values[.Subject], 512) || !file_path(values[.Policy]) {return {}, false}
		for role in Role {
			if values[.Role] == role_name(role) {s.role = role; break}
		}
		s.subject, s.policy, s.download_origin = values[.Subject], values[.Policy], values[.Origin]
		s.key_file, s.env_name, s.use_store = values[.Key_File], values[.Env], .Store in seen
		if s.role == .Invalid || (.Key_File in seen && !file_path(s.key_file)) ||
					(.Env in seen && !env_identifier(s.env_name)) ||
					(s.role == .Verifier && (s.key_file == "" || s.env_name != "" || s.use_store)) {return {}, false}
		return s, true
	}

	row := get(s.id)
	if values[.Grant] != row.name {return {}, false}
	s.role, s.grant = row.role, values[.Grant]
	required: bit_set[Flag] = {.Account, .Grant}
	optional: bit_set[Flag]
	if row.role == .Writer {
		if .Status in seen {
			s.mode, s.intent = .Status, values[.Status]
			if !hex_value(s.intent, 32) {return {}, false}
			if seen == required + {.Status} {return s, true}
			s.read_account, s.read_grant = values[.Read_Account], values[.Read]
			return s, seen == required + {.Status, .Read_Account, .Read} &&
				alias(s.read_account) && s.read_account != s.account && s.read_grant == "emails.get"
		}
		required += {.Input, .Read}
		optional += {.Key}
		if .Plan in seen {
			s.mode = .Plan
			required += {.Plan}
		} else {
			s.mode, s.intent, s.confirm = .Apply, values[.Apply], values[.Confirm]
			required += {.Apply, .Confirm}
			if !hex_value(s.intent, 32) || !hex_value(s.confirm, 64) {return {}, false}
		}
		if row.kind == .Send {required += {.Paid}}
		if row.kind == .Update {
			required += {.Target, .State_Account, .State_Grant}
			s.state_account, s.state_grant = values[.State_Account], values[.State_Grant]
			if !alias(s.state_account) || s.state_account == s.account || s.state_grant != "emails.get" {return {}, false}
		}
		if !file_path(values[.Input]) || values[.Input] != values[.Read] ||
					values[.Key] != "" && !visible(values[.Key], 256) {return {}, false}
	} else if row.kind == .Verify {
		required += {.Headers, .Body, .Headers_Read, .Body_Read}
		if !file_path(values[.Headers]) || !file_path(values[.Body]) ||
					values[.Headers] != values[.Headers_Read] || values[.Body] != values[.Body_Read] ||
					values[.Headers] == values[.Body] {return {}, false}
	} else {
		if row.kind == .List {
			optional += {.Limit, .Before, .After}
			if .Limit in seen {
				num, good := decimal(values[.Limit], MAX_LIMIT)
				if !good || num == 0 {return {}, false}
				s.limit = int(num)
			}
			if .Before in seen && .After in seen {return {}, false}
		}
		#partial switch s.id {
		case .Sent_List, .Received_List: required += {.Email}
		case .Sent_Get, .Received_Get: required += {.Email, .Attachment}
		case .Sent_Download, .Received_Download:
			required += {.Email, .Attachment, .Read, .Output, .Create}
			if values[.Read] != get(attachment_metadata(s.id)).name ||
						!file_path(values[.Output]) || values[.Output] != values[.Create] {return {}, false}
		case .Domains_Get, .Emails_Get, .Receiving_Get: required += {.Target}
		case:
		}
	}

	if seen & required != required || seen &~ (required + optional) != {} {return {}, false}
	s.target = values[.Email] if .Email in seen else values[.Target]
	s.attachment, s.after, s.before = values[.Attachment], values[.After], values[.Before]
	if s.target != "" && !identifier(s.target) || s.attachment != "" && !identifier(s.attachment) {return {}, false}
	s.input, s.output, s.headers, s.body = values[.Input], values[.Output], values[.Headers], values[.Body]
	s.read_grant, s.create_grant = values[.Read], values[.Create]
	s.headers_grant, s.body_grant = values[.Headers_Read], values[.Body_Read]
	s.key, s.paid = values[.Key], .Paid in seen
	return s, true
}

help_flag :: proc "contextless" (s: string) -> bool {return s == "--help" || s == "-h" || s == "--skill"}

plain :: proc(s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 32 || c == 127 {return false}
	}
	return true
}

visible :: proc "contextless" (s: string, limit: int) -> bool {
	if len(s) == 0 || len(s) > limit {return false}
	for c in transmute([]u8)s {
		if c < 33 || c > 126 {return false}
	}
	return true
}

identifier :: proc(s: string) -> bool {return plain(s, 512) && s != "." && s != ".."}

alias :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 64 {return false}
	for c, index in transmute([]u8)s {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || index > 0 && (c == '-' || c == '_')) {return false}
	}
	return true
}

env_identifier :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > 128 {return false}
	for c, i in transmute([]u8)s {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c == '_' || i > 0 && c >= '0' && c <= '9') {return false}
	}
	return true
}

file_path :: proc(s: string) -> bool {
	if !plain(s, 1023) || s[0] != '/' {return false}
	path := s[1:]
	for {
		head, tail, more := split_once(path, '/')
		if head == "" || len(head) > 255 || head == "." || head == ".." {return false}
		if !more {return true}
		path = tail
	}
}

decimal :: proc "contextless" (s: string, bound: i64) -> (i64, bool) {
	if s == "" || bound < 0 {return 0, false}
	n: i64
	for c in transmute([]u8)s {
		d := i64(c) - '0'
		if d < 0 || d > 9 || d > bound || n > (bound - d) / 10 {return 0, false}
		n = n * 10 + d
	}
	return n, true
}

hex_value :: proc "contextless" (s: string, size: int) -> bool {
	if len(s) != size {return false}
	for c in transmute([]u8)s {
		if !(c >= 'a' && c <= 'f' || c >= '0' && c <= '9') {return false}
	}
	return true
}

split_once :: proc(s: string, delim: u8) -> (string, string, bool) {
	i := strings.index_byte(s, delim)
	if i < 0 {return s, "", false}
	return s[:i], s[i+1:], true
}

// Recheck typed values when they enter from a native host without argv.
operation_valid :: proc(s: ^Selection) -> bool {
	row := get(s.id)
	if row.id == .Invalid || s.grant != row.name || !alias(s.account) || s.role != row.role ||
	   s.policy != "" || s.subject != "" || s.download_origin != "" || s.key_file != "" ||
	   s.env_name != "" || s.use_store {return false}
	if row.role == .Writer {
		if s.attachment != "" || s.after != "" || s.before != "" || s.limit != 0 || s.output != "" ||
		   s.create_grant != "" || s.headers != "" || s.body != "" ||
		   s.headers_grant != "" || s.body_grant != "" {return false}
		if s.mode == .Status {
			return hex_value(s.intent, 32) && s.target == "" && s.input == "" && s.confirm == "" &&
				s.key == "" && !s.paid && s.state_account == "" && s.state_grant == "" && (s.read_grant == "" && s.read_account == "" ||
				s.read_grant == "emails.get" && s.read_account != s.account && alias(s.read_account))
		}
		if s.mode != .Plan && s.mode != .Apply || !file_path(s.input) || s.read_grant != s.input ||
					s.key != "" && !visible(s.key, 256) || s.read_account != "" ||
					s.mode == .Apply && (!hex_value(s.intent, 32) || !hex_value(s.confirm, 64)) ||
					s.mode == .Plan && (s.intent != "" || s.confirm != "") {return false}
		if row.kind == .Update {
			return identifier(s.target) && !s.paid && alias(s.state_account) &&
				s.state_account != s.account && s.state_grant == "emails.get"
		}
		return s.target == "" && s.paid && s.state_account == "" && s.state_grant == ""
	}
	if s.mode != .Execute || s.paid || s.input != "" || s.key != "" || s.intent != "" || s.confirm != "" ||
	   s.read_account != "" || s.state_account != "" || s.state_grant != "" {return false}
	if row.kind == .Verify {
		return s.target == "" && s.attachment == "" && s.after == "" && s.before == "" && s.limit == 0 &&
		   s.output == "" && s.create_grant == "" && s.read_grant == "" && file_path(s.headers) && file_path(s.body) &&
			s.headers != s.body && s.headers == s.headers_grant && s.body == s.body_grant
	}
	if s.headers != "" || s.body != "" || s.headers_grant != "" || s.body_grant != "" ||
	   row.kind != .Download && (s.output != "" || s.create_grant != "" || s.read_grant != "") {return false}
	if row.kind == .List {
		if s.limit < 0 || s.limit > MAX_LIMIT || s.before != "" && s.after != "" ||
					s.after != "" && !plain(s.after, 4096) || s.before != "" && !plain(s.before, 4096) {return false}
	} else if s.limit != 0 || s.before != "" || s.after != "" {return false}
	#partial switch s.id {
	case .Domains_List, .Emails_List, .Receiving_List: return s.target == "" && s.attachment == ""
	case .Domains_Get, .Emails_Get, .Receiving_Get, .Sent_List, .Received_List:
		return identifier(s.target) && s.attachment == ""
	case .Sent_Get, .Received_Get: return identifier(s.target) && identifier(s.attachment)
	case .Sent_Download, .Received_Download:
		return identifier(s.target) && identifier(s.attachment) && file_path(s.output) &&
			s.output == s.create_grant && s.read_grant == get(attachment_metadata(s.id)).name
	}
	return false
}
