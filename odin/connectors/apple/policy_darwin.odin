#+build darwin
package connector_apple

import "core:encoding/json"
import "core:mem"
import "core:strings"
import px "core:sys/posix"
import "core:unicode/utf8"

@(private)
Policy :: struct {
	generation: i64,
	helper_cdhash: string,
	phone_calls: bool,
	grants: []Grant,
}

@(private)
Grant_Field :: enum {
	Scope, Note, Attachment, Leaf, Id, Uri, Device, UID,
}

@(private)
GRANT_KEYS := [Grant_Field]string {
	.Scope = "scope", .Note = "note_id", .Attachment = "attachment_id", .Leaf = "leaf",
	.Id = "id", .Uri = "uri", .Device = "device", .UID = "uid",
}

@(private)
Grant :: struct {
	value: [Grant_Field]string,
}

@(private)
effect_text :: proc(s: string, empty := false) -> bool {
	return (empty || s != "") && len(s) <= MAX_TEXT && utf8.valid_string(s) && !strings.contains(s, "\x00")
}

@(private = "file")
policy_string :: proc(p: ^json.Parser) -> (string, bool) {
	if p.curr_token.kind != .String || p.curr_token_err != nil {return "", false}
	value, err := json.parse_value(p)
	s, ok := value.(string)
	return s, err == nil && ok && effect_text(s)
}

@(private = "file")
policy_key :: proc(p: ^json.Parser) -> (result: string, ok: bool) {
	s := policy_string(p) or_return
	return s, json.parse_colon(p) == nil
}

@(private = "file")
grant_parse :: proc(p: ^json.Parser) -> (result: Grant, ok: bool) {
	g: Grant
	if !json.allow_token(p, .Open_Brace) {return {}, false}
	seen: bit_set[Grant_Field]
	for {
		key := policy_key(p) or_return
		field: Grant_Field
		found := false
		for name, f in GRANT_KEYS {
			if name == key {field, found = f, true; break}
		}
		if !found || field in seen {return {}, false}
		g.value[field] = policy_string(p) or_return
		seen += {field}
		if !json.allow_token(p, .Comma) {break}
	}
	if !json.allow_token(p, .Close_Brace) {return {}, false}
	required: bit_set[Grant_Field]
	switch g.value[.Scope] {
	case "notes_attachments": required = {.Note}
	case "file_export":
		if !safe_leaf(g.value[.Leaf]) {return {}, false}
		required = {.Note, .Attachment, .Leaf}
	case "notifications_read":
	case "notifications_dismiss": required = {.Id}
	case "continuity_call", "continuity_end":
		if !valid_tel(g.value[.Uri]) {return {}, false}
		required = {.Uri}
	case "phone_audio": required = {.Device, .UID}
	case: return {}, false
	}
	return g, seen == required + {.Scope}
}

@(private)
policy_parse :: proc(bytes: []u8, allocator: mem.Allocator) -> (result: Policy, ok: bool) {
	if !utf8.valid_string(string(bytes)) || strings.contains(string(bytes), "\x00") {return {}, false}
	p := json.make_parser(bytes, .JSON, true, allocator)
	if !json.allow_token(&p, .Open_Brace) {return {}, false}
	Key :: enum {Version, Generation, Hash, Phone, Grants}
	seen: bit_set[Key]
	policy: Policy
	grants: [dynamic]Grant
	grants.allocator = allocator
	for {
		key := policy_key(&p) or_return
		field: Key
		switch key {
		case "version": field = .Version
		case "generation": field = .Generation
		case "helper_cdhash": field = .Hash
		case "phone_calls": field = .Phone
		case "grants": field = .Grants
		case: return {}, false
		}
		if field in seen {return {}, false}
		seen += {field}
		switch field {
		case .Version, .Generation:
			if p.curr_token_err != nil || p.curr_token.kind != .Integer {return {}, false}
			number := policy_positive_integer(p.curr_token.text) or_return
			json.advance_token(&p)
			if number <= 0 || (field == .Version && number != 1) {return {}, false}
			if field == .Generation {policy.generation = number}
		case .Hash:
			policy.helper_cdhash = policy_string(&p) or_return
			if !valid_cdhash(policy.helper_cdhash) {return {}, false}
		case .Phone:
			if json.allow_token(&p, .True) {
				policy.phone_calls = true
			} else if !json.allow_token(&p, .False) {
				return {}, false
			}
		case .Grants:
			if !json.allow_token(&p, .Open_Bracket) {return {}, false}
			if json.allow_token(&p, .Close_Bracket) {break}
			for {
				grant := grant_parse(&p) or_return
				// The file cap bounds the input. Limit the number of grants independently.
				if len(grants) == 512 {return {}, false}
				for other in grants {
					if other.value == grant.value {return {}, false}
				}
				if _, err := append(&grants, grant); err != nil {return {}, false}
				if !json.allow_token(&p, .Comma) {break}
			}
			if !json.allow_token(&p, .Close_Bracket) {return {}, false}
		}
		if !json.allow_token(&p, .Comma) {break}
	}
	if !json.allow_token(&p, .Close_Brace) || p.curr_token.kind != .EOF ||
	   seen != {.Version, .Generation, .Hash, .Phone, .Grants} {return {}, false}
	policy.grants = grants[:]
	return policy, true
}

