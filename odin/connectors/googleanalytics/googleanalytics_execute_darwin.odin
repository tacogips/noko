package googleanalytics

import "core:mem"
import "core:fmt"
import "core:crypto"
import "core:crypto/hmac"
import "core:strings"
import auth "../auth"
import strict "../../authusers/strictjson"
import store "../intentstore"
import secret "../secret"
import effects "../soceffects"
import social "../socialauth"
import spec "spec"

Host :: struct {
	auth: ^social.Env,
	execution: effects.Context,
}

profile :: proc(role: spec.Role) -> social.Profile {
	switch role {
	case .Reader: return .Analytics_Reader
	case .Writer: return .Analytics_Writer
	case .Admin: return .Analytics_Admin
	case .Invalid: return .Invalid
	}
	return .Invalid
}

origin :: proc(service: spec.Service) -> social.Origin {
	switch service {
	case .Admin_Alpha, .Admin_Beta: return .Analytics_Admin
	case .Data_Alpha, .Data_Beta: return .Analytics_Data
	case .Tag_Manager: return .Tag_Manager
	case .Invalid: return .Invalid
	}
	return .Invalid
}

catalog :: proc(p: social.Profile, audience: social.Origin, right: social.Right) -> bool {
	row := spec.get(spec.ID(right.id))
	return row.supported && row.name == right.name && profile(row.role) == p && origin(row.service) == audience
}

scopes_allow :: proc(p: social.Profile, audience: social.Origin, kind: social.Credential_Kind,
                     right: social.Right, scopes: string) -> bool {
	return kind == .Bearer && catalog(p, audience, right) && scopes == social.profile_info(p).scopes
}

@(private)
Work :: struct {
	host: ^Host,
	ctx: effects.Context,
	binding: social.Binding,
	lease: social.Lease,
	row: spec.Row,
	access: effects.Access,
	wire: effects.Wire,
	phase: [1]effects.Phase,
	selection: [dynamic]Selection_Node,
	output: []u8,
	written: int,
	scratch: mem.Allocator,
	report: Report,
}

@(private)
wall :: proc(user: rawptr) -> i64 {
	w := (^Work)(user)
	if w == nil || w.host.execution.wall_seconds == nil do return 0
	return w.host.execution.wall_seconds(w.host.execution.user)
}

@(private)
live :: proc(user: rawptr) -> bool {
	w := (^Work)(user)
	return w != nil && social.gate_live(w.host.auth.gate) &&
	       (w.host.execution.live == nil || w.host.execution.live(w.host.execution.user))
}

@(private)
fault :: proc(user: rawptr, at: effects.Fault, ordinal: u32) -> bool {
	w := (^Work)(user)
	return w != nil && w.host.execution.fault != nil && w.host.execution.fault(w.host.execution.user, at, ordinal)
}

@(private)
authorized :: proc(user: rawptr, request: effects.Authorization) -> bool {
	w := (^Work)(user)
	if w == nil || request.access != w.access || request.file_path != "" do return false
	if request.http_authority != "" {
		digest, valid := effects.wire_digest(&w.wire)
		if !valid || request.http_authority != w.wire.authority || request.http_target != w.wire.target ||
		   request.method != w.wire.method || request.wire != digest { return false }
	}
	if w.host.execution.authorize != nil && !w.host.execution.authorize(w.host.execution.user, request) do return false
	if request.point == .Preview || request.point == .Apply || request.point == .Status {
		return social.gate_active(w.host.auth.gate)
	}
	return social.revalidate(w.host.auth, &w.binding) == .Ok
}

