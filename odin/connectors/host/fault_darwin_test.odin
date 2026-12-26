#+build darwin
#+test
package connector_host

import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Publication cuts. Built only with -define:HOST_FAULTS=true, which the gate does in
// its own run. Each cut is followed by an independent reopen that must see exactly the
// old or the new complete head.

// Keep the imports used when HOST_FAULTS is off.
_ :: os
_ :: strings
_ :: posix
_ :: testing

when FAULTS {
	@(private = "file")
	Test_T :: testing.T

	// The caller owns lab: its strings point into its own buffers.
	@(private = "file")
	install_with_fault :: proc(t: ^testing.T, lab: ^Lab, f: Fault) -> (Reason, Mode) {
		lab_make(t, lab)
		fk := new_fake()
		env := fake_env(&fk, context.allocator)
		pin, _ := verified_pin(route_id(1), 2)
		s: Store
		testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
		inject_fault(f)
		_, why := op_change(&s, .Install, 1, Args{store_id = lab.id, pin = pin, release = 2}, env)
		mode := s.mode
		store_close(&s)
		return why, mode
	}

	// The name and identity of the file that took the stage's place.
	@(private = "file")
	swapped: Cname
	@(private = "file")
	swapped_inode: u64

	// Puts another file of the image's size under the stage name.
	@(private = "file")
	swap_stage :: proc(dir: i32, name: cstring) {
		swapped = cname(string(name))
		_ = posix.unlinkat(posix.FD(dir), name, {})
		fd := i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
		if fd < 0 {return}
		defer close_fd(fd)
		other: [IMAGE_BYTES]u8
		for &b in other {b = 'x'}
		_ = write_fd_all(fd, other[:])
		m, _ := fd_meta(fd)
		swapped_inode = m.inode
	}

	// A stage name that no longer leads to the open file is not ours to remove.
	@(private = "file")
	a_replaced_stage_is_left_alone :: proc(t: ^testing.T) {
		for row in ([]struct {
			early: bool,
			fault: Fault,
			want:  Reason,
		} {
			{false, .None, .Unsafe}, // found by the check before the rename
			{true, .Write, .IO}, // an earlier failure
		}) {
			lab: Lab
			lab_make(t, &lab)
			fk := new_fake()
			env := fake_env(&fk, context.allocator)
			pin, _ := verified_pin(route_id(1), 2)
			s: Store
			testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
			// Set only now: creating the store publishes too.
			swapped, swapped_inode = {}, 0
			if row.early {stage_made = swap_stage} else {stage_written = swap_stage}
			inject_fault(row.fault)
			_, why := op_change(&s, .Install, 1, Args{store_id = lab.id, pin = pin, release = 2}, env)
			testing.expect_value(t, why, row.want)
			testing.expect_value(t, s.mode, Mode.Ready)
			store_close(&s)
			testing.expect(t, swapped.ok && swapped_inode != 0, "nothing was swapped")
			path := strings.concatenate({lab.store, "/", string(cptr(&swapped))}, context.temp_allocator)
			content, failed := os.read_entire_file(path, context.temp_allocator)
			if testing.expect(t, failed == nil, "the other file was removed") {
				testing.expect_value(t, len(content), IMAGE_BYTES)
				testing.expect(t, content[0] == 'x' && content[len(content) - 1] == 'x', "the other file was changed")
			}
			st: posix.stat_t
			kept := posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &st) == .OK
			testing.expect(t, kept && u64(st.st_ino) == swapped_inode, "another file has the name")
			ins := inspect(t, &lab, 1, env)
			testing.expect(t, ins.slot.state == .Absent && ins.slot.generation == 0, "the head changed")
		}
		free_all(context.temp_allocator)
	}

	@(test)
	cuts_before_the_rename_keep_the_old_head :: proc(t: ^testing.T) {
		a_replaced_stage_is_left_alone(t)
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename}) {
			lab: Lab
			why, mode := install_with_fault(t, &lab, f)
			testing.expectf(t, why == .IO, "%v: %v", f, why)
			testing.expect_value(t, mode, Mode.Ready)
			fk := new_fake()
			env := fake_env(&fk, context.allocator)
			ins := inspect(t, &lab, 1, env)
			testing.expectf(t, ins.slot.state == .Absent && ins.slot.generation == 0, "%v altered the head", f)
			// No automatic retry happened and a fresh attempt at the same generation wins.
			pin, _ := verified_pin(route_id(1), 2)
			slot, w := change(t, &lab, .Install, 1, Args{pin = pin, release = 2}, env)
			testing.expect_value(t, w, Reason.None)
			testing.expect_value(t, slot.generation, u64(1))
		}
	}

	@(test)
	cuts_after_the_rename_are_unknown_and_never_replayed :: proc(t: ^testing.T) {
		for f in ([]Fault{.Rename_Ack, .Dir_Sync, .Readback}) {
			lab: Lab
			why, _ := install_with_fault(t, &lab, f)
			testing.expectf(t, why == .Unknown_Write, "%v: %v", f, why)
			fk := new_fake()
			env := fake_env(&fk, context.allocator)
			// The rename landed: an independent reopen sees the complete new head.
			ins := inspect(t, &lab, 1, env)
			testing.expectf(t, ins.slot.state == .Inactive && ins.slot.generation == 1, "%v: %v", f, ins.slot)
			// The same install again is refused. Nothing replayed the change.
			pin, _ := verified_pin(route_id(1), 2)
			_, w := change(t, &lab, .Install, 1, Args{pin = pin, release = 2}, env)
			testing.expect_value(t, w, Reason.Stale)
		}
	}

	@(private = "file")
	replace_input :: proc(dir: i32, name: cstring) {
		_ = posix.renameat(posix.FD(dir), "next.csv", posix.FD(dir), name)
	}

	@(private = "file")
	link_input :: proc(dir: i32, name: cstring) {
		_ = posix.linkat(posix.FD(dir), name, posix.FD(dir), "hard.csv", {})
	}

	// A replacement on either side of the first description of the open file is a
	// changed target. A second name for it stays a refusal.
	@(test)
	a_replaced_input_is_a_changed_target_not_a_link :: proc(t: ^testing.T) {
		csv := "name,value\nalpha,42\n"
		content := transmute([]u8)csv
		Row :: struct {
			name:      string,
			described: bool,
			hook:      proc(dir: i32, name: cstring),
			want:      Reason,
		}
		for row in ([]Row {
			{"replaced before the description", false, replace_input, .Target_Changed},
			{"replaced after it", true, replace_input, .Target_Changed},
			{"linked a second time", false, link_input, .Unsafe},
		}) {
			lab: Lab
			lab_make(t, &lab)
			fk := new_fake()
			env := fake_env(&fk, context.allocator)
			testing.expect(t, write_file(lab.input, "a.csv", content, 0o600))
			a := bring_up(t, &lab, 1, 2, "a.csv", content, BASE_TIME + 3600, env)
			testing.expect(t, write_file(lab.input, "next.csv", content, 0o600))
			probe: Handler_Probe
			outer := observe(&probe)
			// Set only now: activation takes a snapshot too.
			if row.described {input_described = row.hook} else {input_opened = row.hook}
			_, why := invoke_in(&lab, 1, a, env)
			testing.expectf(t, why == row.want, "%s: %v", row.name, why)
			testing.expectf(t, input_opened == nil && input_described == nil, "%s: not reached", row.name)
			testing.expectf(t, probe.calls[.Anydoc_Convert] == 0, "%s dispatched", row.name)
			observe(outer)
		}
	}

	// A listing that fails is not an empty directory.
	@(test)
	a_failed_listing_never_creates_a_store :: proc(t: ^testing.T) {
		buf: [posix.PATH_MAX + 1]u8
		dir := fixture(t, &buf, "/connector-list.XXXXXXXX")
		inject_fault(.List_Directory)
		_, why := op_create(dir)
		testing.expect_value(t, why, Reason.IO)
		testing.expect(t, fault_next == .None, "the listing was not reached")
		s: Store
		// Neither a head nor a held lock is left.
		testing.expect_value(t, store_open(&s, dir, false), Reason.Missing)
		// An earlier failure left in errno is not the listing's, and no stage was left.
		inject_fault(.Stale_Errno)
		_, why = op_create(dir)
		testing.expect_value(t, why, Reason.None)
		testing.expect(t, fault_next == .None, "the stale errno was not set")
		other: [posix.PATH_MAX + 1]u8
		used := fixture(t, &other, "/connector-used.XXXXXXXX")
		byte := [1]u8{'x'}
		testing.expect(t, write_file(used, "unrelated", byte[:], 0o600))
		_, why = op_create(used)
		testing.expect_value(t, why, Reason.Exists)
	}

	@(test)
	unresolved_ambiguity_blocks_the_handle :: proc(t: ^testing.T) {
		lab: Lab
		lab_make(t, &lab)
		fk := new_fake()
		env := fake_env(&fk, context.allocator)
		pin, _ := verified_pin(route_id(1), 2)
		s: Store
		testing.expect_value(t, store_open(&s, lab.store, false), Reason.None)
		defer store_close(&s)
		image := s.img
		image.slots[1] = Slot{route = 1, state = .Inactive, generation = 1, release = 2, floor = 2, pin = pin}
		inject_fault(.Dir_Sync)
		p, why := publish(&s, image, false)
		testing.expect_value(t, p, Publish.Ambiguous)
		testing.expect_value(t, why, Reason.Unknown_Write)
		testing.expect_value(t, s.mode, Mode.Unknown)
		// No operation proceeds on the handle.
		_, w := op_change(&s, .Revoke, 1, Args{store_id = lab.id, generation = 1, pin = pin}, env)
		testing.expect_value(t, w, Reason.Unknown_Write)
		_, w = op_inspect(&s, 1, lab.id, env)
		testing.expect_value(t, w, Reason.Unknown_Write)
		// A failed reopen leaves it unresolved. A validated one adopts the winning head.
		inject_fault(.Readback)
		_, w = store_reopen(&s)
		testing.expect_value(t, w, Reason.Corrupt)
		testing.expect_value(t, s.mode, Mode.Unknown)
		o, w2 := store_reopen(&s)
		testing.expect_value(t, w2, Reason.None)
		testing.expect_value(t, o, Observed.New)
		testing.expect_value(t, s.mode, Mode.Ready)
		testing.expect_value(t, s.img.slots[1].generation, u64(1))
	}
}
