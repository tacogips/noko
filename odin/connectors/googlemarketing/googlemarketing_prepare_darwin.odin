package googlemarketing

import "core:crypto/hash"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import google "../google"
import intent "../intentstore"
import secret "../secret"
import soc "../socialauth"
import effects "../soceffects"
import spec "spec"
import wire "wire"

Prepare_Result :: enum {Failed, Ok, Usage}

@(private = "file")
PREPARE_BYTES :: 96 * 1024

// The strict tree and duplicate-key preflight both use this bounded scratch.
@(private = "file")
PREPARE_SCRATCH :: 16 * 1024 * 1024

@(private = "file")
PREPARE_CHECK := [5]string{"--check", "--read-grant", "approval.json", "--read-grant", "credential"}

@(private = "file")
PREPARE_CREATE := [6]string{"--read-grant", "approval.json", "--read-grant", "credential", "--create-grant", "login.packet"}

prepare_login :: proc(args: []string, a: mem.Allocator) -> Prepare_Result {
	return prepare_login_at(args, ".", a)
}

// The installed command supplies ".". A private fixture can be addressed
// directly here without changing the test process's working directory.
@(private)
prepare_login_at :: proc(args: []string, directory: cstring, a: mem.Allocator) -> Prepare_Result {
	check := prepare_vector_equal(args, PREPARE_CHECK[:])
	if !check && !prepare_vector_equal(args, PREPARE_CREATE[:]) {return .Usage}

	// O_RDONLY is zero on Darwin.
	dir := posix.open(directory, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return .Failed}
	session := Prepare_Session{
		dir = dir, directory = directory,
		approval = {fd = -1, leaf = "approval.json"},
		credential = {fd = -1, leaf = "credential"},
	}
	defer prepare_wipe(session.approval.data, a)
	defer prepare_wipe(session.credential.data, a)
	ok := prepare_session(&session, check, a)
	approval_closed := prepare_close(&session.approval)
	credential_closed := prepare_close(&session.credential)
	closed := posix.close(dir)
	return .Ok if ok && approval_closed && credential_closed && closed == .OK else .Failed
}

@(private = "file")
Prepare_Session :: struct {
	dir: posix.FD,
	directory: cstring,
	approval, credential: Prepare_Input,
	reread: []u8,
}

@(private = "file")
Prepare_Input :: struct {
	fd: posix.FD,
	leaf: cstring,
	info: posix.stat_t,
	data: []u8,
}

@(private = "file")
prepare_session :: proc(s: ^Prepare_Session, check: bool, a: mem.Allocator) -> bool {
	if !prepare_directory_current(s) || !prepare_read(s.dir, &s.approval, PREPARE_BYTES, a) {return false}

	scratch, alloc := make([]u8, PREPARE_SCRATCH, a)
	if alloc != nil {return false}
	defer prepare_wipe(scratch, a)
	arena: mem.Arena
	mem.arena_init(&arena, scratch)
	parsing := mem.arena_allocator(&arena)
	policy, mode, approved := prepare_approval(string(s.approval.data), parsing)
	if !approved {return false}
	encoded, status := soc.policy_encode(policy, catalog, a)
	if status != .Ok {return false}
	defer prepare_wipe(transmute([]u8)encoded, a)

	max_credential := google.MAX_CLIENT_FILE if mode == .Pkce else PREPARE_BYTES
	if !prepare_read(s.dir, &s.credential, max_credential, a) ||
	   !prepare_credential(s.credential.data, mode, policy.client, parsing, a) {return false}

	packet, packet_alloc := make([]u8, PREPARE_BYTES, a)
	if packet_alloc != nil {return false}
	defer prepare_wipe(packet, a)
	tail := string(s.credential.data)
	size := prepare_packet(packet, mode, encoded, tail)
	if size == 0 || !prepare_roundtrip(string(packet[:size]), mode, tail, policy, a) {return false}

	reread, reread_alloc := make([]u8, max(len(s.approval.data), len(s.credential.data)), a)
	if reread_alloc != nil {return false}
	defer prepare_wipe(reread, a)
	s.reread = reread
	defer s.reread = nil
	if check {return prepare_admit(s)}
	// lifetime: publish_guarded calls the admission guard synchronously before linkat.
	return intent.publish_guarded(s.dir, "login.packet", packet[:size], {s, prepare_admit})
}

@(private = "file")
prepare_wipe :: proc(data: []u8, a: mem.Allocator) {
	if data == nil {return}
	mem.zero_explicit(raw_data(data), len(data))
	delete(data, a)
}

