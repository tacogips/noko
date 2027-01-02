#+build darwin
package main

// The GraphQL side of `noko work serve --write-once`: one mutation root,
// workHandover, and a query placeholder that always denies
// (docs/migration/noko-graphql-work-control.md).
//
// The request is first checked for the exact closed envelope and document. The
// pinned engine then compiles it once against a probe resolver that never
// touches a store. The probe only validates the typed inputs, copies the two
// signed hex strings into server owned storage and returns maximum width
// placeholder strings. Only then are both final responses reserved, the
// selected one with six quoted slots. The static proof checks run before any
// directory is opened. A single owner call follows, through the typed signed
// path of workcli. The success body is the reserved bytes with the confirmed
// values written into the slots, so nothing can fail after the commit. Nothing
// here parses CLI output, spawns a process or signs anything.

import "core:mem"
import "core:time"
import "core:crypto/ed25519"
import "core:encoding/json"
import vmem "core:mem/virtual"
import turn "../../turnproposal"
import rs "../../runtimesession"
import flowapi "../../flowapi"
import wb "../../workboard"
import workcli "../../workcli"
import wcn "../../workcontrol"
import wp "../../workplan"
import gql "../../../vendor/odin-graphql/graphql"

WORK_CONTROL_FIELD :: "workHandover"
WORK_CONTROL_QUERY_FIELD :: "workUnavailable"
WORK_CONTROL_DOCUMENT :: `mutation Work($operation:String!,$expected:String!,$revision:String!,$request:String!,$signature:String!){workHandover(operation:$operation,expected:$expected,revision:$revision,request:$request,signature:$signature){storeVersion revision generation attempt phase entry}}`

@(rodata)
WORK_CONTROL_VARIABLES := [5]string{"operation", "expected", "revision", "request", "signature"}

// The six result fields in selection order with the width of their slots.
Work_Control_Slot :: struct {
	name:  string,
	width: int,
}

@(rodata)
WORK_CONTROL_SLOTS := [6]Work_Control_Slot {
	{"storeVersion", wcn.MAX_DECIMAL_DIGITS},
	{"revision", wcn.MAX_DECIMAL_DIGITS},
	{"generation", wcn.MAX_DECIMAL_DIGITS},
	{"attempt", wcn.MAX_DECIMAL_DIGITS},
	{"phase", 8},
	{"entry", 2 * len(wb.Digest)},
}

// The owner call, injected so tests can count and fail it. Production uses
// workcli.apply_signed.
Work_Control_Run_Proc :: #type proc(ctx: rawptr, root: string, sc: workcli.Signed_Scope, req: wp.Handover_Req, out: ^workcli.Signed_Result) -> workcli.Signed_Status

// Monotonic nanoseconds since launch start. False for a clock failure, which
// retires the grant.
Work_Control_Clock_Proc :: #type proc(ctx: rawptr) -> (ns: u64, ok: bool)

// Keep this storage at a stable address until the mounted server is unused.
Work_Control_Schema :: struct {
	args:        [5]gql.Input_Field,
	result:      [6]gql.Field_Def,
	types:       [1]gql.Type_Def,
	queries:     [1]gql.Root,
	mutations:   [1]gql.Root,
	schema:      gql.Schema,
}

// The immutable launch tuple. Strings borrow argv for the whole run.
Work_Control_Server :: struct {
	session:        rs.Runtime_Session,
	grant:          wcn.Grant,
	schema:         Work_Control_Schema,
	principal:      u8, // its address is the one principal of this generation
	root:           string,
	sc:             workcli.Signed_Scope,
	operation:      string, // the full operation ID, for example noko.work.accept
	expected_text:  string,
	revision_text:  string,
	run:            Work_Control_Run_Proc,
	run_ctx:        rawptr,
	clock:          Work_Control_Clock_Proc,
	clock_ctx:      rawptr,
	alloc:          mem.Allocator, // the transport allocator of the current request
	request_hex:    []u8, // copied by the probe, released after every request
	signature_hex:  []u8,
	probe_calls:    int,
	dispatches:     int, // owner entries started
	applies:        int, // apply calls handed to the owner
	settlements:    int,
}

