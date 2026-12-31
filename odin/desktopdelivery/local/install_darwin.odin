#+build darwin
package local

import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import dd ".."
import "../../renameexcl"

// The composition supplies the pure delivery policy, native inspectors and the
// trusted launcher's lease. Every callback is synchronous. user borrows the
// launcher context for the lifetime of Root. The source callback transfers one
// CLOEXEC descriptor on success, for the inspected staged Noko.app itself.
Install_Adapter :: struct {
	user: rawptr,
	caller, run: dd.ID,
	decide: proc(dd.Request, dd.Snapshot, dd.Grant) -> (dd.Step, dd.Decision),
	inspect: proc(^Root, dd.Slot, dd.Bundle_Pin, mem.Allocator) -> (dd.Bundle, dd.Outcome),
	source: proc(^Workspace, dd.Bundle_Pin, mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error),
	acquire: proc(rawptr, dd.Root_ID) -> dd.Error,
	release: proc(rawptr) -> dd.Error,
	// Consume must validate the fresh launcher channel and reject repeated
	// nonces across invocations. It is called under both exclusive leases.
	consume: proc(rawptr, dd.Grant) -> dd.Error,
	profile_compatible: proc(rawptr, dd.Bundle_Pin, dd.Bundle_Pin) -> bool,
	cancelled: proc(rawptr) -> bool,
}

// Call from trusted launcher composition after opening the pinned owners.
installer_bind :: proc(root: ^Root, adapter: Install_Adapter) -> dd.Error {
	if root == nil || !root.directory.held || root.installer.decide != nil do return .Invalid
	if adapter.caller == {} || adapter.run == {} || adapter.decide == nil ||
	   adapter.inspect == nil || adapter.source == nil || adapter.acquire == nil ||
	   adapter.release == nil || adapter.consume == nil || adapter.profile_compatible == nil ||
	   adapter.cancelled == nil {
		return .Authority
	}
	root.installer = adapter
	return .None
}

foreign import install_libc "system:c"
@(default_calling_convention = "c")
foreign install_libc {
	@(private, link_name = "renameatx_np")
	install_rename :: proc(f: i32, source: cstring, t: i32, destination: cstring, flags: u32) -> i32 ---
	@(private, link_name = "__error")
	install_errno :: proc() -> ^i32 ---
	@(private, link_name = "clock_gettime_nsec_np")
	install_clock :: proc(clock: i32) -> u64 ---
	@(private, link_name = "flistxattr")
	install_xattrs :: proc(fd: i32, buffer: rawptr, size: uint, flags: i32) -> int ---
}

@(private)
Install_Run :: struct {
	root: ^Root,
	workspace: ^Workspace,
	fd, control: posix.FD,
	record: Install_Record,
	record_id: dd.Root_ID,
	snapshot: dd.Snapshot,
	attempted: bool,
	uncertain: bit_set[dd.Slot],
	cleanup_error: dd.Error,
	transaction_hint: dd.ID,
}

@(private)
install_fail :: proc(run: ^Install_Run, err: dd.Error, decision := dd.Decision.Recovery_Required) -> dd.Outcome {
	out := dd.Outcome{decision = decision, primary = err, state = run.record.state,
		publication = .Unchanged, transaction = run.record.journal.transaction, cleanup = run.cleanup_error}
	if out.transaction == {} do out.transaction = run.record.preparing.transaction
	if out.transaction == {} && run.attempted do out.transaction = run.transaction_hint
	for slot in dd.Slot {
		if run.snapshot.slots[slot] != {} do out.remaining += {slot}
	}
	if run.record.preparing != {} && run.record.preparing.candidate != {} do out.remaining += {.Candidate}
	if run.attempted do out.remaining += run.uncertain
	if run.attempted || run.record.journal != {} || run.record.preparing != {} ||
	   decision == .Recovery_Required {
		out.publication = .Recovery_Required
	}
	return out
}

@(private)
install_error :: proc(d: dd.Decision) -> dd.Error {
	switch d {
	case .Invalid, .Malformed: return .Invalid
	case .Mismatch: return .Pin
	case .Stale: return .Stale
	case .Busy: return .Busy
	case .Unauthorized: return .Authority
	case .Recovery_Required: return .Recovery_Required
	case .Allow: return .None
	}
	return .Invalid
}

@(private)
install_roots :: proc(run: ^Install_Run) -> bool {
	_, r, re := root_descriptor(run.root)
	_, w, we := workspace_descriptor(run.workspace)
	if re != .None || we != .None || r == w do return false
	a, b := &run.root.directory, &run.workspace.directory
	return a.length + len("/.delivery-retired-previous/") + INSTALL_LONGEST_MEMBER < PATH_CAP &&
		disjoint(string(a.path[:a.length]), string(b.path[:b.length]))
}

