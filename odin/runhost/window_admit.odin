package runhost

// Admission, immutable plan pin and typed binding of the durable window mode
// (docs/migration/noko-window-durable.md, Admission and pinning).
//
// Nothing here creates, appends or launches. Only an explicit --durable-window
// request on run or resume reaches the mode.
//
// Calls for the later driver
//   run     window_admit_run  -> window_seal   -> write source, binding, create
//   reopen  decode_binding_any -> window_mode_agrees -> window_unseal
//           -> window_resume_authority before recovery writes and again before
//              every launch. Status and cancel never need a grant.
// The window policy digest commits the mode, the compiler revision and
// instance digests, the effective step limit, the operand count and the
// capacity on top of the existing policy digest. The binding fingerprint field
// stays the plain grant fingerprint, so grant paths and consent are never
// stored and structural inspection needs no grant.

import fp "../flowplan"
import local "../flowplan/local"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"

// The one flag. It is consumed once, directly after --run-id.
WINDOW_FLAG :: "--durable-window"

// Own magic: NOKOHST4 on regular HST bindings belongs to monitored runs.
BINDING_MAGIC_WINDOW :: "NOKOWIN1"

@(private)
WINDOW_FLAG_AT :: 4
@(private)
WINDOW_MAX_TAIL :: 40
@(private)
WINDOW_POLICY_TAG :: "noko-window-policy-1"
@(private)
WINDOW_POLICY_BYTES :: len(WINDOW_POLICY_TAG) + 3 * 32 + 3 * 4

Binding_Mode :: enum u8 {
	Legacy,
	Window,
}

// Pure argv hook. `taken` is false only when the flag is absent, so every
// legacy tail reaches parse_request unchanged. When the flag is present the
// tail is consumed here, rewritten without the flag and handed to the one
// existing parser.
parse_window_flag :: proc(verb: string, tail: []string) -> (req: Request, kind: Parse_Kind, taken: bool) {
	seen := 0
	for tok in tail {
		if tok == WINDOW_FLAG {
			seen += 1
		}
	}
	if seen == 0 {
		return {}, .Ok, false
	}
	if seen != 1 || (verb != "run" && verb != "resume") || len(tail) <= WINDOW_FLAG_AT ||
	   tail[WINDOW_FLAG_AT] != WINDOW_FLAG || len(tail) > WINDOW_MAX_TAIL {
		return {}, .Usage, true
	}
	buf: [WINDOW_MAX_TAIL]string
	n := copy(buf[:WINDOW_FLAG_AT], tail[:WINDOW_FLAG_AT])
	n += copy(buf[n:], tail[WINDOW_FLAG_AT + 1:])
	parsed, parsed_kind := parse_request(verb, buf[:n])
	if parsed_kind != .Ok || parsed.profile_mode || len(parsed.allow_model) != 0 || parsed.progress.enabled ||
	   parsed.pause_uncertain || parsed.prompt != {} {
		return {}, .Usage, true
	}
	parsed.durable_window = true
	return parsed, .Ok, true
}

// Typed request rule. A request without the mode is never touched here.
window_request_valid :: proc(req: Request) -> bool {
	if !req.durable_window {
		return true
	}
	return (req.op == .Run || req.op == .Resume) && !req.profile_mode && len(req.allow_model) == 0 &&
	       !req.progress.enabled && !req.pause_uncertain && req.prompt == {}
}

// Wrong mode is refused before any mutation. Status and cancel serve both
// modes by ID alone and never launch. Resume and continue must match the
// sealed mode in both directions.
window_mode_agrees :: proc(req: Request, mode: Binding_Mode) -> bool {
	switch req.op {
	case .Status, .Cancel: return !req.durable_window
	case .Resume: return req.durable_window == (mode == .Window)
	case .Continue, .Reconcile: return !req.durable_window && mode == .Legacy
	case .Run, .Model_Inspect, .Model_Set: return false
	}
	return false
}

binding_is_window :: proc(bytes: []u8) -> bool {
	return len(bytes) == BINDING_BYTES && string(bytes[:8]) == BINDING_MAGIC_WINDOW
}

