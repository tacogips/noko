#+test
#+build darwin
package desktopjobs

import "core:crypto/sha2"
import "core:fmt"
import "core:sys/posix"
import "core:testing"
import app "../appmodel"
import wh "../workerhost"

@(private = "file")
Generation_Fixture :: struct {
	approval: Generation_Approval,
	observed: Generation_Observation,
	challenge: Generation_Challenge,
	stamp: app.Desktop_Stamp,
}

@(private = "file")
generation_fixture :: proc() -> Generation_Fixture {
	f: Generation_Fixture
	a := &f.approval
	a.owner = {{125, 4300}, {0 = 1}, {0 = 2}, u32(posix.geteuid())}
	a.session, a.issued, a.deadline = {0 = 9}, 100, 300
	p := &a.pin
	p.roots = {{1, 10}, {1, 11}, {1, 12}, {1, 13}}
	p.status = {
		result = .Clean, cleanup_ok = true, sidecars_ok = true,
		receipt = {root = p.roots.install, sequence = 1, current = {{0 = 1}, {0 = 2}}, transaction = {0 = 3}},
		current = {file = {1, 14}, contents = {1, 15}, macos = {1, 16}, digest = {0 = 4}},
	}
	for &member, i in p.status.current.members {
		member = {kind = Generation_Member_Kind(i + 1), mode = 0o755}
	}
	for member in ([3]int{1, 5, 7}) {
		p.status.current.members[member].digest = {0 = u8(member)}
		p.status.current.members[member].length = 20
	}
	p.status.current.members[1].mode = 0o644
	p.status.current.members[7].mode = 0o644
	p.app.file = {{1, 17}, {size = 20, mode = 0o100755, uid = a.owner.uid}}
	p.cli.file = {{1, 18}, {size = 20, mode = 0o100755, uid = a.owner.uid}}
	p.app.image.path_len = copy(p.app.image.path[:], "/private/managed/Noko.app/Contents/MacOS/noko-app")
	p.cli.image.path_len = copy(p.cli.image.path[:], "/private/managed/Noko.app/Contents/MacOS/noko")
	p.app.image.dev, p.app.image.ino, p.app.image.sha = 1, 17, {0 = 10}
	p.cli.image.dev, p.cli.image.ino, p.cli.image.sha = 1, 18, {0 = 11}
	p.status.current.members[4].length, p.status.current.members[4].digest = 20, p.app.image.sha
	p.status.current.members[3].length, p.status.current.members[3].digest = 20, p.cli.image.sha
	a.review = {p.status.receipt, p.status.receipt, {0 = 8}}
	f.observed = {
		status = p.status, app = p.app.image, cli = p.cli.image,
		names = {
			opened = p.roots, named = p.roots, tree = p.status.current.file,
			contents = p.status.current.contents, macos = p.status.current.macos,
			app_named = p.app.file, app_held = p.app.file, cli_named = p.cli.file, cli_held = p.cli.file,
			owner = a.owner, lease_contended = true, channel_live = true,
		},
	}
	f.challenge = {
		entry = .Managed, handoff = true, exact_frame = true, frame_session = a.session, reply_session = a.session,
		frame_owner = a.owner, peer = a.owner, frame_child = {126, 4400}, spawned = {126, 4400}, self = {126, 4400},
		frame_issued = a.issued, frame_deadline = a.deadline, now = 110, resolved_app = p.app.image,
		names = f.observed.names,
	}
	f.stamp = {owner = {0 = 1}, root = {1, 19}, profile = {0 = 'p'}, profile_n = 1, selection_generation = 1}
	return f
}

@(private = "file")
generation_expect :: proc(t: ^testing.T, result: Generation_Result,
	decision: Generation_Decision, fault: Generation_Fault = .None) -> bool {
	return testing.expect_value(t, result, Generation_Result{decision, fault})
}

@(private = "file")
generation_to_election :: proc(t: ^testing.T, g: ^Generation_Guard, f: ^Generation_Fixture) -> bool {
	s := f.approval.session
	return generation_expect(t, generation_approve(g, &f.approval, &f.observed), .Approved) &&
	       generation_expect(t, generation_exec(g, s, &f.observed), .Accepted) &&
	       generation_expect(t, generation_challenge(g, s, &f.challenge), .Accepted)
}

@(private = "file")
generation_to_ready :: proc(t: ^testing.T, g: ^Generation_Guard, f: ^Generation_Fixture) -> bool {
	s := f.approval.session
	selected := f.observed.cli
	copy(selected.path[selected.path_len+1:], "app")
	return generation_to_election(t, g, f) &&
	       generation_expect(t, generation_election(g, s, &f.observed, .Elected), .Accepted) &&
	       generation_expect(t, generation_startup_check(g, s, .Sibling, &f.observed), .Accepted) &&
	       generation_expect(t, generation_sibling(g, s, &f.observed, &selected, true), .Accepted)
}

@(private = "file")
generation_to_spawn :: proc(t: ^testing.T, g: ^Generation_Guard, f: ^Generation_Fixture,
	route: Generation_Route, ticket: u64) -> (Generation_Request, bool) {
	request, result := generation_select(g, f.approval.session, route, f.stamp, &f.observed)
	if !generation_expect(t, result, .Accepted) {return {}, false}
	if route == .Catalog {
		if !generation_expect(t, generation_job_check_full(g, request, .Catalog_Before_Reserve,
			&f.observed, f.stamp, 0, 0, false), .Accepted) {return {}, false}
	}
	ok := generation_expect(t, generation_enqueue(g, request, f.stamp, ticket), .Accepted) &&
	      generation_expect(t, generation_job_check_full(g, request, .Before_Slot,
	             &f.observed, f.stamp, 0, 0, false), .Accepted) &&
	      generation_expect(t, generation_job_check_full(g, request, .Before_Spawn,
	             &f.observed, f.stamp, 500, 800, false), .Accepted)
	return request, ok
}