// The command can include this bounded text in its I/O-free help path.
INSTALL_HELP :: `  status
  install --bundle PIN --expect STATE [--apply DIGEST]
  rollback --previous PIN --expect STATE [--apply DIGEST]
  uninstall --expect STATE [--apply DIGEST]
  recover --transaction ID --expect STATE [--apply DIGEST]

Preview changes without --apply. Applying requires a fresh trusted launcher grant.
Use status to obtain the current STATE. Uninstall preserves the isolated profile.
`

// Preview borrows both owners. A zero review is required, and no grant is
// consumed. The plan is returned by value for rendering by the command.
install_preview :: proc(root: ^Root, workspace: ^Workspace, request: dd.Request) -> (dd.Step, dd.Outcome) {
	if request.review != {} do return {}, {decision = .Malformed, primary = .Invalid, publication = .Unchanged}
	return install_run(root, workspace, request, nil)
}

apply :: proc(root: ^Root, workspace: ^Workspace, request: dd.Request, grant: ^dd.Grant) -> dd.Outcome {
	_, out := install_run(root, workspace, request, grant)
	return out
}

@(private)
install_run :: proc(root: ^Root, workspace: ^Workspace, request: dd.Request, grant: ^dd.Grant) -> (dd.Step, dd.Outcome) {
	run := Install_Run{root = root, workspace = workspace, fd = -1, control = -1}
	if request.verb != .Install && request.verb != .Rollback && request.verb != .Uninstall &&
	   request.verb != .Recover && request.verb != .Status {
		return {}, install_fail(&run, .Invalid, .Malformed)
	}
	if (request.review == {}) != (grant == nil) || (request.verb == .Status && grant != nil) {
		return {}, install_fail(&run, .Authority, .Unauthorized)
	}
	if root == nil || root.installer.decide == nil || !install_roots(&run) {
		return {}, install_fail(&run, .Authority, .Unauthorized)
	}
	run.record.state.root = root.directory.id
	// An independent description gives flock contention even when two owners
	// originated from the same launcher descriptor.
	run.fd = posix.openat(root.directory.fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if run.fd < 0 do return {}, install_fail(&run, .IO, .Busy)
	step: dd.Step
	out: dd.Outcome
	s: posix.stat_t
	if posix.fstat(run.fd, &s) != .OK || identity(s) != root.directory.id {
		out = install_fail(&run, .Identity)
	} else if delivery_flock(i32(run.fd), 2 | 4) != 0 {
		why := posix.errno()
		if why == .EAGAIN || why == .EWOULDBLOCK {
			out = install_fail(&run, .Busy, .Busy)
		} else {
			out = install_fail(&run, .IO)
		}
	} else {
		adapter := &root.installer
		err := adapter.acquire(adapter.user, root.directory.id)
		if err == .None {
			step, out = install_locked(&run, request, grant)
			if run.control >= 0 && posix.close(run.control) != .OK do out.cleanup = .IO
			released := adapter.release(adapter.user)
			if released != .None && out.cleanup == .None do out.cleanup = released
		} else {
			out = install_fail(&run, err, .Busy)
		}
	}
	if posix.close(run.fd) != .OK && out.cleanup == .None do out.cleanup = .IO
	if out.cleanup != .None do out.publication = .Recovery_Required
	return step, out
}

@(private)
install_locked :: proc(run: ^Install_Run, request: dd.Request, grant: ^dd.Grant) -> (dd.Step, dd.Outcome) {
	if !install_roots(run) do return {}, install_fail(run, .Identity)
	err := load_install_record(run)
	if err != .None do return {}, install_fail(run, err)
	adapter := &run.root.installer
	authority := dd.Grant{}
	if grant != nil do authority = grant^
	consumed := false
	owned_transaction: dd.ID
	// Every iteration either observes a durable change or returns. The bound
	// covers all members of three trees plus publication and inverse moves.
	for _ in 0..<64 {
		if adapter.cancelled(adapter.user) do return {}, install_fail(run, .Cancelled, .Unauthorized)
		if !install_roots(run) || !install_record_current(run) do return {}, install_fail(run, .Identity)
		err = observe_install(run, request.verb == .Recover)
		if err != .None do return {}, install_fail(run, err)
		run.uncertain = {}
		run.snapshot.caller = adapter.caller
		run.snapshot.run = adapter.run
		run.snapshot.custody = true
		run.snapshot.now = install_clock(4) // CLOCK_MONOTONIC_RAW, nanoseconds.
		if run.snapshot.now == 0 do return {}, install_fail(run, .IO)
		if request.verb == .Install && run.record.state.current != {} && run.record.journal == {} {
			run.snapshot.profile_compatible = adapter.profile_compatible(adapter.user, run.record.state.current, request.bundle)
		}
		if request.verb == .Recover && request.review != {} &&
		   run.record.recovered_transaction == request.transaction && run.record.recovered_review == request.review &&
		   run.record.state == request.expect && run.record.journal == {} && run.record.preparing == {} {
			out := install_fail(run, .None, .Allow)
			out.publication = .Unchanged
			out.transaction = request.transaction
			if request.transaction == run.record.receipt_transaction do out.publication = .Committed
			return {change = {effect = .Complete}, transaction = request.transaction}, out
		}
		step, decision := adapter.decide(request, run.snapshot, authority)
		if decision != .Allow {
			return step, install_fail(run, install_error(decision), decision)
		}
		#partial switch step.change.effect {
		case .Preview:
			if grant != nil || step.review == {} || step.preview_count < 1 ||
			   step.preview_count > len(step.preview) {
				return {}, install_fail(run, .Invalid)
			}
			out := install_fail(run, .None, .Allow)
			return step, out
		case .Complete:
			if run.record.journal != {} || run.record.preparing != {} {
				return step, install_fail(run, .Recovery_Required)
			}
			if grant != nil && !consumed && (step.transaction != run.record.receipt_transaction ||
			   run.record.receipt_review != request.review || request.expect.sequence == max(u64) ||
			   run.record.state.sequence != request.expect.sequence + 1) {
				return step, install_fail(run, .Stale, .Stale)
			}
			if grant != nil && (step.transaction == {} || step.transaction != run.record.receipt_transaction) {
				// A successful inverse recovery has no new commit receipt.
				if request.verb != .Recover || !consumed || step.transaction != owned_transaction {
					return step, install_fail(run, .Recovery_Required)
				}
			}
			out := install_fail(run, .None, .Allow)
			out.transaction = step.transaction
			if step.transaction != {} && step.transaction == run.record.receipt_transaction {
				out.publication = .Committed
			} else {
				out.publication = .Unchanged
			}
			return step, out
		case .Invalid:
			return {}, install_fail(run, .Invalid)
		case:
		}
		if !consumed {
			if request.verb != .Recover && (run.record.journal != {} || run.record.preparing != {}) {
				return step, install_fail(run, .Recovery_Required)
			}
			if request.expect != run.record.state do return step, install_fail(run, .Stale, .Stale)
			now := install_clock(4)
			if grant == nil || !authority.verified || authority.nonce == {} || authority.review != request.review ||
			   authority.root != run.record.state.root || authority.caller != adapter.caller ||
			   authority.run != adapter.run || authority.verb != request.verb ||
			   authority.sequence != request.expect.sequence || authority.source != request.expect.current ||
			   authority.desired != request.bundle || (now == 0 || authority.deadline <= now) ||
			   step.transaction == {} || (authority.transaction != {} && authority.transaction != step.transaction) ||
			   (request.verb == .Recover && authority.transaction != request.transaction) {
				return step, install_fail(run, .Authority, .Unauthorized)
			}
			err = adapter.consume(adapter.user, authority)
			if err != .None do return step, install_fail(run, err, .Unauthorized)
			consumed = true
			owned_transaction = step.transaction
			run.transaction_hint = step.transaction
		}
		if step.transaction != owned_transaction do return step, install_fail(run, .Identity)
		if step.change.source != .None do run.uncertain += {step.change.source}
		if step.change.destination != .None do run.uncertain += {step.change.destination}
		if step.change.effect == .Copy_Candidate do run.uncertain += {.Candidate}
		err = enact_install(run, request, step)
		if err != .None do return step, install_fail(run, err)
	}
	return {}, install_fail(run, .Recovery_Required)
}