// Same layout as every binding. The field at 168 holds the grant fingerprint.
// The embedded header is the ordinary version-one header; any other header
// version, including monitored bytes, never decodes.
build_window_binding :: proc(header: rs.Header, boot: [16]u8, grant_fp: [32]u8) -> ([BINDING_BYTES]u8, bool) {
	return build_binding_magic(BINDING_MAGIC_WINDOW, header, boot, grant_fp)
}

decode_window_binding :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, grant_fp: [32]u8, ok: bool) {
	if !binding_is_window(bytes) {
		return {}, {}, {}, false
	}
	digest := sha256(bytes[:200])
	for b, i in digest {
		if b != bytes[200 + i] {
			return {}, {}, {}, false
		}
	}
	h, hok := st.decode_header(bytes[8:8 + st.HEADER_BYTES])
	if !hok || h.monitored {
		return {}, {}, {}, false
	}
	copy(boot[:], bytes[152:168])
	copy(grant_fp[:], bytes[168:200])
	return h, boot, grant_fp, true
}

// Reads a legacy or a window binding. The legacy reader stays exactly as it
// was and never accepts the window magic. Here a monitored header is accepted
// only under the monitored magic, and that magic only with a monitored header.
decode_binding_any :: proc(bytes: []u8) -> (header: rs.Header, boot: [16]u8, grant_fp: [32]u8, mode: Binding_Mode, ok: bool) {
	if binding_is_window(bytes) {
		h, b, g, vok := decode_window_binding(bytes)
		return h, b, g, .Window, vok
	}
	h, b, g, lok := decode_binding(bytes)
	if !lok || binding_is_v4(bytes) != h.monitored {
		return {}, {}, {}, .Legacy, false
	}
	return h, b, g, .Legacy, true
}

// Owner of one admitted window plan. Release order is owner then plan.
Window_Pin :: struct {
	plan:       fp.Plan,
	owner:      local.Window_Owner,
	revision:   [32]u8,
	instance:   [32]u8,
	entry:      u32,
	max_issues: u32,
	agents:     u32,
	count:      u32, // may be zero
	capacity:   u32, // 1 or 2
}

window_pin_release :: proc(p: ^Window_Pin) {
	if p == nil {
		return
	}
	local.release_window_owner(&p.owner)
	fp.release(&p.plan)
	p^ = {}
}

@(private)
window_plan_code :: proc(code: fp.Code) -> fr.Code {
	#partial switch code {
	case .Denied: return .Denied
	case .Limit, .Count_Limit, .Projection_Limit: return .Limit
	case .Invalid_Json: return .Invalid_Json
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Internal: return .Internal
	}
	return .Invalid_Plan
}

// Closed set. Three steps, one edge, no dependencies and no reviewer role.
@(private)
window_closed_shape :: proc(pin: ^Window_Pin) -> bool {
	mode, known := fp.plan_mode(&pin.plan)
	if !known || mode != .Checked_Window {
		return false
	}
	s, ok := fp.summary(&pin.plan)
	if !ok || s.steps != local.DURABLE_WINDOW_STEPS || s.edges != 1 || s.dependencies != 0 {
		return false
	}
	for i in 0 ..< s.nodes {
		n, found := fp.node(&pin.plan, fp.Node_Index(i))
		if !found || n.role == .Reviewer {
			return false
		}
	}
	pin.revision, pin.instance, pin.max_issues, pin.agents = s.revision, s.instance, s.max_issues, s.agents
	pin.entry = u32(s.entry)
	return true
}

// The typed projection must agree with the compiled plan with nothing cut.
@(private)
window_projection_ok :: proc(pin: ^Window_Pin) -> bool {
	view, ok := local.window_owner_view(&pin.owner)
	if !ok || fr.window_view_sources(view) != 1 {
		return false
	}
	shape, read := fr.window_view_source(view, 0)
	total, has := fp.window_total(&pin.plan)
	if read != .Ok || !has || shape.step != pin.entry || shape.count != total || shape.count != fr.window_view_total(view) ||
	   shape.count > fp.WINDOW_MAX_ITEMS || shape.capacity < 1 || shape.capacity > fr.MAX_CONCURRENCY {
		return false
	}
	for k in 0 ..< shape.count {
		text, rr := fr.window_view_item(view, shape.step, k)
		if rr != .Ok || len(text) > fr.MAX_TEXT_BYTES {
			return false
		}
	}
	if !local.window_owner_matches(&pin.owner, &pin.plan) {
		return false
	}
	pin.count, pin.capacity = shape.count, shape.capacity
	return true
}