@(test)
generation_instance_frames_use_the_real_channel_and_preserve_start_after_loss :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_ready(t, &g, &f) {return}
	request, ready := generation_to_spawn(t, &g, &f, .Source, 27)
	if !ready {return}
	other, overlap := generation_to_spawn(t, &g, &f, .Catalog, 28)
	if !overlap {return}
	generation_expect(t, generation_enqueue(&g, request, f.stamp, 29), .Refused, .Order)
	fds, opened := wh.desktop_socket_pair()
	if !testing.expect(t, opened) {return}
	from, to := wh.Desktop_Channel{fd = fds[0]}, wh.Desktop_Channel{fd = fds[1]}
	defer testing.expect(t, wh.desktop_channel_close(&from))
	defer testing.expect(t, wh.desktop_channel_close(&to))
	send := Generation_Send_Observation{names = f.observed.names, stamp = f.stamp, now = 501}
	for phase in ([3]wh.Desktop_Phase{.Intent, .Prepared_Ack, .Start_Ack}) {
		if !generation_expect(t, generation_queue(&g, request, phase, &send), .Accepted) {return}
		frame := wh.Desktop_Frame{record = {ticket = 27}, phase = phase}
		if !testing.expect(t, wh.desktop_queue(&from, frame)) {return}
		if !generation_expect(t, generation_flush(&g, request, phase, &send, generation_write_channel, &from), .Accepted) {
			return
		}
		got, state := wh.desktop_receive(&to)
		if !testing.expect(t, state == .Ready && got == frame) {return}
		send.now += 1
	}
	generation_expect(t, generation_lose_owner(&g, f.approval.session), .Fenced, .Channel)
	generation_expect(t, generation_queue(&g, other, .Intent, &send), .Refused, .Channel)
	generation_expect(t, generation_observe_start(&g, request), .Started)
	generation_expect(t, generation_observe_start(&g, request), .Refused, .Order)
	view, found := generation_request_view(&g, request)
	testing.expect(t, found && view.started && view.ticket == 27 && view.next == .Observe_Start)
}

@(test)
generation_rejects_independent_startup_and_first_sibling_observations :: proc(t: ^testing.T) {
	for want in ([7]Generation_Fault{.Handoff, .Nonce, .Clock, .Original_App, .CLI_Path, .Seal, .Original_CLI}) {
		f := generation_fixture()
		g: Generation_Guard
		s := f.approval.session
		if !generation_expect(t, generation_approve(&g, &f.approval, &f.observed), .Approved) ||
		   !generation_expect(t, generation_exec(&g, s, &f.observed), .Accepted) {return}
		switch want {
		case .Handoff: f.challenge.handoff = false
		case .Nonce: f.challenge.reply_session[0] += 1
		case .Clock: f.challenge.now = f.approval.issued - 1
		case .Original_App: f.challenge.names.app_held.id.inode += 1
		case .CLI_Path, .Seal, .Original_CLI:
			// These faults are introduced at the sibling check.
		case .None, .History, .Status, .Current, .Previous, .State, .Receipt, .Run, .Workspace,
		     .Install, .Home, .Caller, .Parent, .Child, .Frame, .Deadline, .Lease, .Channel, .Tree,
		     .Contents, .MacOS, .App_Inode, .App_Bytes, .App_Metadata, .CLI_Inode, .CLI_Bytes,
		     .CLI_Metadata, .Members, .Cleanup, .App_Path, .Stamp, .Job_Time, .Classification,
		     .Sidecar, .Storage, .Icon, .Plist, .Custody, .Fence, .Recovery_Review, .Incumbent,
		     .Recovery_Needed, .Order:
			testing.expect(t, false, "unexpected startup fault fixture")
			return
		}
		res := generation_challenge(&g, s, &f.challenge)
		if want == .Handoff || want == .Nonce || want == .Clock || want == .Original_App {
			generation_expect(t, res, .Refused, want)
			testing.expect_value(t, generation_view(&g).startup, Generation_Startup.Challenge)
			continue
		}
		if !generation_expect(t, res, .Accepted) ||
		   !generation_expect(t, generation_election(&g, s, &f.observed, .Elected), .Accepted) {return}
		selected := f.observed.cli
		if want == .CLI_Path {selected.path[1] = 'x'}
		if want == .Original_CLI {f.observed.names.cli_held.id.inode += 1}
		generation_expect(t, generation_sibling(&g, s, &f.observed, &selected, want != .Seal), .Refused, want)
		testing.expect_value(t, generation_view(&g).startup, Generation_Startup.Sibling)
	}
}

@(test)
generation_app_accepts_only_the_same_authenticated_handoff_and_loose_entry_stays_available :: proc(t: ^testing.T) {
	f := generation_fixture()
	g, denied: Generation_Guard
	a := f.approval
	h := Generation_Handoff{a.pin, a.owner, a.session, a.issued, a.deadline}
	generation_expect(t, generation_entry(.Loose, false), .Accepted)
	generation_expect(t, generation_entry(.Ambiguous, false), .Refused, .Handoff)
	generation_expect(t, generation_entry(.Loose, true), .Refused, .Classification)
	bad := f.observed
	bad.status.receipt.transaction[0] += 1
	generation_expect(t, generation_accept_handoff(&denied, &h, &bad, &f.challenge), .Refused, .Receipt)
	testing.expect_value(t, generation_view(&denied), Generation_View{})
	if !generation_expect(t, generation_accept_handoff(&g, &h, &f.observed, &f.challenge), .Accepted) {return}
	generation_expect(t, generation_accept_handoff(&g, &h, &f.observed, &f.challenge), .Refused, .Custody)
	generation_expect(t, generation_election(&g, a.session, &f.observed, .Elected), .Accepted)
}

@(test)
generation_enqueue_uses_only_the_matching_live_request_and_slot_revalidates :: proc(t: ^testing.T) {
	for lost in ([2]bool{false, true}) {
		f := generation_fixture()
		g: Generation_Guard
		if !generation_to_ready(t, &g, &f) {return}
		s := f.approval.session
		request, selected := generation_select(&g, s, .Catalog, f.stamp, &f.observed)
		if !generation_expect(t, selected, .Accepted) {return}
		generation_expect(t, generation_enqueue(&g, request, f.stamp, 13), .Refused, .Order)
		if !generation_expect(t, generation_job_check_full(&g, request, .Catalog_Before_Reserve,
			&f.observed, f.stamp, 0, 0, false), .Accepted) {return}
		f.observed.names.cli_named.id.inode += 1
		if lost {
			generation_expect(t, generation_lose_owner(&g, s), .Fenced, .Channel)
			generation_expect(t, generation_enqueue(&g, request, f.stamp, 13), .Refused, .Channel)
			view, found := generation_request_view(&g, request)
			testing.expect(t, found && view.ticket == 0 && view.next == .Enqueue)
		} else {
			generation_expect(t, generation_enqueue(&g, request, f.stamp, 13), .Accepted)
			generation_expect(t, generation_job_check_full(&g, request, .Before_Slot,
				&f.observed, f.stamp, 0, 0, false), .Refused, .CLI_Inode)
			view, found := generation_request_view(&g, request)
			testing.expect(t, found && view.ticket == 13 && view.next == .Before_Slot)
		}
	}
}

