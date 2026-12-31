package x

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:time"
import clock "../../taskreconcile"
import journal "../intentstore"
import auth "../auth"
import soc "../soceffects"
import "spec"

// Settings are supplied by the owner policy, with zero numeric fields
// selecting the reviewed defaults. No environment variables are consulted.
Digest_Settings :: struct {
	account_username: string,
	lookback_minutes, max_posts: u64,
	backend, file, kv_root, store, scope, key: string,
}

Digest_Point :: enum u8 {Invalid, Bind, Input, Read, Plan, Claim, Replace, Status, Receipt, Publish}
Digest_Check :: struct {
	point: Digest_Point,
	verb: Verb,
	account: string,
	right: spec.Right,
	capability: Local_Capability,
	path: string,
	owner, generation, preview, launch: soc.Digest,
	intent: soc.Intent_ID,
}

Digest_Cut :: enum u8 {After_Claim, After_Stage, After_Replace, Before_Directory_Sync, After_Receipt, Before_Publish}

// All descriptors, exact local policy and callbacks are borrowed. The host
// authenticates dispatch and the capability at each check, including current
// root identity, limits, account, target and generation. A successful check
// is point-specific. An absent binding, callback or deadline denies.
Digest_Context :: struct {
	user: rawptr,
	authorize: proc(user: rawptr, check: Digest_Check) -> bool,
	live: proc(user: rawptr) -> bool,
	wall_seconds: proc(user: rawptr) -> i64,
	deadline: time.Tick,
	owner, generation, preview, launch: soc.Digest,
	now: clock.Instant, // captured once by the caller for this dispatch
	root: File_Root,
	capability: Local_Capability,
	settings: Digest_Settings,
	key: ^soc.Digest,
	// Crash seams affect the real private file/SQLite replacement path.
	// Production hosts leave fault nil.
	fault: proc(user: rawptr, at: Digest_Cut) -> bool,
	fault_user: rawptr,
}

// The host only supplies this for a previously pinned input and retains
// ownership of both the descriptor and raw bytes.
Digest_Pin :: struct {
	root: File_Root,
	identity: soc.Digest,
}

@(private)
Digest_Call :: struct {
	ctx: ^Digest_Context,
	cmd: Command,
	input: Digest_Input,
	a: mem.Allocator,
	storage: Digest_Storage,
	binding, resource: soc.Digest,
	root_id: Digest_Identity,
	deadline: time.Tick,
	input_bytes, output_bytes, backing_bytes: int,
	pin: Digest_Pin,
	pin_path, pin_relative: string,
}

@(private)
digest_sha :: proc(bytes: string) -> soc.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	hash.update(&h, transmute([]u8)bytes)
	return finish(&h)
}

@(private)
digest_live :: proc(call: ^Digest_Call) -> bool {
	return call.deadline != {} && time.tick_diff(time.tick_now(), call.deadline) > 0 &&
	       (call.ctx.live == nil || call.ctx.live(call.ctx.user))
}

@(private)
digest_allow :: proc(call: ^Digest_Call, point: Digest_Point, path: string = "",
                      id: soc.Intent_ID = {}) -> bool {
	ctx := call.ctx
	if !digest_live(call) || ctx.authorize == nil || ctx.owner == {} || ctx.generation == {} {return false}
	check := Digest_Check{point, call.cmd.verb, call.cmd.account, call.cmd.primary, ctx.capability,
		path, ctx.owner, ctx.generation, ctx.preview, ctx.launch, id}
	if !ctx.authorize(ctx.user, check) {return false}
	check.right = call.cmd.related[0].right
	return ctx.authorize(ctx.user, check)
}

@(private)
digest_action_matches :: proc(cmd: Command, action: spec.Digest_Action) -> bool {
	return cmd.id == .digest && cmd.primary == spec.operation_right(.digest) &&
	       auth.valid_name(cmd.account) && len(cmd.related) == 1 &&
	       cmd.related[0] == (Related_Right{spec.digest_action_right(action), cmd.account}) &&
	       action != .Invalid && cmd.target == "" && cmd.reader_account == "" &&
	       cmd.origin == .Invalid && cmd.credential == .Invalid
}

@(private)
digest_grant :: proc(grants: []string, path: string) -> bool {
	for grant in grants {if grant == path {return true}}
	return false
}

