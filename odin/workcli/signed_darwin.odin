#+build darwin
package workcli

// The one synchronous signed handover apply for a caller-bound root. It uses
// the same static admission, private no-follow directory walk, store open,
// snapshot and workplan decision as `noko work` and calls store.handover_apply
// once with the original expected version. It never invokes the generic apply
// and never parses CLI output. After a definite success it confirms the commit
// from a fresh snapshot, so a newer writer never leaks into the result.

import store "../workboard/store"
import wb "../workboard"
import wp "../workplan"
import "core:sys/posix"

Signed_Status :: enum u8 {
	Confirmed, // applied and read back at exactly V + 1 and R + 1
	Refused, // nothing was committed, the store was left as it was
	Indeterminate, // the edit may or may not be durable, inspect before granting again
}

// The confirmed fence of one committed edit. Every value is copied.
Signed_Result :: struct {
	version:    u64, // board version, V + 1
	revision:   u64, // task revision, R + 1
	generation: u64,
	attempt:    u64,
	phase:      wb.Phase,
	entry:      wb.Digest,
}

// Apply the one granted edit. The request must already have passed
// signed_check with scope_ok and proof_ok. The store verifies the signature,
// identity and every fence again under its writer lock.
apply_signed :: proc(root: string, sc: Signed_Scope, req: wp.Handover_Req, out: ^Signed_Result) -> Signed_Status {
	if out == nil {return .Refused}
	out^ = {}
	cap := wp.Capability {
		store        = true,
		profile      = .Local,
		target       = .Local,
		write        = true,
		op_grant     = .Named,
		op           = sc.op,
		topic        = sc.topic,
		has_expected = true,
		expected     = sc.version,
	}
	request := wp.Request(req)
	if wp.admit(request, cap) != .None {return .Refused}
	dir, derr := open_dir(root)
	if derr != .None {return .Refused}
	st, owhy := store.open(dir, context.allocator)
	posix.close(posix.FD(dir))
	if owhy != .None {return .Refused}
	defer store.close(st)

	state, swhy := store.snapshot(st, context.allocator)
	if swhy != .None {return .Refused}
	decision := wp.decide(request, cap, wp.facts_of(&state, request))
	d, is_signed := decision.(wp.Signed_Dispatch)
	wb.state_release(&state)
	if !is_signed || d.op != sc.op || d.expected != sc.version {return .Refused}

	res := store.handover_apply(st, d.expected, d.req, d.sig, context.allocator)
	if res.reason == .Indeterminate {return .Indeterminate}
	if res.reason != .None || !res.changed {return .Refused}
	// From here the edit is committed. Anything unconfirmed may hide it.
	if sc.version == max(u64) || sc.revision == max(u64) {return .Indeterminate}
	if res.version != sc.version + 1 || res.task != sc.task || res.revision != sc.revision + 1 {return .Indeterminate}
	entry := wb.entry_id(&d.req, d.sig)
	if entry != sc.entry {return .Indeterminate}
	snap, why := store.snapshot(st, context.allocator)
	if why != .None {return .Indeterminate}
	defer wb.state_release(&snap)
	f, fenced := fence_of(&snap, res.version, res.task, entry)
	i := wb.managed_index(&snap.handover, res.task)
	if !fenced || i < 0 || snap.handover.tasks[i].head != entry {return .Indeterminate}
	out^ = Signed_Result {
		version    = res.version,
		revision   = res.revision,
		generation = f.generation,
		attempt    = f.attempt,
		phase      = f.phase,
		entry      = f.entry,
	}
	return .Confirmed
}