@(private)
bind :: proc(w: ^Work, host: ^Host, cmd: Command, target: string, request_size: int, a: mem.Allocator) -> bool {
	if host == nil || host.auth == nil || host.auth.catalog != catalog || len(target) > social.ID_BYTES do return false
	row := spec.get(cmd.id)
	if !row.supported || (row.effect == .Delete) != cmd.deletion do return false
	right := social.Right{social.Operation(row.id), row.name}
	need := social.Need{
		profile = profile(row.role), origin = origin(row.service), credential = .Bearer,
		account = cmd.account, right = right, grant = right, target = target,
		limits = {request_bytes = u64(request_size), response_bytes = spec.MAX_REPLY,
			requests = REPORT_PAGES if supports_offset(row) || row.field == "gaSearchChangeHistoryEvents" else 1, seconds = 30},
	}
	w.host, w.row, w.scratch = host, row, a
	st: auth.Status
	w.binding, st = social.bind(host.auth, need, a)
	if st != .Ok do return false
	snapshot := social.binding_snapshot(&w.binding)
	identity := social.binding_identity(&w.binding)
	login := snapshot.login
	generation := u64be(snapshot.generation)
	w.access = {
		family = .Google_Analytics, operation = u16(row.id),
		owner = digest({"noko.googleanalytics.owner.v1", host.auth.owner, cmd.account, identity.issuer, identity.subject, snapshot.subject}),
		rights = digest({"noko.googleanalytics.rights.v1", row.qualified, cmd.account, target}),
		generation = digest({"noko.googleanalytics.generation.v1", snapshot.policy, string(login[:]),
			string((cast(^[8]u8)&generation)[:])}),
	}
	w.ctx = host.execution
	w.ctx.user = w
	w.ctx.authorize, w.ctx.live, w.ctx.wall_seconds, w.ctx.fault = authorized, live, wall, fault
	return true
}

@(private)
release :: proc(w: ^Work) {
	destroy_selection(&w.selection)
	social.lease_destroy(&w.lease)
	social.binding_destroy(&w.binding)
}

@(private)
open_lease :: proc(w: ^Work) -> bool {
	lease, status := social.lease(w.host.auth, &w.binding)
	if status != .Ok do return false
	w.lease = lease
	w.wire.credential = effects.Credential{w.wire.authority, "Authorization", "Bearer ", social.lease_secret(&w.lease)}
	return w.wire.credential != nil
}

@(private)
materialize :: proc(user: rawptr, phase: u32, recipe: effects.Phase, predecessor: ^effects.Outcome,
                     a: mem.Allocator) -> (effects.Wire, bool) {
	w := (^Work)(user)
	_ = predecessor
	_ = a
	if w == nil || phase != 1 || recipe != w.phase[0] do return {}, false
	return w.wire, w.wire.credential != nil
}

@(private)
safe_reply :: proc(node: strict.Node, token: string) -> bool {
	if token != "" && node.kind == .String && strings.contains(node.text, token) do return false
	for key in node.keys {
		if token != "" && strings.contains(key, token) do return false
	}
	for item in node.items {
		if !safe_reply(item, token) do return false
	}
	return true
}

@(private)
response_node :: proc(response: ^effects.Response, a: mem.Allocator) -> (strict.Node, bool) {
	node, result := effects.decode_json(string(response.body), effects.json_bounds(spec.MAX_REPLY), a)
	if result != .Valid || node.kind != .Object do return {}, false
	for key in node.keys {
		if key == "error" || key == "errors" do return {}, false
	}
	return node, true
}

@(private)
matches_reply :: proc(user: rawptr, phase: u32, recipe: effects.Phase, wire: ^effects.Wire,
                       response: ^effects.Response, a: mem.Allocator) -> effects.Receipt {
	w := (^Work)(user)
	if w == nil || phase != 1 || recipe != w.phase[0] || wire == nil || response == nil do return {}
	switch response.status {
	case 400, 401, 403, 404, 409, 422:
		status := u64be(response.status)
		return {category = .Rejected, evidence = digest({"noko.googleanalytics.rejection.v1", wire.target,
			string((cast(^[8]u8)&status)[:]), string(response.body)})}
	}
	if response.status < 200 || response.status >= 300 do return {}
	correlation, category := mutation_evidence(w, wire, response, a)
	if category != .Complete && category != .Pending do return {}
	return {
		category = category, correlation = correlation,
		evidence = digest({"noko.googleanalytics.receipt.v1", w.row.qualified, wire.target, string(response.body)}),
	}
}

@(private)
read_wire :: proc(user: rawptr, cursor: string, a: mem.Allocator) -> (effects.Wire, bool) {
	_ = a
	w := (^Work)(user)
	if w == nil do return {}, false
	if w.report.enabled do return report_wire(w, cursor, a)
	return w.wire, cursor == ""
}

