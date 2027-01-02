#+build darwin
package deliverylocal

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
	// Optional synchronous observer of exclusively created empty nodes.
	// The descriptor is borrowed and is revalidated after the observer returns.
	created: proc(rawptr, Install_Creation, posix.FD),
	// Optional synchronous veto of a locally valid sample, under both leases.
	clock_veto: proc(rawptr, Install_Clock_Cut, dd.Grant, u64) -> bool,
}

Install_Creation :: enum { Control, Pending, Candidate, Member }
Install_Clock_Cut :: enum { Invalid, Snapshot, Grant, First_Enactment }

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
}

@(private)
Install_Run :: struct {
	root: ^Root,
	workspace: ^Workspace,
	fd, control: posix.FD,
	record: Install_Record,
	record_node: Install_Node,
	record_hash: dd.Digest,
	snapshot: dd.Snapshot,
	clock_floor: u64,
	slot_nodes: [dd.Slot]Inventory_Nodes,
	attempted: bool,
	uncertain: bit_set[dd.Slot],
	cleanup_error: dd.Error,
	transaction_hint, active_transaction: dd.ID,
	recovery_start: dd.Recovery_Start,
}

@(private)
install_fail :: proc(run: ^Install_Run, err: dd.Error, decision := dd.Decision.Recovery_Required) -> dd.Outcome {
	out := dd.Outcome{decision = decision, primary = err, state = run.record.state,
		publication = .Unchanged, transaction = run.record.journal.transaction, cleanup = run.cleanup_error}
	if out.transaction == {} && run.attempted do out.transaction = run.transaction_hint
	for slot in dd.Slot {
		if run.snapshot.slots[slot] != {} do out.remaining += {slot}
	}
	if run.attempted do out.remaining += run.uncertain
	if run.attempted || run.record.journal != {} ||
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
			released := adapter.release(adapter.user)
			if released != .None && out.cleanup == .None do out.cleanup = released
			if out.primary == .None && out.cleanup == .None && out.decision == .Allow &&
			   !install_snapshot_current(&run) {
				step, out = {}, install_fail(&run, .Identity)
			}
			if run.control >= 0 && posix.close(run.control) != .OK && out.cleanup == .None do out.cleanup = .IO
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
		if adapter.cancelled(adapter.user) {
			if !install_roots(run) || !install_record_current(run) do return {}, install_fail(run, .Identity)
			err = observe_install(run, true, false)
			if err != .None do return {}, install_fail(run, err)
			return {}, install_fail(run, .Cancelled, .Unauthorized)
		}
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
		if !install_snapshot_current(run) do return {}, install_fail(run, .Identity)
		if request.verb == .Status {
			if run.record.journal != {} do return {}, install_fail(run, .Recovery_Required)
			out := install_fail(run, .None, .Allow)
			out.transaction = run.record.receipt_transaction
			if out.transaction != {} do out.publication = .Committed
			return {change = {effect = .Complete}, transaction = out.transaction}, out
		}
		step, decision := adapter.decide(request, run.snapshot, authority)
		if !install_snapshot_current(run) do return step, install_fail(run, .Identity)
		if decision != .Allow {
			return step, install_fail(run, install_error(decision), decision)
		}
		if consumed {
			if run.snapshot.now < run.clock_floor do return step, install_fail(run, .Authority, .Unauthorized)
			run.clock_floor = run.snapshot.now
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
			if run.record.journal != {} do return step, install_fail(run, .Recovery_Required)
			if grant != nil && !consumed {
				if err = admit_install_grant(run, request, authority, step.transaction); err != .None {
					return step, install_clock_failure(run, err)
				}
				if request.verb == .Recover {
					if run.snapshot.resolution.transaction != step.transaction do return step, install_fail(run, .Stale, .Stale)
				} else if step.transaction != run.record.receipt_transaction ||
				          run.record.receipt_review != request.review || request.expect.sequence == max(u64) ||
				          run.record.state.sequence != request.expect.sequence + 1 {
					return step, install_fail(run, .Stale, .Stale)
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
		first := !consumed
		if first {
			if request.verb != .Recover && run.record.journal != {} {
				return step, install_fail(run, .Recovery_Required)
			}
			if request.expect != run.record.state do return step, install_fail(run, .Stale, .Stale)
			if grant == nil do return step, install_fail(run, .Authority, .Unauthorized)
			if err = admit_install_grant(run, request, authority, step.transaction); err != .None {
				return step, install_clock_failure(run, err)
			}
			err = adapter.consume(adapter.user, authority)
			if err != .None do return step, install_fail(run, err, .Unauthorized)
			consumed = true
			run.attempted = true
			owned_transaction = step.transaction
			run.transaction_hint = step.transaction
			if request.verb == .Recover {
				run.recovery_start = {
					transaction = step.transaction, slots = run.snapshot.slots,
					cleanup_started = run.snapshot.journal.cleanup_started,
					partial_cleanup = run.snapshot.partial_cleanup,
					incomplete_candidate = run.snapshot.incomplete_candidate,
				}
			}
		}
		if step.transaction != owned_transaction do return step, install_fail(run, .Identity)
		if first && !accept_grant_clock(run, .First_Enactment, authority, install_clock(4)) {
			return step, install_fail(run, .Authority, .Unauthorized)
		}
		if step.change.source != .None do run.uncertain += {step.change.source}
		if step.change.destination != .None do run.uncertain += {step.change.destination}
		if step.change.effect == .Copy_Candidate do run.uncertain += {.Candidate}
		err = enact_install(run, request, step)
		if err != .None do return step, install_fail(run, err)
	}
	return {}, install_fail(run, .Recovery_Required)
}

@(private)
install_clock_failure :: proc(run: ^Install_Run, err: dd.Error) -> dd.Outcome {
	if err == .Authority do return install_fail(run, err, .Unauthorized)
	return install_fail(run, err)
}

@(private)
install_clock_live :: proc(now, prior, deadline: u64) -> bool {
	return now != 0 && now >= prior && now < deadline
}

@(private)
accept_grant_clock :: proc(run: ^Install_Run, cut: Install_Clock_Cut, grant: dd.Grant, now: u64) -> bool {
	if cut != .Snapshot && cut != .Grant && cut != .First_Enactment do return false
	if !install_clock_live(now, run.clock_floor, grant.deadline) do return false
	adapter := &run.root.installer
	if adapter.clock_veto != nil && !adapter.clock_veto(adapter.user, cut, grant, now) do return false
	run.clock_floor = now
	return true
}

@(private)
admit_install_grant :: proc(run: ^Install_Run, request: dd.Request, grant: dd.Grant, transaction: dd.ID) -> dd.Error {
	adapter := &run.root.installer
	if !accept_grant_clock(run, .Snapshot, grant, run.snapshot.now) do return .Authority
	if adapter.clock_veto != nil && !install_snapshot_current(run) do return .Identity
	now := install_clock(4)
	if !install_grant_matches(run, request, grant, transaction) ||
	   !accept_grant_clock(run, .Grant, grant, now) {
		return .Authority
	}
	if adapter.clock_veto != nil && !install_snapshot_current(run) do return .Identity
	return .None
}

@(private)
install_grant_matches :: proc(run: ^Install_Run, request: dd.Request, grant: dd.Grant, transaction: dd.ID) -> bool {
	adapter := &run.root.installer
	desired := request.expect.current if request.verb == .Recover else request.bundle
	return grant.verified && grant.nonce != {} && grant.review == request.review &&
		grant.root == run.record.state.root && grant.caller == adapter.caller &&
		grant.run == adapter.run && grant.verb == request.verb &&
		grant.sequence == request.expect.sequence && grant.source == request.expect.current &&
		grant.desired == desired &&
		transaction != {} && grant.transaction == transaction &&
		(request.verb != .Recover || transaction == request.transaction)
}

@(private)
enact_install :: proc(run: ^Install_Run, request: dd.Request, step: dd.Step) -> dd.Error {
	change := step.change
	if !install_snapshot_current(run) do return .Identity
	switch change.effect {
	case .Copy_Candidate:
		if change.source != .None || change.destination != .Candidate ||
		   change.before_source != run.record.journal.candidate || change.before_destination != {} {
			return .Identity
		}
		return copy_candidate(run, request, step.transaction)
	case .Write_Intent:
		if run.record.journal != {} do return .Recovery_Required
		intent := step.intent
		candidate: dd.Tree
		if request.verb == .Install do candidate.pin = request.bundle
		if intent.transaction != step.transaction || intent.verb != request.verb ||
		   intent.before != run.record.state || intent.review != request.review ||
		   intent.prior_transaction != run.record.receipt_transaction ||
		   intent.prior_review != run.record.receipt_review ||
		   intent.old_current != run.record.current || intent.old_previous != run.record.previous ||
		   intent.cleanup_started != {} ||
		   intent.candidate != candidate {
			return .Identity
		}
		next := run.record
		next.journal = intent
		err := save_next(run, next)
		if err == .None do run.active_transaction = step.transaction
		return err
	case .Move_Exclusive, .Swap:
		if run.record.journal.transaction != step.transaction do return .Recovery_Required
		return move_installed(run, change)
	case .Publish_Receipt:
		if run.record.journal.transaction != step.transaction || run.record.state.sequence == max(u64) ||
		   step.next_state.root != run.record.state.root ||
		   step.next_state.sequence != run.record.state.sequence + 1 ||
		   step.next_state.current != run.snapshot.slots[.Current].pin ||
		   step.next_state.previous != run.snapshot.slots[.Previous].pin ||
		   step.next_current != run.snapshot.slots[.Current].id ||
		   step.next_previous != run.snapshot.slots[.Previous].id {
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
		if run.record.journal.transaction != step.transaction do return .Identity
		next.journal = {}
		if request.verb == .Recover {
			resolution := step.resolution
			if resolution.transaction != request.transaction || resolution.review != request.review ||
			   resolution.sequence != run.record.state.sequence ||
			   resolution.committed != (resolution.transaction == run.record.receipt_transaction) {
				return .Identity
			}
			next.recovered_transaction = resolution.transaction
			next.recovered_review = resolution.review
		}
		for &inv in next.inventory {
			if inv.tree != next.current && inv.tree != next.previous do inv = {}
		}
		err := save_next(run, next)
		if err == .None {
			run.active_transaction = {}
			run.recovery_start = {}
		}
		return err
	case .Invalid, .Preview, .Complete: return .Invalid
	}
	return .Invalid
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
	source, destination: Inventory_Nodes
	if !pin_move_tree(run, change.source, change.before_source, &source) ||
	   !pin_move_tree(run, change.destination, change.before_destination, &destination) {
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
	at_source, at_destination: Inventory_Nodes
	if !pin_move_tree(run, change.source, change.before_destination, &at_source) ||
	   !pin_move_tree(run, change.destination, change.before_source, &at_destination) ||
	   !moved_tree_matches(destination, at_source) || !moved_tree_matches(source, at_destination) {
		return .Identity
	}
	return .None
}

@(private)
pin_move_tree :: proc(run: ^Install_Run, slot: dd.Slot, tree: dd.Tree, pins: ^Inventory_Nodes) -> bool {
	if tree == {} do return install_missing(run.fd, slot_leaf(slot))
	inv := inventory_by_id(&run.record, tree.id)
	return inv != nil && inv.tree == tree && verify_inventory(run, slot, inv, pins) == .None
}

@(private)
moved_tree_matches :: proc(before, after: Inventory_Nodes) -> bool {
	if !renamed_node_matches(before[0], after[0]) do return false
	for i in 1..<len(before) {
		if !same_node(before[i], after[i]) do return false
	}
	return true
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
	if !install_roots(run) || !install_record_current(run) || !slot_snapshot_current(run, slot) do return .Identity
	if result.primary != .None do return result.primary
	if result.decision != .Allow || !bundle_matches_inventory(&b, inv) do return .Pin
	return .None
}
