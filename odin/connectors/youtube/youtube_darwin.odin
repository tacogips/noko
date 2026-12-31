package youtube

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:time"
import "core:sys/posix"
import auth "../auth"
import sa "../socialauth"
import fx "../soceffects"
import transport "../transport"
import "spec"

// The host owns every descriptor, callback and account environment throughout
// this synchronous call. root_name is the owner-approved canonical root.
Host :: struct {
	accounts: ^sa.Env,
	effects: fx.Context,
	root: posix.FD,
	root_name: string,
	prepare_journal: proc(^Host) -> bool,
}

Call :: struct {
	host: ^Host,
	cmd: spec.Command,
	ctx: fx.Context,
	access: fx.Access,
	bindings: [64]sa.Binding,
	count: int,
	wire: fx.Wire,
	read_status: int,
	session: Session,
}

profile :: proc(role: spec.Role) -> sa.Profile {
	switch role {
	case .Invalid: return .Invalid
	case .Reader: return .YouTube_Reader
	case .Writer: return .YouTube_Writer
	}
	return .Invalid
}

catalog :: proc(p: sa.Profile, origin: sa.Origin, allowed: sa.Right) -> bool {
	row := spec.get(spec.ID(allowed.id))
	return row.id != .Invalid && profile(row.role) == p && origin == .YouTube && row.name == allowed.name
}

scopes_allow :: proc(p: sa.Profile, origin: sa.Origin, kind: sa.Credential_Kind,
                      right: sa.Right, scopes: string) -> bool {
	return kind == .Bearer && catalog(p, origin, right) && scopes == sa.profile_info(p).scopes
}

// SHA-256 over an ordered vector of length-prefixed byte strings.
commitment :: proc(parts: []string) -> fx.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	for part in parts {
		count := u64le(len(part))
		hash.update(&h, mem.ptr_to_bytes(&count))
		hash.update(&h, transmute([]u8)part)
	}
	digest: fx.Digest
	hash.final(&h, digest[:])
	return digest
}

@(private)
generation :: proc(call: ^Call) -> fx.Digest {
	parts: [193]string
	snapshots: [64]auth.Policy_Binding
	parts[0] = "noko.youtube.generation.v1"
	for i in 0..<call.count {
		s := &snapshots[i]
		s^ = sa.binding_snapshot(&call.bindings[i])
		parts[1+3*i] = s.policy
		parts[2+3*i] = string(mem.ptr_to_bytes(&s.login))
		parts[3+3*i] = string(mem.ptr_to_bytes(&s.generation))
	}
	return commitment(parts[:1+3*call.count])
}

@(private)
bind_right :: proc(call: ^Call, id: spec.ID, account, target, root: string,
                   limits: sa.Limits, allocator: mem.Allocator) -> bool {
	if call.count == len(call.bindings) {return false}
	row := spec.get(id)
	right := sa.Right{sa.Operation(id), row.name}
	binding, status := sa.bind(call.host.accounts, {profile(row.role), .YouTube, .Bearer,
		account, right, right, target, root, limits}, allocator)
	if status != .Ok {return false}
	call.bindings[call.count] = binding
	call.count += 1
	return true
}