@(private)
digest_bind_state :: proc(call: ^Digest_Call, target: Digest_Storage, pin_path: string) -> bool {
	ctx := call.ctx
	cap := ctx.capability
	expected_read := 1
	if pin_path != "" && pin_path != target.grant {expected_read += 1}
	write := cap.right == spec.digest_action_right(.Persist_State) && call.cmd.verb != .Status
	if cap.right != call.cmd.related[0].right || cap.account != call.cmd.account ||
	   cap.root != target.root.path || cap.target != target.target || cap.generation != ctx.generation ||
	   cap.limits.requests < 1 || cap.limits.seconds < 1 || cap.max_files < u8(expected_read) ||
	   cap.limits.request_bytes < u64(call.input_bytes) ||
	   pin_path != "" && u64(call.input_bytes) > cap.limits.file_bytes || cap.limits.response_bytes == 0 ||
	   len(call.cmd.read_grants) != expected_read || !digest_grant(call.cmd.read_grants, target.grant) ||
	   len(call.cmd.create_grants) != (1 if write else 0) ||
	   write && call.cmd.create_grants[0] != target.grant {return false}
	max_time := time.tick_add(time.tick_now(), time.Duration(cap.limits.seconds)*time.Second)
	if time.tick_diff(call.deadline, max_time) < 0 {call.deadline = max_time}
	call.output_bytes = int(min(u64(call.output_bytes), cap.limits.response_bytes))
	_, kv := target.target.(KV_State)
	call.backing_bytes = int(min(u64(DIGEST_DATABASE_BYTES if kv else DIGEST_STATE_BYTES), cap.limits.file_bytes))
	if call.backing_bytes == 0 || !digest_allow(call, .Bind, target.grant) ||
	   !journal.private_directory(ctx.root.root) {return false}
	root_id, identified := digest_fd_identity(ctx.root.root)
	if !identified {return false}
	call.root_id, call.storage = root_id, target
	h: hash.Context
	digest_init(&h, "noko.x.digest.backing.v1")
	frame_number(&h, u64(root_id.device))
	frame_number(&h, u64(root_id.inode))
	frame(&h, target.relative)
	call.resource = finish(&h)
	digest_init(&h, "noko.x.digest.binding.v1")
	frame(&h, string(ctx.owner[:]))
	frame(&h, string(ctx.generation[:]))
	frame(&h, call.cmd.account)
	frame(&h, call.cmd.primary.name)
	frame(&h, cap.right.name)
	frame(&h, target.grant)
	resource := call.resource
	frame(&h, string(resource[:]))
	if kv, ok := target.target.(KV_State); ok {
		frame(&h, "kv")
		frame(&h, kv.root)
		frame(&h, kv.store)
		frame(&h, kv.scope)
		frame(&h, kv.key)
	} else {frame(&h, "file")}
	frame_number(&h, cap.limits.file_bytes)
	frame_number(&h, cap.limits.request_bytes)
	frame_number(&h, cap.limits.response_bytes)
	frame_number(&h, u64(cap.limits.seconds))
	frame_number(&h, u64(cap.limits.requests))
	frame_number(&h, u64(cap.max_files))
	call.binding = finish(&h)
	return true
}

@(private)
digest_commitment :: proc(call: ^Digest_Call, raw, pin_path: string, pin: Digest_Pin) -> soc.Digest {
	h: hash.Context
	digest_init(&h, "noko.x.digest.input.v1")
	frame(&h, raw)
	frame(&h, pin_path)
	if ref, pinned := call.cmd.operands.local.source.(spec.File_Ref); pinned {frame(&h, ref.path)}
	identity := pin.identity
	frame(&h, string(identity[:]))
	frame(&h, call.cmd.operands.correlation)
	frame(&h, "payload")
	frame_number(&h, u64(call.cmd.operands.timeout_ms))
	frame(&h, call.storage.display)
	frame(&h, string(call.ctx.preview[:]))
	return finish(&h)
}

// Execute a typed digest command before the OAuth/single-wire path. The
// caller supplies bounded raw input, including for a pinned source. On
// status use digest_status, which never re-executes a write.
digest_run :: proc(ctx: ^Digest_Context, cmd: Command, raw: string, pin: Digest_Pin,
                       out: []u8, allocator: mem.Allocator) -> (int, soc.Outcome) {
	return digest_dispatch(ctx, cmd, raw, pin, out, allocator, false)
}

// Check an unused saved approval against its frozen operands and the
// original preview commitment before launch. The host provides a checked
// launch commitment, then repeats the same checks at dispatch.
digest_workflow_approval :: proc(ctx: ^Digest_Context, cmd: Command, raw: string, pin: Digest_Pin,
                                 a: mem.Allocator) -> bool {
	if ctx == nil || ctx.preview == {} || ctx.launch == {} || cmd.verb != .Apply {return false}
	_, verdict := digest_dispatch(ctx, cmd, raw, pin, nil, a, true)
	return verdict.category == .Complete
}

