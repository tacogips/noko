package x

import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:time"
import journal "../intentstore"
import auth "../auth"
import sa "../socialauth"
import transport "../transport"
import soc "../soceffects"
import "spec"

X_LOCAL_POLICY_BYTES :: 16*1024

@(private)
Local_Policy :: struct {
	alias: string,
	leaf: [96]u8,
	owner, generation: soc.Digest,
	rights: [16]spec.Right,
	count: int,
	settings: Digest_Settings,
	root, input: string,
	cache_paths: [2]string,
	memory: []string,
	limits: sa.Limits,
}

@(private)
local_policy_bytes :: proc(dir: posix.FD, name: cstring, out: []u8) -> (int, bool) {
	if !journal.private_directory(dir) {return 0, false}
	fd := posix.openat(dir, name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return 0, false}
	stat: posix.stat_t
	checked := posix.fstat(fd, &stat) == .OK && stat.st_size > 0 && stat.st_size <= posix.off_t(len(out))
	n := int(stat.st_size) if checked else 0
	read := checked && journal.read_open(fd, out[:n])
	closed := posix.close(fd) == .OK
	return n, read && closed
}

@(private)
local_policy_owner :: proc(dir: posix.FD) -> soc.Digest {
	stat, ok := digest_fd_identity(dir)
	if !ok {return {}}
	h: hash.Context
	digest_init(&h, "noko.x.local.owner.v1")
	frame_number(&h, u64(stat.device))
	frame_number(&h, u64(stat.inode))
	frame_number(&h, u64(posix.geteuid()))
	return finish(&h)
}

@(private)
local_policy_read :: proc(dir: posix.FD, alias: string, a: mem.Allocator) -> (Local_Policy, bool) {
	if !auth.valid_name(alias) {return {}, false}
	p := Local_Policy{alias = alias, owner = local_policy_owner(dir)}
	if p.owner == {} {return {}, false}
	_ = fmt.bprintf(p.leaf[:], "x-local-%s.json", alias)
	bytes, failure := make([]u8, X_LOCAL_POLICY_BYTES, a)
	if failure != nil {return {}, false}
	n, ready := local_policy_bytes(dir, cstring(&p.leaf[0]), bytes)
	if !ready {return {}, false}
	raw := string(bytes[:n])
	object, decoded := decode_input_json(raw, a)
	if !decoded || object.kind != .Object {return {}, false}
	p.generation = digest_sha(raw)
	version := false
	for name, i in object.keys {
		node := object.items[i]
		switch name {
		case "version":
			if node.kind != .String || node.text != "1" {return {}, false}
			version = true
		case "rights":
			if node.kind != .Array || len(node.items) == 0 || len(node.items) > len(p.rights) {return {}, false}
			for entry, j in node.items {
				if entry.kind != .String {return {}, false}
				right := spec.resolve_right(entry.text)
				if right.id != 10 && right.id != 75 && (right.id < 11 || right.id > 15) &&
				   (right.id < 79 || right.id > 83) {return {}, false}
				for previous in p.rights[:j] {if previous == right {return {}, false}}
				p.rights[j] = right
				p.count += 1
			}
		case "memoryParts":
			if node.kind != .Array || len(node.items) == 0 || len(node.items) > READER_MEMORY_PARTS {return {}, false}
			parts, err := make([]string, len(node.items), a)
			if err != nil {return {}, false}
			for item, j in node.items {
				if item.kind != .String || !spec.absolute_input_path(item.text) {return {}, false}
				for prior in parts[:j] {if prior == item.text {return {}, false}}
				parts[j] = item.text
			}
			p.memory = parts
		case "root", "inputPath", "authorCache", "usageCache", "accountUsername", "stateBackend", "stateFile", "kvRoot", "stateStoreId", "stateScope", "stateKey":
			if node.kind != .String || !spec.clean(node.text, spec.MAX_PATH_BYTES) {return {}, false}
			switch name {
			case "root": p.root = node.text
			case "inputPath": p.input = node.text
			case "authorCache": p.cache_paths[0] = node.text
			case "usageCache": p.cache_paths[1] = node.text
			case "accountUsername": p.settings.account_username = node.text
			case "stateBackend": p.settings.backend = node.text
			case "stateFile": p.settings.file = node.text
			case "kvRoot": p.settings.kv_root = node.text
			case "stateStoreId": p.settings.store = node.text
			case "stateScope": p.settings.scope = node.text
			case "stateKey": p.settings.key = node.text
			}
		case "inputBytes", "outputBytes", "fileBytes", "seconds":
			// Parse a bounded decimal integer from the checked JSON token.
			if node.kind != .Number {return {}, false}
			limit := u64(DIGEST_DATABASE_BYTES)
			if name == "seconds" {limit = 600}
			if name == "inputBytes" || name == "outputBytes" {limit = spec.MAX_LOCAL_INPUT}
			n, ok := reader_decimal(node.text, 1, limit)
			if !ok {return {}, false}
			switch name {
			case "inputBytes": p.limits.request_bytes = n
			case "outputBytes": p.limits.response_bytes = n
			case "fileBytes": p.limits.file_bytes = n
			case "seconds": p.limits.seconds = u32(n)
			}
		case: return {}, false
		}
	}
	p.limits.requests = 1
	if !version || p.count == 0 || p.limits.seconds == 0 ||
	   p.limits.request_bytes == 0 || p.limits.response_bytes == 0 ||
	   (p.root != "" && !spec.absolute_input_path(p.root)) || (p.input != "" && !spec.absolute_input_path(p.input)) {return {}, false}
	return p, true
}

