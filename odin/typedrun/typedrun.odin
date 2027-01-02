package typedrun

// Pure decisions of the typed executeWorkflow and rerunSession hosts. No IO,
// GraphQL, provider or import. The host feeds measured values only. See
// docs/migration/noko-execute-and-rerun-compatibility.md.

NAME_MAX :: 128
MAGIC :: "NKOWFID1"
RECORD_BYTES :: 8 + 1 + NAME_MAX + 1 + NAME_MAX + 32

Refusal :: enum u8 {
	None,
	Validation,
	Unsupported,
	Resolver,
}

// A workflow name or ID. Printable ASCII without space, quote or backslash.
name_valid :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 || len(s) > NAME_MAX { return false }
	for i in 0 ..< len(s) {
		c := s[i]
		if c <= 0x20 || c >= 0x7f || c == '"' || c == '\\' { return false }
	}
	return true
}

// The durable identity record. Fixed size with zero padding, so equal inputs
// give equal bytes and a reopen compares the whole record.
record_encode :: proc "contextless" (name, id: string, definition: [32]u8, out: ^[RECORD_BYTES]u8) -> bool {
	if out == nil || !name_valid(name) || !name_valid(id) { return false }
	out^ = {}
	digest := definition
	copy(out[0:8], MAGIC)
	out[8] = u8(len(name))
	copy(out[9:9 + NAME_MAX], name)
	out[9 + NAME_MAX] = u8(len(id))
	copy(out[10 + NAME_MAX:10 + 2 * NAME_MAX], id)
	copy(out[10 + 2 * NAME_MAX:], digest[:])
	return true
}

// One measured JSONObject override. Omission and explicit null leave it zero.
Object_Field :: struct {
	present:   bool, // a non-null value was supplied
	is_object: bool,
	members:   int, // top-level members of an object
}

@(private)
object_bad :: proc "contextless" (field: Object_Field) -> bool {
	return field.present && !field.is_object
}

// No durable binding exists for any member, so one member is already unbound.
@(private)
object_unbound :: proc "contextless" (field: Object_Field) -> bool {
	return field.present && field.is_object && field.members > 0
}

// What one executeWorkflow request asserted against the local launch.
Execute_Facts :: struct {
	name_equal:        bool,
	bot_blank:         bool, // botId present and blank after trim
	bad_object:        bool, // an object override already known to have the wrong shape
	bad_budget:        bool, // maxSteps present and not positive
	unbound:           bool, // an explicit override with no exact local binding
	has_max_steps:     bool,
	has_local_max:     bool,
	max_equal:         bool,
	has_entry:         bool,
	entry_equal:       bool,
	runtime_variables: Object_Field,
	node_patch:        Object_Field,
}

// The typed hosts serve one root occurrence, or fewer when the caller says so.
root_limit :: proc "contextless" (caller: int) -> int {
	return min(caller, 1)
}

// A reply is usable only after exactly one resolver entry.
probed_once :: proc "contextless" (calls: int) -> bool {
	return calls == 1
}

// Shape errors first, then unsupported forms, then identity mismatches.
decide_execute :: proc "contextless" (f: Execute_Facts) -> Refusal {
	bad_object := f.bad_object || object_bad(f.runtime_variables) || object_bad(f.node_patch)
	unbound := f.unbound || object_unbound(f.runtime_variables) || object_unbound(f.node_patch)
	if f.bot_blank || bad_object || f.bad_budget { return .Validation }
	if unbound || (f.has_max_steps && !f.has_local_max) { return .Unsupported }
	if !f.name_equal || (f.has_max_steps && !f.max_equal) || (f.has_entry && !f.entry_equal) { return .Resolver }
	return .None
}

// What one rerunSession request asserted against the local rerun.
Rerun_Facts :: struct {
	workflow_equal: bool,
	session_equal:  bool,
	step_equal:     bool,
	has_manager:    bool,
	preserve:       bool, // preserveHistory is explicitly true
	bad_budget:     bool,
	has_max_steps:  bool,
	has_local_max:  bool,
	max_equal:      bool,
}

// The read-only screen can nominate a candidate. Only owner measurements can
// authorize an import, and a candidate remains a distinct pending decision.
History_State :: enum u8 {Unchecked, Candidate, Measured}
Import_Mode :: enum u8 {Invalid, Fresh, Preserve}