@(private = "file")
Generation_Write_Script :: struct {result: Generation_Write, calls: int}
@(private = "file")
generation_test_writer :: proc(user: rawptr, phase: wh.Desktop_Phase, ticket: u64) -> Generation_Write {
	script := (^Generation_Write_Script)(user)
	if phase == .Empty || ticket == 0 {return .Failed}
	script.calls += 1
	return script.result
}

@(private = "file")
generation_to_partial_start :: proc(t: ^testing.T, g: ^Generation_Guard, f: ^Generation_Fixture,
	tx: ^Generation_Send_Observation, writes: ^Generation_Write_Script) -> (Generation_Request, bool) {
	request, ready := generation_to_spawn(t, g, f, .Source, 90)
	if !ready {return {}, false}
	tx^ = {names = f.observed.names, stamp = f.stamp, now = 501}
	writes.result = .Complete
	for phase in ([2]wh.Desktop_Phase{.Intent, .Prepared_Ack}) {
		if !generation_expect(t, generation_queue(g, request, phase, tx), .Accepted) ||
		   !generation_expect(t, generation_flush(g, request, phase, tx, generation_test_writer, writes), .Accepted) {
			return {}, false
		}
	}
	if !generation_expect(t, generation_queue(g, request, .Start_Ack, tx), .Accepted) {return {}, false}
	writes.result = .Would_Block
	if !generation_expect(t, generation_flush(g, request, .Start_Ack, tx, generation_test_writer, writes), .Would_Block) {
		return {}, false
	}
	writes.result = .Partial
	ok := generation_expect(t, generation_flush(g, request, .Start_Ack, tx, generation_test_writer, writes), .Partial)
	return request, ok
}

@(test)
generation_wrong_cut_and_phase_preserve_partial_delivery :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_ready(t, &g, &f) {return}
	tx: Generation_Send_Observation
	writes: Generation_Write_Script
	request, partial := generation_to_partial_start(t, &g, &f, &tx, &writes)
	if !partial {return}
	before, found := generation_request_view(&g, request)
	if !testing.expect(t, found && before.partial && before.next == .Flush_Start_Ack) {return}
	calls := writes.calls
	writes.result = .Complete
	generation_expect(t, generation_job_check_full(&g, request, .Flush_Start_Ack,
		&f.observed, f.stamp, tx.now, 800, false), .Indeterminate, .Order)
	for phase in ([6]wh.Desktop_Phase{.Empty, .Prepare, .Reserved, .Admitted, .Finished, .Refused}) {
		generation_expect(t, generation_queue(&g, request, phase, &tx), .Indeterminate, .Order)
		generation_expect(t, generation_flush(&g, request, phase, &tx, generation_test_writer, &writes),
			.Indeterminate, .Order)
	}
	after, retained := generation_request_view(&g, request)
	testing.expect(t, retained && after == before)
	testing.expect_value(t, writes.calls, calls)
	generation_expect(t, generation_flush(&g, request, .Start_Ack, &tx, generation_test_writer, &writes), .Accepted)
	testing.expect_value(t, writes.calls, calls + 1)
}

@(test)
generation_partial_start_does_not_flush_after_loss_or_deadline :: proc(t: ^testing.T) {
	for lost in ([2]bool{false, true}) {
		f := generation_fixture()
		g: Generation_Guard
		if !generation_to_ready(t, &g, &f) {return}
		tx: Generation_Send_Observation
		writes: Generation_Write_Script
		request, partial := generation_to_partial_start(t, &g, &f, &tx, &writes)
		if !partial {return}
		if lost {generation_expect(t, generation_lose_owner(&g, f.approval.session), .Fenced, .Channel)}
		tx.now = 800
		before := writes.calls
		writes.result = .Complete
		generation_expect(t, generation_flush(&g, request, .Start_Ack, &tx, generation_test_writer, &writes),
			.Indeterminate, .Channel if lost else .Job_Time)
		testing.expect_value(t, writes.calls, before)
		generation_expect(t, generation_observe_start(&g, request), .Refused)
		view, found := generation_request_view(&g, request)
		testing.expect(t, found && view.partial && !view.started && view.next == .Flush_Start_Ack)
	}
}

@(private = "file")
generation_fixture_image :: proc(dir: posix.FD, leaf: cstring) -> posix.FD {
	fd := posix.openat(dir, leaf, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o755))
	if fd < 0 {return fd}
	bytes := [4]u8{1, 2, 3, 4}
	if posix.write(fd, raw_data(bytes[:]), uint(len(bytes))) != len(bytes) ||
	   posix.fchmod(fd, transmute(posix.mode_t)u16(0o755)) != .OK {
		_ = posix.close(fd)
		_ = posix.unlinkat(dir, leaf, {})
		return -1
	}
	return fd
}

