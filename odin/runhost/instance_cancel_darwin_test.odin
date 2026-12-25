#+build darwin
#+test
package runhost

import fr "../flowrun"
import rs "../runstate"
import st "../runstore"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// pinned_cancel_checked and pinned_terminal over private stores. Every run is a real one of the
// ordinary driver; an interrupted one is committed and has no owner.

@(private = "file")
PIN_RUN :: u64(77)
@(private = "file")
PIN_HOST :: "/h-000000000000004d"
@(private = "file")
PIN_JOURNAL :: "/000000000000004d"

@(private = "file")
Pin_Store :: struct {
	root:               string, // borrows the caller's buffer
	revision, instance: [32]u8,
}

// bar_snapshot with another literal, so another definition.
@(private = "file")
other_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
	out := bar_snapshot(ctx, path, a)
	if out.status != .Ok {return out}
	at := strings.index(string(out.bytes), `"go"`)
	if at < 0 {return {status = .Io}}
	out.bytes[at + 1] = 'n'
	return out
}

@(private = "file")
pin_fixture :: proc(
	t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8, suffix: string, interrupted: bool,
	snapshot: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot = bar_snapshot,
) -> (f: Pin_Store, ok: bool) {
	f.root = fixture_store(t, buf, suffix)
	source := snapshot(nil, "", context.temp_allocator)
	if !testing.expect_value(t, source.status, fr.Snapshot_Status.Ok) {return}
	f.revision, f.instance, ok = pinned_digests(source.bytes, context.temp_allocator)
	if !testing.expect(t, ok) {return}
	// Receipt_Failure_Ctx starts with the Bar_Ctx that bar_write and bar_hit read.
	c := Receipt_Failure_Ctx{root = f.root}
	platform := Platform{
		ctx = &c, write = bar_write, snapshot = snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
		barrier = receipt_failure_barrier if interrupted else bar_hit,
	}
	req, kind := parse_request("run", {"--store", f.root, "--run-id", "77", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return f, false}
	out: Report
	code := execute(req, platform, context.allocator, &out)
	if !interrupted {
		ok = testing.expect(t, code == 0 && out.view.has_terminal && out.view.terminal.cause == .Succeeded)
		return
	}
	receipt := strings.concatenate({f.root, PIN_HOST, "/receipt"}, context.temp_allocator)
	ok = testing.expect(t, c.obstructed && posix.rmdir(strings.clone_to_cstring(receipt, context.temp_allocator)) == .OK)
	return
}

@(private = "file")
pin_quiet :: proc(ctx: rawptr = nil, wait: proc(ctx: rawptr, ms: u64) = fake_wait) -> Platform {
	return {
		ctx = ctx, arm = fake_arm, disarm = fake_disarm, signalled = fake_signalled, wait_ms = wait,
		now_ms = fake_now, boot_uuid = fake_boot,
	}
}

@(private = "file")
pin_cancel :: proc(f: Pin_Store, pin: Plan_Pin, platform: Platform) -> Pinned_Cancel {
	return cancel_request(f.root, PIN_RUN, pin, platform, context.allocator)
}

// The pins that name another plan under the same run id.
@(private = "file")
other_pins :: proc(f: Pin_Store) -> [2]Plan_Pin {
	out := [2]Plan_Pin{{f.revision, f.instance}, {f.revision, f.instance}}
	out[0].revision[0] ~= 1
	out[1].instance[0] ~= 1
	return out
}

@(test)
a_checked_cancel_leaves_another_plan_untouched :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-pin-XXXXXX", true)
	if !ok {return}
	right := Plan_Pin{f.revision, f.instance}

	// No owner: nothing at all is written.
	before := pe_tree(f.root)
	for pin in other_pins(f) {
		testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)
		testing.expect_value(t, pe_tree(f.root), before)
	}

	root_fd, device, inode, reason := walk_root(f.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer close_fd(root_fd)
	host, host_reason := open_named_dir(root_fd, PIN_HOST[1:])
	if !testing.expect_value(t, host_reason, st.Reason.None) {return}
	defer close_fd(host)

	// The same binding, but of a generation that does not bind the instance.
	binding: [BINDING_BYTES]u8
	n, read := read_private_file(host, "binding", binding[:], BINDING_BYTES, device)
	info, decoded := decode_binding_info(binding[:])
	if !testing.expect(t, read == .None && n == BINDING_BYTES && decoded && selected_plan_matches(info, PIN_RUN, right)) {return}
	legacy := info
	legacy.version = .Legacy
	testing.expect(t, !selected_plan_matches(legacy, PIN_RUN, right), "another binding version matched")
	testing.expect(t, !selected_plan_matches(info, PIN_RUN + 1, right), "another run matched")

	// A live owner: a foreign pin places no marker, the selected one does.
	owner: st.Owner
	token, status := st.acquire(&owner, root_fd, device, inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}
	for pin in other_pins(f) {
		testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)
		testing.expect(t, !marker_present(host, device), "a marker for another plan")
	}
	testing.expect_value(t, pin_cancel(f, right, pin_quiet()), Pinned_Cancel.Requested)
	testing.expect(t, marker_present(host, device))
	testing.expect_value(t, st.close(&owner, token).reason, st.Reason.None)

	// No owner: the selected plan is cancelled.
	testing.expect_value(t, pin_cancel(f, right, pin_quiet()), Pinned_Cancel.Settled)
	testing.expect_value(t, pinned_observe(f.root, PIN_RUN, f.revision, f.instance), Pinned_End.Cancelled)
}

