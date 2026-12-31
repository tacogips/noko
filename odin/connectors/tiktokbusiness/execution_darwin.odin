#+build darwin
package tiktokbusiness

import "core:crypto"
import "core:crypto/hash"
import "core:crypto/hmac"
import "core:fmt"
import "core:mem"
import "core:time"
import "core:sys/posix"
import "core:strconv"
import spec "spec"
import auth "../auth"
import sa "../socialauth"
import fx "../soceffects"
import sec "../secret"
import store "../intentstore"

Host :: struct {
	auth: ^sa.Env,
	effects: fx.Context,
	input_root: posix.FD,
	input_policy_root: string,
}

Request :: struct {
	command: Command,
	preview, launch, expected: fx.Digest,
}

@(private)
Call :: struct {
	host: ^Host,
	command: Command,
	access: fx.Access,
	primary, app: sa.Binding,
	token, app_token: sa.Lease,
	ctx: fx.Context,
	app_query: sec.Secret,
	redactions: [2]Redaction,
	wire: fx.Wire,
	wire_seal: fx.Digest,
	target: [fx.MAX_TARGET]u8,
	payload: [256]u8,
	phases: [1]fx.Phase,
	plan: fx.Plan,
	out: []u8,
	written: int,
	advertiser: string,
	page: spec.Pagination,
	targets: []string,
	metadata_only: bool,
	predecessor: fx.Intent_ID,
	launch: fx.Digest,
}

profile :: proc(role: spec.Role) -> sa.Profile {
	switch role {
	case .Reader: return .TikTok_Reader
	case .Writer: return .TikTok_Writer
	case .Invalid: return .Invalid
	}
	return .Invalid
}

catalog :: proc(p: sa.Profile, origin: sa.Origin, right: sa.Right) -> bool {
	row := spec.get(spec.ID(right.id))
	return origin == .TikTok && row.id != .Invalid && profile(row.role) == p && row.name == right.name
}

scopes_allow :: proc(p: sa.Profile, origin: sa.Origin, credential: sa.Credential_Kind,
                      right: sa.Right, scopes: string) -> bool {
	if !catalog(p, origin, right) {return false}
	if credential == .App_Secret {return spec.ID(right.id) == .Advertisers_List && scopes == ""}
	return credential == .Bearer && scopes != ""
}

@(private)
frame :: proc(h: ^hash.Context, bytes: []u8) {
	size := u64be(len(bytes))
	hash.update(h, (cast(^[8]u8)&size)[:])
	hash.update(h, bytes)
}

commitment :: proc(domain: string, fields: []string) -> fx.Digest {
	h: hash.Context
	hash.init(&h, .SHA256)
	frame(&h, transmute([]u8)domain)
	for field in fields {frame(&h, transmute([]u8)field)}
	d: fx.Digest
	hash.final(&h, d[:])
	return d
}

@(private)
generation :: proc(b: ^sa.Binding) -> fx.Digest {
	snapshot := sa.binding_snapshot(b)
	serial := u64be(snapshot.generation)
	return commitment("noko.tiktok-business.generation.v1", {
		snapshot.subject, snapshot.policy, string((cast(^[size_of(auth.Login)]u8)&snapshot.login)[:]),
		string((cast(^[8]u8)&serial)[:]),
	})
}

@(private)
need :: proc(command: Command, advertiser, root: string, kind: sa.Credential_Kind) -> sa.Need {
	row := spec.get(command.id)
	right := sa.Right{sa.Operation(row.id), row.name}
	account := command.account if kind == .Bearer else command.app_account
	granted := sa.Right{sa.Operation(row.id), command.grant if kind == .Bearer else command.app_grant}
	return {profile(row.role), .TikTok, kind, account, right, granted, advertiser, root,
		{spec.INPUT_LIMIT, spec.BODY_LIMIT, spec.INPUT_LIMIT if root != "" else 0, spec.ATTEMPTS, 120}}
}

@(private)
live :: proc(user: rawptr) -> bool {
	c := (^Call)(user)
	host := c.host
	if host.auth == nil || host.auth.gate.active == nil || !host.auth.gate.active(host.auth.gate.ctx) {return false}
	if c.metadata_only {return true}
	return host.effects.live != nil && host.effects.live(host.effects.user)
}