@(private = "file")
work_control_generation_counter: u64

work_control_principal :: proc(server: ^Work_Control_Server) -> rawptr {
	return rawptr(&server.principal)
}

work_control_limits :: proc() -> gql.Limits {
	limits := flowapi.service_limits()
	limits.root_fields = 1
	return limits
}

@(private = "file")
work_control_schema_init :: proc(server: ^Work_Control_Server) {
	s := &server.schema
	s^ = {}
	for name, i in WORK_CONTROL_VARIABLES { s.args[i] = {name = name, type = gql.ty_nn("String")} }
	for slot, i in WORK_CONTROL_SLOTS { s.result[i] = {name = slot.name, type = gql.ty_nn("String")} }
	s.types[0] = {name = "WorkControl", kind = .Object, fields = s.result[:]}
	s.queries[0] = {name = WORK_CONTROL_QUERY_FIELD, result = gql.ty("String"), resolve = work_control_probe_resolve}
	s.mutations[0] = {name = WORK_CONTROL_FIELD, args = s.args[:], result = gql.ty_nn("WorkControl"), resolve = work_control_probe_resolve}
	s.schema = {types = s.types[:], queries = s.queries[:], mutations = s.mutations[:]}
}

// Prepare the server in place. False for an unusable launch tuple. The session
// is then still New and nothing was acquired. The grant lifetime starts at the
// clock origin, so ttl_ns counts from the launch start.
work_control_server_init :: proc(
	server: ^Work_Control_Server, root: string, sc: workcli.Signed_Scope, operation, expected_text, revision_text: string, ttl_ns: u64,
	run: Work_Control_Run_Proc, run_ctx: rawptr, clock: Work_Control_Clock_Proc, clock_ctx: rawptr,
) -> bool {
	if server == nil { return false }
	server^ = {}
	if len(root) == 0 || run == nil || clock == nil { return false }
	action := wcn.Action(u8(wp.operation_action(sc.op)))
	work_control_generation_counter += 1
	if !wcn.wc_init(&server.grant, action, work_control_generation_counter, sc.version, sc.revision, sc.entry, 0, ttl_ns) { return false }
	server.root, server.sc = root, sc
	server.operation, server.expected_text, server.revision_text = operation, expected_text, revision_text
	server.run, server.run_ctx, server.clock, server.clock_ctx = run, run_ctx, clock, clock_ctx
	rs.rs_init(&server.session)
	work_control_schema_init(server)
	return true
}

// The mount check behind rs_prepare.
work_control_server_mount_ok :: proc(server: ^Work_Control_Server) -> bool {
	_, err := gql.mount(server.schema.schema, work_control_authorize, rawptr(server), work_control_limits())
	return err == .None
}

// Authorization admits only this generation's principal, the mutation kind and
// the one granted root. The query placeholder always denies.
@(private = "file")
work_control_authorize :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value) -> gql.Decision {
	server := cast(^Work_Control_Server)host
	if server == nil { return .Deny }
	allowed := principal != nil && principal == work_control_principal(server) && kind == .Mutation && field == WORK_CONTROL_FIELD
	if !allowed {
		_ = rs.rs_check(&server.session, false)
		return .Deny
	}
	if server.session.base.admitted { return .Allow }
	return .Allow if rs.rs_check(&server.session, true) else .Deny
}

@(private = "file")
work_control_clone :: proc(text: string, allocator: mem.Allocator) -> ([]u8, bool) {
	bytes, err := make([]u8, len(text), allocator)
	if err != nil { return nil, false }
	copy(bytes, text)
	return bytes, true
}

@(private = "file")
work_control_capture_release :: proc(server: ^Work_Control_Server) {
	if server.request_hex != nil {
		mem.zero_explicit(raw_data(server.request_hex), len(server.request_hex))
		delete(server.request_hex, server.alloc)
	}
	if server.signature_hex != nil {
		mem.zero_explicit(raw_data(server.signature_hex), len(server.signature_hex))
		delete(server.signature_hex, server.alloc)
	}
	server.request_hex, server.signature_hex = nil, nil
}