@(test)
a_checked_cancel_after_completion_is_settled :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-done-XXXXXX", false)
	if !ok {return}
	before := pe_tree(f.root)
	for pin in other_pins(f) {testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)}
	testing.expect_value(t, pin_cancel(f, {f.revision, f.instance}, pin_quiet()), Pinned_Cancel.Settled)
	testing.expect_value(t, pinned_observe(f.root, PIN_RUN, f.revision, f.instance), Pinned_End.Completed)
	testing.expect_value(t, pe_tree(f.root), before)
}

@(private = "file")
pin_join :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}

@(private = "file")
pin_c :: proc(path: string) -> cstring {return strings.clone_to_cstring(path, context.temp_allocator)}

@(private = "file")
pin_absent :: proc(path: cstring) -> bool {
	info: posix.stat_t
	return posix.lstat(path, &info) != .OK && posix.errno() == .ENOENT
}

@(private = "file")
Pin_Swap :: struct {
	owner:        ^st.Owner, // lifetime: the test's local
	token:        u64,
	moves:        [4][2]cstring, // lifetime: temporary memory of the test
	count:        int,
	done, moved:  bool,
	closed:       bool,
}

// While the canceller waits, the names are moved and then the owner ends.
@(private = "file")
swap_on_wait :: proc(ctx: rawptr, ms: u64) {
	s := (^Pin_Swap)(ctx)
	if s.done {return}
	s.done = true
	s.moved = true
	for move in s.moves[:s.count] {
		s.moved = s.moved && posix.rename(move[0], move[1]) == 0
	}
	s.closed = st.close(s.owner, s.token).reason == .None
}

@(test)
a_checked_cancel_never_creates_the_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-nolock-XXXXXX", true)
	if !ok {return}
	lock := pin_c(pin_join(f.root, "/owner.lock"))
	if !testing.expect_value(t, posix.rename(lock, pin_c(pin_join(f.root, "/owner.aside"))), 0) {return}

	// A foreign pin and the selected one: neither may leave anything behind,
	// neither a lock, a marker, a recovery record nor a receipt.
	pins := [3]Plan_Pin{other_pins(f)[0], other_pins(f)[1], {f.revision, f.instance}}
	before := pe_tree(f.root)
	for pin in pins {
		testing.expect(t, pin_absent(lock), "the lock exists before the cancel")
		testing.expect_value(t, pin_cancel(f, pin, pin_quiet()), Pinned_Cancel.Failed)
		testing.expect(t, pin_absent(lock), "the cancel created the lock")
		testing.expect_value(t, pe_tree(f.root), before)
	}
}

@(test)
a_checked_cancel_retry_never_creates_the_lock :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-cancel-retry-XXXXXX", true)
	if !ok {return}
	lock := pin_c(pin_join(f.root, "/owner.lock"))
	root_fd, device, inode, reason := walk_root(f.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer close_fd(root_fd)
	owner: st.Owner
	token, status := st.acquire(&owner, root_fd, device, inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}
	swap := Pin_Swap{owner = &owner, token = token, count = 1}
	swap.moves[0] = {lock, pin_c(pin_join(f.root, "/owner.aside"))}
	defer if !swap.done {_ = st.close(&owner, token)}

	journal_before := pe_tree(pin_join(f.root, PIN_JOURNAL))
	got := pin_cancel(f, {f.revision, f.instance}, pin_quiet(&swap, swap_on_wait))
	if !testing.expect(t, swap.done && swap.moved && swap.closed, "the handoff was not reached") {return}
	testing.expect_value(t, got, Pinned_Cancel.Failed)
	testing.expect(t, pin_absent(lock), "the retry created the lock")
	testing.expect_value(t, pe_tree(pin_join(f.root, PIN_JOURNAL)), journal_before)
}