@(private)
wall :: proc(user: rawptr) -> i64 {
	host := (^Call)(user).host
	return host.auth.now(host.auth.clock_ctx)
}

@(private)
authorize :: proc(user: rawptr, request: fx.Authorization) -> bool {
	c := (^Call)(user)
	if request.access != c.access || !live(c) {return false}
	if request.http_authority != "" &&
	   (request.http_authority != spec.HOST || request.http_target != c.wire.target ||
	    request.method != c.wire.method || request.wire != c.wire_seal) {return false}
	if request.file_path != "" && request.file_path != c.command.input {return false}
	if request.launch != {} && request.launch != c.launch {return false}
	if request.point == .Status && c.predecessor != {} && request.intent == c.predecessor &&
	   (c.metadata_only || c.command.mode == .Preview) {return true}
	if c.metadata_only {return request.point == .Apply || request.point == .Preview}
	if request.point == .Preview {return true}
	if sa.revalidate(c.host.auth, &c.primary) != .Ok {return false}
	return !c.app.valid || sa.revalidate(c.host.auth, &c.app) == .Ok
}

@(private)
close_call :: proc(c: ^Call) {
	sec.destroy(&c.app_query)
	sa.lease_destroy(&c.app_token)
	sa.lease_destroy(&c.token)
	sa.binding_destroy(&c.app)
	sa.binding_destroy(&c.primary)
}

@(private)
target_page :: proc(operands: spec.Operands) -> (string, spec.Pagination) {
	#partial switch value in operands {
	case spec.Advertiser_Get: return value.advertiser, {}
	case spec.Campaigns: return value.advertiser, value.page
	case spec.Adgroups: return value.advertiser, value.page
	case spec.Ads: return value.advertiser, value.page
	case spec.Report: return value.advertiser, value.page
	case spec.Report_File: return value.advertiser, {}
	case spec.Campaign_Update: return value.advertiser, {}
	case spec.Adgroup_Update: return value.advertiser, {}
	case spec.Ad_Update: return value.advertiser, {}
	}
	return "", {}
}

@(private)
prepare :: proc(c: ^Call, host: ^Host, request: Request, target: string, allocator: mem.Allocator,
                metadata_only := false) -> bool {
	if host == nil || host.auth == nil || host.auth.now == nil {return false}
	c.command, c.host, c.metadata_only, c.launch = request.command, host, metadata_only, request.launch
	if c.command.grant != spec.get(c.command.id).name ||
	   (c.command.id == .Advertisers_List && c.command.app_grant != c.command.grant) ||
	   (c.command.id != .Advertisers_List && (c.command.app_account != "" || c.command.app_grant != "")) {
		return false
	}
	c.advertiser, c.page = target_page(c.command.operands)
	if target != "" {c.advertiser = target}
	root := ""
	if c.command.input != "" {
		root = host.input_policy_root
		if root == "" || !input_path(c.command.input) {return false}
	}
	if !live(c) {return false}
	st: auth.Status
	c.primary, st = sa.bind(host.auth, need(c.command, c.advertiser, root, .Bearer), allocator)
	if st != .Ok {return false}
	identity := sa.binding_identity(&c.primary)
	if identity.issuer != spec.ORIGIN || !spec.decimal_id(identity.client) || !spec.decimal_id(identity.subject) {
		return false
	}
	primary := generation(&c.primary)
	auxiliary: fx.Digest
	if c.command.id == .Advertisers_List {
		if c.command.app_account == c.command.account || !spec.alias_valid(c.command.app_account) {return false}
		c.app, st = sa.bind(host.auth, need(c.command, "", "", .App_Secret), allocator)
		if st != .Ok {return false}
		app := sa.binding_identity(&c.app)
		if app.issuer != identity.issuer || app.client != identity.client || app.subject != identity.subject {return false}
		auxiliary = generation(&c.app)
	}
	c.access = {
		family = .TikTok_Business, operation = u16(c.command.id),
		owner = commitment("noko.tiktok-business.owner.v1", {host.auth.owner, identity.issuer,
			c.advertiser if spec.get(c.command.id).role == .Writer else identity.subject}),
		rights = commitment("noko.tiktok-business.rights.v1", {spec.get(c.command.id).name,
			c.command.account, c.command.app_account, c.advertiser, root, c.command.input}),
		generation = commitment("noko.tiktok-business.bindings.v1", {string(primary[:]), string(auxiliary[:])}),
	}
	c.ctx = host.effects
	c.ctx.user, c.ctx.live, c.ctx.authorize, c.ctx.wall_seconds = c, live, authorize, wall
	if host.effects.fault != nil {c.ctx.fault = forward_fault}
	return true
}