@(private)
call_open :: proc(call: ^Call, host: ^Host, cmd: spec.Command, allocator: mem.Allocator) -> bool {
	row := spec.get(cmd.id)
	if host == nil || host.accounts == nil || row.id == .Invalid || !spec.command_valid(cmd) {return false}
	call.host, call.cmd, call.ctx = host, cmd, host.effects
	call.ctx.user = call
	call.ctx.authorize = authorize
	call.ctx.live = live
	call.ctx.wall_seconds = wall
	if host.effects.fault != nil {call.ctx.fault = fault}
	file := spec.file_of(cmd.operands)
	root := ""
	if file.path != "" {
		if host.root < 0 || host.root_name == "" || cmd.read_grant != file.path {return false}
		root = host.root_name
	}
	target := spec.target_of(cmd.operands)
	request_bytes := row.bounds.file
	if row.role == .Writer {request_bytes = 64 * 1024 + min(request_bytes, u64(spec.CHUNK_BYTES))}
	if cmd.id == .Caption_Upload {request_bytes = 64 * 1024 + spec.CAPTION_BYTES}
	limits := sa.Limits{request_bytes, row.bounds.response, row.bounds.file, row.bounds.requests, 120}
	if cmd.mode == .Status {
		// A status-only policy explicitly includes the empty target and root.
		limits = {0, 0, 0, 1, 120}
	}
	if query, is_query := cmd.operands.(spec.Query); is_query && row.role == .Reader {
		for pair in query.pairs[:query.count] {
			switch pair.key {
			case "id", "videoId", "playlistId", "channelId", "forChannelId", "forHandle", "forUsername", "categoryId":
				remaining := pair.value
				for entry in strings.split_iterator(&remaining, ",") {
					if entry == "" || !bind_right(call, cmd.id, cmd.account, entry, root, limits, allocator) {return false}
				}
			}
		}
	}
	if call.count == 0 && !bind_right(call, cmd.id, cmd.account, target, root, limits, allocator) {return false}
	for i in 1..<call.count {
		if sa.binding_snapshot(&call.bindings[i]) != sa.binding_snapshot(&call.bindings[0]) {return false}
	}
	identity := sa.binding_identity(&call.bindings[0])
	if row.role == .Writer && cmd.mode != .Status {
		channel := spec.channel_of(cmd.operands)
		reader_limits := sa.Limits{0, spec.RESPONSE_BYTES, 0, 1, 120}
		if cmd.reader_grant != "channels" || cmd.reader == cmd.account ||
		   !bind_right(call, .Channels, cmd.reader, channel, "", reader_limits, allocator) {return false}
		if cmd.id == .Caption_Upload || cmd.id == .Video_Privacy {
			if cmd.related_operation != "videos" || cmd.related_account != cmd.reader ||
			   !bind_right(call, .Videos, cmd.reader, target, "", reader_limits, allocator) {return false}
		} else if cmd.related_operation != "" || cmd.related_account != "" {return false}
		for i in 1..<call.count {
			other := sa.binding_identity(&call.bindings[i])
			if identity.issuer != other.issuer || identity.subject != other.subject {return false}
		}
	}
	call.access = {
		family = .YouTube, operation = u16(row.id),
		owner = commitment({"noko.youtube.owner.v1", host.accounts.owner, cmd.account, identity.issuer, identity.subject}),
		rights = commitment({"noko.youtube.rights.v1", row.name, cmd.account, cmd.reader, cmd.reader_grant,
			cmd.related_operation, cmd.related_account, cmd.read_grant, spec.channel_of(cmd.operands), target, cmd.correlation}),
		generation = generation(call),
	}
	return true
}

@(private)
journal_ready :: proc(call: ^Call) -> bool {
	host := call.host
	if host.prepare_journal != nil && !host.prepare_journal(host) {return false}
	call.ctx.dir, call.ctx.key = host.effects.dir, host.effects.key
	return call.ctx.dir >= 0 && call.ctx.key != nil && call.ctx.key^ != {}
}

@(private)
call_close :: proc(call: ^Call) {
	secret_close(&call.session)
	for i in 0..<call.count {sa.binding_destroy(&call.bindings[i])}
}

@(private)
live :: proc(user: rawptr) -> bool {
	call := (^Call)(user)
	host := &call.host.effects
	return host.live != nil && host.live(host.user)
}

@(private)
wall :: proc(user: rawptr) -> i64 {
	host := &(^Call)(user).host.effects
	return host.wall_seconds(host.user) if host.wall_seconds != nil else 0
}

