package pdfinspect

// The publication decision. Extraction drives one `Pub_State` through
// `pub_step` with facts it observed, and acts only on the returned state:
// the rename is allowed exactly when `may_rename` is set, and a commit is
// recorded exactly when a permitted rename succeeded. The Quint model in
// publish.qnt is replayed against this procedure.
//
// PDF_INSPECT_MUTANT is a build-time seed for the negative controls of
// verify:pdf-inspection. It is 0 in every shipped build.
//   1 admits a charge that overflows the counter
//   2 skips the content comparison
//   3 treats a refused exclusive rename as a commit

PDF_INSPECT_MUTANT :: #config(PDF_INSPECT_MUTANT, 0)

Pub_Phase :: enum u8 {
	Start,
	Admitted,
	Granted,
	Staged,
	Verified,
	Committed,
	Failed,
	Reported,
}

Pub_Op :: enum u8 {
	Init,
	Admit, // used, files, bytes
	Grant, // ok: the root is valid, private and the destination is absent
	Stage, // files: how many files were created
	Verify, // files: how many were checked, ok: every byte matched
	Rename, // ok: the exclusive rename succeeded
	Report, // ok: the result line was written
}

Pub_Err :: enum u8 {
	None,
	Empty,
	Budget,
	Grant_Denied,
	Missing_File,
	Byte_Mismatch,
	Collision,
	Report_Failed,
	Order,
}

Pub_State :: struct {
	phase:      Pub_Phase,
	err:        Pub_Err,
	remaining:  u64,
	files:      u64,
	staged:     u64,
	verified:   u64,
	may_rename: bool,
	committed:  bool,
}

Pub_Input :: struct {
	op:    Pub_Op,
	used:  u64,
	files: u64,
	bytes: u64,
	ok:    bool,
}

pub_init :: proc "contextless" () -> Pub_State {
	return Pub_State{phase = .Start, remaining = MAX_PUBLISHED}
}

@(private)
pub_fail :: proc "contextless" (s: Pub_State, e: Pub_Err) -> Pub_State {
	r := s
	r.phase = .Failed
	r.err = e
	r.may_rename = false
	return r
}

@(private)
fits :: proc "contextless" (used, bytes, cap: u64) -> bool {
	when PDF_INSPECT_MUTANT == 1 {
		return used <= cap && used + bytes <= cap // wraps
	} else {
		return admit(used, bytes, cap)
	}
}

// Total and pure. A step in the wrong phase fails with Order. A committed
// batch stays committed whatever happens after.
pub_step :: proc "contextless" (s: Pub_State, in_: Pub_Input) -> Pub_State {
	if s.phase == .Failed || s.phase == .Reported {
		return pub_fail_keep(s, .Order)
	}
	switch in_.op {
	case .Init:
		return pub_fail(s, .Order)
	case .Admit:
		if s.phase != .Start {
			return pub_fail(s, .Order)
		}
		if in_.files == 0 {
			return pub_fail(s, .Empty)
		}
		if in_.files > MAX_FILES || !fits(in_.used, in_.bytes, MAX_PUBLISHED) {
			return pub_fail(s, .Budget)
		}
		r := s
		r.phase = .Admitted
		r.files = in_.files
		r.remaining = MAX_PUBLISHED - in_.used - in_.bytes
		return r
	case .Grant:
		if s.phase != .Admitted {
			return pub_fail(s, .Order)
		}
		if !in_.ok {
			return pub_fail(s, .Grant_Denied)
		}
		r := s
		r.phase = .Granted
		return r
	case .Stage:
		if s.phase != .Granted {
			return pub_fail(s, .Order)
		}
		if in_.files != s.files {
			return pub_fail(s, .Missing_File)
		}
		r := s
		r.phase = .Staged
		r.staged = in_.files
		return r
	case .Verify:
		if s.phase != .Staged {
			return pub_fail(s, .Order)
		}
		if in_.files != s.files {
			return pub_fail(s, .Missing_File)
		}
		when PDF_INSPECT_MUTANT != 2 {
			if !in_.ok {
				return pub_fail(s, .Byte_Mismatch)
			}
		}
		r := s
		r.phase = .Verified
		r.verified = in_.files
		r.may_rename = true
		return r
	case .Rename:
		if s.phase != .Verified || !s.may_rename {
			return pub_fail(s, .Order)
		}
		when PDF_INSPECT_MUTANT == 3 {
			r := s
			r.phase = .Committed
			r.committed = true
			r.may_rename = false
			return r
		} else {
			if !in_.ok {
				return pub_fail(s, .Collision)
			}
			r := s
			r.phase = .Committed
			r.committed = true
			r.may_rename = false
			return r
		}
	case .Report:
		if s.phase != .Committed {
			return pub_fail(s, .Order)
		}
		r := s
		r.phase = .Reported
		if !in_.ok {
			r.err = .Report_Failed
		}
		return r
	}
	return pub_fail(s, .Order)
}

// A step after the end changes nothing but the recorded error.
@(private)
pub_fail_keep :: proc "contextless" (s: Pub_State, e: Pub_Err) -> Pub_State {
	r := s
	if r.err == .None {
		r.err = e
	}
	return r
}