@(private)
digest_dispatch :: proc(ctx: ^Digest_Context, cmd: Command, raw: string, pin: Digest_Pin,
                        out: []u8, allocator: mem.Allocator, check_only: bool) -> (int, soc.Outcome) {
	if ctx == nil || (cmd.verb == .Apply && (ctx.preview == {}) != (ctx.launch == {})) ||
	   (cmd.verb != .Apply && ctx.launch != {}) || spec.validate(.digest, cmd.operands) != .Extended ||
	   cmd.verb == .Status || cmd.operands.timeout_ms < 1 || cmd.operands.timeout_ms > 600000 ||
	   len(raw) == 0 || len(raw) > spec.MAX_LOCAL_INPUT {
		return 0, {category = .Invalid}
	}
	mode, mode_ok := cmd.operands.local.mode.(spec.Digest_Action)
	if !mode_ok || !digest_action_matches(cmd, mode) {return 0, {category = .Denied}}
	persist := mode == .Persist_State
	if (!persist && cmd.verb != .Read) || (persist && cmd.verb != .Plan && cmd.verb != .Apply) ||
	   (cmd.verb == .Apply && (cmd.approval.id == {} || cmd.approval.confirm == {})) ||
	   (cmd.verb != .Apply && cmd.approval != {}) {return 0, {category = .Denied}}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	call := Digest_Call{ctx = ctx, cmd = cmd, a = a, deadline = ctx.deadline,
		input_bytes = len(raw), output_bytes = min(len(out), spec.MAX_LOCAL_INPUT)}
	if call.deadline == {} {return 0, {category = .Denied}}
	cmd_deadline := time.tick_add(time.tick_now(), time.Duration(cmd.operands.timeout_ms)*time.Millisecond)
	if time.tick_diff(call.deadline, cmd_deadline) < 0 {call.deadline = cmd_deadline}
	pin_path, pin_relative := "", ""
	switch source in cmd.operands.local.source {
	case spec.Inline_Local_Input:
		if string(source) != raw || pin.identity != {} {return 0, {category = .Invalid}}
	case spec.File_Ref:
		if !strings.starts_with(pin.root.path, "/") || !digest_path_valid(pin.root.path[1:]) ||
		   pin.identity == {} {return 0, {category = .Denied}}
		relative, valid := digest_under(pin.root.path, source.path)
		if !valid {return 0, {category = .Denied}}
		path, err := strings.concatenate({pin.root.path, "/", relative}, a)
		if err != nil || len(path) > 4096 || !digest_grant(cmd.read_grants, path) {return 0, {category = .Denied}}
		pin_path, pin_relative = path, relative
		if source.length != u64(len(raw)) || digest_sha(raw) != source.sha256 {return 0, {category = .Denied}}
	case nil: return 0, {category = .Invalid}
	}
	input, valid := digest_input(raw, a)
	if !valid || input.action != mode {return 0, {category = .Invalid}}
	call.input = input
	if persist || mode == .Read_State {
		target, resolved := digest_resolve_storage(ctx.root, input, ctx.settings, a)
		if !resolved {return 0, {category = .Invalid}}
		if !digest_bind_state(&call, target, pin_path) {return 0, {category = .Denied}}
	} else if len(cmd.create_grants) != 0 || len(cmd.read_grants) != (1 if pin_path != "" else 0) ||
	          !digest_allow(&call, .Bind) {return 0, {category = .Denied}}
	call.pin, call.pin_path, call.pin_relative = pin, pin_path, pin_relative
	if !digest_pin_current(&call) {return 0, {category = .Denied}}

	now := ctx.now
	if explicit, ok := input.now.(clock.Instant); ok {now = explicit}
	if !digest_clock_valid(now) {return 0, {category = .Invalid}}
	if check_only {
		commitment := digest_commitment(&call, raw, pin_path, pin)
		return 0, {category = digest_check_workflow(&call, commitment)}
	}
	b := buffer_start(call.output_bytes, a)
	switch mode {
	case .Read_State:
		return digest_read_state(&call, now, &b, out)
	case .Persist_State:
		return digest_persist(&call, digest_commitment(&call, raw, pin_path, pin), now, &b, out)
	case .Normalize_Fetched_Posts:
		if !digest_normalize(input, now, &b) {return 0, {category = .Invalid}}
	case .Validate_Summary_Output:
		if !digest_summary(input, &b, a) {return 0, {category = .Invalid}}
	case .No_Digest_Output:
		digest_no_output(input, &b)
	case .Invalid: return 0, {category = .Denied}
	}
	return digest_output(&call, &b, out, {category = .Complete})
}

@(private)
digest_output :: proc(call: ^Digest_Call, b: ^Buffer, out: []u8, outcome: soc.Outcome) -> (int, soc.Outcome) {
	if b.failed {return 0, {category = .Invalid}}
	effect := outcome
	if !digest_allow(call, .Publish, call.storage.grant, outcome.intent) {
		effect.category = .Denied
		return 0, effect
	}
	n := copy(out, buffer_text(b))
	effect.written = n
	return n, effect
}

@(private)
digest_pin_current :: proc(call: ^Digest_Call) -> bool {
	if call.pin_path == "" {return true}
	if !digest_allow(call, .Input, call.pin_path) {return false}
	current, checked := soc.file_identity(call.pin.root.root, call.pin_relative)
	return checked && current == call.pin.identity
}