@(private = "file")
prepare_close :: proc(input: ^Prepare_Input) -> bool {
	if input.fd < 0 {return true}
	fd := input.fd
	input.fd = -1
	return posix.close(fd) == .OK
}

@(private = "file")
prepare_directory_current :: proc(s: ^Prepare_Session) -> bool {
	pinned, named: posix.stat_t
	return intent.private_directory(s.dir) &&
		posix.fstat(s.dir, &pinned) == .OK &&
		posix.fstatat(posix.AT_FDCWD, s.directory, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		pinned.st_dev == named.st_dev && pinned.st_ino == named.st_ino
}

@(private = "file")
prepare_same_stat :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino &&
		a.st_size == b.st_size && a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private = "file")
prepare_current :: proc(dir: posix.FD, input: ^Prepare_Input) -> bool {
	pinned, named: posix.stat_t
	return intent.private_input_stat(input.fd, &pinned) &&
		posix.fstatat(dir, input.leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		prepare_same_stat(input.info, pinned) && prepare_same_stat(input.info, named)
}

@(private = "file")
prepare_read :: proc(dir: posix.FD, input: ^Prepare_Input, limit: int, a: mem.Allocator) -> bool {
	input.fd = posix.openat(dir, input.leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if input.fd < 0 || !intent.private_input_stat(input.fd, &input.info) ||
	   input.info.st_size < 1 || i64(input.info.st_size) > i64(limit) ||
	   !prepare_current(dir, input) {return false}
	data, alloc := make([]u8, int(input.info.st_size), a)
	if alloc != nil {return false}
	input.data = data
	return intent.read_open(input.fd, data) && prepare_current(dir, input)
}

@(private = "file")
prepare_digest :: proc(data: []u8, out: ^[32]u8) {
	h: hash.Context
	defer mem.zero_explicit(&h, size_of(h))
	hash.init(&h, .SHA256)
	hash.update(&h, data)
	hash.final(&h, out[:])
}

@(private = "file")
prepare_reread :: proc(dir: posix.FD, input: ^Prepare_Input, scratch: []u8) -> bool {
	data := scratch[:len(input.data)]
	if !prepare_current(dir, input) || posix.lseek(input.fd, 0, .SET) != 0 ||
	   !intent.read_open(input.fd, data) || !prepare_current(dir, input) {return false}
	before, after: [32]u8
	defer {
		mem.zero_explicit(&before, size_of(before))
		mem.zero_explicit(&after, size_of(after))
	}
	prepare_digest(input.data, &before)
	prepare_digest(data, &after)
	return before == after
}

@(private = "file")
prepare_admit :: proc(user: rawptr) -> bool {
	s := (^Prepare_Session)(user)
	current := prepare_directory_current(s) &&
		prepare_reread(s.dir, &s.approval, s.reread) &&
		prepare_reread(s.dir, &s.credential, s.reread) &&
		prepare_current(s.dir, &s.approval) && prepare_current(s.dir, &s.credential) &&
		prepare_directory_current(s)
	approval_closed := prepare_close(&s.approval)
	credential_closed := prepare_close(&s.credential)
	return current && approval_closed && credential_closed
}

@(private = "file")
Prepare_Mode :: enum {Invalid, Pkce, Bearer_Import, Developer_Import}

@(private = "file")
prepare_string :: proc(node: effects.JSON_Node, key: string) -> string {
	value, ok := wire.text(node, key)
	if !ok {return ""}
	return value
}

@(private = "file")
prepare_number :: proc(node: effects.JSON_Node, key: string) -> (u64, bool) {
	value, found := effects.json_member(node, key)
	if !found || value.kind != .Number || value.text == "" ||
	   (len(value.text) > 1 && value.text[0] == '0') {return 0, false}
	for i in 0..<len(value.text) {
		if value.text[i] < '0' || value.text[i] > '9' {return 0, false}
	}
	return strconv.parse_u64(value.text, 10)
}

@(private = "file")
prepare_limits :: proc(root: effects.JSON_Node) -> (soc.Limits, bool) {
	node, found := effects.json_member(root, "limits")
	if !found || node.kind != .Object || len(node.keys) != 5 {return {}, false}
	request, rq := prepare_number(node, "requestBytes")
	response, rs := prepare_number(node, "responseBytes")
	files, f := prepare_number(node, "fileBytes")
	count, c := prepare_number(node, "requests")
	seconds, s := prepare_number(node, "seconds")
	if !rq || !rs || !f || !c || !s || files != 0 ||
	   count == 0 || count > u64(max(u32)) || seconds == 0 || seconds > u64(max(u32)) {return {}, false}
	return {request, response, files, u32(count), u32(seconds)}, true
}

@(private = "file")
prepare_targets :: proc(root: effects.JSON_Node, a: mem.Allocator) -> ([]string, bool) {
	node, found := effects.json_member(root, "targets")
	if !found || node.kind != .Array || len(node.items) == 0 {return nil, false}
	targets, alloc := make([]string, len(node.items), a)
	if alloc != nil {return nil, false}
	for item, i in node.items {
		if item.kind != .String || item.text == "*" ||
		   (i > 0 && targets[i-1] >= item.text) {return nil, false}
		targets[i] = item.text
	}
	return targets, true
}

@(private = "file")
prepare_rights :: proc(root: effects.JSON_Node, p: ^soc.Policy, a: mem.Allocator) -> bool {
	node, found := effects.json_member(root, "rights")
	if !found || node.kind != .Array || len(node.items) == 0 || len(node.items) > 256 {return false}
	rights, alloc := make([]soc.Right, len(node.items), a)
	if alloc != nil {return false}
	has_empty := p.targets[0] == ""
	needs_target, status_only := false, true
	for item, i in node.items {
		if item.kind != .String || (i > 0 && rights[i-1].name >= item.text) {return false}
		row := spec.get(spec.resolve(item.text))
		if row.id == .Invalid || row.name != item.text {return false}
		profile_id, origin := profile(row)
		if i == 0 {p.origin = origin}
		if p.profile != profile_id || p.origin != origin || !soc.profile_audience(profile_id, origin, p.credential) {return false}
		right := soc.Right{soc.Operation(row.id), row.name}
		if p.credential == .Bearer && !scopes_allow(profile_id, origin, p.credential, right, p.scopes) {return false}
		status := p.credential == .Bearer && spec.effects(row)
		if has_empty && row.shape != .Empty && !status {return false}
		needs_target = needs_target || row.shape != .Empty
		status_only = status_only && status
		if p.limits.request_bytes < row.bounds.request_bytes || p.limits.response_bytes < row.bounds.response_bytes ||
		   p.limits.requests < row.bounds.requests || p.limits.seconds < row.bounds.seconds {return false}
		rights[i] = right
	}
	p.rights = rights
	return !(has_empty && len(p.targets) == 1 && needs_target && !status_only)
}

@(private = "file")
prepare_approval :: proc(data: string, a: mem.Allocator) -> (soc.Policy, Prepare_Mode, bool) {
	// The schema has one level of lists and the limits object. Reject
	// nested containers before the tree reader allocates their maps.
	bounds := effects.json_bounds(PREPARE_BYTES)
	bounds.depth = 2
	if effects.preflight_json(data, bounds, a) != .Valid {return {}, .Invalid, false}
	root, parsed := wire.object(data, PREPARE_BYTES, a)
	if !parsed || len(root.keys) != 14 {return {}, .Invalid, false}
	version, numbered := prepare_number(root, "version")
	approved, found := effects.json_member(root, "approved")
	if !numbered || version != 1 || !found || approved.kind != .Bool || !approved.flag {return {}, .Invalid, false}

	p := soc.Policy{
		version = soc.POLICY_VERSION, owner = prepare_string(root, "owner"),
		issuer = prepare_string(root, "issuer"), account = prepare_string(root, "account"),
		subject = prepare_string(root, "subject"), client = prepare_string(root, "client"),
		credential = .Bearer,
	}
	scopes, has_scopes := wire.text(root, "scopes")
	if !has_scopes || p.owner != OWNER || p.issuer != google.GOOGLE_SOCIAL_ISSUER ||
	   p.subject == "" || p.client == "" {return {}, .Invalid, false}
	p.scopes = scopes
	mode: Prepare_Mode
	switch prepare_string(root, "mode") {
	case "pkce": mode = .Pkce
	case "bearer-import": mode = .Bearer_Import
	case "developer-import": mode, p.credential = .Developer_Import, .App_Secret
	case: return {}, .Invalid, false
	}
	args := [5]string{"login", "--account", p.account, "--role", prepare_string(root, "role")}
	command, selected := soc.parse_auth(.Google_Marketing, args[:])
	if !selected {return {}, .Invalid, false}
	p.profile = command.profile
	if p.scopes != ("" if mode == .Developer_Import else soc.profile_info(p.profile).scopes) {return {}, .Invalid, false}

	roots, has_roots := effects.json_member(root, "roots")
	if !has_roots || roots.kind != .Array || len(roots.items) != 1 ||
	   roots.items[0].kind != .String || roots.items[0].text != "" {return {}, .Invalid, false}
	root_values, alloc := make([]string, 1, a)
	if alloc != nil {return {}, .Invalid, false}
	p.roots = root_values

	targets, targeted := prepare_targets(root, a)
	limits, limited := prepare_limits(root)
	if !targeted || !limited {return {}, .Invalid, false}
	p.targets, p.limits = targets, limits
	if !prepare_rights(root, &p, a) {return {}, .Invalid, false}
	return p, mode, true
}

@(private = "file")
prepare_credential :: proc(data: []u8, mode: Prepare_Mode, client: string, parsing, a: mem.Allocator) -> bool {
	if mode == .Pkce {
		text := string(data)
		if !strings.has_prefix(strings.trim_space(text), "{") ||
		   effects.preflight_json(text, effects.json_bounds(google.MAX_CLIENT_FILE), parsing) != .Valid {return false}
		context.allocator = a
		config: google.Client_Config
		if google.client_parse(data, &config) != .None {return false}
		defer google.client_destroy(&config)
		defer {
			mem.zero_explicit(raw_data(config.client_id), len(config.client_id))
			mem.zero_explicit(raw_data(config.path), len(config.path))
		}
		return config.client_id == client && strings.has_prefix(config.path, "/") &&
			len(config.path) <= 1024 && secret.visible(config.path) && strings.index_any(config.path, "%?#@") < 0
	}
	rest := string(data)
	expiry_text, expiry_line := take_line(&rest)
	access, access_line := take_line(&rest)
	refresh, refresh_line := take_line(&rest)
	client_private, private_line := take_line(&rest)
	if !expiry_line || !access_line || !refresh_line || !private_line || rest != "" ||
	   !decimal_size(expiry_text) || access == "" {return false}
	expiry, parsed := strconv.parse_i64(expiry_text, 10)
	if !parsed {return false}
	for value in ([3]string{access, refresh, client_private}) {
		if len(value) > secret.MAX_BYTES || !secret.visible(value) {return false}
	}
	if mode == .Developer_Import {return expiry == 0 && refresh == "" && client_private == ""}
	now := wall(nil)
	return mode == .Bearer_Import && now > 0 && expiry > now
}

@(private = "file")
PREPARE_HEADER :: "noko.google-marketing.login.v1"

@(private = "file")
prepare_packet_mode :: proc(mode: Prepare_Mode) -> string {
	return "pkce" if mode == .Pkce else "import"
}

@(private = "file")
prepare_packet :: proc(data: []u8, mode: Prepare_Mode, encoded, tail: string) -> int {
	digits: [20]u8
	size := strconv.write_int(digits[:], i64(len(encoded)), 10)
	used := 0
	for part in ([8]string{PREPARE_HEADER, "\n", prepare_packet_mode(mode), "\n", size, "\n", encoded, "\n"}) {
		if len(part) > len(data) - used {return 0}
		used += copy(data[used:], part)
	}
	if len(tail) > len(data) - used {return 0}
	return used + copy(data[used:], tail)
}

@(private = "file")
prepare_roundtrip :: proc(data: string, mode: Prepare_Mode, tail: string, p: soc.Policy, a: mem.Allocator) -> bool {
	rest := data
	header, header_line := take_line(&rest)
	kind, kind_line := take_line(&rest)
	size, size_line := take_line(&rest)
	if !header_line || !kind_line || !size_line || header != PREPARE_HEADER ||
	   kind != prepare_packet_mode(mode) || !decimal_size(size) {return false}
	n, parsed := strconv.parse_int(size, 10)
	if !parsed || n < 1 || n > soc.POLICY_BYTES || n >= len(rest) || rest[n] != '\n' ||
	   rest[n+1:] != tail {return false}
	decoded, status := soc.policy_decode(rest[:n], OWNER, catalog, a)
	defer soc.policy_destroy(&decoded, a)
	if status != .Ok || decoded.version != p.version || decoded.profile != p.profile ||
	   decoded.origin != p.origin || decoded.credential != p.credential ||
	   decoded.account != p.account || decoded.owner != p.owner || decoded.issuer != p.issuer ||
	   decoded.subject != p.subject || decoded.client != p.client || decoded.scopes != p.scopes ||
	   decoded.limits != p.limits || len(decoded.rights) != len(p.rights) ||
	   !prepare_vector_equal(decoded.targets, p.targets) || !prepare_vector_equal(decoded.roots, p.roots) {return false}
	for right, i in decoded.rights {
		if right != p.rights[i] {return false}
	}
	return true
}

@(private = "file")
prepare_vector_equal :: proc(a, b: []string) -> bool {
	if len(a) != len(b) {return false}
	for value, i in a {
		if value != b[i] {return false}
	}
	return true
}
