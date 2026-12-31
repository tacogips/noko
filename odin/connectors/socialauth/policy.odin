package connector_socialauth

import "core:strconv"
import "base:intrinsics"
import "base:runtime"
import "core:strings"
import "core:unicode/utf8"
import auth "../auth"

@(private)
PREFIX :: "noko-social-policy:1:"
@(private)
MAX_RIGHTS :: 256

@(private)
printable :: proc(text: string, limit: int) -> bool {
	if len(text) > limit || !utf8.valid_string(text) {return false}
	for r in text {
		if r < 0x20 || (r >= 0x7f && r <= 0x9f) {return false}
	}
	return true
}

@(private)
right_shape :: proc(r: Right) -> bool {
	if r.id == 0 || r.name == "" || len(r.name) > 128 {return false}
	for i in 0 ..< len(r.name) {
		c := r.name[i]
		if c >= 'a' && c <= 'z' {continue}
		if i == 0 || !(c >= '0' && c <= '9' || c == '-' || c == '_' || c == '.') {return false}
	}
	return true
}

// Canonical scope sets use one space and lexicographic order.
scope_set :: proc(text: string) -> bool {
	if !printable(text, POLICY_BYTES) {return false}
	prior := ""
	remaining := text
	for len(remaining) > 0 {
		word, separator, rest := strings.partition(remaining, " ")
		if word <= prior || separator != "" && rest == "" {return false}
		for i in 0 ..< len(word) {if word[i] < 0x21 || word[i] > 0x7e {return false}}
		prior, remaining = word, rest
	}
	return true
}

@(private)
root_ok :: proc(path: string) -> bool {
	if path == "" || path == "/" {return true}
	if !strings.has_prefix(path, "/") {return false}
	rest := path[1:]
	for {
		part, separator, tail := strings.partition(rest, "/")
		if part == "" || part == "." || part == ".." {return false}
		if separator == "" {return true}
		rest = tail
	}
}

@(private)
policy_valid :: proc(p: Policy, catalog: Catalog) -> bool {
	info := profile_info(p.profile)
	if p.version != POLICY_VERSION || info.family == .Invalid || catalog == nil ||
	   !profile_audience(p.profile, p.origin, p.credential) ||
	   !auth.valid_name(p.account) || p.owner == "" || p.issuer == "" || p.subject == "" || p.client == "" ||
	   !printable(p.owner, ID_BYTES) || !printable(p.issuer, ID_BYTES) ||
	   !printable(p.subject, ID_BYTES) || !printable(p.client, ID_BYTES) ||
	   !scope_set(p.scopes) || p.limits.requests == 0 || p.limits.seconds == 0 ||
	   len(p.rights) == 0 || len(p.rights) > MAX_RIGHTS ||
	   len(p.targets) == 0 || len(p.targets) > POLICY_BYTES ||
	   len(p.roots) == 0 || len(p.roots) > POLICY_BYTES {
		return false
	}
	if info.service == "google" && p.credential == .Bearer && p.issuer != "https://accounts.google.com" {return false}
	if auxiliary(p.credential) && p.scopes != "" {return false}
	if info.scopes != "" && p.credential == .Bearer && p.scopes != info.scopes {return false}
	for right, i in p.rights {
		if !right_shape(right) || i > 0 && p.rights[i - 1].name >= right.name ||
		   !catalog(p.profile, p.origin, right) {return false}
		for previous in p.rights[:i] {if previous.id == right.id {return false}}
	}
	for target, i in p.targets {
		if !printable(target, ID_BYTES) || target == "*" || i > 0 && p.targets[i - 1] >= target {return false}
	}
	for root, i in p.roots {
		if !printable(root, POLICY_BYTES) || !root_ok(root) || i > 0 && p.roots[i - 1] >= root {return false}
	}
	return true
}

// A decimal size followed by a colon and the exact bytes. Number fields use
// the same framing, so no character in a policy value can become a delimiter.
@(private)
Writer :: struct {
	data: []u8,
	used: int,
	full: bool,
}

@(private)
text_field :: proc(w: ^Writer, text: string) {
	digits: [20]u8
	size := strconv.write_int(digits[:], i64(len(text)), 10)
	if w.full || len(size) + 1 + len(text) > len(w.data) - w.used {
		w.full = true
		return
	}
	w.used += copy(w.data[w.used:], size)
	w.data[w.used] = ':'
	w.used += 1 + copy(w.data[w.used + 1:], text)
}

@(private)
number_field :: proc(w: ^Writer, n: u64) {
	digits: [20]u8
	text_field(w, strconv.write_uint(digits[:], n, 10))
}