// Typed inputs of the coerced arguments, compared with the launch operands. The
// operation and both counters must equal the launch text. The two signed
// strings are copied for the static checks and nothing else.
@(private = "file")
work_control_args_ok :: proc(server: ^Work_Control_Server, args: gql.Value) -> bool {
	if args.kind != .Object || len(args.fields) != len(WORK_CONTROL_VARIABLES) { return false }
	seen: [5]bool
	request, signature: string
	for f in args.fields {
		if f.value.kind != .String { return false }
		idx := -1
		for name, i in WORK_CONTROL_VARIABLES {
			if f.name == name { idx = i }
		}
		if idx < 0 || seen[idx] { return false }
		seen[idx] = true
		switch idx {
		case 0: if f.value.s != server.operation { return false }
		case 1: if f.value.s != server.expected_text { return false }
		case 2: if f.value.s != server.revision_text { return false }
		case 3: request = f.value.s
		case 4: signature = f.value.s
		}
	}
	for s in seen { if !s { return false } }
	if len(request) == 0 || len(request) % 2 != 0 || len(request) > 2 * wp.MAX_SIGNED_WIRE { return false }
	if len(signature) != workcli.SIGNATURE_HEX_LEN { return false }
	req_copy, req_ok := work_control_clone(request, server.alloc)
	if !req_ok { return false }
	sig_copy, sig_ok := work_control_clone(signature, server.alloc)
	if !sig_ok {
		delete(req_copy, server.alloc)
		return false
	}
	server.request_hex, server.signature_hex = req_copy, sig_copy
	return true
}

// The probe never dispatches. It records one typed admission and returns the
// fixed maximum width placeholders.
@(private = "file")
work_control_probe_resolve :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	server := cast(^Work_Control_Server)host
	if server == nil || principal == nil || principal != work_control_principal(server) || kind != .Mutation || field != WORK_CONTROL_FIELD { return {}, .Failed }
	if server.probe_calls != 0 || !work_control_args_ok(server, args) { return {}, .Failed }
	server.probe_calls += 1
	fields, err := make([]gql.Field_Value, len(WORK_CONTROL_SLOTS), arena)
	if err != nil { return {}, .Failed }
	for slot, i in WORK_CONTROL_SLOTS {
		text, text_err := make([]u8, slot.width, arena)
		if text_err != nil { return {}, .Failed }
		for k in 0 ..< len(text) { text[k] = '0' }
		fields[i] = {name = slot.name, value = gql.v_str(string(text))}
	}
	return gql.v_obj(fields), .None
}

// Monotonic time since launch. A stop signal, a clock failure or an earlier
// retirement retires the grant for good.
@(private = "file")
work_control_time :: proc(server: ^Work_Control_Server) -> (now: u64, live: bool) {
	if catalog_serve_stopped() != 0 {
		_ = wcn.wc_retire(&server.grant)
		return 0, false
	}
	ns, ok := server.clock(server.clock_ctx)
	if !ok {
		_ = wcn.wc_retire(&server.grant)
		return 0, false
	}
	return ns, !server.grant.retired
}

// Production clock: monotonic nanoseconds since the launch start.
work_control_clock_native :: proc(ctx: rawptr) -> (u64, bool) {
	start := cast(^time.Tick)ctx
	if start == nil { return 0, false }
	diff := time.tick_diff(start^, time.tick_now())
	if diff < 0 { return 0, false }
	return u64(diff), true
}

// Production owner call: the typed signed path of workcli.
work_control_run_native :: proc(ctx: rawptr, root: string, sc: workcli.Signed_Scope, req: wp.Handover_Req, out: ^workcli.Signed_Result) -> workcli.Signed_Status {
	return workcli.apply_signed(root, sc, req, out)
}

// Both responses are reserved before the owner is entered. The success one has
// six quoted slots to fill.
@(private = "file")
Work_Control_Reserve :: struct {
	success: gql.Response,
	failure: gql.Response,
	slots:   [6]int, // offsets of the quoted placeholders in success.body
}