@(test)
generation_pending_flush_denies_same_bytes_darwin_name_replacement :: proc(t: ^testing.T) {
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil) {return}
	path: [1024]u8
	n := len(fmt.bprintf(path[:len(path)-1], "%s/generation-guard.XXXXXXXX", string(tmp)))
	if !testing.expect(t, n < len(path)-1 && posix.mkdtemp(raw_data(path[:])) != nil) {return}
	dir_path := cstring(raw_data(path[:]))
	defer testing.expect(t, posix.rmdir(dir_path) == .OK)
	dir := posix.open(dir_path, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, dir >= 0) {return}
	defer testing.expect(t, posix.close(dir) == .OK)
	for cli in ([2]bool{false, true}) {
		leaf: cstring = "noko" if cli else "noko-app"
		original := generation_fixture_image(dir, leaf)
		if !testing.expect(t, original >= 0) {return}
		defer testing.expect(t, posix.close(original) == .OK)
		defer testing.expect(t, posix.unlinkat(dir, leaf, {}) == .OK)
		replacement := generation_fixture_image(dir, "replacement")
		if !testing.expect(t, replacement >= 0) {return}
		defer testing.expect(t, posix.close(replacement) == .OK)
		defer {
			status := posix.unlinkat(dir, "replacement", {})
			testing.expect(t, status == .OK || posix.errno() == .ENOENT)
		}
		named, held := generation_named_file(dir, original, leaf)
		if !testing.expect(t, named.id.inode != 0 && named == held) {return}
		f := generation_fixture()
		image := &f.approval.pin.cli if cli else &f.approval.pin.app
		image.file = held
		image.image.dev, image.image.ino = held.id.device, held.id.inode
		bytes := [4]u8{1, 2, 3, 4}
		hash: sha2.Context_256
		sha2.init_256(&hash)
		sha2.update(&hash, bytes[:])
		sha2.final(&hash, image.image.sha[:])
		i := 3 if cli else 4
		f.approval.pin.status.current.members[i].length = u64(len(bytes))
		f.approval.pin.status.current.members[i].digest = image.image.sha
		f.observed.status = f.approval.pin.status
		if cli {
			f.observed.cli = image.image
			f.observed.names.cli_named, f.observed.names.cli_held = named, held
		} else {
			f.observed.app, f.challenge.resolved_app = image.image, image.image
			f.observed.names.app_named, f.observed.names.app_held = named, held
		}
		f.challenge.names = f.observed.names
		g: Generation_Guard
		if !generation_to_ready(t, &g, &f) {return}
		tx: Generation_Send_Observation
		writes: Generation_Write_Script
		request, partial := generation_to_partial_start(t, &g, &f, &tx, &writes)
		if !partial {return}
		if !testing.expect(t, posix.renameat(dir, "replacement", dir, leaf) == .OK) {return}
		named, held = generation_named_file(dir, original, leaf)
		if !testing.expect(t, named.id.inode != 0 && held.id.inode != 0 && named.id != held.id &&
		   named.metadata.size == held.metadata.size) {return}
		if cli {tx.names.cli_named, tx.names.cli_held = named, held}
		else {tx.names.app_named, tx.names.app_held = named, held}
		before := writes.calls
		writes.result = .Complete
		generation_expect(t, generation_flush(&g, request, .Start_Ack, &tx, generation_test_writer, &writes),
			.Indeterminate, .CLI_Inode if cli else .App_Inode)
		testing.expect_value(t, writes.calls, before)
		testing.expect(t, generation_view(&g).fenced)
		pin: Generation_Pin
		testing.expect(t, generation_pin(&g, f.approval.session, &pin) && pin == f.approval.pin)
	}
}

@(test)
generation_keeps_custody_until_join_and_independent_reconciliation :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_ready(t, &g, &f) {return}
	s := f.approval.session
	generation_expect(t, generation_drain(&g, s), .Stopping)
	generation_expect(t, generation_join(&g, s, .Not_Stopped, &f.observed), .Not_Stopped)
	status := &f.observed.status
	review := &f.approval.review
	generation_expect(t, generation_reconcile(&g, status, status, status, review), .Refused, .Custody)
	generation_expect(t, generation_delivery(&g, status, status), .Refused, .Custody)
	generation_expect(t, generation_join(&g, s, .Clean, &f.observed), .Reconcile_Required)
	generation_expect(t, generation_delivery(&g, status, status), .Refused, .Fence)
	generation_expect(t, generation_reconcile(&g, status, status, status, review), .Reconciled)
	view := generation_view(&g)
	testing.expect(t, view.reconciled && view.fenced && view.session == s)
	generation_expect(t, generation_exec(&g, s, &f.observed), .Refused, .Fence)
	fresh := f
	fresh.approval.session[0] += 1
	fresh.approval.owner.parent.birth += 1
	fresh.observed.names.owner = fresh.approval.owner
	fresh.observed.status.receipt.sequence += 2
	fresh.observed.status.receipt.transaction[0] += 1
	generation_expect(t, generation_approve(&g, &fresh.approval, &fresh.observed), .Refused, .State)
	fresh.approval.pin.status = fresh.observed.status
	fresh.approval.review.selected, fresh.approval.review.retained = fresh.observed.status.receipt, fresh.observed.status.receipt
	if !generation_expect(t, generation_approve(&g, &fresh.approval, &fresh.observed), .Approved) {return}
	view = generation_view(&g)
	testing.expect(t, view.fresh && !view.fenced && view.receipt == fresh.observed.status.receipt)
	generation_expect(t, generation_lose_owner(&g, s), .Refused, .Nonce)
}

@(test)
generation_attached_release_requires_actual_incumbent_confirmation :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_election(t, &g, &f) {return}
	s := f.approval.session
	incumbent := Generation_Process{640, 4900}
	generation_expect(t, generation_election(&g, s, &f.observed, .Attached, incumbent), .Attached)
	generation_expect(t, generation_join(&g, s, .Clean, &f.observed), .Reconcile_Required)
	status := &f.observed.status
	generation_expect(t, generation_reconcile(&g, status, status, status, &f.approval.review,
		{{640, 4901}, true}), .Refused, .Incumbent)
	generation_expect(t, generation_reconcile(&g, status, status, status, &f.approval.review,
		{incumbent, true}), .Reconciled)
	for idle in ([2]bool{false, true}) {
		generation_check_owned_incumbent(t, idle)
	}
}

@(private = "file")
generation_incumbent_reap :: proc(t: ^testing.T, pid: posix.pid_t, release: posix.FD) -> bool {
	closed := posix.close(release)
	status: i32
	waited := posix.waitpid(pid, &status, {})
	for waited < 0 && posix.errno() == .EINTR {
		waited = posix.waitpid(pid, &status, {})
	}
	return testing.expect(t, closed == .OK && waited == pid && posix.WIFEXITED(status) &&
		posix.WEXITSTATUS(status) == 0, "the owned incumbent fixture must close and reap cleanly")
}