policy_encode :: proc(p: Policy, catalog: Catalog, allocator := context.allocator) -> (string, auth.Status) {
	if !policy_valid(p, catalog) {return "", .Invalid}
	raw: [POLICY_BYTES]u8
	w := Writer{raw[:], copy(raw[:], PREFIX), false}
	for n in ([3]u64{u64(p.profile), u64(p.origin), u64(p.credential)}) {number_field(&w, n)}
	for value in ([6]string{p.account, p.owner, p.issuer, p.subject, p.client, p.scopes}) {text_field(&w, value)}
	for n in ([6]u64{p.limits.request_bytes, p.limits.response_bytes, p.limits.file_bytes,
	               u64(p.limits.requests), u64(p.limits.seconds), u64(len(p.rights))}) {number_field(&w, n)}
	for right in p.rights {
		number_field(&w, u64(right.id))
		text_field(&w, right.name)
	}
	for values in ([2][]string{p.targets, p.roots}) {
		number_field(&w, u64(len(values)))
		for value in values {text_field(&w, value)}
	}
	if w.full {return "", .Too_Large}
	out, err := strings.clone(string(raw[:w.used]), allocator)
	if err != nil {return "", .Memory}
	return out, .Ok
}

@(private)
decimal :: proc(text: string, out: ^u64) -> bool {
	if text == "" || len(text) > 20 || len(text) > 1 && text[0] == '0' {return false}
	n: u64
	for i in 0 ..< len(text) {
		c := text[i]
		if c < '0' || c > '9' {return false}
		d := u64(c - '0')
		if n > (max(u64) - d) / 10 {return false}
		n = n * 10 + d
	}
	out^ = n
	return true
}

@(private)
Reader :: struct {
	rest: string,
	bad: bool,
}

@(private)
read_text :: proc(r: ^Reader) -> string {
	prefix, separator, body := strings.partition(r.rest, ":")
	n: u64
	if r.bad || separator == "" || !decimal(prefix, &n) || n > u64(len(body)) {
		r.bad = true
		return ""
	}
	r.rest = body[int(n):]
	return body[:int(n)]
}

@(private)
read_number :: proc(r: ^Reader, $T: typeid) -> T where intrinsics.type_is_unsigned(T) {
	n: u64
	if !decimal(read_text(r), &n) || n > u64(max(T)) {
		r.bad = true
		return 0
	}
	return T(n)
}

// Strings borrow text. Only the three vectors belong to the returned policy.
policy_decode :: proc(text: string, owner: string, catalog: Catalog, allocator := context.allocator) -> (Policy, auth.Status) {
	if len(text) > POLICY_BYTES {return {}, .Too_Large}
	if !strings.has_prefix(text, PREFIX) || owner == "" {return {}, .Invalid}
	r := Reader{rest = text[len(PREFIX):]}
	p := Policy{version = POLICY_VERSION}
	p.profile = Profile(read_number(&r, u8))
	p.origin = Origin(read_number(&r, u8))
	p.credential = Credential_Kind(read_number(&r, u8))
	p.account = read_text(&r)
	p.owner = read_text(&r)
	p.issuer = read_text(&r)
	p.subject = read_text(&r)
	p.client = read_text(&r)
	p.scopes = read_text(&r)
	p.limits.request_bytes = read_number(&r, u64)
	p.limits.response_bytes = read_number(&r, u64)
	p.limits.file_bytes = read_number(&r, u64)
	p.limits.requests = read_number(&r, u32)
	p.limits.seconds = read_number(&r, u32)
	count := int(read_number(&r, u16))
	if r.bad || p.owner != owner || count == 0 || count > MAX_RIGHTS || count > len(r.rest) / 6 {
		return {}, .Invalid
	}
	keep := false
	defer if !keep {policy_destroy(&p, allocator)}
	err: runtime.Allocator_Error
	p.rights, err = make([]Right, count, allocator)
	if err != nil {return {}, .Memory}
	for &right in p.rights {
		right.id = Operation(read_number(&r, u16))
		right.name = read_text(&r)
	}
	for values in ([2]^[]string{&p.targets, &p.roots}) {
		count = int(read_number(&r, u16))
		if r.bad || count == 0 || count > len(r.rest) / 2 {return {}, .Invalid}
		values^, err = make([]string, count, allocator)
		if err != nil {return {}, .Memory}
		for &value in values^ {value = read_text(&r)}
	}
	if r.bad || r.rest != "" || !policy_valid(p, catalog) {return {}, .Invalid}
	keep = true
	return p, .Ok
}

policy_destroy :: proc(p: ^Policy, allocator := context.allocator) {
	delete(p.rights, allocator)
	delete(p.targets, allocator)
	delete(p.roots, allocator)
	p^ = {}
}
