#+test
#+build darwin
package documentcli

// The stderr guard with every descriptor call scripted. No real descriptor is touched.

import "base:runtime"
import "core:c"
import "core:testing"
import anydoc "../anydoc"
import local "../anydoc/local"

@(private = "file")
NULL_FD :: c.int(9)

@(private = "file")
Guard_Fake :: struct {
	stderr_closed:    bool,
	null_fd:          c.int, // what opening /dev/null returns, NULL_FD when 0
	probe_err:        c.int,
	save_err:         c.int,
	open_err:         c.int,
	move_err:         c.int,
	redirect_err:     c.int,
	restore_err:      c.int,
	null_close_err:   c.int,
	saved_close_err:  c.int,
	open:             [32]bool, // descriptors the guard holds
	next, saved:      c.int,
	probes:           int,
	redirects:        int,
	double_closes:    int,
	conversions:      int,
}

@(private = "file")
fake_calls :: proc(s: ^Guard_Fake) -> Guard_Calls {
	probe :: proc(user: rawptr, fd: c.int) -> c.int {
		s := (^Guard_Fake)(user)
		s.probes += 1
		return EBADF if s.stderr_closed else s.probe_err
	}
	dup_above :: proc(user: rawptr, fd: c.int) -> (c.int, c.int) {
		s := (^Guard_Fake)(user)
		saving := fd == STDERR_FD
		err := s.save_err if saving else s.move_err
		if err != 0 {return -1, err}
		dupfd := s.next
		s.next += 1
		s.open[dupfd] = true
		if saving {s.saved = dupfd}
		return dupfd, 0
	}
	open_null :: proc(user: rawptr) -> (c.int, c.int) {
		s := (^Guard_Fake)(user)
		if s.open_err != 0 {return -1, s.open_err}
		fd := s.null_fd if s.null_fd != 0 else NULL_FD
		s.open[fd] = true
		return fd, 0
	}
	redirect :: proc(user: rawptr, from, to: c.int) -> c.int {
		s := (^Guard_Fake)(user)
		s.redirects += 1
		return s.restore_err if from == s.saved else s.redirect_err
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		s := (^Guard_Fake)(user)
		if !s.open[fd] {s.double_closes += 1}
		s.open[fd] = false
		return s.saved_close_err if fd == s.saved else s.null_close_err
	}
	return Guard_Calls{user = s, probe = probe, dup_above = dup_above, open_null = open_null, redirect = redirect, close = close}
}

@(private = "file")
count_conversion :: proc(req: ^anydoc.Request, grant: ^local.Grant, probe: ^local.Probe, allocator: runtime.Allocator) -> (anydoc.Batch, anydoc.Reject) {
	(^Guard_Fake)(probe.ctx).conversions += 1
	return {}, .None
}

@(test)
the_converter_runs_only_under_a_certain_guard :: proc(t: ^testing.T) {
	Case :: struct {
		fake:        Guard_Fake,
		conversions: int,
		redirects:   int,
		failure:     Run_Failure,
	}
	EIO :: c.int(5)
	for &cs, k in ([]Case {
		{{}, 1, 2, .None},
		{{stderr_closed = true}, 1, 0, .None},
		// /dev/null landed on a closed standard descriptor.
		{{null_fd = 1}, 1, 2, .None},
		{{probe_err = EIO}, 0, 0, .Diagnostics},
		{{probe_err = EINTR}, 0, 0, .Diagnostics},
		{{save_err = EIO}, 0, 0, .Diagnostics},
		{{save_err = EINTR}, 0, 0, .Diagnostics},
		{{open_err = EIO}, 0, 0, .Diagnostics},
		{{null_fd = 1, move_err = EIO}, 0, 0, .Diagnostics},
		{{null_fd = 1, null_close_err = EIO}, 0, 0, .Diagnostics},
		{{redirect_err = EIO}, 0, 1, .Diagnostics},
		{{redirect_err = EINTR}, 0, EINTR_RETRIES + 1, .Diagnostics},
		// The redirect worked but /dev/null did not close: put back and refuse.
		{{null_close_err = EIO}, 0, 2, .Diagnostics},
		{{restore_err = EIO}, 1, 2, .Diagnostics},
		{{restore_err = EINTR}, 1, EINTR_RETRIES + 2, .Diagnostics},
		{{saved_close_err = EIO}, 1, 2, .Diagnostics},
	}) {
		cs.fake.next = 10
		cs.fake.saved = -1
		probe := local.Probe{ctx = &cs.fake}
		grant: local.Grant
		req: anydoc.Request
		batch, reject, failure := run_guarded(fake_calls(&cs.fake), count_conversion, &req, &grant, &probe, context.allocator)
		anydoc.batch_release(&batch)
		testing.expectf(t, reject == .None && failure == cs.failure, "case %d: %v %v", k, reject, failure)
		testing.expectf(t, cs.fake.conversions == cs.conversions, "case %d: %d conversions", k, cs.fake.conversions)
		testing.expectf(t, cs.fake.redirects == cs.redirects, "case %d: %d redirects", k, cs.fake.redirects)
		testing.expectf(t, cs.fake.double_closes == 0, "case %d closed twice", k)
		for held, fd in cs.fake.open {
			testing.expectf(t, !held, "case %d left %d open", k, fd)
		}
		testing.expectf(t, cs.fake.probes <= EINTR_RETRIES + 1, "case %d: %d probes", k, cs.fake.probes)
	}
}