@(private = "file")
generation_incumbent_reconcile :: proc(g: ^Generation_Guard, f: ^Generation_Fixture, idle: bool,
	review: ^Generation_Review, exit: Generation_Incumbent_Exit = {}, after_drift := false) -> Generation_Result {
	baseline := &f.approval.pin
	if idle {
		before, after := generation_idle_sample(baseline), generation_idle_sample(baseline)
		after.physical.status.cleanup_ok = !after_drift
		return generation_reconcile_idle(g, baseline, &before, baseline, &after, review, exit)
	}
	after := baseline.status
	after.cleanup_ok = !after_drift
	return generation_reconcile(g, &baseline.status, &baseline.status, &after, review, exit)
}

@(private = "file")
generation_incumbent_denied :: proc(t: ^testing.T, g: ^Generation_Guard, f: ^Generation_Fixture,
	idle: bool, fault: Generation_Fault, review: ^Generation_Review, exit: Generation_Incumbent_Exit = {},
	after_drift := false) {
	frozen := generation_view(g)
	result := generation_incumbent_reconcile(g, f, idle, review, exit, after_drift)
	generation_expect(t, result, .Refused, fault)
	testing.expect_value(t, generation_view(g), frozen)
	pin: Generation_Pin
	testing.expect(t, generation_pin(g, f.approval.session, &pin) && pin == f.approval.pin)
}

@(private = "file")
generation_check_owned_incumbent :: proc(t: ^testing.T, idle: bool) {
	ends: [2]posix.FD
	if !testing.expect(t, posix.pipe(&ends) == .OK) {return}
	if posix.fcntl(ends[0], .SETFD, i32(posix.FD_CLOEXEC)) < 0 ||
	   posix.fcntl(ends[1], .SETFD, i32(posix.FD_CLOEXEC)) < 0 {
		for fd in ends {testing.expect(t, posix.close(fd) == .OK)}
		testing.expect(t, false, "could not protect incumbent fixture descriptors")
		return
	}
	uid := posix.geteuid()
	pid := posix.fork()
	if pid == 0 {
		// Only POSIX calls in the forked child. The poll also bounds teardown
		// if the parent or another process unexpectedly retains a writer.
		if posix.close(ends[1]) != .OK || posix.geteuid() != uid {posix._exit(1)}
		ready := posix.pollfd{fd = ends[0], events = {.IN}}
		if posix.poll(&ready, 1, 10_000) != 1 || .HUP not_in ready.revents {posix._exit(2)}
		posix._exit(0 if posix.close(ends[0]) == .OK else 3)
	}
	reader_closed := posix.close(ends[0])
	if !testing.expect(t, pid > 1) {
		testing.expect(t, posix.close(ends[1]) == .OK)
		return
	}
	reaped := false
	defer if !reaped {generation_incumbent_reap(t, pid, ends[1])}
	if !testing.expect(t, reader_closed == .OK) {return}

	// The fixture owns the sample given to the retained-guard API. The
	// synthetic Attached result exercises the guard, without a rendezvous.
	pair := Generation_Process{i32(pid), wh.desktop_birth(i32(pid))}
	live := Generation_Incumbent_Exit{pair, wh.desktop_gone(pair.pid, pair.birth)}
	if !testing.expect(t, pair.birth != 0 && !live.gone) {return}

	f := generation_fixture()
	session, review := f.approval.session, &f.approval.review
	guards: [4]Generation_Guard
	for &g, i in guards {
		if !generation_to_election(t, &g, &f) {return}
		result: Generation_Result
		switch i {
		case 0: result = generation_election(&g, session, &f.observed, .Attached)
		case 1: result = generation_election(&g, session, &f.observed, .Attached, {})
		case 2, 3: result = generation_election(&g, session, &f.observed, .Attached, pair)
		}
		if !generation_expect(t, result, .Attached) {return}
		generation_incumbent_denied(t, &g, &f, idle, .Custody, review)
		generation_incumbent_denied(t, &g, &f, idle, .Custody, review, live)
		if !generation_expect(t, generation_join(&g, session, .Not_Stopped, &f.observed), .Not_Stopped) {return}
		generation_incumbent_denied(t, &g, &f, idle, .Custody, review, live)
		if i == 3 {continue} // Preserve one unresolved join through incumbent exit.
		if !generation_expect(t, generation_join(&g, session, .Clean, &f.observed), .Reconcile_Required) {return}
		generation_incumbent_denied(t, &g, &f, idle, .Incumbent, review)
		generation_incumbent_denied(t, &g, &f, idle, .Incumbent, review, live)
	}
	reaped = true
	if !generation_incumbent_reap(t, pid, ends[1]) {return}
	gone := Generation_Incumbent_Exit{pair, wh.desktop_gone(pair.pid, pair.birth)}
	if !testing.expect(t, gone.gone) {return}
	for &g in guards[:2] {
		// A subsequent genuine exit cannot backfill the missing election pair.
		generation_incumbent_denied(t, &g, &f, idle, .Incumbent, review, gone)
	}
	g := &guards[2]
	wrong_pid, wrong_birth := gone, gone
	wrong_pid.observed.pid = wh.desktop_pid()
	wrong_birth.observed.birth ~= 1
	for exit in ([4]Generation_Incumbent_Exit{{{}, true}, wrong_pid, wrong_birth, gone}) {
		generation_incumbent_denied(t, &guards[3], &f, idle, .Custody, review, exit)
	}
	generation_incumbent_denied(t, g, &f, idle, .Incumbent, review, {{}, true})
	generation_incumbent_denied(t, g, &f, idle, .Incumbent, review, wrong_pid)
	generation_incumbent_denied(t, g, &f, idle, .Incumbent, review, wrong_birth)
	bad_review := review^
	bad_review.retained.transaction[0] ~= 1
	generation_incumbent_denied(t, g, &f, idle, .Recovery_Review, &bad_review, gone)
	generation_incumbent_denied(t, g, &f, idle, .Cleanup, review, gone, true)
	expected := generation_view(g)
	expected.life, expected.reconciled = .Available, true
	generation_expect(t, generation_incumbent_reconcile(g, &f, idle, review, gone), .Reconciled)
	testing.expect_value(t, generation_view(g), expected)
	pin: Generation_Pin
	testing.expect(t, generation_pin(g, session, &pin) && pin == f.approval.pin)
	generation_expect(t, generation_exec(g, session, &f.observed), .Refused, .Fence)
}