Prefix_Evidence :: struct {
	state: History_State,
	identity, linear, attempts, receipts, results, provenance: bool,
	revision, owner, atomic_import: bool,
}

prefix_verified :: proc "contextless" (e: Prefix_Evidence) -> bool {
	return e.state == .Measured && e.identity && e.linear && e.attempts &&
		e.receipts && e.results && e.provenance && e.revision && e.owner && e.atomic_import
}

Rerun_Decision :: struct {
	refusal: Refusal,
	mode: Import_Mode,
	needs_owner: bool,
}

decide_rerun_with_prefix :: proc "contextless" (f: Rerun_Facts, e: Prefix_Evidence) -> Rerun_Decision {
	if f.bad_budget { return {refusal = .Validation} }
	if f.has_manager || (f.preserve && e.state == .Unchecked) || (f.has_max_steps && !f.has_local_max) {
		return {refusal = .Unsupported}
	}
	if !f.workflow_equal || !f.session_equal || !f.step_equal { return {refusal = .Resolver} }
	if f.has_local_max && (!f.has_max_steps || !f.max_equal) { return {refusal = .Resolver} }
	if !f.preserve { return {mode = .Fresh} }
	switch e.state {
	case .Unchecked: return {refusal = .Unsupported}
	case .Candidate: return {needs_owner = true}
	case .Measured:
		if prefix_verified(e) { return {mode = .Preserve} }
	}
	return {refusal = .Resolver}
}

decide_rerun :: proc "contextless" (f: Rerun_Facts) -> Refusal {
	return decide_rerun_with_prefix(f, {}).refusal
}

PREFIX_MAX :: 3

// Only the verified order may be selected. Zero is a valid plan step index.
Prefix_Order :: struct {
	count: u8,
	steps: [PREFIX_MAX]u32,
}

prefix_order_valid :: proc "contextless" (order: Prefix_Order) -> bool {
	if order.count == 0 || order.count > PREFIX_MAX { return false }
	for i in 0 ..< int(order.count) {
		for j in 0 ..< i {
			if order.steps[i] == order.steps[j] { return false }
		}
	}
	for i in int(order.count) ..< PREFIX_MAX {
		if order.steps[i] != 0 { return false }
	}
	return true
}

prefix_publication :: proc "contextless" (
	decision: Rerun_Decision, evidence: Prefix_Evidence,
	witness_equal, destination_free: bool, expected, observed: Prefix_Order,
) -> (Prefix_Order, bool) {
	if decision.refusal != .None || decision.needs_owner || !prefix_verified(evidence) ||
	   !witness_equal || !destination_free {
		return {}, false
	}
	switch decision.mode {
	case .Invalid: return {}, false
	case .Fresh: return {}, observed == (Prefix_Order{})
	case .Preserve:
		if prefix_order_valid(expected) && expected == observed { return observed, true }
	}
	return {}, false
}

// The destination budget of a rerun. Zero requested means inherit.
rerun_limit :: proc "contextless" (requested, parent, base_used: u32) -> (limit: u32, ok: bool) {
	if requested == 0 { return parent, base_used < parent }
	if base_used >= requested || requested > parent { return 0, false }
	return requested, true
}

Terminal :: enum u8 {
	Missing,
	Succeeded,
	Failed,
	Cancelled,
	Other,
}

terminal_of :: proc "contextless" (cause: string) -> Terminal {
	switch cause {
	case "", "none": return .Missing
	case "succeeded": return .Succeeded
	case "failed": return .Failed
	case "cancelled": return .Cancelled
	}
	return .Other
}

// executeWorkflow answers only a completed or cancelled run.
execute_status :: proc "contextless" (t: Terminal) -> (status: string, exit_code: int, ok: bool) {
	#partial switch t {
	case .Succeeded: return "completed", 0, true
	case .Cancelled: return "cancelled", 130, true
	}
	return "", 0, false
}

// rerunSession answers a completed, failed or cancelled child.
rerun_status :: proc "contextless" (t: Terminal) -> (status: string, ok: bool) {
	#partial switch t {
	case .Succeeded: return "completed", true
	case .Failed: return "failed", true
	case .Cancelled: return "cancelled", true
	}
	return "", false
}

// A data reply needs a confirmed receipt, a matching identity record and, for a
// rerun, agreement of the child with the sealed lineage.
publishable :: proc "contextless" (confirmed, identity_matches, lineage_agrees: bool) -> bool {
	return confirmed && identity_matches && lineage_agrees
}