@(private)
local_policy_allows :: proc(policy: ^Local_Policy, right: spec.Right) -> bool {
	for entry in policy.rights[:policy.count] {if entry == right {return true}}
	return false
}

@(private)
Local_Digest :: struct {
	env: ^Environment,
	policy: Local_Policy,
	ctx: Digest_Context,
	root_identity: Digest_Identity,
	pin: Local_Pin,
	path: string,
	command: Command,
}

@(private)
local_dispatch_live :: proc(env: ^Environment) -> bool {
	return env != nil && env.effects.live != nil && env.effects.live(env.effects.user) &&
	       env.effects.deadline != {} && time.tick_diff(time.tick_now(), env.effects.deadline) > 0 &&
	       !transport.cancelled(env.effects.cancel)
}

@(private)
local_policy_current :: proc(env: ^Environment, policy: ^Local_Policy) -> bool {
	if !local_dispatch_live(env) || local_policy_owner(env.effects.dir) != policy.owner {return false}
	bytes: [X_LOCAL_POLICY_BYTES]u8
	n, ready := local_policy_bytes(env.effects.dir, cstring(&policy.leaf[0]), bytes[:])
	return ready && digest_sha(string(bytes[:n])) == policy.generation
}

@(private)
local_digest_live :: proc(user: rawptr) -> bool {return local_dispatch_live((cast(^Local_Digest)user).env)}

@(private)
local_digest_wall :: proc(user: rawptr) -> i64 {
	env := (cast(^Local_Digest)user).env
	return env.effects.wall_seconds(env.effects.user)
}

@(private)
local_digest_authorize :: proc(user: rawptr, check: Digest_Check) -> bool {
	t := cast(^Local_Digest)user
	ctx := &t.ctx
	if check.point == .Invalid || check.verb != t.command.verb || check.owner != ctx.owner ||
	   check.generation != ctx.generation || check.preview != ctx.preview || check.launch != ctx.launch ||
	   check.account != t.policy.alias || check.capability != ctx.capability ||
	   !local_policy_allows(&t.policy, check.right) || !local_policy_current(t.env, &t.policy) ||
	   (check.path != "" && check.path != t.path &&
	    !(check.point == .Input && check.path == t.policy.input && local_pin_current(&t.pin))) {return false}
	if ctx.root.root >= 0 {
		identity, checked := digest_fd_identity(ctx.root.root)
		if !checked || identity != t.root_identity || !journal.private_directory(ctx.root.root) {return false}
	}
	#partial switch check.point {
	case .Plan: return t.command.verb == .Plan
	case .Claim, .Replace: return t.command.verb == .Apply
	case .Status: return t.command.verb == .Status
	case .Input: return check.path == t.policy.input && t.pin.identity != {}
	}
	return true
}