// Compiles with the checked front end and the real local capabilities, then
// builds the owner and the projection. No bindings, so plan defaults only. A
// failure returns a zero pin with nothing left allocated.
window_pin_open :: proc(source: []u8, agent_cap: bool, a: mem.Allocator) -> (pin: Window_Pin, code: fr.Code) {
	return window_pin_open_in_mode(source, agent_cap, a, false)
}

@(private)
window_pin_open_in_mode :: proc(source: []u8, agent_cap: bool, a: mem.Allocator, watched: bool) -> (pin: Window_Pin, code: fr.Code) {
	plan, d := admit_checked_plan(source, agent_cap, a, watched)
	if d.code != .None {
		return {}, window_plan_code(d.code)
	}
	pin.plan = plan
	if !window_closed_shape(&pin) {
		window_pin_release(&pin)
		return {}, .Invalid_Plan
	}
	owner, ocode := local.open_window_owner(&pin.plan, a)
	if ocode != .None {
		window_pin_release(&pin)
		if ocode == .Out_Of_Memory {
			return {}, .Out_Of_Memory
		}
		return {}, .Invalid_Plan
	}
	pin.owner = owner
	if !window_projection_ok(&pin) {
		window_pin_release(&pin)
		return {}, .Internal
	}
	return pin, .None
}

// Agent plans need one valid grant. Pure plans take none.
window_authority_ok :: proc(agents: u32, has_grant: bool, grant: fr.Grant) -> bool {
	if agents == 0 {
		return !has_grant
	}
	g := grant
	return has_grant && fr.grant_valid(&g)
}

// Create path. Typed request check, grant syntax, checked compile with the
// grant bit as the agent capability, projection and authority. Nothing durable
// is touched. The caller owns the pin on success.
window_admit_run :: proc(source: []u8, req: Request, a: mem.Allocator) -> (pin: Window_Pin, code: fr.Code) {
	return window_admit_run_in_mode(source, req, a, false)
}

@(private)
window_admit_run_in_mode :: proc(source: []u8, req: Request, a: mem.Allocator, watched: bool) -> (pin: Window_Pin, code: fr.Code) {
	if req.op != .Run || !window_request_valid(req) || !req.durable_window {
		return {}, .Usage
	}
	if req.has_grant {
		g := req.grant
		if !fr.grant_valid(&g) {
			return {}, .Denied
		}
	}
	pin, code = window_pin_open_in_mode(source, req.has_grant, a, watched)
	if code != .None {
		return {}, code
	}
	if !window_authority_ok(pin.agents, req.has_grant, req.grant) {
		window_pin_release(&pin)
		return {}, .Denied
	}
	return pin, .None
}

@(private)
window_effective_limit :: proc(max_steps, max_issues: u32) -> u32 {
	return min(max_steps, max_issues, u32(fr.MAX_BUDGET))
}

// Policy identity of a window run. Built over the legacy policy digest so the
// boot, clock and limit policy keep their one definition.
window_policy_digest :: proc(
	pin: ^Window_Pin, grant_fp: [32]u8, boot: [16]u8, limit: u32, start_ms, deadline_ms, stall_ms: u64,
	rule := Access_Rule.Locked_V1,
) -> [32]u8 {
	base := policy_digest(grant_fp, boot, limit, start_ms, deadline_ms, stall_ms, rule)
	buf: [WINDOW_POLICY_BYTES]u8
	n := copy(buf[:], WINDOW_POLICY_TAG)
	copy(buf[n:n + 32], base[:])
	n += 32
	copy(buf[n:n + 32], pin.revision[:])
	n += 32
	copy(buf[n:n + 32], pin.instance[:])
	n += 32
	put_le(buf[n:n + 4], u64(window_effective_limit(limit, pin.max_issues)))
	n += 4
	put_le(buf[n:n + 4], u64(pin.count))
	n += 4
	put_le(buf[n:n + 4], u64(pin.capacity))
	return sha256(buf[:])
}

Window_Seal :: struct {
	header:   rs.Header,
	binding:  [BINDING_BYTES]u8,
	grant_fp: [32]u8,
}