@(private = "file")
work_control_release :: proc(r: ^Work_Control_Reserve, allocator: mem.Allocator) {
	if r.success.body != nil { gql.destroy_response(&r.success, allocator) }
	if r.failure.body != nil { gql.destroy_response(&r.failure, allocator) }
}

// The fixed redacted failure with null data. It has the fixed RESOLVER error of
// the engine and never carries request, store or proof bytes.
@(private = "file")
work_control_failure_make :: proc(allocator: mem.Allocator) -> gql.Response {
	base := gql.error_response(.Resolver, allocator = allocator)
	if base.body == nil || len(base.body) < 2 || base.body[0] != '{' {
		if base.body != nil { gql.destroy_response(&base, allocator) }
		return {}
	}
	prefix := `{"data":null,`
	body, err := make([]u8, len(prefix) + len(base.body) - 1, allocator)
	if err != nil {
		gql.destroy_response(&base, allocator)
		return {}
	}
	n := copy(body, prefix)
	copy(body[n:], base.body[1:])
	gql.destroy_response(&base, allocator)
	return gql.Response{body = body, outcome = .Failed, code = .Resolver}
}

// Check the probe envelope exactly, then reserve. The probe response itself
// becomes the success reservation.
@(private = "file")
work_control_reserve :: proc(server: ^Work_Control_Server, probe: gql.Response, limits: gql.Limits, allocator: mem.Allocator) -> (r: Work_Control_Reserve, ok: bool) {
	prefix := `{"data":{"` + WORK_CONTROL_FIELD + `":{`
	suffix := `}}}`
	total := len(prefix) + len(suffix)
	for slot, i in WORK_CONTROL_SLOTS {
		if i > 0 { total += 1 }
		total += len(`"`) + len(slot.name) + len(`":`) + slot.width + 2
	}
	if probe.outcome != .Data || server.probe_calls != 1 || len(probe.body) != total || total > limits.response_bytes { return {}, false }
	want, werr := make([]u8, total, allocator)
	if werr != nil { return {}, false }
	defer delete(want, allocator)
	n := copy(want, prefix)
	for slot, i in WORK_CONTROL_SLOTS {
		if i > 0 {
			want[n] = ','
			n += 1
		}
		want[n] = '"'
		n += 1
		n += copy(want[n:], slot.name)
		n += copy(want[n:], `":`)
		r.slots[i] = n
		want[n] = '"'
		for k in 0 ..< slot.width { want[n + 1 + k] = '0' }
		want[n + 1 + slot.width] = '"'
		n += slot.width + 2
	}
	n += copy(want[n:], suffix)
	if n != total || string(want) != string(probe.body) { return {}, false }
	r.failure = work_control_failure_make(allocator)
	if r.failure.body == nil { return {}, false }
	if len(r.failure.body) > limits.response_bytes {
		gql.destroy_response(&r.failure, allocator)
		return {}, false
	}
	r.success = probe
	return r, true
}

// Production transport callback. ctx must be the Work_Control_Server and
// principal its own principal. Envelope, probe and budget failures return before
// the owner is entered, so no store is opened.
work_control_server_execute_proc :: proc(ctx, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := cast(^Work_Control_Server)ctx
	if server == nil || principal == nil || principal != work_control_principal(server) {
		return gql.error_response(.Unauthenticated, allocator = allocator), .None
	}
	// The one attempt is spent by every authenticated request, valid or not.
	_ = wcn.wc_reserve(&server.grant, server.grant.generation)
	if !wcn.wc_envelope_ok(body, WORK_CONTROL_DOCUMENT, WORK_CONTROL_VARIABLES[:]) {
		return gql.error_response(.Bad_Request, allocator = allocator), .None
	}
	lim := limits
	lim.root_fields = 1
	mounted, err := gql.mount(server.schema.schema, work_control_authorize, rawptr(server), lim)
	if err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	server.alloc = allocator
	server.probe_calls = 0
	defer work_control_capture_release(server)
	probe, exec_err := gql.execute_single_json(&mounted, principal, body, lim, allocator)
	if exec_err != .None { return gql.error_response(.Internal, allocator = allocator), .None }
	if probe.outcome != .Data {
		// A fixed engine refusal. Nothing was dispatched.
		return probe, .None
	}
	reserve, reserved := work_control_reserve(server, probe, lim, allocator)
	if !reserved {
		gql.destroy_response(&probe, allocator)
		return gql.error_response(.Forbidden, allocator = allocator), .None
	}
	return work_control_dispatch(server, &reserve, allocator), .None
}