@(private)
decode_page :: proc(user: rawptr, reply: ^effects.Response, a: mem.Allocator) -> (effects.Page, bool) {
	w := (^Work)(user)
	if w == nil || reply == nil do return {}, false
	if w.report.enabled do return report_page(w, reply, a)
	node, valid := response_node(reply, a)
	if !valid || !redact_node(&node, secret.expose(social.lease_secret(&w.lease)), a) do return {}, false
	count: u64 = 1
	if w.row.collection != "" {
		nodes, found := strict.member(node, w.row.collection)
		if !found do nodes = {kind = .Array}
		if nodes.kind != .Array do return {}, false
		count = u64(len(nodes.items))
		if w.row.result == .List {
			node = nodes
		} else {
			next, present := strict.member(node, "nextPageToken")
			if present && (next.kind != .String || len(next.text) > effects.MAX_CURSOR) do return {}, false
			node = {
				kind = .Object, keys = {"nodes", "pageInfo"},
				items = {nodes, {kind = .Object, keys = {"nextPageToken"}, items = {next}}},
			}
		}
	} else if w.binding.need.target != "" && w.row.method == .GET && w.row.route == "{name}" {
		resource, present := strict.member(node, "name")
		if present && (resource.kind != .String || resource.text != w.binding.need.target) do return {}, false
	}
	page, ok := render_page(w, node, a)
	page.items = count
	return page, ok
}

@(private)
render_page :: proc(w: ^Work, node: strict.Node, a: mem.Allocator) -> (effects.Page, bool) {
	out := Writer{bytes = w.output}
	if !project(&out, node, w.selection[:], a) do return {}, false
	byte(&out, '\n')
	if out.full do return {}, false
	w.written = out.n
	return {}, true
}

// Hints are private lookup data. The shared authenticated approval checks their
// timestamps and full plan before consuming. Status still binds current policy.
@(private)
Hint :: struct {
	issued, expires: i64be,
	length: u16be,
	target: [social.ID_BYTES]u8,
	tag: effects.Digest,
}

@(private)
hint_leaf :: proc(id: effects.Intent_ID) -> [39]u8 {
	leaf: [39]u8
	copy(leaf[:], "ga-")
	id := id
	for b, i in id {
		leaf[3+i*2] = HEX[b>>4]+32 if b>>4 >= 10 else HEX[b>>4]
		leaf[4+i*2] = HEX[b&15]+32 if b&15 >= 10 else HEX[b&15]
	}
	return leaf
}

@(private)
hint_open :: proc(ctx: ^effects.Context, id: effects.Intent_ID) -> (Hint, bool) {
	leaf := hint_leaf(id)
	hint: Hint
	if ctx == nil || ctx.key == nil || ctx.key^ == {} do return {}, false
	ok := store.read(ctx.dir, cstring(&leaf[0]), (cast(^[size_of(Hint)]u8)&hint)[:])
	tag := hint_tag(ctx.key, id, &hint)
	return hint, ok && crypto.compare_constant_time(tag[:], hint.tag[:]) == 1 && hint.length <= social.ID_BYTES && hint.issued > 0 && hint.expires > hint.issued &&
	       i64(hint.expires)-i64(hint.issued) == effects.APPROVAL_SECONDS
}

@(private)
prepare :: proc(w: ^Work, host: ^Host, cmd: Command, a: mem.Allocator) -> (effects.Plan, bool) {
	row := spec.get(cmd.id)
	args, _ := spec.unpack(cmd.operands)
	target_buffer, target_error := make([]u8, effects.MAX_TARGET, a)
	if target_error != nil do return {}, false
	body_buffer, body_error := make([]u8, spec.MAX_DOCUMENT, a)
	if body_error != nil do return {}, false
	wire, valid := build_wire(cmd.id, cmd.operands, target_buffer, body_buffer, a)
	if !valid do return {}, false
	target := policy_target(row, args)
	if row.field == "gtmLookupContainer" && strings.contains(wire.target, "?") do target = wire.target
	fields, projected := selection(args.select, row, a)
	if !projected do return {}, false
	w.selection = fields
	if !bind(w, host, cmd, target, len(wire.body), a) do return {}, false
	w.wire = wire
	if row.effect == .Read do return {}, setup_report(w)
	frame, ok := effects.wire_digest(&wire)
	if !ok do return {}, false
	source_binding := cmd.source_binding
	w.phase[0] = {.Exact, false, frame, digest({"noko.googleanalytics.reply.v1", row.qualified, target})}
	resource := digest({"noko.googleanalytics.resource.v1", wire.authority, target})
	return {
		access = w.access, resource = resource, action = digest({"noko.googleanalytics.action.v1", row.name}),
		operands = digest({"noko.googleanalytics.operands.v1", string(frame[:]), string(args.select), target, string(source_binding[:])}),
		phases = w.phase[:], user = w, materialize = materialize, match = matches_reply,
	}, true
}