@(test)
generation_approval_attributes_rollback_with_equal_current_to_previous :: proc(t: ^testing.T) {
	f := generation_fixture()
	a := &f.approval
	earlier := a.pin.status.receipt
	rollback := earlier
	rollback.previous, rollback.sequence, rollback.transaction = {{0 = 9}, {0 = 10}}, 3, {0 = 11}
	cases := [2]Generation_Receipt{earlier, rollback}
	faults := [6]Generation_Fault{.Previous, .State, .State, .Receipt, .Previous, .State}
	for selected, i in cases {
		surviving := cases[1-i]
		a.pin.status.receipt = selected
		a.review.selected, a.review.retained = selected, selected
		for fault, j in faults {
			o := f.observed
			r := &o.status.receipt
			r^ = selected
			switch j {
			case 0: r^ = surviving
			case 1:
				r^ = surviving
				r.root.inode += 1
			case 2: r.sequence = surviving.sequence
			case 3: r.transaction = surviving.transaction
			case 4: r.previous = surviving.previous
			case 5: r.sequence, r.transaction = surviving.sequence, surviving.transaction
			}
			g: Generation_Guard
			generation_expect(t, generation_approve(&g, a, &o), .Refused, fault)
			testing.expect_value(t, generation_view(&g), Generation_View{})
			if j == 0 {
				testing.expect_value(t, generation_status_difference(&a.pin.status, &o.status), Generation_Fault.State)
			}
		}
	}
}

@(private = "file")
generation_idle_sample :: proc(pin: ^Generation_Pin) -> Generation_Idle {
	return {true, {
		status = pin.status, app = pin.app.image, cli = pin.cli.image,
		names = {
			opened = pin.roots, named = pin.roots, lease_contended = true,
			tree = pin.status.current.file, contents = pin.status.current.contents, macos = pin.status.current.macos,
			app_named = pin.app.file, app_held = pin.app.file, cli_named = pin.cli.file, cli_held = pin.cli.file,
		},
	}}
}

@(test)
generation_idle_reports_independent_inventory_discrepancies :: proc(t: ^testing.T) {
	f := generation_fixture()
	a := f.approval.pin
	b := a
	b.status.receipt.current = {{0 = 12}, {0 = 13}}
	b.status.current.file.inode += 100
	b.status.current.contents.inode += 100
	b.status.current.macos.inode += 100
	b.app.file.id.inode += 100
	b.cli.file.id.inode += 100
	b.app.image.ino, b.cli.image.ino = b.app.file.id.inode, b.cli.file.id.inode
	b.app.image.sha[0] += 100
	b.cli.image.sha[0] += 100
	b.status.current.members[4].digest, b.status.current.members[3].digest = b.app.image.sha, b.cli.image.sha
	b.status.current.digest[0] += 100
	b.status.previous, b.status.receipt.previous = a.status.current, a.status.receipt.current
	b.status.receipt.sequence, b.status.receipt.transaction = 2, {0 = 14}
	rollback := a
	rollback.status.previous, rollback.status.receipt.previous = b.status.current, b.status.receipt.current
	rollback.status.receipt.sequence, rollback.status.receipt.transaction = 3, {0 = 15}
	initial := Generation_Pin{roots = a.roots, status = {
		result = .Clean, sidecars_ok = true, cleanup_ok = true, receipt = {root = a.roots.install},
	}}
	removed := initial
	removed.status.receipt.sequence, removed.status.receipt.transaction = 4, {0 = 16}
	faults := [?]Generation_Fault{
		.Status, .Cleanup, .Current, .Previous, .State, .Receipt, .Run, .Workspace, .Install, .Home,
		.Lease, .Tree, .Contents, .MacOS, .App_Inode, .App_Bytes, .App_Metadata, .CLI_Inode,
		.CLI_Bytes, .CLI_Metadata, .Members, .App_Path, .CLI_Path, .Original_App, .Original_CLI,
		.Sidecar, .Storage, .Icon, .Plist,
	}
	for retained in ([5]Generation_Pin{initial, a, b, rollback, removed}) {
		baseline := retained
		recovered := baseline
		before, after := generation_idle_sample(&baseline), generation_idle_sample(&recovered)
		review := Generation_Review{baseline.status.receipt, baseline.status.receipt, {0 = 1}}
		empty := baseline.status.receipt.current == {}
		g: Generation_Guard
		generation_expect(t, generation_delivery_idle(&g, &baseline, &before), .Accepted)
		generation_expect(t, generation_reconcile_idle(&g, &baseline, &before, &recovered, &after, &review),
			.Refused, .Recovery_Needed)
		for want in faults {
			bad := before
			o := &bad.physical
			expected := want
			#partial switch want {
			case .Status: o.status.result = .Interrupted
			case .Cleanup: o.status.cleanup_ok = false
			case .Current: o.status.receipt.current.digest[0] += 1
			case .Previous:
				o.status.receipt.previous = {{0 = 30}, {0 = 31}}
				if baseline.status.receipt.sequence == 0 {expected = .State}
			case .State: o.status.receipt.sequence += 12
			case .Receipt: o.status.receipt.transaction[0] += 1
			case .Run: o.names.named.run.inode += 1
			case .Workspace: o.names.named.workspace.inode += 1
			case .Install: o.names.named.install.inode += 1
			case .Home: o.names.named.home.inode += 1
			case .Lease: o.names.lease_contended = false
			case .Tree:
				if empty {o.names.tree.inode += 1} else {o.status.current.file.inode += 1}
			case .Contents:
				if empty {o.names.contents.inode += 1} else {o.status.current.contents.inode += 1}
			case .MacOS:
				if empty {o.names.macos.inode += 1} else {o.status.current.macos.inode += 1}
			case .App_Inode: o.names.app_named.id.inode += 1
			case .App_Bytes: o.app.sha[0] += 1
			case .App_Metadata: o.names.app_held.metadata.generation += 1
			case .CLI_Inode: o.names.cli_named.id.inode += 1
			case .CLI_Bytes: o.cli.sha[0] += 1
			case .CLI_Metadata: o.names.cli_held.metadata.generation += 1
			case .Members: o.status.current.members[3].digest[0] += 1
			case .App_Path:
				o.app.path = {}
				o.app.path_len = copy(o.app.path[:], "/unexpected/app")
			case .CLI_Path:
				o.cli.path = {}
				o.cli.path_len = copy(o.cli.path[:], "/unexpected/cli")
			case .Original_App: o.names.app_held.id.inode += 1
			case .Original_CLI: o.names.cli_held.id.inode += 1
			case .Sidecar: o.status.sidecars_ok = false
			case .Storage: o.status.current.members[5].digest[0] += 1
			case .Icon: o.status.current.members[7].digest[0] += 1
			case .Plist: o.status.current.members[1].digest[0] += 1
			}
			generation_expect(t, generation_delivery_idle(&g, &baseline, &bad), .Refused, expected)
			// A later sample with the same discrepancy is still dirty.
			dirty_after := bad
			after_fault := expected
			if o.status.receipt != review.retained {after_fault = .Recovery_Review}
			generation_expect(t, generation_reconcile_idle(&g, &baseline, &bad, &recovered, &dirty_after, &review),
				.Refused, after_fault)
			generation_expect(t, generation_reconcile_idle(&g, &baseline, &bad, &recovered, &after, &review),
				.Reconciled, expected)
			testing.expect_value(t, generation_view(&g), Generation_View{})
		}
	}
}