@(private = "file")
work_control_take_failure :: proc(r: ^Work_Control_Reserve) -> gql.Response {
	out := r.failure
	r.failure = {}
	return out
}

@(private = "file")
work_control_hex :: proc(dst: []u8, data: []u8) {
	digits := "0123456789abcdef"
	for c, i in data {
		dst[2 * i] = digits[c >> 4]
		dst[2 * i + 1] = digits[c & 0xf]
	}
}

// Spend the one dispatch, enter the owner once and select the response. Every
// reservation is destroyed exactly once with its own allocator. Static proof
// checks run before the owner and never open a directory.
@(private = "file")
work_control_dispatch :: proc(server: ^Work_Control_Server, r: ^Work_Control_Reserve, allocator: mem.Allocator) -> gql.Response {
	defer work_control_release(r, allocator)
	gen := server.grant.generation
	wire: [dynamic]u8
	defer workcli.signed_release(&wire)
	check, why := workcli.signed_check(server.sc, string(server.request_hex), string(server.signature_hex), &wire)
	if why != .None { return work_control_take_failure(r) }
	signed := check.req.signed
	binding := wcn.Binding {
		action   = wcn.Action(u8(signed.action)),
		version  = signed.version,
		revision = signed.revision,
		entry    = check.entry,
		scope_ok = check.scope_ok,
		proof_ok = check.proof_ok,
	}
	now, live := work_control_time(server)
	if !live { return work_control_take_failure(r) }
	if !rs.rs_dispatch(&server.session) { return work_control_take_failure(r) }
	if !wcn.wc_dispatch(&server.grant, gen, binding, now) {
		_ = rs.rs_settle(&server.session, false)
		return work_control_take_failure(r)
	}
	server.dispatches += 1
	// Recheck time and generation immediately before handing off to apply.
	now, live = work_control_time(server)
	if !live || !wcn.wc_apply(&server.grant, gen, now) {
		_ = wcn.wc_settle(&server.grant, gen, false)
		_ = rs.rs_settle(&server.session, false)
		return work_control_take_failure(r)
	}
	server.applies += 1
	result: workcli.Signed_Result
	status := server.run(server.run_ctx, server.root, server.sc, check.req, &result)
	exact := status == .Confirmed && result.version == server.sc.version + 1 && result.revision == server.sc.revision + 1 && result.entry == server.sc.entry
	if !exact || !wcn.wc_settle(&server.grant, gen, true) {
		_ = wcn.wc_settle(&server.grant, gen, false)
		_ = rs.rs_settle(&server.session, false)
		return work_control_take_failure(r)
	}
	server.settlements += 1
	_ = rs.rs_settle(&server.session, true)
	// Recheck liveness before handing off. Late success is suppressed.
	now, live = work_control_time(server)
	if !live || !wcn.wc_reply(&server.grant, gen, now) { return work_control_take_failure(r) }
	body := r.success.body
	entry_hex: [2 * len(wb.Digest)]u8
	work_control_hex(entry_hex[:], result.entry[:])
	phase := workcli.PHASE_NAMES[result.phase]
	filled := wcn.wc_fill_decimal(body[r.slots[0]:r.slots[0] + wcn.MAX_DECIMAL_DIGITS + 2], result.version) &&
		wcn.wc_fill_decimal(body[r.slots[1]:r.slots[1] + wcn.MAX_DECIMAL_DIGITS + 2], result.revision) &&
		wcn.wc_fill_decimal(body[r.slots[2]:r.slots[2] + wcn.MAX_DECIMAL_DIGITS + 2], result.generation) &&
		wcn.wc_fill_decimal(body[r.slots[3]:r.slots[3] + wcn.MAX_DECIMAL_DIGITS + 2], result.attempt) &&
		wcn.wc_fill_text(body[r.slots[4]:r.slots[4] + 10], 8, phase) &&
		wcn.wc_fill_text(body[r.slots[5]:r.slots[5] + len(entry_hex) + 2], len(entry_hex), string(entry_hex[:]))
	if !filled { return work_control_take_failure(r) }
	out := r.success
	r.success = {}
	return out
}


