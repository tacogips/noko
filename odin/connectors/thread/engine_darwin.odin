package connector_thread

import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:strings"
import store "../intentstore"
import accounts "../socialauth"
import effects "../soceffects"
import secret "../secret"
import spec "spec"

// The embedding host owns both contexts, the journal key and all callbacks.
// An operation borrows them only until the public entry point returns.
Host :: struct {
	accounts: ^accounts.Env,
	effects: ^effects.Context,
}

profile :: proc "contextless" (role: spec.Role) -> accounts.Profile {
	switch role {
	case .Reader: return .Threads_Reader
	case .Writer: return .Threads_Writer
	case .App: return .Threads_App
	case .Webhook: return .Threads_Webhook
	case .Invalid, .Local: return .Invalid
	}
	return .Invalid
}

catalog :: proc(p: accounts.Profile, origin: accounts.Origin, right: accounts.Right) -> bool {
	entry := spec.row(spec.ID(right.id))
	return p != .Invalid && origin == .Threads && entry.id != .Invalid && profile(entry.role) == p && entry.name == right.name
}

@(private)
need :: proc(id: spec.ID, account, target: string) -> accounts.Need {
	entry := spec.row(id)
	right := accounts.Right{accounts.Operation(id), entry.name}
	kind := accounts.Credential_Kind.Bearer
	if entry.role == .App {kind = .Application}
	if entry.role == .Webhook {kind = .Webhook_Secret}
	return {profile(entry.role), .Threads, kind, account, right, right, target, "",
		{spec.WIRE_BYTES, spec.RESPONSE_BYTES, 0, 1, 120}}
}

@(private)
seal :: proc(domain: string, parts: []string) -> effects.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	frame(&h, domain)
	for part in parts {frame(&h, part)}
	out: effects.Digest
	hash.final(&h, out[:])
	return out
}

@(private)
frame :: proc(h: ^hash.Context, s: string) {
	size := u64le(len(s))
	hash.update(h, (cast(^[8]u8)&size)[:])
	hash.update(h, transmute([]u8)s)
}

@(private)
operand_seal :: proc(call: spec.Invocation) -> effects.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	frame(&h, "noko.thread.operands.v1")
	frame(&h, spec.row(call.id).name)
	for value, key in call.operands.values {
		frame(&h, spec.KEYS[key])
		frame(&h, value)
	}
	out: effects.Digest
	hash.final(&h, out[:])
	return out
}

@(private)
generation :: proc(bindings: []accounts.Binding) -> effects.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	frame(&h, "noko.thread.policy.v1")
	for &binding in bindings {
		pin := accounts.binding_snapshot(&binding)
		counter := u64le(pin.generation)
		login := ([16]u8)(pin.login)
		frame(&h, pin.subject)
		frame(&h, pin.policy)
		frame(&h, string(login[:]))
		frame(&h, string((cast(^[8]u8)&counter)[:]))
	}
	out: effects.Digest
	hash.final(&h, out[:])
	return out
}

@(private)
Work :: struct {
	host: ^Host,
	call: spec.Invocation,
	ctx: effects.Context,
	bindings: [3]accounts.Binding,
	count: int,
	access: effects.Access,
	reader_wire, primary_wire: effects.Wire,
	read_view: spec.Operands,
	read_id: spec.ID,
	credential: secret.Secret,
	output: []u8,
	written: int,
	created_here: bool,
}

@(private)
destroy :: proc(w: ^Work) {
	for &binding in w.bindings {accounts.binding_destroy(&binding)}
	w^ = {}
}

@(private)
bind_one :: proc(w: ^Work, n: accounts.Need, a: mem.Allocator) -> bool {
	b, status := accounts.bind(w.host.accounts, n, a)
	if status != .Ok {return false}
	w.bindings[w.count] = b
	w.count += 1
	return true
}