@(private)
fault :: proc(user: rawptr, point: fx.Fault, ordinal: u32) -> bool {
	host := &(^Call)(user).host.effects
	return host.fault(host.user, point, ordinal)
}

@(private)
authorize :: proc(user: rawptr, request: fx.Authorization) -> bool {
	call := (^Call)(user)
	host := &call.host.effects
	if request.access != call.access || request.http_authority != "" && request.http_authority != spec.ORIGIN ||
	   request.file_path != "" && request.file_path != call.cmd.read_grant {return false}
	if request.http_authority != "" {
		path, _, _ := strings.partition(request.http_target, "?")
		#partial switch request.method {
		case .GET:
			if path != call.wire.target {
				expected, _, _ := strings.partition(call.wire.target, "?")
				if path != expected {return false}
			}
			if request.http_target != call.wire.target {return false}
		case .POST, .PUT, .DELETE:
			if call.cmd.mode != .Apply || path != spec.get(call.cmd.id).path {return false}
		case: return false
		}
	}
	if host.authorize != nil && !host.authorize(host.user, request) {return false}
	if request.point == .Before_Send || request.point == .Publish {
		for i in 0..<call.count {
			if i > 0 && call.bindings[i].need.account == call.bindings[i-1].need.account &&
			   sa.binding_snapshot(&call.bindings[i]) == sa.binding_snapshot(&call.bindings[i-1]) {continue}
			if sa.revalidate(call.host.accounts, &call.bindings[i]) != .Ok {return false}
		}
	}
	return true
}

@(private)
query_target :: proc(path: string, pairs: []spec.Pair, allocator: mem.Allocator) -> (string, bool) {
	capacity := len(path)
	for pair in pairs {capacity += 2 + len(pair.key) + 3*len(pair.value)}
	data, err := make([]byte, min(capacity, fx.MAX_TARGET), allocator)
	if err != nil {return "", false}
	n := copy(data, path)
	digits := "0123456789ABCDEF"
	for pair, i in pairs {
		if n+len(pair.key)+2 > len(data) {return "", false}
		data[n] = '?' if i == 0 else '&'
		n += 1
		n += copy(data[n:], pair.key)
		data[n] = '='
		n += 1
		for c in transmute([]u8)pair.value {
			if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' ||
			   c == '_' || c == '-' || c == '.' || c == '~' {
				if n == len(data) {return "", false}
				data[n] = c
				n += 1
			} else {
				if len(data)-n < 3 {return "", false}
				data[n], data[n+1], data[n+2] = '%', digits[c>>4], digits[c&15]
				n += 3
			}
		}
	}
	return string(data[:n]), true
}

@(private)
bearer :: proc(lease: ^sa.Lease) -> fx.Credential {
	return {spec.ORIGIN, "Authorization", "Bearer ", sa.lease_secret(lease)}
}

@(private)
Read_Gate :: struct {
	call: ^Call,
	auth: fx.Authorization,
}

@(private)
read_admitted :: proc(raw: rawptr) -> bool {
	gate := (^Read_Gate)(raw)
	return live(gate.call) && !transport.cancelled(gate.call.ctx.cancel) &&
	       time.tick_diff(time.tick_now(), gate.call.ctx.deadline) > 0 &&
	       authorize(gate.call, gate.auth)
}

