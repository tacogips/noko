package runhost

import fpl "../flowplan"
import rs "../runstate"
import st "../runstore"

@(private)
summary_allowed :: proc(s: ^Session) -> bool {
	return s.req.summary && s.req.op == .Status && s.is_catalog && s.has_pin &&
		s.req.inputs.n_pairs == 0 && s.req.inputs.n_dependencies == 0
}

// Scan the verified source before admission, which requires actual values.
@(private)
summary_requires_inputs :: proc(s: ^Session, source: []u8) -> (bool, string) {
	if _, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n]); !ok {
		return false, "corrupt_validate"
	}
	parameters: [64]fpl.Parameter_Name
	n, code := fpl.declared_parameters(source, &parameters, s.a)
	if code != .None {return false, admit_code_text(code)}
	for parameter in parameters[:n] {
		if parameter.required {return true, ""}
	}
	return false, ""
}

// A verified definition with parameters can compile to another instance
// when read with defaults. The catalog ID and definition must still match.
@(private)
inputs_differ :: proc(s: ^Session) -> bool {
	c, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok || !admitted_id_is(&s.admitted, c.id) ||
	   s.admitted.revision != s.identity.definition || s.admitted.instance == s.pin {
		return false
	}
	sum, summed := fpl.summary(&s.admitted.handle)
	return summed && sum.parameters > 0
}

@(private)
Summary_Observer :: struct {
	pending:  bool,
	key:      rs.Key,
	revision: u64,
}

@(private)
observe_wait :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	if record == nil {return}
	o := cast(^Summary_Observer)ctx
	#partial switch record.event.op {
	case .Park: o^ = {true, record.event.key, revision}
	case .Answer_True, .Answer_False: o^ = {}
	}
}

@(private)
fill_summary :: proc(s: ^Session, out: ^Report) {
	wait: Summary_Observer
	// lifetime: committed borrows the stack observer for this call.
	header, seen, status := st.committed(s.root_fd, s.identity.run_id, observe = observe_wait, observe_ctx = &wait)
	if status.reason != .None {
		set_store_error(out, status.reason, status.phase)
		return
	}
	if header != s.header || seen.identity != s.identity ||
	   seen.revision != s.summary.revision || seen.digest != s.summary.digest {
		set_store_error(out, .Stale, .Validate)
		return
	}
	v: View
	v.identity, v.revision, v.digest = s.identity, seen.revision, seen.digest
	v.has_snapshot, v.snapshot, v.snapshot_n = true, s.cat_snap, s.cat_snap_n
	v.terminal, v.has_terminal = seen.terminal, seen.terminal.cause != .None
	if v.has_terminal {
		v.used, v.highest_attempt = seen.terminal.used, seen.terminal.highest_attempt
	}
	if wait.pending && !v.has_terminal {
		v.has_pending, v.pending_key, v.pending_revision = true, wait.key, wait.revision
	}
	out.view = v
	out.kind = .View_Report
}