@(private)
local_digest_prepare :: proc(t: ^Local_Digest, env: ^Environment, cmd: Command,
                             preview, launch: soc.Digest, a: mem.Allocator) -> soc.Category {
	t.ctx.root.root, t.pin.root.root = -1, -1
	if !local_dispatch_live(env) || env.effects.wall_seconds == nil || len(cmd.related) != 1 ||
	   cmd.primary != spec.operation_right(.digest) {return .Denied}
	action := spec.Digest_Action.Persist_State
	if cmd.verb != .Status {
		if chosen, ok := cmd.operands.local.mode.(spec.Digest_Action); ok {action = chosen} else {return .Denied}
	}
	if !digest_action_matches(cmd, action) {return .Denied}
	if !preflight_local_semantics(cmd, a) {return .Invalid}
	policy, allowed := local_policy_read(env.effects.dir, cmd.account, a)
	if !allowed || !local_policy_allows(&policy, cmd.primary) ||
	   !local_policy_allows(&policy, cmd.related[0].right) ||
	   !local_pin_prepare(&t.pin, env, &policy, cmd, a) ||
	   u64(len(t.pin.raw)) > policy.limits.request_bytes {return .Denied}
	if cmd.verb != .Status && !local_input_matches(.digest, cmd.operands.local, t.pin.raw, a) {return .Denied}
	t.env, t.policy, t.command = env, policy, cmd
	t.ctx = {user = t, authorize = local_digest_authorize, wall_seconds = local_digest_wall,
		live = local_digest_live, deadline = env.effects.deadline, owner = policy.owner, generation = policy.generation,
		now = {seconds = env.effects.wall_seconds(env.effects.user)}, root = {policy.root, -1}, key = env.effects.key,
		settings = policy.settings, preview = preview, launch = launch,
		fault = env.digest_fault, fault_user = env.effects.user}
	max_deadline := time.tick_add(time.tick_now(), time.Duration(policy.limits.seconds)*time.Second)
	if time.tick_diff(max_deadline, t.ctx.deadline) > 0 {t.ctx.deadline = max_deadline}
	if action != .Read_State && action != .Persist_State {return .Complete}
	if policy.root == "" || policy.limits.file_bytes == 0 {return .Denied}
	expected, resolved := digest_resolve_storage(t.ctx.root, {}, policy.settings, a)
	if !resolved || !digest_grant(cmd.read_grants, expected.grant) {return .Denied}
	t.path = expected.grant
	fd := open_file_root(policy.root)
	if fd < 0 {return .Denied}
	t.ctx.root.root = fd
	identity, ok := digest_fd_identity(fd)
	if !ok || !journal.private_directory(fd) {return .Denied}
	t.root_identity = identity
	t.ctx.capability = {right = cmd.related[0].right, account = cmd.account, root = policy.root,
		target = expected.target, limits = policy.limits, max_files = 1+u8(t.pin.identity != {}), generation = policy.generation}
	return .Complete
}