// Run borrows the caller's host and output through the synchronous operation.
run :: proc(host: ^Host, cmd: Command, preview, launch: effects.Digest, out: []u8, allocator: mem.Allocator) -> (int, effects.Outcome) {
	if host == nil || host.auth == nil || len(out) == 0 do return 2, {category = .Invalid}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	work: Work
	defer release(&work)
	if cmd.mode == .Status {
		hint, found := hint_open(&host.execution, cmd.approval.id)
		if !found || !bind(&work, host, cmd, string(hint.target[:hint.length]), 0, a) do return 2, {category = .Denied}
		code, result := effects.status(&work.ctx, work.access, cmd.approval.id, nil, allocator)
		return render_receipt(out, code, result)
	}
	plan, ready := prepare(&work, host, cmd, a)
	if !ready do return 2, {category = .Denied}
	plan.preview = preview
	switch cmd.mode {
	case .Read:
		if !open_lease(&work) do return 2, {category = .Denied}
		stage, err := make([]u8, min(len(out), spec.MAX_REPLY), a)
		if err != nil do return 1, {category = .Unsent}
		work.output = stage
		result := read_work(&work, allocator)
		if result.category != .Complete do return 1, result
		result.written = copy(out, stage[:work.written])
		return 0, result
	case .Plan:
		if launch != {} || work.row.effect == .Read do return 2, {category = .Invalid}
		approval, category := effects.issue(&work.ctx, &plan)
		if category != .Complete do return 1, {category = category}
		target := work.binding.need.target
		hint := Hint{issued = i64be(approval.issued), expires = i64be(approval.expires)}
		hint.length = u16be(copy(hint.target[:], target))
		hint.tag = hint_tag(work.ctx.key, approval.id, &hint)
		leaf := hint_leaf(approval.id)
		if store.create_once(work.ctx.dir, cstring(&leaf[0]), (cast(^[size_of(Hint)]u8)&hint)[:]) != .Durable do return 1, {category = .Unsent}
		n, rendered := render_plan(out, approval, &work, &plan)
		if !rendered do return 1, {category = .Unsent}
		return 0, {category = .Complete, intent = approval.id, written = n, durable = true}
	case .Apply:
		if work.row.effect == .Read || (work.row.effect == .Delete && cmd.assertion != work.binding.need.target) do return 2, {category = .Invalid}
		hint, found := hint_open(&work.ctx, cmd.approval.id)
		if !found || string(hint.target[:hint.length]) != work.binding.need.target do return 2, {category = .Denied}
		approval := cmd.approval
		approval.issued, approval.expires = i64(hint.issued), i64(hint.expires)
		if _, approved := effects.check_approval(&work.ctx, &plan, approval, launch, true); !approved do return 2, {category = .Denied}
		if !open_lease(&work) do return 2, {category = .Denied}
		if launch != {} && !save_launch(&work.ctx, approval.id, launch) do return 2, {category = .Denied}
		code, result := effects.execute(&work.ctx, &plan, approval, launch, nil, allocator)
		return render_receipt(out, code, result)
	case .Invalid, .Saved_Preview, .Status: return 2, {category = .Invalid}
	}
	return 2, {category = .Invalid}
}

@(private)
hint_tag :: proc(key: ^effects.Digest, id: effects.Intent_ID, hint: ^Hint) -> effects.Digest {
	mac: hmac.Context
	defer mem.zero_explicit(&mac, size_of(mac))
	hmac.init(&mac, .SHA256, key[:])
	hmac.update(&mac, transmute([]u8)string("noko.googleanalytics.hint.v1"))
	id := id
	hmac.update(&mac, id[:])
	hmac.update(&mac, (cast(^[size_of(Hint)]u8)hint)[:offset_of(Hint, tag)])
	tag: effects.Digest
	hmac.final(&mac, tag[:])
	return tag
}