@(private)
read :: proc(call: ^Call, binding: int, id: spec.ID, pairs: []spec.Pair,
             out: []u8, limit: u64, allocator: mem.Allocator) -> (int, fx.Category) {
	call.read_status = 0
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	target, ok := query_target(spec.get(id).path, pairs, a)
	if !ok {return 0, .Invalid}
	lease, status := sa.lease(call.host.accounts, &call.bindings[binding])
	defer sa.lease_destroy(&lease)
	if status != .Ok {return 0, .Denied}
	limits := transport.default_limits()
	limits.body, limits.attempts = limit, 1
	limits.total = min(limits.total, time.tick_diff(time.tick_now(), call.ctx.deadline))
	if limits.total <= 0 {return 0, .Denied}
	call.wire = {method = .GET, authority = spec.ORIGIN, target = target, limits = limits, credential = bearer(&lease)}
	defer call.wire = {}
	wire, valid := fx.wire_digest(&call.wire)
	if !valid {return 0, .Invalid}
	gate := Read_Gate{call, {point = .Read, access = call.access, method = .GET, http_authority = spec.ORIGIN,
	                        http_target = target, wire = wire}}
	if !read_admitted(&gate) {return 0, .Denied}
	client: transport.Client
	hosts := [1]string{spec.ORIGIN}
	if transport.client_open(&client, {hosts = hosts[:], test = call.ctx.test_transport}, a) != .None {
		return 0, .Unsent
	}
	defer transport.client_close(&client)
	url, err := strings.concatenate({"https://", spec.ORIGIN, target}, a)
	if err != nil {return 0, .Unsent}
	gate.auth.point, gate.auth.purpose = .Before_Send, .Read
	reply, failure := transport.perform(&client, {method = .GET, url = url, limits = limits,
		credential = call.wire.credential, cancel = call.ctx.cancel, admission = {&gate, read_admitted},
		before_send = {&gate, read_admitted}, foreground_admission = true})
	defer transport.response_destroy(&reply)
	call.read_status = max(reply.status, failure.status)
	if !read_admitted(&gate) {return 0, .Denied}
	if failure.code != .None || reply.status != 200 {return 0, .Partial}
	if len(reply.body) > len(out) || fx.preflight_json(string(reply.body), fx.json_bounds(int(limit)), a) != .Valid {
		return 0, .Invalid
	}
	gate.auth.point = .Publish
	if !read_admitted(&gate) {return 0, .Denied}
	return copy(out, reply.body), .Complete
}

// Read, preview, apply and status all authorize through the same family adapter.
run :: proc(host: ^Host, cmd: spec.Command, out: []u8, allocator: mem.Allocator) -> (int, fx.Outcome) {
	call: Call
	defer call_close(&call)
	if !call_open(&call, host, cmd, allocator) {return 2, {category = .Denied}}
	switch cmd.mode {
	case .Get:
		if query, ok := cmd.operands.(spec.Query); ok {
			n, status := read(&call, 0, cmd.id, query.pairs[:query.count], out, spec.RESPONSE_BYTES, allocator)
			return 0 if status == .Complete else 1, {category = status, written = n}
		}
		if !journal_ready(&call) {return 1, {category = .Unsent}}
		return collect_file(&call, out, allocator)
	case .Plan, .Apply:
		if !journal_ready(&call) {return 1, {category = .Unsent}}
		return effect(&call, {}, {}, out, allocator)
	case .Status:
		id: fx.Intent_ID
		if !decode_hex(cmd.intent, id[:]) {return 2, {category = .Invalid}}
		if !journal_ready(&call) {return 1, {category = .Unsent}}
		code, result := fx.status(&call.ctx, call.access, id, out, allocator)
		return render_resource(code, result, out)
	case .Invalid: return 2, {category = .Invalid}
	}
	return 2, {category = .Invalid}
}

decode_hex :: proc(text: string, bytes: []u8) -> bool {
	if len(text) != len(bytes)*2 {return false}
	table :: "0123456789abcdef"
	for i in 0..<len(bytes) {
		a, b := strings.index_byte(table, text[i*2]), strings.index_byte(table, text[i*2+1])
		if a < 0 || b < 0 {return false}
		bytes[i] = u8(a*16+b)
	}
	for byte in bytes {if byte != 0 {return true}}
	return false
}

encode_hex :: proc(out, data: []u8) {
	table := "0123456789abcdef"
	for byte, i in data {
		out[i*2], out[i*2+1] = table[byte>>4], table[byte&15]
	}
}