@(private)
prepare :: proc(w: ^Work, host: ^Host, call: spec.Invocation, allocator: mem.Allocator) -> bool {
	if host == nil || host.accounts == nil || host.effects == nil ||
		!spec.alias(call.account) || !spec.valid(call.id, call.operands) {return false}
	w.host, w.call = host, call
	target := spec.target(call.id, call.operands)
	if !bind_one(w, need(call.id, call.account, target), allocator) {return false}
	identity := accounts.binding_identity(&w.bindings[0])
	if user := call.operands.values[.User_Id]; user != "" && spec.row(call.id).mode == .Effect &&
		user != "me" && user != identity.subject {return false}
	reader, reader_target := spec.reader_need(call.id, call.operands)
	if reader != .Invalid {
		if !spec.alias(call.reader_account) || call.reader_grant != spec.row(reader).name ||
			!bind_one(w, need(reader, call.reader_account, reader_target), allocator) {return false}
		other := accounts.binding_identity(&w.bindings[1])
		if identity.issuer != other.issuer || identity.subject != other.subject {return false}
	} else if call.reader_account != "" || call.reader_grant != "" {return false}
	if other, related_target := spec.related_need(call.id, call.operands); other != .Invalid {
		op, alias, split := spec.split_once(call.related, "@")
		if !split || op != spec.row(other).name || alias != call.account ||
			!bind_one(w, need(other, alias, related_target), allocator) {return false}
	} else if call.related != "" {return false}
	// Alias and role are sealed in rights and the policy generation. The owner
	// key is provider identity so a second alias cannot repeat a publication.
	w.access = {.Thread, u16(call.id),
		seal("noko.thread.subject.v1", {identity.issuer, identity.subject}),
		seal("noko.thread.rights.v1", {spec.row(call.id).name, call.account, target,
			call.reader_account, call.reader_grant, call.related, call.file_grant}),
		generation(w.bindings[:w.count])}
	w.ctx = host.effects^
	w.ctx.user, w.ctx.live, w.ctx.authorize, w.ctx.wall_seconds, w.ctx.fault =
		w, work_live, work_authorize, work_clock, work_fault
	w.ctx.anchor = nil
	return true
}

@(private)
work_live :: proc(user: rawptr) -> bool {
	base := (^Work)(user).host.effects
	return base.live != nil && base.live(base.user)
}

@(private)
work_clock :: proc(user: rawptr) -> i64 {
	base := (^Work)(user).host.effects
	if base.wall_seconds == nil {return 0}
	return base.wall_seconds(base.user)
}

@(private)
work_fault :: proc(user: rawptr, fault: effects.Fault, ordinal: u32) -> bool {
	base := (^Work)(user).host.effects
	return base.fault == nil || base.fault(base.user, fault, ordinal)
}

@(private)
work_authorize :: proc(user: rawptr, request: effects.Authorization) -> bool {
	w := (^Work)(user)
	base := w.host.effects
	if request.access != w.access || base.authorize == nil || !base.authorize(base.user, request) {return false}
	if request.http_authority != "" {
		match_primary := request.http_authority == w.primary_wire.authority &&
			request.http_target == w.primary_wire.target && request.method == w.primary_wire.method
		match_reader := request.http_authority == w.reader_wire.authority &&
			request.http_target == w.reader_wire.target && request.method == w.reader_wire.method
		if !match_primary && !match_reader {return false}
	}
	for &binding in w.bindings[:w.count] {
		current, status := accounts.bind(w.host.accounts, binding.need, binding.allocator)
		if status != .Ok {return false}
		same := accounts.binding_snapshot(&binding) == accounts.binding_snapshot(&current)
		accounts.binding_destroy(&current)
		if !same {return false}
	}
	return true
}

@(private)
decode_hex :: proc(s: string, out: []u8) -> bool {
	if !spec.hex(s, 2 * len(out)) {return false}
	digits := "0123456789abcdef"
	for i in 0..<len(out) {
		a := strings.index_byte(digits, s[2*i])
		b := strings.index_byte(digits, s[2*i+1])
		out[i] = u8(a * 16 + b)
	}
	return true
}

@(private)
Approval_Coordinates :: struct #packed {issued, expires: i64le}

@(private)
evidence_leaf :: proc(id: effects.Intent_ID, suffix: string) -> ([83]u8, bool) {
	leaf: [83]u8
	n := copy(leaf[:], "thread-coordinate-v1-")
	if len(suffix) > len(leaf) - n - 33 {return {}, false}
	digits := "0123456789abcdef"
	for byte, pos in id {
		leaf[n+pos*2], leaf[n+pos*2+1] = digits[byte>>4], digits[byte&15]
	}
	copy(leaf[n+32:], suffix)
	return leaf, true
}

