package gitfinalize

// Pure decisions for one explicitly requested local Git finalization.
// No process, filesystem, store, clock or provider import. Strings and
// slices are borrowed for the call only. Every decision compares independent
// expected and observed fields and returns a typed reason and next action.

// Test-only seeded defects. The default empty value is production. The gate
// compiles each named mutant and requires a specific observable mismatch.
MUTANT :: #config(GITFINALIZE_MUTANT, "")

OID_LEN :: 40
W_LEN :: 64
MAX_REF :: 96
MAX_SINK :: 4096
REF_PREFIX :: "refs/heads/noko-finalize/"
SINK_MAGIC :: "noko-git-v1"
MAX_EPOCH :: u64(1) << 32

Oid :: [OID_LEN]u8

Reason :: enum u8 {
	None, Usage, Sink, Namespace, Lineage, Missing_Evidence, Identity,
	Workspace, Claim, Revoked, Cancelled, Stale_Owner, Exhausted,
	No_Intent, Unchanged, Divergent, Drift, Conflict, Done, Unknown,
	Grant, Unsupported_Policy,
}

Action :: enum u8 {
	Deny, Start_Intent, Send_Cas, Settle_Done, Record_Conflict,
	Return_Done, Report_Unchanged, Report_Divergence, Report_Unknown,
}

Phase :: enum u8 {Absent, Pending, Conflict, Done}

// What the pinned direct ref shows relative to the recorded request.
Tip :: enum u8 {Unknown, Missing, Is_P, Is_C, Other}

Sink :: struct {
	w:       [W_LEN]u8,
	ref:     [MAX_REF]u8,
	ref_len: int,
	p, c:    Oid,
}

lower_hex :: proc "contextless" (b: u8) -> bool {
	return (b >= '0' && b <= '9') || (b >= 'a' && b <= 'f')
}

// A full lowercase SHA-1 object id. The all-zero id never names an object.
oid_valid :: proc "contextless" (s: string) -> bool {
	if len(s) != OID_LEN {return false}
	zero := true
	for i in 0 ..< len(s) {
		if !lower_hex(s[i]) {return false}
		if s[i] != '0' {zero = false}
	}
	return !zero
}

// `refs/heads/noko-finalize/` then [a-z][a-z0-9-]{0,47}. Nothing else.
ref_valid :: proc "contextless" (s: string) -> bool {
	if len(s) <= len(REF_PREFIX) || len(s) > MAX_REF || s[:len(REF_PREFIX)] != REF_PREFIX {return false}
	tail := s[len(REF_PREFIX):]
	if len(tail) > 48 {return false}
	for i in 0 ..< len(tail) {
		ch := tail[i]
		ok := (ch >= 'a' && ch <= 'z') || (i > 0 && ((ch >= '0' && ch <= '9') || ch == '-'))
		if !ok {return false}
	}
	return true
}

// Exactly `noko-git-v1 W REF P C` with single spaces and no trailing bytes.
// The sink is evidence only. It never chooses a path or grants authority.
sink_parse :: proc "contextless" (text: string) -> (sink: Sink, reason: Reason) {
	if len(text) == 0 || len(text) > MAX_SINK {return {}, .Sink}
	fields: [5]string
	n, start := 0, 0
	for i in 0 ..= len(text) {
		if i == len(text) || text[i] == ' ' {
			if n == 5 || i == start {return {}, .Sink}
			fields[n] = text[start:i]
			n += 1
			start = i + 1
		}
	}
	if n != 5 || fields[0] != SINK_MAGIC || len(fields[1]) != W_LEN {return {}, .Sink}
	for i in 0 ..< W_LEN {
		if !lower_hex(fields[1][i]) {return {}, .Sink}
	}
	if !ref_valid(fields[2]) {return {}, .Namespace}
	if !oid_valid(fields[3]) || !oid_valid(fields[4]) || fields[3] == fields[4] {return {}, .Lineage}
	for i in 0 ..< W_LEN {sink.w[i] = fields[1][i]}
	sink.ref_len = len(fields[2])
	for i in 0 ..< len(fields[2]) {sink.ref[i] = fields[2][i]}
	for i in 0 ..< OID_LEN {
		sink.p[i] = fields[3][i]
		sink.c[i] = fields[4][i]
	}
	return sink, .None
}

// The operator request, copied into bounded values by the host.
Request :: struct {
	w:       [W_LEN]u8,
	ref:     [MAX_REF]u8,
	ref_len: int,
	p, c:    Oid,
}

// Full generation identity. Definition, policy, terminal ticket and attempt,
// revision and chain digest come from the rebuilt head and the receipt.
Generation :: struct {
	run_id, revision:        u64,
	definition, policy, digest: [32]u8,
	ticket:                  [4]u32, // serial, step, wave, item of the decisive ticket
	attempt:                 u64,
}

// Select: the sink, the request and the confirmed generation must agree.
select :: proc "contextless" (sink: Sink, req: Request, expected, observed: Generation, succeeded, uncertain, stopped: bool) -> Reason {
	if !succeeded || uncertain || stopped {return .Missing_Evidence}
	if MUTANT != "drop_generation" && expected != observed {return .Identity}
	if MUTANT != "drop_workspace" && sink.w != req.w {return .Workspace}
	if sink.ref_len != req.ref_len || sink.ref != req.ref || sink.p != req.p || sink.c != req.c {return .Lineage}
	return .None
}