@(private)
forward_fault :: proc(user: rawptr, point: fx.Fault, ordinal: u32) -> bool {
	c := (^Call)(user)
	return c.host.effects.fault(c.host.effects.user, point, ordinal)
}

@(private)
materialize :: proc(user: rawptr, phase: u32, recipe: fx.Phase, predecessor: ^fx.Outcome,
                     a: mem.Allocator) -> (fx.Wire, bool) {
	_ = a
	_ = predecessor
	c := (^Call)(user)
	return c.wire, phase == 1 && recipe == c.phases[0] && sa.lease_secret(&c.token) != nil
}

@(private)
plan_update :: proc(c: ^Call, preview: fx.Digest) -> bool {
	id, input := c.command.id, update_value(c.command.operands)
	built: bool
	c.wire, built = make_update_wire(id, c.command.operands, sa.lease_secret(&c.token), c.payload[:])
	if !built {return false}
	c.wire_seal, built = fx.wire_digest(&c.wire)
	if !built {return false}
	row := spec.get(id)
	if input.after_receipt != "" && !complete_predecessor(c, input) {return false}
	c.phases[0] = {mode = .Exact, wire = c.wire_seal, reply = commitment("noko.tiktok-business.response.v1", {row.name, input.resource, input.status})}
	c.plan = {
		access = c.access, resource = commitment("noko.tiktok-business.resource.v1", {row.name, input.advertiser, input.resource}),
		action = commitment("noko.tiktok-business.status-once.v1", {row.name, input.after_receipt}),
		operands = commitment("noko.tiktok-business.status-operands.v1", {row.name, input.advertiser,
			input.resource, input.family, input.status, input.status, input.after_receipt}),
		preview = preview, phases = c.phases[:], user = c, materialize = materialize, match = match_update,
	}
	return true
}

// The private scope record supplies the timestamps required by the shared
// approval API and authorizes receipt reopening against the exact advertiser.
@(private)
Scope :: struct #packed {
	id: fx.Intent_ID,
	issued, expires: i64le,
	advertiser, resource: [spec.ID_LIMIT]u8,
	length, resource_len: u8,
	operation: u16le,
	account: fx.Digest,
	tag: fx.Digest,
}

@(private)
scope_leaf :: proc(id: fx.Intent_ID) -> [64]u8 {
	name: [64]u8
	n := copy(name[:], "tiktok-scope-v1-")
	hex := "0123456789abcdef"
	for v, i in id {
		name[n+2*i] = hex[v>>4]
		name[n+2*i+1] = hex[v&15]
	}
	return name
}

@(private)
scope_mac :: proc(s: ^Scope, key: ^fx.Digest) -> fx.Digest {
	h: hmac.Context
	defer mem.zero_explicit(&h, size_of(h))
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, (cast(^[size_of(Scope)]u8)s)[:offset_of(Scope, tag)])
	d: fx.Digest
	hmac.final(&h, d[:])
	return d
}

@(private)
scope_save :: proc(c: ^Call, approval: fx.Approval) -> bool {
	if c.ctx.key == nil || c.ctx.key^ == {} || !live(c) {return false}
	s := Scope{id = approval.id, issued = i64le(approval.issued), expires = i64le(approval.expires),
		operation = u16le(c.command.id), account = commitment("noko.tiktok-business.alias.v1", {c.command.account})}
	s.length = u8(copy(s.advertiser[:], c.advertiser))
	s.resource_len = u8(copy(s.resource[:], update_value(c.command.operands).resource))
	s.tag = scope_mac(&s, c.ctx.key)
	name := scope_leaf(approval.id)
	return store.create_once(c.ctx.dir, cstring(&name[0]), (cast(^[size_of(Scope)]u8)&s)[:]) == .Durable
}