@(private)
save_coordinates :: proc(ctx: ^effects.Context, approval: effects.Approval) -> bool {
	name, ok := evidence_leaf(approval.id, ".times")
	if !ok {return false}
	times := Approval_Coordinates{i64le(approval.issued), i64le(approval.expires)}
	return store.create_once(ctx.dir, cstring(&name[0]), (cast(^[size_of(times)]u8)&times)[:]) == .Durable
}

@(private)
approval :: proc(ctx: ^effects.Context, call: spec.Invocation) -> (effects.Approval, bool) {
	value: effects.Approval
	if !decode_hex(call.apply, value.id[:]) || !decode_hex(call.confirm, value.confirm[:]) {
		return {}, false
	}
	name, made := evidence_leaf(value.id, ".times")
	times: Approval_Coordinates
	if !made || !store.read(ctx.dir, cstring(&name[0]), (cast(^[size_of(times)]u8)&times)[:]) ||
		times.issued <= 0 || times.expires <= times.issued || times.expires - times.issued != effects.APPROVAL_SECONDS {
		return {}, false
	}
	value.issued, value.expires = i64(times.issued), i64(times.expires)
	return value, true
}

@(private)
launch_evidence :: proc(ctx: ^effects.Context, id: effects.Intent_ID, launch: effects.Digest,
                        write: bool) -> (effects.Digest, bool) {
	name, made := evidence_leaf(id, ".launch")
	if !made {return {}, false}
	value: effects.Digest
	if write {
		if launch == {} {return {}, false}
		data := launch
		created := store.create_once(ctx.dir, cstring(&name[0]), data[:])
		if created == .Durable {return launch, true}
		if created != .Exists {return {}, false}
	}
	ok := store.read(ctx.dir, cstring(&name[0]), value[:])
	return value, ok && value != {} && (!write || value == launch)
}

@(private)
setup_plan :: proc(w: ^Work, preview: effects.Digest, phase: ^effects.Phase,
                   plan: ^effects.Plan, allocator: mem.Allocator) -> bool {
	wire, built := build_wire(w.call.id, w.call.operands, nil, allocator)
	if !built {return false}
	digest, valid := effects.wire_digest(&wire)
	if !valid {return false}
	w.primary_wire = wire
	name := spec.row(w.call.id).name
	target := spec.target(w.call.id, w.call.operands)
	if w.call.id == .Create {
		target = accounts.binding_identity(&w.bindings[0]).subject
	}
	operands := operand_seal(w.call)
	action := seal("noko.thread.effect.v1", {name})
	if w.call.id == .Create {action = seal("noko.thread.create.v1", {string(digest[:])})}
	phase^ = {.Exact, false, digest, seal("noko.thread.reply.v1", {name, target})}
	plan^ = {
		access = w.access, resource = seal("noko.thread.resource.v1", {target}),
		action = action, operands = operands, preview = preview,
		phases = (cast(^[1]effects.Phase)phase)[:], user = w, materialize = materialize, match = match_receipt,
	}
	return true
}

@(private)
materialize :: proc(user: rawptr, ordinal: u32, recipe: effects.Phase, _: ^effects.Outcome,
                     allocator: mem.Allocator) -> (effects.Wire, bool) {
	w := (^Work)(user)
	if ordinal != 1 || recipe.mode != .Exact || w.credential == nil {return {}, false}
	return build_wire(w.call.id, w.call.operands, w.credential, allocator)
}

// Validates a stored preview without acquiring an access lease or sending.
bind_approval :: proc(host: ^Host, call: spec.Invocation, preview, launch: effects.Digest,
                      fresh: bool, allocator: mem.Allocator) -> (effects.Digest, bool) {
	w: Work
	defer destroy(&w)
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	if !prepare(&w, host, call, allocator) {return {}, false}
	phase: effects.Phase
	plan: effects.Plan
	if !setup_plan(&w, preview, &phase, &plan, mem.dynamic_arena_allocator(&arena)) {return {}, false}
	ok: bool
	confirmed: effects.Approval
	confirmed, ok = approval(&w.ctx, call)
	if !ok {return {}, false}
	launch := launch
	if fresh {return effects.check_approval(&w.ctx, &plan, confirmed, launch, true)}
	// The worker liveness check also uses non-fresh bind before consumption.
	// Admit an unused, unexpired approval there without issuing or consuming it.
	if launch == {} {
		launch, ok = launch_evidence(&w.ctx, confirmed.id, {}, false)
	}
	if ok && launch != {} {
		if digest, consumed := effects.check_approval(&w.ctx, &plan, confirmed, launch, false); consumed {
			return digest, true
		}
	}
	return effects.check_approval(&w.ctx, &plan, confirmed, {}, true)
}