@(test)
a_run_swapped_in_during_the_handoff_is_untouched :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf, other_buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-swap-XXXXXX", true)
	if !ok {return}
	replacement, made := pin_fixture(t, &other_buf, "/rh-swapped-XXXXXX", true, other_snapshot)
	if !made {return}
	if !testing.expect(t, replacement.revision != f.revision) {return}
	here, there := pin_join(f.root, PIN_HOST), pin_join(replacement.root, PIN_HOST)
	journal, other_journal := pin_join(f.root, PIN_JOURNAL), pin_join(replacement.root, PIN_JOURNAL)

	root_fd, device, inode, reason := walk_root(f.root)
	if !testing.expect_value(t, reason, st.Reason.None) {return}
	defer close_fd(root_fd)
	owner: st.Owner
	token, status := st.acquire(&owner, root_fd, device, inode)
	if !testing.expect_value(t, status.reason, st.Reason.None) {return}
	// Host and journal move together, so the replacement is coherent and only
	// the pins can refuse it.
	swap := Pin_Swap{owner = &owner, token = token, count = 4}
	swap.moves = {
		{pin_c(here), pin_c(pin_join(f.root, "/h-aside"))},
		{pin_c(there), pin_c(here)},
		{pin_c(journal), pin_c(pin_join(f.root, "/j-aside"))},
		{pin_c(other_journal), pin_c(journal)},
	}
	// Closing twice is harmless: the second close finds a spent token.
	defer if !swap.done {_ = st.close(&owner, token)}

	host_before := pe_tree(there)
	journal_before := pe_tree(other_journal)
	got := pin_cancel(f, {f.revision, f.instance}, pin_quiet(&swap, swap_on_wait))
	if !testing.expect(t, swap.done && swap.moved && swap.closed, "the handoff was not reached") {return}
	testing.expect_value(t, got, Pinned_Cancel.Failed)
	// The marker of the matching busy request stays with the original host.
	testing.expect(t, !pin_absent(pin_c(pin_join(f.root, "/h-aside/cancel"))), "the original host was not marked")
	after_host, _ := strings.replace_all(pe_tree(here), here, there, context.temp_allocator)
	testing.expect_value(t, after_host, host_before)
	after_journal, _ := strings.replace_all(pe_tree(journal), journal, other_journal, context.temp_allocator)
	testing.expect_value(t, after_journal, journal_before)
}

@(private = "file")
Head_Change :: struct {
	path:          cstring, // lifetime: temporary memory of the test
	calls:         int,
	changed:       bool,
}

// Grows the journal while the confirmed walk is still validating it.
@(private = "file")
grow_head :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	h := (^Head_Change)(ctx)
	h.calls += 1
	if h.changed {return}
	fd := posix.open(h.path, {.WRONLY, .APPEND})
	if fd < 0 {return}
	defer posix.close(fd)
	byte := [1]u8{0}
	h.changed = posix.write(fd, raw_data(byte[:]), 1) == 1
}

@(test)
terminal_facts_come_from_one_confirmed_walk :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-terminal-XXXXXX", false)
	if !ok {return}
	receipt, reason := session_read(f.root, PIN_RUN)
	if !testing.expect_value(t, reason, st.Reason.None) {return}

	session_stream_walks = 0
	got := pinned_terminal(f.root, PIN_RUN, f.revision, f.instance)
	testing.expect_value(t, session_stream_walks, 1)
	testing.expect_value(t, got, Pinned_Terminal{.Completed, .Succeeded, receipt.revision, receipt.chain})

	for pin in other_pins(f) {
		testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, pin.revision, pin.instance), Pinned_Terminal{end = .Unconfirmed})
	}

	journal := pin_join(f.root, PIN_JOURNAL)
	// The head moves during validation: nothing read before it is confirmed.
	change := Head_Change{path = pin_c(pin_join(journal, "/journal"))}
	changed := pinned_confirm(f.root, PIN_RUN, {f.revision, f.instance}, grow_head, &change)
	testing.expect(t, change.changed && change.calls > 0, "the walk was not reached")
	testing.expect_value(t, changed, Pinned_Terminal{end = .Unconfirmed})

	// No journal, no walk and no facts.
	if !testing.expect_value(t, posix.rename(pin_c(journal), pin_c(pin_join(f.root, "/aside"))), 0) {return}
	session_stream_walks = 0
	testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, f.revision, f.instance), Pinned_Terminal{end = .Unstarted})
	testing.expect_value(t, session_stream_walks, 0)
}

@(test)
terminal_facts_of_an_interrupted_run_appear_when_it_settles :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	buf: [posix.PATH_MAX + 1]u8
	f, ok := pin_fixture(t, &buf, "/rh-terminal-cut-XXXXXX", true)
	if !ok {return}
	testing.expect_value(t, pinned_terminal(f.root, PIN_RUN, f.revision, f.instance), Pinned_Terminal{end = .Unconfirmed})
	testing.expect_value(t, pin_cancel(f, {f.revision, f.instance}, pin_quiet()), Pinned_Cancel.Settled)
	got := pinned_terminal(f.root, PIN_RUN, f.revision, f.instance)
	testing.expect(t, got.end == .Cancelled && got.cause == .Cancelled && got.revision > 0 && got.chain != {})
}

@(test)
every_terminal_cause_has_one_pinned_end :: proc(t: ^testing.T) {
	for cause in rs.Cause {
		want: Pinned_End
		switch cause {
		case .None: want = .Unconfirmed
		case .Succeeded: want = .Completed
		case .Cancelled: want = .Cancelled
		case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory: want = .Failed
		}
		testing.expect_value(t, pinned_end(cause), want)
	}
}