@(private)
scope_load :: proc(host: ^Host, command: ^Command, s: ^Scope) -> bool {
	if host == nil || host.effects.key == nil || host.effects.key^ == {} {return false}
	name := scope_leaf(command.approval.id)
	if !store.read(host.effects.dir, cstring(&name[0]), (cast(^[size_of(Scope)]u8)s)[:]) ||
	   s.id != command.approval.id || u16(s.operation) != u16(command.id) ||
	   s.account != commitment("noko.tiktok-business.alias.v1", {command.account}) ||
	   s.length == 0 || s.length > spec.ID_LIMIT || s.resource_len == 0 || s.resource_len > spec.ID_LIMIT {return false}
	d := scope_mac(s, host.effects.key)
	if crypto.compare_constant_time(d[:], s.tag[:]) != 1 || !spec.decimal_id(string(s.advertiser[:s.length])) {return false}
	command.approval.issued, command.approval.expires = i64(s.issued), i64(s.expires)
	return true
}

// A deliberate new transition consumes one successor slot anchored to a
// durable completed receipt. An ambiguous predecessor cannot open a slot.
@(private)
complete_predecessor :: proc(c: ^Call, update: spec.Update) -> bool {
	previous := c.command
	previous.approval = {}
	if !hex_decode(update.after_receipt, previous.approval.id[:]) || previous.approval.id == {} {return false}
	s: Scope
	if !scope_load(c.host, &previous, &s) || string(s.advertiser[:s.length]) != update.advertiser ||
	   string(s.resource[:s.resource_len]) != update.resource {return false}
	c.predecessor = previous.approval.id
	defer {c.predecessor = {}}
	_, verdict := fx.status(&c.ctx, c.access, previous.approval.id, nil, context.allocator)
	return verdict.category == .Complete && verdict.durable && verdict.confirmed == 1
}

@(private)
read_build :: proc(user: rawptr, cursor: string, a: mem.Allocator) -> (fx.Wire, bool) {
	_ = a
	c := (^Call)(user)
	return c.wire, cursor == ""
}

@(private)
read_decode :: proc(user: rawptr, reply: ^fx.Response, a: mem.Allocator) -> (fx.Page, bool) {
	c := (^Call)(user)
	n, count, ok := project_read(c.command.id, c.advertiser, c.page, c.targets, reply, c.redactions[:], c.out, a)
	if !ok {return {}, false}
	c.written = n
	return {items = count}, true
}

@(private)
lease_for_send :: proc(c: ^Call) -> bool {
	st: auth.Status
	c.token, st = sa.lease(c.host.auth, &c.primary)
	if st != .Ok {return false}
	if c.app.valid {
		c.app_token, st = sa.lease(c.host.auth, &c.app)
		if st != .Ok {return false}
	}
	return true
}

@(private)
patterns :: proc(c: ^Call, scratch: []u8) -> bool {
	leases := [2]^sa.Lease{&c.token, &c.app_token}
	for lease, i in leases {
		buf := scratch[i*9*sec.MAX_BYTES:][:9*sec.MAX_BYTES]
		r, ok := redact_pattern(sa.lease_secret(lease), buf[:3*sec.MAX_BYTES],
			buf[3*sec.MAX_BYTES:6*sec.MAX_BYTES], buf[6*sec.MAX_BYTES:])
		if !ok {return false}
		c.redactions[i] = r
	}
	return true
}