// Lineage observed from the object store. C must have exactly one parent P.
lineage :: proc "contextless" (p_is_commit, c_is_commit: bool, parent_count: int, parent, p: Oid) -> Reason {
	if !p_is_commit || !c_is_commit {return .Lineage}
	if parent_count != 1 || parent != p {return .Lineage}
	return .None
}

Claim :: struct {
	generation:          Generation,
	workspace:           [W_LEN]u8,
	ref:                 [MAX_REF]u8,
	ref_len:             int,
	p, c:                Oid,
	epoch:               u64,
	owner_token, cursor: u64,
	pid:                 i32,
}

// The durable operation record. The first intent is never rewritten.
Record :: struct {
	phase: Phase,
	claim: Claim,
}

request_matches :: proc "contextless" (r: Record, expected: Claim) -> bool {
	a, b := r.claim, expected
	return a.generation == b.generation && a.workspace == b.workspace && a.ref_len == b.ref_len &&
		a.ref == b.ref && a.p == b.p && a.c == b.c
}

// A new owner may adopt only the identical pending lineage with a bounded
// monotone epoch. The new epoch is persisted before a fresh claim is granted.
adopt :: proc "contextless" (r: Record, expected: Claim) -> (next_epoch: u64, reason: Reason) {
	if r.phase != .Pending {return 0, .Conflict}
	if !request_matches(r, expected) {return 0, .Identity}
	if r.claim.epoch >= MAX_EPOCH {return 0, .Exhausted}
	return r.claim.epoch + 1, .None
}

Decision :: struct {
	action: Action,
	reason: Reason,
}

// Recovery table. `present` is whether a durable record exists.
// A single invocation sends the update at most once.
observe :: proc "contextless" (present: bool, phase: Phase, tip: Tip) -> Decision {
	if tip == .Unknown || tip == .Missing {return {.Report_Unknown, .Unknown}}
	if !present {
		if tip == .Is_P {return {.Start_Intent, .None}}
		if MUTANT == "accept_c_without_intent" && tip == .Is_C {return {.Settle_Done, .None}}
		return {.Deny, .No_Intent}
	}
	switch phase {
	case .Absent:
		return {.Deny, .No_Intent}
	case .Pending:
		switch tip {
		case .Is_P:
			return {.Send_Cas, .Unchanged}
		case .Is_C:
			if MUTANT == "retry_at_c" {return {.Send_Cas, .Unchanged}}
			return {.Settle_Done, .None}
		case .Other, .Unknown, .Missing:
			if MUTANT == "observed_for_p" && tip == .Other {return {.Send_Cas, .Unchanged}}
			return {.Record_Conflict, .Divergent}
		}
	case .Done:
		if tip == .Is_C {return {.Return_Done, .Done}}
		return {.Report_Divergence, .Drift}
	case .Conflict:
		return {.Report_Divergence, .Conflict}
	}
	return {.Deny, .Unknown}
}

// Live authority at the publication boundary. Every field is compared with
// an independently observed value. A single false field denies publication.
Guards :: struct {
	owner_valid, cursor_valid, generation_ok, root_ok, host_ok, binding_ok,
	receipt_ok, workspace_ok, ref_direct, claim_exact, revoked, cancelled: bool,
}

publish_allowed :: proc "contextless" (g: Guards) -> Reason {
	if !g.owner_valid || !g.cursor_valid {return .Stale_Owner}
	if !g.generation_ok || !g.root_ok || !g.host_ok || !g.binding_ok || !g.receipt_ok {return .Identity}
	if (MUTANT != "drop_workspace" && !g.workspace_ok) || !g.ref_direct {return .Workspace}
	if MUTANT != "drop_claim" && !g.claim_exact {return .Claim}
	if g.revoked {return .Revoked}
	if g.cancelled {return .Cancelled}
	return .None
}

// Independently observed facts of one derived child. The expected side is what
// the sealed child claims. The observed side is rebuilt from live parent
// evidence, the child journal and the persisted control policy.
Child_Evidence :: struct {
	generation:      Generation,
	lineage:         [32]u8, // digest of the canonical lineage manifest
	parent:          u64,
	parent_revision: u64,
	parent_chain:    [32]u8,
}

// What the child itself demands. repo is the explicit local repository request.
// grant is the exact persisted grant commitment of this child. parent_grant only
// says that the parent held a launch grant. It never authorizes anything.
Child_Approval :: struct {
	repo, grant, parent_grant, policy: bool,
}

// A derived child is eligible only on exact evidence and its own approvals.
derived_eligible :: proc "contextless" (expected, observed: Child_Evidence, approval: Child_Approval) -> Reason {
	e, o := expected.generation, observed.generation
	if MUTANT == "ignore_policy" {o.policy = e.policy}
	if e != o {return .Identity}
	if MUTANT != "ignore_lineage" && (expected.lineage != observed.lineage || expected.parent != observed.parent ||
	   expected.parent_revision != observed.parent_revision || expected.parent_chain != observed.parent_chain) {
		return .Lineage
	}
	granted := approval.grant || (MUTANT == "parent_authority" && approval.parent_grant)
	if !approval.repo || !granted {return .Grant}
	if !approval.policy {return .Unsupported_Policy}
	return .None
}

// The publication boundary of a derived child. Live authority is judged first so
// existing guard reasons stay the same. The repeated evidence check is last.
derived_publish_allowed :: proc "contextless" (expected, observed: Child_Evidence, approval: Child_Approval, g: Guards) -> Reason {
	if denied := publish_allowed(g); denied != .None {return denied}
	if MUTANT == "skip_final_evidence" {return .None}
	return derived_eligible(expected, observed, approval)
}