// Header and binding for the exact snapshot bytes the pin was compiled from.
// The definition is the digest of those bytes, which are staged unchanged.
window_seal :: proc(pin: ^Window_Pin, source: []u8, req: Request, boot: [16]u8, now_ms: u64) -> (seal: Window_Seal, ok: bool) {
	if pin == nil || req.op != .Run || !req.durable_window || !window_request_valid(req) ||
	   !window_authority_ok(pin.agents, req.has_grant, req.grant) {
		return {}, false
	}
	seal.grant_fp = grant_fingerprint(req.has_grant, req.grant)
	seal.header = rs.Header {
		identity = {run_id = req.run_id, definition = sha256(source)},
		limit = window_effective_limit(req.max_steps, pin.max_issues),
		start_ms = now_ms,
		deadline_ms = req.deadline_ms,
		stall_ms = 0,
	}
	seal.header.identity.policy = window_policy_digest(
		pin, seal.grant_fp, boot, seal.header.limit, seal.header.start_ms, seal.header.deadline_ms, seal.header.stall_ms,
		ACCESS_CREATE_RULE,
	)
	if !rs.header_valid(seal.header) {
		return {}, false
	}
	seal.binding, ok = build_window_binding(seal.header, boot, seal.grant_fp)
	if !ok {
		return {}, false
	}
	return seal, true
}

Window_Fail :: enum u8 {
	None,
	Binding, // not a valid window binding
	Identity, // run ID differs
	Source, // pinned bytes do not match the definition digest
	Plan, // compilation, shape or projection, see the code
	Policy, // policy identity differs from the recomputed one
}

Window_Reopened :: struct {
	pin:      Window_Pin,
	header:   rs.Header,
	boot:     [16]u8,
	grant_fp: [32]u8,
	rule:     Access_Rule,
}

// Reopens from the pinned bytes only. Order is binding, identity, source
// digest, compilation, projection, policy. Structural, so it needs no grant
// and compiles with the agent capability set. The caller owns the pin on
// success. A failure leaves nothing allocated.
window_unseal :: proc(binding, source: []u8, run_id: u64, a: mem.Allocator) -> (re: Window_Reopened, fail: Window_Fail, code: fr.Code) {
	header, boot, grant_fp, ok := decode_window_binding(binding)
	if !ok {
		return {}, .Binding, .None
	}
	if header.identity.run_id != run_id {
		return {}, .Identity, .None
	}
	if len(source) == 0 || sha256(source) != header.identity.definition {
		return {}, .Source, .None
	}
	pin, pcode := window_pin_open(source, true, a)
	if pcode != .None {
		return {}, .Plan, pcode
	}
	if header.limit > pin.max_issues {
		window_pin_release(&pin)
		return {}, .Policy, .None
	}
	for rule in ([2]Access_Rule{.Node_Access_V2, .Locked_V1}) {
		want := window_policy_digest(&pin, grant_fp, boot, header.limit, header.start_ms, header.deadline_ms, header.stall_ms, rule)
		if want == header.identity.policy {
			return {pin = pin, header = header, boot = boot, grant_fp = grant_fp, rule = rule}, .None, .None
		}
	}
	window_pin_release(&pin)
	return {}, .Policy, .None
}

Window_Authority :: enum u8 {
	Denied, // supplied grant is wrong, or a grant for a pure plan
	Pure, // no agents, no grant, nothing to authorize
	Absent, // agents, no grant. Safety recovery without a start only
	Granted, // agents and the supplied grant reproduces the sealed fingerprint
}

// Fresh authority for resume. Call before recovery writes and again before
// each start. A supplied wrong grant is denied even when safety recovery is
// otherwise possible.
window_resume_authority :: proc(pin: ^Window_Pin, sealed_fp: [32]u8, supplied: bool, grant: fr.Grant) -> Window_Authority {
	if pin == nil {
		return .Denied
	}
	if pin.agents == 0 {
		if supplied || sealed_fp != grant_fingerprint(false, {}) {
			return .Denied
		}
		return .Pure
	}
	if !supplied {
		return .Absent
	}
	g := grant
	if !fr.grant_valid(&g) || grant_fingerprint(true, g) != sealed_fp {
		return .Denied
	}
	return .Granted
}