// Project complete read results and durable execution/receipt summaries into
// caller-owned storage. Category is authoritative, including on output failure.
run :: proc(host: ^Host, request: Request, out: []u8, allocator: mem.Allocator) -> (int, fx.Outcome) {
	command := request.command
	row := spec.get(command.id)
	if len(out) < 512 || row.id == .Invalid || command.grant != row.name || !spec.alias_valid(command.account) ||
	   command.mode == .Apply && (command.confirm_status == "" || command.confirm_status != update_value(command.operands).status) ||
	   command.mode != .Apply && command.confirm_status != "" || command.input != command.file_grant ||
	   (command.input != "" && (command.id != .Reports_Integrated || command.mode != .Read)) ||
	   (command.app_account != "" && command.id != .Advertisers_List) {
		return 0, {category = .Invalid}
	}
	if host == nil || host.effects.live == nil || !host.effects.live(host.effects.user) {return 0, {category = .Denied}}
	scope: Scope
	if command.mode == .Apply || command.mode == .Status {
		if row.role != .Writer || !scope_load(host, &command, &scope) {return 0, {category = .Denied}}
	}
	if command.mode != .Status && command.input == "" && spec.validate(command.id, command.operands) != .Ok {
		return 0, {category = .Invalid}
	}
	if row.role == .Writer && command.mode == .Read ||
	   row.role == .Reader && command.mode != .Read || command.mode == .Snapshot || command.mode == .Invalid {
		return 0, {category = .Invalid}
	}
	c: Call
	defer close_call(&c)
	current := request
	current.command = command
	target := string(scope.advertiser[:scope.length]) if command.mode == .Status else ""
	if !prepare(&c, host, current, target, allocator) {return 0, {category = .Denied}}
	if request.expected != {} && command.mode == .Read {
		bound, ok := saved_binding_value(&c, request, {}, allocator)
		if !ok || bound != request.expected {return 0, {category = .Denied}}
	}
	if command.mode == .Status {
		_, receipt := fx.status(&c.ctx, c.access, command.approval.id, nil, allocator)
		receipt.written = render_receipt(out, receipt)
		return receipt.written, receipt
	}
	if command.mode == .Preview {
		if !plan_update(&c, request.preview) {return 0, {category = .Invalid}}
		approval, category := fx.issue(&c.ctx, &c.plan)
		if category != .Complete || !scope_save(&c, approval) {return 0, {category = .Unsent}}
		update := update_value(command.operands)
		label := fmt.bprintf(out, "%s advertiser=%s resource=%s family=%s status=%s phases=1\n",
			row.name, update.advertiser, update.resource, update.family, update.status)
		n, rendered := fx.render_approval(out[len(label):], approval)
		if !rendered {return 0, {category = .Unsent}}
		return len(label)+n, {category = .Complete, intent = approval.id, durable = true}
	}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	if command.input != "" && !load_report(&c, a) {return 0, {category = .Invalid}}
	if command.id == .Reports_Integrated {
		report, ok := c.command.operands.(spec.Report)
		end, valid := spec.date(report.end_date)
		now := wall(&c)
		if now <= 0 || now > 253_402_300_799 {return 0, {category = .Invalid}}
		today_buffer: [10]u8
		today, valid_clock := spec.date(time.to_string_yyyy_mm_dd(time.unix(now, 0), today_buffer[:]))
		if !ok || !valid || !valid_clock || end > today {return 0, {category = .Invalid}}
	}
	if !lease_for_send(&c) {return 0, {category = .Denied}}
	scratch, allocated := make([]u8, 18*sec.MAX_BYTES, a)
	if allocated != nil {return 0, {category = .Unsent}}
	defer mem.zero_explicit(raw_data(scratch), len(scratch))
	defer mem.zero_explicit(&c.target, size_of(c.target))
	if !patterns(&c, scratch[:]) {return 0, {category = .Unsent}}
	if command.mode == .Apply {
		if !plan_update(&c, request.preview) {return 0, {category = .Invalid}}
		_, receipt := fx.execute(&c.ctx, &c.plan, command.approval, request.launch, nil, allocator)
		receipt.written = render_receipt(out, receipt)
		return receipt.written, receipt
	}
	if command.mode != .Read {return 0, {category = .Invalid}}
	identity := sa.binding_identity(&c.primary)
	p, st := sa.policy_decode(sa.binding_snapshot(&c.primary).policy, host.auth.owner, catalog, a)
	defer sa.policy_destroy(&p, a)
	if st != .Ok {return 0, {category = .Denied}}
	c.targets, c.out = p.targets, out
	built: bool
	c.wire, built = make_read_wire(command.id, c.command.operands, sa.lease_secret(&c.token),
		sa.lease_secret(&c.app_token), identity.client, c.target[:], allocator)
	c.app_query = c.wire.sealed_target
	if !built {return 0, {category = .Invalid}}
	c.wire_seal, built = fx.wire_digest(&c.wire)
	if !built {return 0, {category = .Invalid}}
	outcome, _ := fx.read_pages(&c.ctx, c.access, "", {1, spec.BODY_LIMIT, 0, 1}, read_build, read_decode, allocator)
	if outcome.category == .Complete {outcome.written = c.written}
	return outcome.written, outcome
}