@(private)
local_digest_execute :: proc(env: ^Environment, cmd: Command, out: []u8, preview, launch: soc.Digest,
                             a: mem.Allocator) -> (int, soc.Outcome) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	t: Local_Digest
	prepared := local_digest_prepare(&t, env, cmd, preview, launch, scratch)
	if prepared != .Complete {
		pin_closed := local_pin_close(&t.pin)
		root_closed := t.ctx.root.root < 0 || posix.close(t.ctx.root.root) == .OK
		if !pin_closed || !root_closed {return 1, {category = .Unsent}}
		return exit_code(prepared), {category = prepared}
	}
	max_bytes := int(t.policy.limits.response_bytes)
	result: soc.Outcome
	if cmd.verb == .Status {
		result = digest_status(&t.ctx, cmd, scratch)
		if result.category != .Denied {
			text: [96]u8
			line := fmt.bprintf(text[:], "{{\"category\":\"%v\",\"durable\":%v}}\n", result.category, result.durable)
			result.written = copy(out, line)
		}
	} else if launch != {} && cmd.verb == .Apply && local_digest_consumed(&t, scratch) {
		result = {category = .Unknown, intent = cmd.approval.id}
	} else {
		_, result = digest_run(&t.ctx, cmd, t.pin.raw, {t.pin.root, t.pin.identity}, out[:min(len(out), max_bytes)], scratch)
	}
	if cmd.verb == .Plan && result.durable && result.category == .Complete {
		detailed, safe := local_digest_preview(&t, out[:min(len(out), max_bytes)], result, scratch)
		if !safe {result.category, result.written = .Unsent, 0} else {result.written = detailed}
	}
	pin_closed := local_pin_close(&t.pin)
	root_closed := t.ctx.root.root < 0 || posix.close(t.ctx.root.root) == .OK
	if !pin_closed || !root_closed {return 1, result}
	return exit_code(result.category), result
}

@(private)
local_digest_binding :: proc(env: ^Environment, command: Command, preview, launch: soc.Digest,
                              fresh: bool, a: mem.Allocator) -> (soc.Digest, bool) {
	t: Local_Digest
	ready := local_digest_prepare(&t, env, command, preview, launch, a) == .Complete
	pin := Digest_Pin{t.pin.root, t.pin.identity}
	pin_path := t.policy.input if t.pin.identity != {} else ""
	valid := ready && command.verb == .Read
	h: hash.Context
	if ready && command.verb == .Apply {
		if fresh {
			valid = digest_workflow_approval(&t.ctx, command, t.pin.raw, pin, a)
		} else {
			call := Digest_Call{ctx = &t.ctx, cmd = command, a = a, deadline = t.ctx.deadline,
				input_bytes = len(t.pin.raw), output_bytes = int(t.policy.limits.response_bytes)}
			input, parsed := digest_input(t.pin.raw, a)
			target, resolved := digest_resolve_storage(t.ctx.root, input, t.ctx.settings, a)
			if parsed && resolved && digest_bind_state(&call, target, pin_path) && digest_journal_ready(&call) {
				plan, found := digest_record_read(&call, .Preview, command.approval.id)
				sealed := digest_commitment(&call, t.pin.raw, pin_path, pin)
				valid = found == .Found && plan.preview == preview && plan.binding == call.binding &&
				        plan.input == sealed && digest_digest_equal(plan.tag, command.approval.confirm)
			}
		}
	}
	if t.ctx.root.root >= 0 && posix.close(t.ctx.root.root) != .OK {valid = false}
	defer local_pin_close(&t.pin)
	if !valid || !local_policy_current(env, &t.policy) {return {}, false}
	digest_init(&h, "noko.x.digest.saved.v1")
	p := preview
	frame_bytes(&h, p[:])
	frame_bytes(&h, t.policy.owner[:])
	frame_bytes(&h, t.policy.generation[:])
	frame(&h, command.account)
	frame(&h, command.related[0].right.name)
	frame(&h, t.pin.raw)
	frame_bytes(&h, pin.identity[:])
	frame_number(&h, u64(t.root_identity.device))
	frame_number(&h, u64(t.root_identity.inode))
	id, confirm := command.approval.id, command.approval.confirm
	frame_bytes(&h, id[:])
	frame_bytes(&h, confirm[:])
	return finish(&h), true
}

@(private)
Local_Pin :: struct {
	root: File_Root,
	leaf, raw: string,
	owned: bool,
	identity: soc.Digest,
}