@(test)
generation_idle_requires_complete_samples_and_trusted_receipts :: proc(t: ^testing.T) {
	f := generation_fixture()
	baseline := &f.approval.pin
	recovered := baseline^
	before, after := generation_idle_sample(baseline), generation_idle_sample(&recovered)
	before.physical.names.opened.run.inode += 1
	review := &f.approval.review
	g: Generation_Guard
	generation_expect(t, generation_delivery_idle(nil, baseline, &before), .Refused, .Status)
	generation_expect(t, generation_delivery_idle(&g, nil, &before), .Refused, .Status)
	generation_expect(t, generation_delivery_idle(&g, baseline, nil), .Refused, .Status)
	incomplete := before
	incomplete.complete = false
	generation_expect(t, generation_reconcile_idle(&g, baseline, &incomplete, &recovered, &after, review), .Refused, .Status)
	unavailable := before
	unavailable.physical.status.result = .Unavailable
	generation_expect(t, generation_reconcile_idle(&g, baseline, &unavailable, &recovered, &after, review), .Refused, .Status)
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, nil, review), .Refused, .Status)
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, nil, &after, review), .Refused, .Status)
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, &after, nil), .Refused, .Status)
	stale := review^
	stale.retained.sequence += 1
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, &after, &stale),
		.Refused, .Recovery_Review)
	stale.selected = stale.retained
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, &after, &stale),
		.Refused, .Recovery_Review)
	stale = review^
	stale.review = {}
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, &after, &stale),
		.Refused, .Recovery_Review)
	for i in 0..<6 {
		bad := baseline^
		switch i {
		case 0: bad.roots.home = bad.roots.run
		case 1: bad.roots.install.inode += 1
		case 2: bad.roots.workspace.device = 0
		case 3: bad.status.sidecars_ok = false
		case 4: bad.app.image.path_len = 0
		case 5: bad.status.current.members[4].digest[0] += 1
		}
		generation_expect(t, generation_delivery_idle(&g, &bad, &before), .Refused, .Status)
		generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &bad, &after, review), .Refused, .Status)
	}
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, &after, review),
		.Reconciled, .Run)
}

@(test)
generation_idle_recovery_preserves_frozen_request_until_fresh_approval :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_ready(t, &g, &f) {return}
	s := f.approval.session
	tx: Generation_Send_Observation
	writes: Generation_Write_Script
	request, partial := generation_to_partial_start(t, &g, &f, &tx, &writes)
	if !partial {return}
	frozen_request, found := generation_request_view(&g, request)
	if !testing.expect(t, found && frozen_request.partial) {return}
	generation_expect(t, generation_delivery_idle(&g, nil, nil), .Refused, .Custody)
	generation_expect(t, generation_lose_owner(&g, s), .Fenced, .Channel)
	generation_expect(t, generation_reconcile_idle(&g, nil, nil, nil, nil, nil), .Refused, .Custody)
	generation_expect(t, generation_join(&g, s, .Abnormal, &f.observed), .Reconcile_Required)
	generation_expect(t, generation_delivery_idle(&g, nil, nil), .Refused, .Fence)
	frozen := generation_view(&g)
	baseline := f.approval.pin
	recovered := baseline
	before, after := generation_idle_sample(&baseline), generation_idle_sample(&recovered)
	generation_expect(t, generation_reconcile_idle(&g, &baseline, &before, &recovered, &after, &f.approval.review),
		.Reconciled)
	expected := frozen
	expected.life, expected.reconciled = .Available, true
	testing.expect_value(t, generation_view(&g), expected)
	pin: Generation_Pin
	testing.expect(t, generation_pin(&g, s, &pin) && pin == f.approval.pin)
	current_request, still_found := generation_request_view(&g, request)
	testing.expect(t, still_found)
	testing.expect_value(t, current_request, frozen_request)
	generation_expect(t, generation_delivery_idle(&g, &baseline, &after), .Accepted)
	generation_expect(t, generation_preflight(&g, s, &f.observed), .Refused, .Channel)
	calls := writes.calls
	writes.result = .Complete
	generation_expect(t, generation_flush(&g, request, .Start_Ack, &tx, generation_test_writer, &writes),
		.Indeterminate, .Channel)
	testing.expect_value(t, writes.calls, calls)
	f.approval.session[0] += 1
	f.approval.owner.parent.birth += 1
	f.observed.names.owner = f.approval.owner
	if !generation_expect(t, generation_approve(&g, &f.approval, &f.observed), .Approved) {return}
	testing.expect(t, generation_view(&g).fresh)
	_, old_request := generation_request_view(&g, request)
	testing.expect(t, !old_request)
}

