package serviceclient

import "core:strings"
import "core:unicode/utf8"
import cli "../cliargs"

Error :: enum {
	Invalid, None, Usage, Malformed_Reference, Missing_Credential, Unenrolled,
	Stale, Missing_Name, No_Selection, Denied, Unsafe, Unavailable, Conflict, Output,
}

Verb :: enum { Enroll, Save, List, Show, Use, Remove, Status }
Selector :: enum { Direct, Named, Selected }

@(private)
USER_MAX :: 100

Name :: [cli.REMOTE_NAME_MAX + 1]u8
Identifier :: [32]u8

Direct :: struct #packed {
	generation, run: u64,
	instance, reference: Identifier,
	port: u16,
}

Request :: struct {
	profile: string,
	verb: Verb,
	selector: Selector,
	name: Name,
	direct: Direct,
	pid, auth_pid: i32,
	auth_port: u16,
	user: string,
}

@(private)
Pin :: struct #packed {
	start_sec, start_usec: u64,
	pid: i32,
	uid: u32,
}

@(private)
File_ID :: struct #packed {
	device, inode: u64,
	birth_sec, birth_nsec: i64,
}

@(private)
Binding :: struct #packed {
	direct: Direct,
	name: Name,
	nonce: [16]u8,
	service, auth: Pin,
	auth_port: u16,
	delivery, session: File_ID,
	delivery_tag, session_tag: [32]u8,
}

@(private)
Snapshot :: struct #packed {
	version: [8]u8,
	profile, lock: File_ID,
	incarnation: [16]u8,
	revision: u64,
	selected: Name,
	count: u32,
	bindings: [32]Binding,
}

@(private)
Ticket :: struct {
	profile, lock: File_ID,
	incarnation: [16]u8,
	revision: u64,
	selector: Selector,
	binding: Binding,
}

@(private)
name_text :: proc(name: ^Name) -> string {
	for c, i in name {
		if c == 0 {return string(name[:i])}
	}
	return ""
}

@(private)
decimal :: proc(s: string, limit: u64, allow_zero := false) -> (u64, bool) {
	if len(s) == 0 || (s[0] == '0' && (len(s) != 1 || !allow_zero)) {return 0, false}
	result: u64
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0, false}
		digit := u64(c - '0')
		if digit > limit || result > (limit - digit) / 10 {return 0, false}
		result = 10 * result + digit
	}
	return result, true
}

@(private)
hex_text :: proc(s: string) -> bool {
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
identifier :: proc(s: string) -> bool {
	return len(s) == len(Identifier{}) && s != "00000000000000000000000000000000" && hex_text(s)
}

@(private)
port_number :: proc(url, suffix: string) -> u16 {
	prefix :: "http://127.0.0.1:"
	if !strings.has_prefix(url, prefix) || !strings.has_suffix(url, suffix) ||
	   len(url) <= len(prefix) + len(suffix) {return 0}
	p, ok := decimal(url[len(prefix):len(url)-len(suffix)], u64(max(u16)))
	return u16(p) if ok else 0
}

@(private)
user_valid :: proc(s: string) -> bool {
	if len(s) == 0 || len(s) > USER_MAX || !utf8.valid_string(s) {return false}
	for c in transmute([]u8)s {
		if c < 32 || c == 127 {return false}
	}
	return true
}

@(private)
direct_args :: proc(args: []string) -> (Direct, Error) {
	if len(args) != 10 || args[0] != "--endpoint" || args[2] != "--instance" ||
	   args[4] != "--generation" || args[6] != "--ref" || args[8] != "--run-id" {return {}, .Usage}
	if !identifier(args[7]) {return {}, .Malformed_Reference}
	port := port_number(args[1], "/graphql")
	g, gok := decimal(args[5], max(u64))
	r, rok := decimal(args[9], max(u64))
	if port == 0 || !identifier(args[3]) || !gok || !rok {return {}, .Usage}
	d := Direct{port = port, generation = g, run = r}
	copy(d.instance[:], args[3])
	copy(d.reference[:], args[7])
	return d, .None
}

parse :: proc(verb: Verb, args: []string) -> (Request, Error) {
	if len(args) < 2 || args[0] != "--profile-dir" || !valid_path(args[1]) {return {}, .Usage}
	r := Request{verb = verb, profile = args[1]}
	tail := args[2:]
	switch verb {
	case .List:
		if len(tail) != 0 {return {}, .Usage}
	case .Save, .Show, .Use, .Remove:
		if len(tail) == 0 || cli.remote_name_check(tail[0]) != .None {return {}, .Usage}
		copy(r.name[:], tail[0])
		if verb == .Save {
			d, err := direct_args(tail[1:])
			if err != .None {return {}, err}
			r.direct = d
		} else if len(tail) != 1 {
			return {}, .Usage
		}
	case .Status:
		if len(tail) == 2 && tail[0] == "--remote" && cli.remote_name_check(tail[1]) == .None {
			r.selector = .Named
			copy(r.name[:], tail[1])
		} else if len(tail) == 1 && tail[0] == "--selected" {
			r.selector = .Selected
		} else {
			d, err := direct_args(tail)
			if err != .None {return {}, err}
			r.direct = d
		}
	case .Enroll:
		if len(tail) != 18 || tail[10] != "--pid" || tail[12] != "--auth-origin" ||
		   tail[14] != "--auth-pid" || tail[16] != "--user" || !user_valid(tail[17]) || tail[17][0] == '-' {return {}, .Usage}
		d, err := direct_args(tail[:10])
		if err != .None {return {}, err}
		r.direct = d
		pid, ok := decimal(tail[11], u64(max(i32)))
		auth_pid, auth_ok := decimal(tail[15], u64(max(i32)))
		r.auth_port = port_number(tail[13], "")
		if !ok || !auth_ok || r.auth_port == 0 || r.auth_port == r.direct.port {return {}, .Usage}
		r.pid, r.auth_pid, r.user = i32(pid), i32(auth_pid), tail[17]
	}
	return r, .None
}

@(private)
valid_path :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > 900 || path[0] != '/' {return false}
	start := 1
	for i := 1; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '/' {
			if path[i] < 32 || path[i] == 127 {return false}
			continue
		}
		part := path[start:i]
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {return false}
		start = i + 1
	}
	return true
}

@(private)
named_index :: proc(s: ^Snapshot, name: Name) -> (int, Error) {
	if name != {} {
		for i in 0..<s.count {
			if s.bindings[i].name == name {return int(i), .None}
		}
	}
	return 0, .Missing_Name
}

@(private)
resolve :: proc(s: ^Snapshot, r: Request) -> (Ticket, Error) {
	ticket := Ticket{profile = s.profile, lock = s.lock, incarnation = s.incarnation, revision = s.revision, selector = r.selector}
	switch r.selector {
	case .Direct:
		for i in 0..<s.count {
			if s.bindings[i].direct == r.direct {
				ticket.binding = s.bindings[i]
				return ticket, .None
			}
		}
		return {}, .Unenrolled
	case .Named, .Selected:
		name := r.name
		if r.selector == .Selected {
			name = s.selected
			if name == {} {return {}, .No_Selection}
		}
		index, err := named_index(s, name)
		if err != .None {return {}, err}
		ticket.binding = s.bindings[index]
		return ticket, .None
	}
	return {}, .Invalid
}

@(private)
current_ticket :: proc(s: ^Snapshot, r: Request, old: Ticket) -> bool {
	now, err := resolve(s, r)
	return err == .None && now == old
}