invoke :: proc(host: ^Host, call: spec.Invocation, preview, launch: effects.Digest,
               out: []u8, allocator: mem.Allocator) -> (int, effects.Outcome) {
	entry := spec.row(call.id)
	if call.mode == .Read && entry.mode == .Intent {
		n, valid := intent_link(call.id, call.operands, out)
		return n, {category = .Complete if valid else .Invalid, written = n}
	}
	if entry.mode != .Object && entry.mode != .Collection && entry.mode != .Effect {
		return 0, {category = .Invalid}
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	scratch := mem.dynamic_arena_allocator(&arena)
	if _, fits := build_wire(call.id, call.operands, nil, scratch); !fits {return 0, {category = .Invalid}}
	w: Work
	defer destroy(&w)
	if !prepare(&w, host, call, allocator) {return 0, {category = .Denied}}
	if call.mode == .Read && entry.mode != .Effect {
		return read_result(&w, out, scratch)
	}
	if entry.mode != .Effect {return 0, {category = .Invalid}}
	if call.mode == .Status {
		id: effects.Intent_ID
		if !decode_hex(call.apply, id[:]) {return 0, {category = .Invalid}}
		return recover_status(&w, id, out, allocator)
	}
	phase: effects.Phase
	plan: effects.Plan
	if !setup_plan(&w, preview, &phase, &plan, scratch) {return 0, {category = .Invalid}}
	if call.mode == .Preview {
		if len(out) < 1024 {return 0, {category = .Unsent}}
		approved, category := effects.issue(&w.ctx, &plan)
		if category != .Complete {return 0, {category = category}}
		if !save_coordinates(&w.ctx, approved) {return 0, {category = .Unsent}}
		base: [256]u8
		n, rendered := effects.render_approval(base[:], approved)
		if !rendered || n < 2 {return 0, {category = .Unsent}}
		preview := fmt.bprintf(out, `%s,"operation":"%s","form_bytes":%d,"fingerprint":"%x","phases":["owner-check","submit"]}`+"\n",
			string(base[:n-2]), entry.name, len(w.primary_wire.body), plan.operands)
		return len(preview), {category = .Complete, intent = approved.id, written = len(preview)}
	}
	if call.mode != .Apply || call.assertion != spec.target(call.id, call.operands) {
		return 0, {category = .Invalid}
	}
	confirmed, valid := approval(&w.ctx, call)
	if !valid {return 0, {category = .Invalid}}
	if _, unused := effects.check_approval(&w.ctx, &plan, confirmed, launch, true); !unused {
		return 0, {category = .Denied}
	}
	if !check_owner(&w, scratch) {return 0, {category = .Denied}}
	lease, status := accounts.lease(host.accounts, &w.bindings[0])
	defer accounts.lease_destroy(&lease)
	if status != .Ok {return 0, {category = .Denied}}
	w.credential = accounts.lease_secret(&lease)
	if launch != {} {
		if _, saved := launch_evidence(&w.ctx, confirmed.id, launch, true); !saved {return 0, {category = .Denied}}
	}
	staged: [512]u8
	_, result := effects.execute(&w.ctx, &plan, confirmed, launch, staged[:], allocator)
	return render_outcome(call, staged[:result.written], result, out)
}

// A read commitment binds the selected literal, account metadata and catalog
// coordinate without opening a credential lease during admission or resume.
bind_read :: proc(host: ^Host, call: spec.Invocation, preview: effects.Digest,
                  a: mem.Allocator) -> (effects.Digest, bool) {
	preview := preview
	entry := spec.row(call.id)
	if preview == {} || !spec.saved(entry) || entry.mode == .Effect {return {}, false}
	operands := operand_seal(call)
	w: Work
	defer destroy(&w)
	if entry.mode == .Intent {
		return seal("noko.thread.saved-intent.v1", {call.account, string(operands[:]), string(preview[:])}), true
	}
	if !prepare(&w, host, call, a) {return {}, false}
	return seal("noko.thread.saved-read.v1", {string(operands[:]), string(preview[:]),
		string(w.access.rights[:]), string(w.access.generation[:])}), true
}