@(private = "file")
policy_positive_integer :: proc(text: string) -> (i64, bool) {
	if len(text) == 0 || len(text) > 19 || text[0] < '1' || text[0] > '9' {return 0, false}
	n: i64
	for ch in transmute([]u8)text {
		if ch < '0' || ch > '9' {return 0, false}
		digit := i64(ch - '0')
		if n > (max(i64) - digit) / 10 {return 0, false}
		n = n * 10 + digit
	}
	return n, true
}

@(private)
valid_cdhash :: proc(s: string) -> bool {
	if len(s) != 40 {return false}
	for c in transmute([]u8)s {
		if !(c >= '0' && c <= '9') && !(c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
owned_dir :: proc(fd: px.FD, strict: bool) -> bool {
	st: px.stat_t
	if px.fstat(fd, &st) != .OK || !px.S_ISDIR(st.st_mode) {return false}
	if strict {return st.st_uid == px.geteuid() && st.st_mode & (px.S_IRWXG | px.S_IRWXO) == {}}
	return (st.st_uid == 0 || st.st_uid == px.geteuid()) && st.st_mode & {.IWGRP, .IWOTH} == {}
}

// Walk the literal HOME by descriptor. Ancestors may be readable or be
// root-owned sticky temporary directories. Every component disallows symlinks.
@(private)
open_home :: proc(home: string, allocator: mem.Allocator) -> px.FD {
	if !strings.has_prefix(home, "/") || len(home) < 2 || len(home) > 1023 ||
	   strings.contains(home, "\x00") {return -1}
	fd := px.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return -1}
	rest := home[1:]
	for {
		slash := strings.index_byte(rest, '/')
		more := slash >= 0
		part := rest[:slash] if more else rest
		if !safe_leaf(part) {
			_ = px.close(fd)
			return -1
		}
		name, err := strings.clone_to_cstring(part, allocator)
		next: px.FD = -1
		if err == nil {next = px.openat(fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})}
		closed := px.close(fd) == .OK
		if next < 0 {return -1}
		st: px.stat_t
		safe := owned_dir(next, !more)
		if !safe && more && px.fstat(next, &st) == .OK {
			safe = st.st_uid == 0 && .ISVXT in st.st_mode
		}
		if !closed || !safe {
			_ = px.close(next)
			return -1
		}
		if !more {return next}
		fd, rest = next, rest[slash + 1:]
	}
}

@(private)
open_private_dir :: proc(parent: px.FD, name: cstring) -> px.FD {
	fd := px.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd >= 0 && !owned_dir(fd, true) {
		_ = px.close(fd)
		return -1
	}
	return fd
}

@(private)
open_policy_dir :: proc(home: string, allocator: mem.Allocator) -> px.FD {
	home_fd := open_home(home, allocator)
	if home_fd < 0 {return -1}
	noko := open_private_dir(home_fd, ".noko")
	closed := px.close(home_fd) == .OK
	if noko < 0 {return -1}
	if !closed {
		_ = px.close(noko)
		return -1
	}
	apple := open_private_dir(noko, "apple")
	noko_closed := px.close(noko) == .OK
	if !noko_closed && apple >= 0 {
		_ = px.close(apple)
		return -1
	}
	return apple
}

@(private)
private_file :: proc(parent: px.FD, name: cstring, cap: int) -> (px.FD, int, Status) {
	fd := px.openat(parent, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return -1, 0, .Permission}
	st: px.stat_t
	if px.fstat(fd, &st) != .OK || !px.S_ISREG(st.st_mode) || st.st_nlink != 1 ||
	   st.st_uid != px.geteuid() || st.st_mode & (px.S_IRWXG | px.S_IRWXO) != {} || st.st_size < 0 {
		_ = px.close(fd)
		return -1, 0, .Permission
	}
	if i64(st.st_size) > i64(cap) {
		_ = px.close(fd)
		return -1, 0, .Too_Large
	}
	return fd, int(st.st_size), .Ok
}

@(private)
load_policy :: proc(home: string, allocator: mem.Allocator) -> (result: Policy, ok: bool) {
	dir := open_policy_dir(home, allocator)
	if dir < 0 {return {}, false}
	fd, n, status := private_file(dir, "effects.json", 65536)
	dir_closed := px.close(dir) == .OK
	if status != .Ok {return {}, false}
	if !dir_closed {
		_ = px.close(fd)
		return {}, false
	}
	bytes, err := make([]u8, n, allocator)
	complete := err == nil && exact_file(fd, bytes)
	closed := px.close(fd) == .OK
	if !complete || !closed {return {}, false}
	return policy_parse(bytes, allocator)
}

@(private)
exact_file :: proc(fd: px.FD, bytes: []u8) -> bool {
	before: px.stat_t
	if px.fstat(fd, &before) != .OK || i64(before.st_size) != i64(len(bytes)) {return false}
	at := 0
	for at < len(bytes) {
		n := px.read(fd, raw_data(bytes[at:]), uint(len(bytes)) - uint(at))
		if n < 0 && px.errno() == .EINTR {continue}
		if n <= 0 {return false}
		at += int(n)
	}
	extra: u8
	for {
		n := px.read(fd, &extra, 1)
		if n < 0 && px.errno() == .EINTR {continue}
		after: px.stat_t
		return n == 0 && px.fstat(fd, &after) == .OK && before.st_size == after.st_size &&
		       before.st_mtim == after.st_mtim && before.st_ctim == after.st_ctim &&
		       before.st_nlink == after.st_nlink && before.st_mode == after.st_mode &&
		       before.st_uid == after.st_uid
	}
}