// Binding borrows the checked saved operands and executes no network work.
bind_saved :: proc(host: ^Host, cmd: Command, preview, launch: effects.Digest, fresh: bool, allocator: mem.Allocator) -> (effects.Digest, bool) {
	if preview == {} do return {}, false
	preview, launch := preview, launch
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	work: Work
	defer release(&work)
	plan, ready := prepare(&work, host, cmd, mem.dynamic_arena_allocator(&arena))
	if !ready do return {}, false
	plan.preview = preview
	if work.row.effect == .Read {
		if cmd.mode != .Read do return {}, false
		pinned, ok := effects.wire_digest(&work.wire)
		if !ok do return {}, false
		args, _ := spec.unpack(cmd.operands)
		return digest({"noko.googleanalytics.saved-read.v1", string(preview[:]), string(work.access.owner[:]),
			string(work.access.rights[:]), string(work.access.generation[:]), string(pinned[:]), string(args.select)}), true
	}
	if cmd.mode != .Apply || (work.row.effect == .Delete && cmd.assertion != work.binding.need.target) do return {}, false
	hint, found := hint_open(&work.ctx, cmd.approval.id)
	if !found || string(hint.target[:hint.length]) != work.binding.need.target do return {}, false
	approval := cmd.approval
	approval.issued, approval.expires = i64(hint.issued), i64(hint.expires)
	// The host calls its nonfresh liveness hook both before and after the
	// claim. An unused approval stays subject to its original expiry. Only
	// the original consumed launch can reopen an already-used approval.
	plan_id, approved := effects.check_approval(&work.ctx, &plan, approval, {}, true)
	if !fresh && !approved {
		if launch == {} do launch = load_launch(&work.ctx, approval.id)
		plan_id, approved = effects.check_approval(&work.ctx, &plan, approval, launch, false)
	}
	if !approved do return {}, false
	return digest({"noko.googleanalytics.saved-effect.v1", string(plan_id[:]), string(approval.id[:]), string(approval.confirm[:])}), true
}