TURN_CONTROL_DOCUMENT :: `mutation Turn($operation:String!,$proposal:String!,$review:String!,$request:String!,$signature:String!){decideTurnProposal(operation:$operation,proposal:$proposal,review:$review,request:$request,signature:$signature){decision status}}`
TURN_CONTROL_VARIABLES := [5]string{"operation","proposal","review","request","signature"}
TURN_CONTROL_WIRE_MAX :: 1400

Turn_Control_Server :: struct {
	session: rs.Runtime_Session,
	grant: wcn.Proposal_Grant,
	options: Turn_Control_Options,
	principal: u8,
	start: time.Tick,
	last_ns: u64,
	wire: [TURN_CONTROL_WIRE_MAX]u8,
	wire_len: int,
}

turn_control_choice :: proc(verb: Turn_Verb) -> wcn.Proposal_Choice {
	if verb == .Confirm {return .Confirm}
	if verb == .Dismiss {return .Dismiss}
	return .Invalid
}

// Canonical signed bytes use length-prefixed strings and big-endian fixed
// counters. The owner key is part of the request and the verification key.
turn_control_wire :: proc(server: ^Turn_Control_Server) -> ([]u8, bool) {
	opts := &server.options
	sc := &opts.scope
	wire := turn.Wire{bytes = server.wire[:]}
	for value in ([]string{"noko.turn.service.v1",sc.store,wb.topic_string(&sc.topic),"local","local",opts.operation,sc.proposal,sc.review,string(opts.owner[:])}) {
		turn.wire_text(&wire,value)
	}
	for n in ([]u64{u64(sc.task),sc.version,sc.revision,opts.ttl}) {turn.wire_number(&wire,n)}
	return wire.bytes[:wire.used], !wire.failed
}

turn_control_mount :: proc(data: rawptr) -> bool {
	server := (^Turn_Control_Server)(data)
	return server.wire_len > 0 && server.grant.choice != .Invalid
}

turn_control_now :: proc(server: ^Turn_Control_Server) -> (u64, bool) {
	now, clock := work_control_clock_native(&server.start)
	if !clock || now < server.last_ns || catalog_serve_stopped() != 0 {
		server.grant.retired = true
		return 0,false
	}
	server.last_ns = now
	return now,wcn.proposal_live(&server.grant,now)
}

turn_control_live :: proc(data: rawptr) -> bool {
	server := (^Turn_Control_Server)(data)
	_, live := turn_control_now(server)
	return live && server.grant.applied
}