@(private)
render_receipt :: proc(out: []u8, receipt: fx.Outcome) -> int {
	receipt := receipt
	if receipt.correlation_len > len(receipt.correlation) {return 0}
	b := Buffer{data = out}
	scratch: [192]u8
	status := fmt.bprintf(scratch[:], "{{\"category\":\"%v\",\"phase\":%d,\"confirmed\":%d,\"durable\":%v,\"request_id\":",
		receipt.category, receipt.phase, receipt.confirmed, receipt.durable)
	add(&b, status)
	quoted(&b, string(receipt.correlation[:receipt.correlation_len]))
	if receipt.category == .Complete {add(&b, ",\"data\":{\"updated\":1}")}
	add(&b, "}\n")
	return b.n if !b.failed else 0
}

@(private)
load_report :: proc(c: ^Call, a: mem.Allocator) -> bool {
	view, typed := c.command.operands.(spec.Report_File)
	if !typed || view.file.path != c.command.input || !spec.decimal_id(view.advertiser) ||
	   (view.file.length == 0) != (view.file.sha256 == {}) || view.file.length > spec.INPUT_LIMIT ||
	   !authorize(c, {point = .Read, access = c.access, file_path = c.command.input}) {return false}
	bytes, ok := read_private(c.host.input_root, c.command.input, a)
	if !ok {return false}
	if view.file.length != 0 && (u64(len(bytes)) != view.file.length || hash_bytes(bytes) != view.file.sha256) {return false}
	page, size: [16]u8
	page_arg, size_arg: string
	if c.command.page != 0 {page_arg = strconv.write_int(page[:], i64(c.command.page), 10)}
	if c.command.size != 0 {size_arg = strconv.write_int(size[:], i64(c.command.size), 10)}
	// Command and saved-view advertiser is required before opening the file.
	// The file may repeat that same target, and must never select another one.
	file_node, parsed := fx.decode_json(string(bytes), fx.json_bounds(spec.INPUT_LIMIT), a)
	if parsed != .Valid {return false}
	target := text_member(file_node, "advertiser_id")
	if member_present(file_node, "advertiser_id") && target != view.advertiser {return false}
	c.command.operands = parse_read(.Reports_Integrated, string(bytes),
		view.advertiser if target == "" else "", "", page_arg, size_arg, a)
	if spec.validate(.Reports_Integrated, c.command.operands) != .Ok {return false}
	c.advertiser, c.page = target_page(c.command.operands)
	return c.advertiser == view.advertiser
}

// Bind a saved step to its exact policy and preview. Reopen can read the
// original authenticated launch pin; this never turns a family receipt into
// a workflow result.
bind_saved :: proc(host: ^Host, request: Request, fresh: bool, a: mem.Allocator) -> (fx.Digest, bool) {
	command := request.command
	if request.preview == {} || command.grant != spec.get(command.id).name ||
	   spec.validate(command.id, command.operands) != .Ok ||
	   command.input != command.file_grant {return {}, false}
	c: Call
	defer close_call(&c)
	scope: Scope
	launch: fx.Digest
	if command.mode == .Apply {
		if command.confirm_status != update_value(command.operands).status || !scope_load(host, &command, &scope) {
			return {}, false
		}
	} else if command.mode != .Read {
		return {}, false
	}
	current := request
	current.command, current.launch = command, launch
	if !prepare(&c, host, current, "", a, true) {return {}, false}
	approval: fx.Digest
	if command.mode == .Apply {
		if !plan_update(&c, request.preview) {return {}, false}
		matched: bool
		approval, matched = fx.check_approval(&c.ctx, &c.plan, command.approval, {}, true)
		if !fresh && !matched {
			pin, found := launch_load(host, command.approval.id)
			if !found || pin.preview != request.preview || (request.launch != {} && pin.launch != request.launch) {return {}, false}
			current.launch = pin.launch
			c.launch = pin.launch
			approval, matched = fx.check_approval(&c.ctx, &c.plan, command.approval, pin.launch, false)
		}
		if !matched {return {}, false}
	}
	return saved_binding_value(&c, current, approval, a)
}