// Document reads bind every exact participant and acquire its lease before
// any Analytics request. Results are staged until all roots and bindings pass.
run_document_reads :: proc(host: ^Host, commands: []Command, document: Document, out: []u8,
                            allocator: mem.Allocator) -> (int, effects.Outcome) {
	if document.mutation || len(commands) == 0 || len(commands) > spec.MAX_ROOTS ||
	   len(commands) != int(document.count) || len(out) == 0 {
		return 2, {category = .Invalid}
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	works: [spec.MAX_ROOTS]Work
	defer for &work in works { release(&work) }
	for cmd, i in commands {
		if cmd.mode != .Read || cmd.id != document.roots[i].operation {
			return 2, {category = .Invalid}
		}
		cmd := cmd
		cmd.operands = document.roots[i].operands
		if _, ok := prepare(&works[i], host, cmd, a); !ok do return 2, {category = .Denied}
	}
	for i in 0..<len(commands) {
		if !open_lease(&works[i]) do return 2, {category = .Denied}
	}
	stage, allocated := make([]u8, min(len(out), spec.MAX_REPLY), a)
	if allocated != nil do return 1, {category = .Unsent}
	result := Writer{bytes = stage}
	put(&result, "{\"data\":{")
	for i in 0..<len(commands) {
		for j in 0..<len(commands) {
			if social.revalidate(host.auth, &works[j].binding) != .Ok do return 2, {category = .Denied}
		}
		if i != 0 do byte(&result, ',')
		quoted(&result, document.roots[i].key)
		byte(&result, ':')
		work := &works[i]
		work.output = stage[result.n:]
		outcome := read_work(work, allocator)
		if outcome.category != .Complete || work.written == 0 do return 1, outcome
		result.n += work.written-1
	}
	for i in 0..<len(commands) {
		if social.revalidate(host.auth, &works[i].binding) != .Ok do return 2, {category = .Denied}
	}
	put(&result, "}}\n")
	if result.full do return 1, {category = .Partial}
	return 0, {category = .Complete, written = copy(out, stage[:result.n])}
}

@(private)
Launch_Hint :: struct {
	launch, tag: effects.Digest,
}

@(private)
launch_leaf :: proc(id: effects.Intent_ID) -> [39]u8 {
	leaf := hint_leaf(id)
	leaf[0], leaf[1] = 'g', 'l'
	return leaf
}

@(private)
launch_tag :: proc(ctx: ^effects.Context, id: effects.Intent_ID, launch: effects.Digest) -> effects.Digest {
	mac: hmac.Context
	defer mem.zero_explicit(&mac, size_of(mac))
	hmac.init(&mac, .SHA256, ctx.key[:])
	hmac.update(&mac, transmute([]u8)string("noko.googleanalytics.launch.v1"))
	id, launch := id, launch
	hmac.update(&mac, id[:])
	hmac.update(&mac, launch[:])
	tag: effects.Digest
	hmac.final(&mac, tag[:])
	return tag
}

@(private)
load_launch :: proc(ctx: ^effects.Context, id: effects.Intent_ID) -> effects.Digest {
	if ctx.key == nil || ctx.key^ == {} do return {}
	hint: Launch_Hint
	leaf := launch_leaf(id)
	if !store.read(ctx.dir, cstring(&leaf[0]), (cast(^[size_of(Launch_Hint)]u8)&hint)[:]) do return {}
	valid := launch_tag(ctx, id, hint.launch)
	return hint.launch if crypto.compare_constant_time(valid[:], hint.tag[:]) == 1 else {}
}

@(private)
save_launch :: proc(ctx: ^effects.Context, id: effects.Intent_ID, launch: effects.Digest) -> bool {
	if ctx.key == nil || ctx.key^ == {} || launch == {} do return false
	leaf := launch_leaf(id)
	hint := Launch_Hint{launch, launch_tag(ctx, id, launch)}
	result := store.create_once(ctx.dir, cstring(&leaf[0]), (cast(^[size_of(Launch_Hint)]u8)&hint)[:])
	return result == .Durable || load_launch(ctx, id) == launch
}

@(private)
hex_text :: proc(w: ^Writer, source: []u8) {
	for b in source {
		hi, lo := b>>4, b&15
		byte(w, HEX[hi]+32 if hi >= 10 else HEX[hi])
		byte(w, HEX[lo]+32 if lo >= 10 else HEX[lo])
	}
}

@(private)
render_plan :: proc(out: []u8, approval: effects.Approval, work: ^Work, plan: ^effects.Plan) -> (int, bool) {
	approval := approval
	w := Writer{bytes = out}
	put(&w, "{\"intent\":\"")
	hex_text(&w, approval.id[:])
	put(&w, "\",\"confirm\":\"")
	hex_text(&w, approval.confirm[:])
	put(&w, "\",\"issued\":")
	decimal(&w, u64(approval.issued))
	put(&w, ",\"expires\":")
	decimal(&w, u64(approval.expires))
	put(&w, ",\"operation\":")
	quoted(&w, work.row.name)
	put(&w, ",\"authority\":")
	quoted(&w, work.wire.authority)
	put(&w, ",\"targetFingerprint\":\"")
	hex_text(&w, plan.resource[:])
	put(&w, "\",\"requestFingerprint\":\"")
	hex_text(&w, work.phase[0].wire[:])
	put(&w, "\",\"phases\":[\"request\"]}\n")
	return w.n if !w.full else 0, !w.full
}

@(private)
render_receipt :: proc(out: []u8, code: int, receipt: effects.Outcome) -> (int, effects.Outcome) {
	receipt := receipt
	w := Writer{bytes = out}
	summary: [192]u8
	put(&w, fmt.bprintf(summary[:], "{{\"category\":\"%v\",\"phase\":%d,\"confirmed\":%d,\"durable\":%v",
		receipt.category, receipt.phase, receipt.confirmed, receipt.durable))
	if receipt.intent != {} {
		put(&w, ",\"intent\":\"")
		hex_text(&w, receipt.intent[:])
		byte(&w, '"')
	}
	if receipt.correlation_len != 0 {
		put(&w, ",\"resource\":")
		quoted(&w, string(receipt.correlation[:receipt.correlation_len]))
	}
	if receipt.evidence != {} {
		put(&w, ",\"evidence\":\"")
		hex_text(&w, receipt.evidence[:])
		byte(&w, '"')
	}
	put(&w, "}\n")
	if w.full do return 1, receipt
	receipt.written = w.n
	return code, receipt
}