@(private)
local_pin_close :: proc(pin: ^Local_Pin) -> bool {
	if pin.owned && pin.raw != "" {mem.zero_explicit(raw_data(transmute([]u8)pin.raw), len(pin.raw))}
	closed := pin.root.root < 0 || posix.close(pin.root.root) == .OK
	pin^ = {root = {root = -1}}
	return closed
}

@(private)
local_pin_current :: proc(pin: ^Local_Pin) -> bool {
	if pin.identity == {} {return pin.root.root < 0}
	current, checked := soc.file_identity(pin.root.root, pin.leaf)
	return checked && current == pin.identity
}

@(private)
local_pin_prepare :: proc(pin: ^Local_Pin, env: ^Environment, policy: ^Local_Policy, cmd: Command,
                           a: mem.Allocator) -> bool {
	pin^ = {root = {root = -1}}
	switch file in cmd.operands.local.source {
	case spec.Inline_Local_Input: pin.raw = string(file); return true
	case spec.File_Ref:
		path := file.path
		if policy.input != path || !local_policy_allows(policy, cmd.primary) ||
		   !digest_grant(cmd.read_grants, path) || !spec.file_ref_valid(file, spec.MAX_LOCAL_INPUT) ||
		   file.length > policy.limits.file_bytes || file.length > policy.limits.request_bytes ||
		   !local_policy_current(env, policy) {return false}
		dir, leaf, valid := file_parent(path)
		if !valid || len(leaf) > 255 {return false}
		root := open_file_root(dir)
		if root < 0 {return false}
		pin.root, pin.leaf = {dir, root}, leaf
		identity, checked := soc.file_identity(root, leaf)
		if !checked {return false}
		pin.identity = identity
		name: [256]u8
		copy(name[:], leaf)
		fd := posix.openat(root, cstring(&name[0]), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
		if fd < 0 {return false}
		raw, err := make([]u8, int(file.length), a)
		read := err == nil && journal.read_open(fd, raw)
		closed := posix.close(fd) == .OK
		if err == nil {pin.raw, pin.owned = string(raw), true}
		return read && closed && local_pin_current(pin) && digest_sha(string(raw)) == file.sha256 &&
		       local_policy_current(env, policy)
	case nil: return cmd.verb == .Status
	}
	return false
}

@(private)
decode_pinned_local :: proc(id: spec.ID, text: string, a: mem.Allocator) -> (spec.Local_Input, bool) {
	doc, parsed := decode_input_json(text, a)
	if !parsed || doc.kind != .Object || len(doc.items) != 2 {return {}, false}
	file, valid := member_kind(doc, "input", .Object)
	mode, found := soc.json_member(doc, "inputMode")
	if !valid || !found {return {}, false}
	wire := buffer_start(spec.MAX_DOCUMENT, a)
	write_node(&wire, file)
	if wire.failed {return {}, false}
	ref, resolved := decode_file_reference(buffer_text(&wire), a)
	if !resolved || !spec.file_ref_valid(ref, spec.MAX_LOCAL_INPUT) {return {}, false}
	source := spec.Local_Input{source = ref}
	if id == .digest {
		action := spec.resolve_digest_action(mode.text)
		if mode.kind != .String || action == .Invalid {return {}, false}
		source.mode = action
	} else {
		if id != .collect || mode.kind != .Object {return {}, false}
		config: spec.Collect_Input_Mode
		for key, i in mode.keys {
			value := mode.items[i]
			switch key {
			case "mode":
				if value.kind != .String {return {}, false}
				switch value.text {
				case "author": config.mode = .Author
				case "lookup": config.mode = .Lookup
				case "empty-lookup": config.mode, config.empty_lookup = .Lookup, true
				case: return {}, false
				}
			case "userCache", "usageCache":
				if value.kind != .Bool {return {}, false}
				if key == "userCache" {config.user_cache = value.flag} else {config.usage_cache = value.flag}
			case: return {}, false
			}
		}
		if config.mode == .Invalid {return {}, false}
		source.mode = config
	}
	return source, true
}

@(private)
local_digest_consumed :: proc(t: ^Local_Digest, a: mem.Allocator) -> bool {
	cmd := t.command
	input, valid := digest_input(t.pin.raw, a)
	if !valid {return false}
	target, resolved := digest_resolve_storage(t.ctx.root, input, t.ctx.settings, a)
	pin_path := t.policy.input if t.pin.identity != {} else ""
	call := Digest_Call{ctx = &t.ctx, cmd = cmd, a = a, deadline = t.ctx.deadline,
		input_bytes = len(t.pin.raw), output_bytes = int(t.policy.limits.response_bytes)}
	if !resolved || !digest_bind_state(&call, target, pin_path) || !digest_journal_ready(&call) {return false}
	plan, found := digest_record_read(&call, .Preview, cmd.approval.id)
	expected := digest_commitment(&call, t.pin.raw, pin_path, {t.pin.root, t.pin.identity})
	if found != .Found || plan.preview != t.ctx.preview || plan.binding != call.binding ||
	   plan.input != expected || !digest_digest_equal(plan.tag, cmd.approval.confirm) {return false}
	receipt, settled := digest_record_read(&call, .Receipt, cmd.approval.id)
	if settled == .Found {
		return receipt.binding == plan.binding && receipt.input == plan.input && receipt.launch == t.ctx.launch
	}
	claim, consumed := digest_record_read(&call, .Claim, {})
	return consumed == .Found && claim.id == plan.id && claim.binding == plan.binding &&
	       claim.input == plan.input && claim.launch == t.ctx.launch
}

// Validate inline configurations before opening account or state storage.
// File configurations are checked again against their pinned bytes.
preflight_local_semantics :: proc(cmd: Command, a: mem.Allocator) -> bool {
	if cmd.id != .collect && cmd.id != .digest || cmd.verb == .Status {return true}
	raw, inline := cmd.operands.local.source.(spec.Inline_Local_Input)
	if !inline {
		_, pinned := cmd.operands.local.source.(spec.File_Ref)
		return pinned
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, a, a)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	if !local_input_matches(cmd.id, cmd.operands.local, string(raw), scratch) {return false}
	if cmd.id == .digest {
		_, valid := digest_input(string(raw), scratch)
		return valid
	}
	_, valid := collect_input(string(raw), scratch)
	return valid
}

@(private)
local_digest_preview :: proc(t: ^Local_Digest, out: []u8, result: soc.Outcome, a: mem.Allocator) -> (int, bool) {
	if result.intent == {} || result.written > len(out) {return 0, false}
	input, valid := digest_input(t.pin.raw, a)
	if !valid {return 0, false}
	target, resolved := digest_resolve_storage(t.ctx.root, input, t.ctx.settings, a)
	pin_path := t.policy.input if t.pin.identity != {} else ""
	call := Digest_Call{ctx = &t.ctx, cmd = t.command, a = a, deadline = t.ctx.deadline,
		input_bytes = len(t.pin.raw), output_bytes = len(out)}
	if !resolved || !digest_bind_state(&call, target, pin_path) ||
	   !digest_allow(&call, .Publish, target.grant, result.intent) {return 0, false}
	plan, found := digest_record_read(&call, .Preview, result.intent)
	if found != .Found {return 0, false}
	previous: [64]u8
	digest_hex(plan.prior.digest, &previous)
	line := buffer_start(len(out)-result.written, a)
	put(&line, `{"operation":"digest","right":"digest.persist-state","phases":1,"priorSha256":`)
	quoted(&line, string(previous[:]))
	put(&line, `,"fileBytes":`)
	write_value(&line, t.policy.limits.file_bytes)
	put(&line, "}\n")
	if line.failed {return 0, false}
	return result.written + copy(out[result.written:], buffer_text(&line)), true
}