@(private)
saved_binding_value :: proc(c: ^Call, req: Request, approval: fx.Digest, a: mem.Allocator) -> (fx.Digest, bool) {
	command := req.command
	read_seal: fx.Digest
	if command.mode == .Read {
		if ref, file := command.operands.(spec.Report_File); file {
			length := u64be(ref.file.length)
			read_seal = commitment("noko.tiktok-business.saved-read-file.v1", {ref.advertiser,
				ref.file.path, string((cast(^[8]u8)&length)[:]), string(ref.file.sha256[:])})
		} else if command.id == .Advertisers_List {
			read_seal = commitment("noko.tiktok-business.saved-read.v1", {spec.get(command.id).name})
		} else {
			wire, built := make_read_wire(command.id, command.operands, nil, nil, "", c.target[:], a)
			if !built {return {}, false}
			read_seal, built = fx.wire_digest(&wire)
			if !built {return {}, false}
		}
	}
	preview := req.preview
	approval := approval
	return commitment("noko.tiktok-business.saved-binding.v1", {string(preview[:]), string(read_seal[:]),
		string(c.access.owner[:]), string(c.access.rights[:]), string(c.access.generation[:]),
		string(command.approval.id[:]), string(command.approval.confirm[:]), string(approval[:])}), true
}

// Read preview performs only local policy inspection, using operands selected
// by the saved compiler. The catalog commitment carries the exact read shape.
preview_read_saved :: proc(host: ^Host, request: Request, a: mem.Allocator) -> bool {
	_, ok := bind_saved(host, request, true, a)
	return request.command.mode == .Read && ok
}

@(private)
Launch_Pin :: struct #packed {
	id: fx.Intent_ID,
	preview, launch, tag: fx.Digest,
}

@(private)
launch_leaf :: proc(id: fx.Intent_ID) -> [64]u8 {
	name := scope_leaf(id)
	copy(name[len("tiktok-"):], "launch")
	return name
}

@(private)
launch_mac :: proc(pin: ^Launch_Pin, key: ^fx.Digest) -> fx.Digest {
	h: hmac.Context
	defer mem.zero_explicit(&h, size_of(h))
	hmac.init(&h, .SHA256, key[:])
	hmac.update(&h, (cast(^[size_of(Launch_Pin)]u8)pin)[:offset_of(Launch_Pin, tag)])
	d: fx.Digest
	hmac.final(&h, d[:])
	return d
}

@(private)
launch_load :: proc(host: ^Host, id: fx.Intent_ID) -> (Launch_Pin, bool) {
	if host == nil || host.effects.key == nil || host.effects.key^ == {} {return {}, false}
	name := launch_leaf(id)
	pin: Launch_Pin
	if !store.read(host.effects.dir, cstring(&name[0]), (cast(^[size_of(Launch_Pin)]u8)&pin)[:]) ||
	   pin.id != id || pin.preview == {} || pin.launch == {} {return {}, false}
	tag := launch_mac(&pin, host.effects.key)
	return pin, crypto.compare_constant_time(tag[:], pin.tag[:]) == 1
}

// A saved physical dispatch may start only once. A pin surviving a crash
// requires host result recovery or operator investigation; it never retries.
run_saved :: proc(host: ^Host, request: Request, expected: fx.Digest, out: []u8, a: mem.Allocator) -> (int, fx.Outcome) {
	if host == nil || request.preview == {} || request.launch == {} || expected == {} ||
	   host.effects.live == nil || !host.effects.live(host.effects.user) {return 0, {category = .Denied}}
	binding, ok := bind_saved(host, request, true, a)
	if !ok || binding != expected {
		if _, used := launch_load(host, request.command.approval.id); used {return 0, {category = .Unknown}}
		return 0, {category = .Denied}
	}
	if request.command.mode == .Apply {
		pin := Launch_Pin{id = request.command.approval.id, preview = request.preview, launch = request.launch}
		pin.tag = launch_mac(&pin, host.effects.key)
		name := launch_leaf(pin.id)
		if !host.effects.live(host.effects.user) ||
		   store.create_once(host.effects.dir, cstring(&name[0]), (cast(^[size_of(Launch_Pin)]u8)&pin)[:]) != .Durable {
			return 0, {category = .Unknown, intent = pin.id}
		}
	}
	checked := request
	checked.expected = expected
	return run(host, checked, out, a)
}
