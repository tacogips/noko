#+build darwin
#+test
package connector_host

import "core:testing"

// Publication cuts. Built only with -define:HOST_FAULTS=true, which the gate does in
// its own run. Each cut is followed by an independent reopen that must see exactly the
// old or the new complete head.

// Keeps the import used when HOST_FAULTS is off.
@(private = "file")
Fault_Test_T :: testing.T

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

	@(test)
	cuts_before_the_rename_keep_the_old_head :: proc(t: ^testing.T) {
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