turn_control_verify :: proc(server: ^Turn_Control_Server, body: []u8) -> (entry, seal: wcn.Digest, valid: bool) {
	if len(body) > 8192 || !wcn.wc_envelope_ok(body,TURN_CONTROL_DOCUMENT,TURN_CONTROL_VARIABLES[:]) {return}
	arena: vmem.Arena
	if vmem.arena_init_growing(&arena) != .None {return}
	defer vmem.arena_destroy(&arena)
	a := vmem.arena_allocator(&arena)
	root, err := json.parse(body,.JSON,true,a)
	if err != .None {return}
	object, object_ok := root.(json.Object)
	if !object_ok || len(object) != 2 {return}
	vars, vars_ok := object["variables"].(json.Object)
	if !vars_ok || len(vars) != 5 {return}
	opts := &server.options
	expected := [3]string{opts.operation,opts.scope.proposal,opts.scope.review}
	for value,i in expected {
		text, ok := vars[TURN_CONTROL_VARIABLES[i]].(json.String)
		if !ok || string(text) != value {return}
	}
	request_hex, request_ok := vars["request"].(json.String)
	signature_hex, sig_ok := vars["signature"].(json.String)
	if !request_ok || !sig_ok {return}
	signed: [TURN_CONTROL_WIRE_MAX + len(wb.Signature)]u8
	wire := signed[:server.wire_len]
	sig := signed[server.wire_len:server.wire_len + len(wb.Signature)]
	if !turn.hex_decode(wire,string(request_hex)) || !turn.hex_decode(sig,string(signature_hex)) ||
	   string(wire) != string(server.wire[:server.wire_len]) {return}
	pub: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&pub,opts.owner[:]) || !ed25519.verify(&pub,wire,sig) {return}
	return wcn.Digest(wb.sha256(signed[:len(wire)+len(sig)])),wcn.Digest(wb.sha256(wire)),true
}

turn_control_execute :: proc(data, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {
	server := (^Turn_Control_Server)(data)
	if server == nil || principal != rawptr(&server.principal) {
		return gql.error_response(.Unauthenticated,allocator = allocator),.None
	}
	now, live := turn_control_now(server)
	if !live || !wcn.proposal_reserve(&server.grant,now) {
		return gql.error_response(.Forbidden,allocator = allocator),.None
	}
	entry,seal,proof := turn_control_verify(server,body)
	if !proof || entry != server.options.entry || !rs.rs_check(&server.session,true) {
		return gql.error_response(.Bad_Request,allocator = allocator),.None
	}
	failure := work_control_failure_make(allocator)
	if failure.body == nil || len(failure.body) > limits.response_bytes {
		if failure.body != nil {gql.destroy_response(&failure,allocator)}
		return gql.error_response(.Internal,allocator = allocator),.None
	}
	sc := server.options.scope
	status := "Approved" if sc.verb == .Confirm else "Rejected"
	prefix :: `{"data":{"decideTurnProposal":{"decision":"`
	middle :: `","status":"`
	suffix :: `"}}}`
	decision_slot :: 32
	size := len(prefix) + decision_slot + len(middle) + len(status) + len(suffix)
	if size > limits.response_bytes {return failure,.None}
	success, err := make([]u8,size,allocator)
	if err != nil {return failure,.None}
	at := copy(success,prefix)
	at += decision_slot
	for item in ([]string{middle,status,suffix}) {at += copy(success[at:],item)}
	responded := false
	defer if !responded {delete(success,allocator)}
	now,live = turn_control_now(server)
	if !live || !rs.rs_dispatch(&server.session) ||
	   !wcn.proposal_dispatch(&server.grant,turn_control_choice(sc.verb),seal,entry,proof,now) {
		_ = rs.rs_settle(&server.session,false)
		return failure,.None
	}
	now,live = turn_control_now(server)
	if !live || !wcn.proposal_apply(&server.grant,now) {
		_ = wcn.proposal_settle(&server.grant,false)
		_ = rs.rs_settle(&server.session,false)
		return failure,.None
	}
	call := Turn_Call{scope = sc,auth_owner = server.options.owner,service_data = server,service_live = turn_control_live}
	turn_apply(&call)
	exact := call.err == .None && call.result.binding.id == sc.proposal &&
	         len(call.result.decision_id) == decision_slot &&
	         (call.result.proposal.status == .Approved && sc.verb == .Confirm ||
	          call.result.proposal.status == .Rejected && sc.verb == .Dismiss)
	settled := wcn.proposal_settle(&server.grant,exact)
	_ = rs.rs_settle(&server.session,exact && settled)
	now,live = turn_control_now(server)
	if !exact || !settled || !live || !wcn.proposal_reply(&server.grant,now) {return failure,.None}
	copy(success[len(prefix):len(prefix) + decision_slot], call.result.decision_id)
	gql.destroy_response(&failure,allocator)
	responded = true
	return {body = success,outcome = .Data},.None
}