@(test)
generation_idle_recovery_requires_exact_incumbent_exit :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_election(t, &g, &f) {return}
	s := f.approval.session
	incumbent := Generation_Process{640, 4900}
	generation_expect(t, generation_election(&g, s, &f.observed, .Attached, incumbent), .Attached)
	generation_expect(t, generation_join(&g, s, .Clean, &f.observed), .Reconcile_Required)
	generation_expect(t, generation_reconcile_idle(&g, nil, nil, nil, nil, nil), .Refused, .Incumbent)
	generation_expect(t, generation_reconcile_idle(&g, nil, nil, nil, nil, nil, {{640, 4901}, true}), .Refused, .Incumbent)
	baseline := &f.approval.pin
	recovered := baseline^
	before, after := generation_idle_sample(baseline), generation_idle_sample(&recovered)
	exit := Generation_Incumbent_Exit{incumbent, true}
	generation_expect(t, generation_reconcile_idle(&g, baseline, &before, &recovered, &after, &f.approval.review, exit),
		.Reconciled)
	testing.expect(t, generation_view(&g).attached)
}

@(test)
generation_idle_clean_join_uses_retained_removal_instead_of_launch_pin :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_ready(t, &g, &f) {return}
	s := f.approval.session
	generation_expect(t, generation_drain(&g, s), .Stopping)
	generation_expect(t, generation_join(&g, s, .Clean, &f.observed), .Joined)
	removed := Generation_Pin{roots = f.approval.pin.roots, status = {
		result = .Clean, sidecars_ok = true, cleanup_ok = true,
		receipt = {root = f.approval.pin.roots.install, sequence = 4, transaction = {0 = 16}},
	}}
	recovered := removed
	before, after := generation_idle_sample(&removed), generation_idle_sample(&recovered)
	generation_expect(t, generation_delivery_idle(&g, &removed, &before), .Accepted)
	residue := before
	residue.physical.status.current.digest = {0 = 1}
	generation_expect(t, generation_delivery_idle(&g, &removed, &residue), .Refused, .Current)
	residue = before
	residue.physical.status.previous.digest = {0 = 1}
	generation_expect(t, generation_delivery_idle(&g, &removed, &residue), .Refused, .Previous)
	before.physical.names.cli_held.id = f.approval.pin.cli.file.id
	review := Generation_Review{removed.status.receipt, removed.status.receipt, {0 = 1}}
	frozen := generation_view(&g)
	generation_expect(t, generation_reconcile(&g, &removed.status, &before.physical.status,
		&after.physical.status, &review), .Refused, .Recovery_Needed)
	generation_expect(t, generation_reconcile_idle(&g, &removed, &before, &recovered, &after, &review),
		.Reconciled, .Original_CLI)
	testing.expect_value(t, generation_view(&g), frozen)
	testing.expect(t, !frozen.reconciled)
	pin: Generation_Pin
	testing.expect(t, generation_pin(&g, s, &pin) && pin == f.approval.pin)
}

@(test)
generation_full_checks_keep_independent_receipt_tree_and_cleanup_evidence :: proc(t: ^testing.T) {
	faults := [12]Generation_Fault{
		.Status, .Current, .Previous, .State, .Receipt, .Workspace,
		.Tree, .Storage, .Icon, .Plist, .Sidecar, .Cleanup,
	}
	for want in faults {
		f := generation_fixture()
		g: Generation_Guard
		if !generation_expect(t, generation_approve(&g, &f.approval, &f.observed), .Approved) {return}
		o := &f.observed
		switch want {
		case .Status: o.status.result = .Interrupted
		case .Current: o.status.receipt.current.digest[0] += 1
		case .Previous: o.status.receipt.previous = {{0 = 2}, {0 = 7}}
		case .State: o.status.receipt.sequence += 2
		case .Receipt: o.status.receipt.transaction[0] += 1
		case .Workspace: o.names.named.workspace.inode += 1
		case .Tree: o.status.current.file.inode += 1
		case .Storage: o.status.current.members[5].digest[0] += 1
		case .Icon: o.status.current.members[7].length += 1
		case .Plist: o.status.current.members[1].mode = 0o666
		case .Sidecar: o.status.sidecars_ok = false
		case .Cleanup: o.status.cleanup_ok = false
		case .None, .History, .Run, .Install, .Home, .Caller, .Parent, .Child, .Frame, .Nonce,
		     .Deadline, .Clock, .Lease, .Channel, .Contents, .MacOS, .App_Inode, .App_Bytes,
		     .App_Metadata, .CLI_Inode, .CLI_Bytes, .CLI_Metadata, .Members, .App_Path, .CLI_Path,
		     .Seal, .Original_App, .Stamp, .Job_Time, .Original_CLI, .Classification, .Handoff,
		     .Custody, .Fence, .Recovery_Review, .Incumbent, .Recovery_Needed, .Order:
			testing.expect(t, false, "unexpected full-check fault fixture")
			return
		}
		generation_expect(t, generation_exec(&g, f.approval.session, o), .Refused, want)
		view := generation_view(&g)
		testing.expect(t, view.fenced && view.startup == .Exec && view.receipt == f.approval.pin.status.receipt)
	}
}

@(test)
generation_catalog_observes_admitted_after_intent_and_job_stop_stays_local :: proc(t: ^testing.T) {
	f := generation_fixture()
	g: Generation_Guard
	if !generation_to_ready(t, &g, &f) {return}
	cancelled, first := generation_to_spawn(t, &g, &f, .Source, 71)
	if !first {return}
	tx := Generation_Send_Observation{names = f.observed.names, stamp = f.stamp, now = 501, stopping = true}
	generation_expect(t, generation_queue(&g, cancelled, .Intent, &tx), .Refused)
	if !testing.expect(t, generation_forget(&g, cancelled)) {return}
	request, next := generation_to_spawn(t, &g, &f, .Catalog, 72)
	if !next {return}
	tx.stopping = false
	writes := Generation_Write_Script{result = .Complete}
	admitted := wh.Desktop_Frame{
		phase = .Admitted, record = {ticket = 72, binding = {mode = u8(app.Desktop_Mode.Catalog_Run)}},
	}
	generation_expect(t, generation_observe_start(&g, request, &admitted), .Refused)
	if !generation_expect(t, generation_queue(&g, request, .Intent, &tx), .Accepted) ||
	   !generation_expect(t, generation_flush(&g, request, .Intent, &tx, generation_test_writer, &writes), .Accepted) {
		return
	}
	generation_expect(t, generation_observe_start(&g, request, &admitted), .Started)
	testing.expect(t, generation_view(&g).life == .Held)
}