// ---- the authority walk ------------------------------------------------------------------

// Every descriptor slot holds the number of the directory level open in it (1 is "/"),
// 0 when free. An open takes the lowest free slot, like the kernel does.
@(private = "file")
Walk_Fake :: struct {
	slots:        [16]int,
	dup_err:      c.int,
	dup_eintr:    int, // copies that are interrupted before one works
	dups:         int,
	fail_close:   int, // the level whose close reports an error, 0 for none
	fail_open:    int, // the level that does not open, 0 for none
	bad_verify:   bool,
	level:        int,
	double_close: int,
	granted:      int, // the level the converter was lent
	lent:         c.int,
	conversions:  int,
	redirects:    int,
}

@(private = "file")
take_slot :: proc(s: ^Walk_Fake, from: int, level: int) -> c.int {
	for i in from ..< len(s.slots) {
		if s.slots[i] == 0 {
			s.slots[i] = level
			return c.int(i)
		}
	}
	return -1
}

@(private = "file")
fake_walk :: proc(s: ^Walk_Fake) -> Walk_Calls {
	probe :: proc(user: rawptr, fd: c.int) -> c.int {
		return EBADF if (^Walk_Fake)(user).slots[fd] == 0 else 0
	}
	dup_above :: proc(user: rawptr, fd: c.int) -> (c.int, c.int) {
		s := (^Walk_Fake)(user)
		s.dups += 1
		if s.dup_eintr > 0 {
			s.dup_eintr -= 1
			return -1, EINTR
		}
		if s.dup_err != 0 {return -1, s.dup_err}
		return take_slot(s, int(STDERR_FD) + 1, s.slots[fd]), 0
	}
	open_null :: proc(user: rawptr) -> (c.int, c.int) {
		return take_slot((^Walk_Fake)(user), 0, -1), 0
	}
	redirect :: proc(user: rawptr, from, to: c.int) -> c.int {
		s := (^Walk_Fake)(user)
		s.redirects += 1
		s.slots[to] = s.slots[from]
		return 0
	}
	close :: proc(user: rawptr, fd: c.int) -> c.int {
		s := (^Walk_Fake)(user)
		level := s.slots[fd]
		if level == 0 {s.double_close += 1}
		s.slots[fd] = 0
		return 5 if level != 0 && level == s.fail_close else 0
	}
	open_top :: proc(user: rawptr) -> (c.int, Root_Failure) {
		s := (^Walk_Fake)(user)
		s.level = 1
		return take_slot(s, 0, s.level), .None
	}
	open_at :: proc(user: rawptr, parent: c.int, name: string) -> (c.int, Root_Failure) {
		s := (^Walk_Fake)(user)
		s.level += 1
		if s.level == s.fail_open {return -1, .Alias}
		return take_slot(s, 0, s.level), .None
	}
	verify :: proc(user: rawptr, fd: c.int, root: string) -> Root_Failure {
		return .Acl if (^Walk_Fake)(user).bad_verify else .None
	}
	return Walk_Calls {
		fds = Guard_Calls{user = s, probe = probe, dup_above = dup_above, open_null = open_null, redirect = redirect, close = close},
		open_top = open_top,
		open_at = open_at,
		verify = verify,
	}
}

