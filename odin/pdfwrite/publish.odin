package pdfwrite

// The publication decision of one write command (design section 9). The shell
// reports each effect to `pub_step` and acts only on the returned state: it
// renames only when `may_commit`, and removes the stage only when the phase is
// Failed and `stage_exists`. publish.qnt is replayed against this procedure.

Pub_Phase :: enum u8 {
	Start,
	Staging,
	Sealed,
	Committed,
	Reported,
	Failed,
}

Pub_Op :: enum u8 {
	Init,
	Begin, // parts: how many outputs, ok: the stage was created
	Part, // ok: one output was written, checked, synced and closed
	Seal, // ok: the stage directory was synced (or nothing needed it)
	Commit, // ok: the exclusive rename succeeded
	Confirm, // ok: the parent directory was synced
	Report, // ok: the result line was written
	Clean, // ok: every name this command created was removed
}

Pub_Err :: enum u8 {
	None,
	Empty,
	Too_Many,
	Part_Failed,
	Short_Batch,
	Seal_Failed,
	Collision,
	Unconfirmed,
	Report_Failed,
	Order,
}

Pub_State :: struct {
	phase:        Pub_Phase,
	err:          Pub_Err,
	want, staged: u32,
	stage_exists: bool,
	may_commit:   bool,
	committed:    bool,
}

Pub_Input :: struct {
	op:    Pub_Op,
	parts: u32,
	ok:    bool,
}

pub_init :: proc "contextless" () -> Pub_State {
	return Pub_State{phase = .Start}
}

@(private)
pub_fail :: proc "contextless" (s: Pub_State, e: Pub_Err) -> Pub_State {
	r := s
	r.phase = .Failed
	r.err = e
	r.may_commit = false
	return r
}

pub_step :: proc "contextless" (s: Pub_State, i: Pub_Input) -> Pub_State {
	r := s
	if i.op == .Clean {
		if !s.stage_exists {
			return r
		}
		if s.phase == .Failed {
			if i.ok {
				r.stage_exists = false
			}
			return r
		}
	}
	switch s.phase {
	case .Failed, .Reported:
		// Ended: only the first error is kept.
		if r.err == .None {
			r.err = .Order
		}
		r.may_commit = false
		return r
	case .Start:
		if i.op != .Begin {
			return pub_fail(s, .Order)
		}
		switch {
		case !i.ok:
			return pub_fail(s, .Part_Failed)
		case i.parts == 0:
			return pub_fail(s, .Empty)
		case i.parts > MAX_PARTS:
			return pub_fail(s, .Too_Many)
		}
		r.phase = .Staging
		r.want = i.parts
		r.stage_exists = true
	case .Staging:
		#partial switch i.op {
		case .Part:
			if !i.ok {
				return pub_fail(s, .Part_Failed)
			}
			if s.staged >= s.want {
				return pub_fail(s, .Order)
			}
			r.staged += 1
		case .Seal:
			if !i.ok {
				return pub_fail(s, .Seal_Failed)
			}
			if s.staged != s.want && PDF_WRITE_MUTANT != 1 {
				return pub_fail(s, .Short_Batch)
			}
			r.phase = .Sealed
			r.may_commit = true
		case:
			return pub_fail(s, .Order)
		}
	case .Sealed:
		if i.op != .Commit {
			return pub_fail(s, .Order)
		}
		if !i.ok && PDF_WRITE_MUTANT != 2 {
			return pub_fail(s, .Collision)
		}
		r.phase = .Committed
		r.committed = true
		r.stage_exists = false
		r.may_commit = false
	case .Committed:
		// A commit is never undone.
		#partial switch i.op {
		case .Confirm:
			if !i.ok {
				r.err = .Unconfirmed
			}
		case .Report:
			r.phase = .Reported
			if !i.ok && r.err == .None {
				r.err = .Report_Failed
			}
		case:
			if r.err == .None {
				r.err = .Order
			}
		}
	}
	return r
}
