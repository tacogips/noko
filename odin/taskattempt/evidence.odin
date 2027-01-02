package taskattempt

MAX_DELIVERABLE_BYTES :: 8192

// The operator's expectation or the host's observation of one deliverable.
Item :: struct {
	id:     Text,
	length: u64,
	digest: Digest,
}

Items :: struct {
	n:  u8,
	at: [MAX_LIST]Item,
}

Step :: struct {
	id:        Text,
	execution: Text,
	completed: bool,
	verified:  bool, // the host recomputed the output digest
}

// What one reported terminal snapshot says.
Evidence :: struct {
	session:      Text,
	has_parent:   bool,
	workflow:     Text,
	completed:    bool,
	started_ms:   u64,
	ended_ms:     u64,
	prior:        List,
	step_count:   u8,
	steps:        [MAX_LIST]Step,
	observed:     Items,
	granted:      Items,
	snapshot_ok:  bool, // the snapshot digest equals the granted one
}

// Exact coverage of the sealed requirements by the confirmed terminal record.
evidence_ok :: proc(r: ^Record, e: ^Evidence) -> bool {
	src := &r.source
	if !e.snapshot_ok || e.session != r.session || e.has_parent || e.workflow != src.workflow {return false}
	if !e.completed || e.started_ms < r.authorized_ms || e.ended_ms < e.started_ms {return false}
	if e.prior != src.prior {return false}
	if int(e.step_count) != int(src.required.n) {return false}
	for i in 0 ..< int(e.step_count) {
		step := e.steps[i]
		if !step.completed || !step.verified || !list_has(&src.required, step.id) {return false}
		if list_has(&src.prior, step.execution) {return false}
		for j in 0 ..< i {
			if e.steps[j].id == step.id || e.steps[j].execution == step.execution {return false}
		}
	}
	if int(e.observed.n) != int(src.deliverables.n) || e.observed.n != e.granted.n {return false}
	for i in 0 ..< int(e.observed.n) {
		got, want := e.observed.at[i], e.granted.at[i]
		if got.id != want.id || got.length != want.length || !digest_equal(got.digest, want.digest) {return false}
		if !list_has(&src.deliverables, got.id) {return false}
		for j in 0 ..< i {
			if e.observed.at[j].id == got.id {return false}
		}
	}
	return true
}

// A source that can ever be claimed. Board facts are checked by the caller.
source_valid :: proc(s: ^Source) -> bool {
	if s.topic.n == 0 || s.handover.n == 0 || s.source_attempt.n == 0 || s.source_session.n == 0 {return false}
	if s.workflow.n == 0 || s.resume_step.n == 0 {return false}
	// First: it bounds every length that the checks below slice by.
	buf: [SOURCE_WIRE_MAX]u8
	digest, bounded := source_digest_checked(s^, buf[:])
	if !bounded {return false}
	if text_of(&s.outcome) != "reconciled" || s.open_claim || s.live_lease || s.superseded != s.fence {return false}
	if !list_unique(&s.required) || !list_unique(&s.deliverables) || !list_unique(&s.prior) {return false}
	if s.required.n == 0 || !list_has(&s.required, s.resume_step) {return false}
	return digest_equal(s.digest, digest)
}