@(private)
enact_install :: proc(run: ^Install_Run, request: dd.Request, step: dd.Step) -> dd.Error {
	change := step.change
	if !install_roots(run) || !install_record_current(run) do return .Identity
	switch change.effect {
	case .Copy_Candidate: return copy_candidate(run, request, step.transaction)
	case .Write_Intent:
		if run.record.journal != {} do return .Recovery_Required
		next := run.record
		if request.verb == .Install {
			j := run.record.preparing
			if j.transaction != step.transaction || j.candidate == {} ||
			   j.candidate != run.snapshot.slots[.Candidate] {
				return .Identity
			}
			next.journal = j
			next.preparing = {}
		} else {
			if request.verb != .Rollback && request.verb != .Uninstall do return .Authority
			next.journal = make_intent(run, request, step.transaction)
		}
		return save_next(run, next)
	case .Move_Exclusive, .Swap:
		if run.record.journal.transaction != step.transaction do return .Recovery_Required
		return move_installed(run, change)
	case .Publish_Receipt:
		if run.record.journal.transaction != step.transaction || run.record.state.sequence == max(u64) ||
		   step.next_state.root != run.record.state.root ||
		   step.next_state.sequence != run.record.state.sequence + 1 ||
		   step.next_state.current != run.snapshot.slots[.Current].pin ||
		   step.next_state.previous != run.snapshot.slots[.Previous].pin {
			return .Identity
		}
		next := run.record
		next.state = step.next_state
		next.receipt_transaction = step.transaction
		next.receipt_review = run.record.journal.review
		next.recovered_transaction = {}
		next.recovered_review = {}
		next.current = run.snapshot.slots[.Current]
		next.previous = run.snapshot.slots[.Previous]
		return save_next(run, next)
	case .Start_Cleanup, .Remove_Tree:
		return cleanup_installed(run, step)
	case .Clear_Intent:
		if run.snapshot.slots[.Current] != run.record.current ||
		   run.snapshot.slots[.Previous] != run.record.previous ||
		   run.snapshot.slots[.Candidate] != {} || run.snapshot.slots[.Retired_Current] != {} ||
		   run.snapshot.slots[.Retired_Previous] != {} || run.record.removing != 0 {
			return .Identity
		}
		next := run.record
		if active_intent(&run.record).transaction != step.transaction do return .Identity
		next.journal = {}
		next.preparing = {}
		if request.verb == .Recover {
			next.recovered_transaction = request.transaction
			next.recovered_review = request.review
		}
		for &inv in next.inventory {
			if inv.tree != next.current && inv.tree != next.previous do inv = {}
		}
		return save_next(run, next)
	case .Invalid, .Preview, .Complete: return .Invalid
	}
	return .Invalid
}