@(private = "file")
record_grant :: proc(req: ^anydoc.Request, grant: ^local.Grant, probe: ^local.Probe, allocator: runtime.Allocator) -> (anydoc.Batch, anydoc.Reject) {
	s := (^Walk_Fake)(probe.ctx)
	s.conversions += 1
	s.lent = c.int(grant.dir)
	s.granted = s.slots[grant.dir]
	return {}, .None
}

@(test)
the_directory_grant_never_sits_in_a_standard_slot :: proc(t: ^testing.T) {
	Case :: struct {
		name:    string,
		root:    string,
		closed:  []int, // standard slots that are closed when the command starts
		fake:    Walk_Fake,
		failure: Root_Failure,
		dups:    int,
	}
	EIO :: c.int(5)
	for cs in ([]Case {
		{"all open", "/a/b", {}, {}, .None, 0},
		// One component apart: the walk ends in the free slot at one of the two depths.
		{"stderr closed, ends in 2", "/a/b", {2}, {}, .None, 1},
		{"stderr closed, ends above", "/a", {2}, {}, .None, 0},
		{"stdin closed", "/a/b", {0}, {}, .None, 1},
		{"stdout closed", "/a/b", {1}, {}, .None, 1},
		{"interrupted copy", "/a/b", {2}, {dup_eintr = 3}, .None, 4},
		{"no copy", "/a/b", {2}, {dup_err = EIO}, .Open, 1},
		{"always interrupted", "/a/b", {2}, {dup_eintr = 1000}, .Open, EINTR_RETRIES + 1},
		{"slot does not close", "/a/b", {2}, {fail_close = 3}, .Open, 1},
		{"parent does not close", "/a/b", {2}, {fail_close = 1}, .Open, 0},
		{"component refused", "/a/b", {2}, {fail_open = 3}, .Alias, 0},
		{"verification refused", "/a/b", {2}, {bad_verify = true}, .Acl, 0},
	}) {
		s := cs.fake
		for slot in 0 ..< 3 {s.slots[slot] = -1} // the standard descriptors
		for slot in cs.closed {s.slots[slot] = 0}
		calls := fake_walk(&s)
		fd, failure := walk_root(calls, cs.root)
		testing.expectf(t, failure == cs.failure && s.dups == cs.dups, "%s: %v after %d copies", cs.name, failure, s.dups)
		testing.expectf(t, (fd >= 0) == (cs.failure == .None), "%s: descriptor %d", cs.name, fd)
		if fd >= 0 {
			testing.expectf(t, fd > STDERR_FD, "%s: grant in slot %d", cs.name, fd)
			probe := local.Probe{ctx = &s}
			grant := local.Grant{dir = i32(fd), read = true}
			req: anydoc.Request
			batch, reject, run := run_guarded(calls.fds, record_grant, &req, &grant, &probe, context.allocator)
			anydoc.batch_release(&batch)
			testing.expectf(t, run == .None && reject == .None && s.conversions == 1, "%s: run %v", cs.name, run)
			// The converter saw the last directory of the walk, not /dev/null.
			testing.expectf(t, s.granted == s.level && s.lent == fd && s.slots[fd] == s.level, "%s: lent level %d of %d", cs.name, s.granted, s.level)
			// The caller's single close.
			_ = calls.fds.close(calls.fds.user, fd)
		} else {
			testing.expectf(t, s.conversions == 0 && s.redirects == 0, "%s: ran anyway", cs.name)
		}
		testing.expectf(t, s.double_close == 0, "%s: closed twice", cs.name)
		for held, slot in s.slots {
			want := 0
			if slot < 3 {
				want = -1
				for gone in cs.closed {
					if gone == slot {want = 0}
				}
			}
			testing.expectf(t, held == want, "%s: slot %d holds %d want %d", cs.name, slot, held, want)
		}
	}
}