@(private)
make_intent :: proc(run: ^Install_Run, request: dd.Request, transaction: dd.ID) -> dd.Journal {
	return {
		transaction = transaction, verb = request.verb, before = run.record.state,
		old_current = run.record.current, old_previous = run.record.previous,
		review = request.review, profile_compatible = run.snapshot.profile_compatible,
	}
}

@(private)
move_installed :: proc(run: ^Install_Run, change: dd.Change) -> dd.Error {
	if change.source == .None || change.destination == .None || change.source == change.destination ||
	   change.before_source == {} || run.snapshot.slots[change.source] != change.before_source ||
	   run.snapshot.slots[change.destination] != change.before_destination ||
	   change.source in run.snapshot.partial_cleanup || change.destination in run.snapshot.partial_cleanup {
		return .Identity
	}
	src, dst := slot_leaf(change.source), slot_leaf(change.destination)
	if !slot_matches(run, change.source, change.before_source) ||
	   !slot_matches(run, change.destination, change.before_destination) {
		return .Identity
	}
	if change.effect == .Swap {
		if change.before_destination == {} do return .Identity
		run.attempted = true
		if install_rename(i32(run.fd), src, i32(run.fd), dst, 2) != 0 {
			why := posix.errno()
			return .Unsupported if why == .ENOTSUP || why == .ENOSYS else .IO
		}
	} else {
		if change.before_destination != {} do return .Identity
		run.attempted = true
		if !renameexcl.rename(run.fd, src, run.fd, dst) do return .IO
	}
	if !install_sync(run.fd) do return .IO
	if !slot_matches(run, change.source, change.before_destination) ||
	   !slot_matches(run, change.destination, change.before_source) {
		return .Identity
	}
	return .None
}

@(private)
inspect_installed :: proc(run: ^Install_Run, slot: dd.Slot, inv: ^Install_Inventory) -> dd.Error {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	b, result := run.root.installer.inspect(run.root, slot, inv.tree.pin, virtual.arena_allocator(&arena))
	if result.cleanup != .None {
		run.cleanup_error = result.cleanup
		if result.primary == .None do return result.cleanup
	}
	if result.primary != .None do return result.primary
	if result.decision != .Allow || !bundle_matches_inventory(&b, inv) do return .Pin
	if !slot_matches(run, slot, inv.tree) do return .Identity
	return .None
}
