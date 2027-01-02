#+build darwin
package desktopjobs

import "core:fmt"
import local "../instanceexecution/local"
import "core:sys/posix"
import app "../appmodel"
import ins "../instances"
import rh "../runhost"
import runhome "../runhome"
import wh "../workerhost"

@(private)
instance_reference :: proc(b: ^wh.Desktop_Binding) -> app.Run_Reference {
	profile, p_ok := app.desktop_text(wire_text(b.profile[:]))
	id, id_ok := app.desktop_text(wire_text(b.id[:]))
	if !p_ok || !id_ok {return {}}
	instance := app.Desktop_Instance{
		root = {b.store.device, b.store.inode}, profile = profile, identity = id,
		scope = app.Desktop_Scope(b.scope), revision = b.revision, selection_revision = b.selection,
		selected = b.selected == 1, birth = {b.birth_revision, b.birth_instance},
		digests = {b.plan_revision, b.plan_instance},
	}
	ref := app.Run_Reference(app.Instance_Run{binding = instance, session = b.number})
	return ref if app.run_reference_valid(ref) else {}
}

@(private)
terminal_state :: proc(end: rh.Pinned_End) -> app.Desktop_State {
	#partial switch end {
	case .Completed: return .Completed
	case .Cancelled: return .Cancelled
	case .Failed: return .Failed
	}
	return .Indeterminate
}

@(private)
recover_record :: proc(home: string, record: ^wh.Desktop_Slot_Record, refused: bool) -> (app.Desktop_Outcome, bool) {
	b := &record.binding
	// A refusal is accepted only from the still-owned child, before any
	// admission frame and followed by exact wait. It cannot claim a run.
	if refused && record.phase == .Intent {return {state = .Refused}, true}
	switch app.Desktop_Mode(b.mode) {
	case .Catalog_Run:
		if record.phase != .Acknowledged {return {}, false}
		buf: [4096]u8
		path, found := runhome.root(home, b.number, buf[:])
		if !found {return {}, false}
		receipt, exact := rh.desktop_catalog_receipt(path, b.number, catalog_pin(b))
		state := terminal_state(receipt.end)
		if !exact || state == .Indeterminate {return {}, false}
		return {state = state, run = app.Default_Run{number = b.number}}, true
	case .Instance_Run, .Instance_Concurrent:
		if record.phase == .Intent {return {state = .Refused}, true}
		if record.phase != .Confirmed {return {}, false}
		ref, bound := instance_reference(b).(app.Instance_Run)
		if !bound {return {}, false}
		dir: [4096]u8
		root := instance_root(home, dir[:])
		if root == "" {return {}, false}
		// slot_recover owns the lifetime flock and established exact exit
		// before reaching this visitor. Preserve this binding at readback.
		row, settled := local.recover_session_record(root, ref, exited_confirmed, record)
		if settled != .Settled {return {}, false}
		if row.session == 0 {return {state = .Refused}, true}
		switch row.phase {
		case .Completed: return {state = .Completed, run = ref}, true
		case .Cancelled: return {state = .Cancelled, run = ref}, true
		case .Failed: return {state = .Failed, run = ref}, true
		case .Starting, .Running, .Cancelling: return {}, false
		}
	case .Instance_Reload:
		if record.phase != .Acknowledged {return {}, false}
		dir: [4096]u8
		root := instance_root(home, dir[:])
		if root == "" {return {}, false}
		target := ins.Target{root, wire_text(b.profile[:]), ins.Scope(b.scope)}
		pin := ins.Root_Pin{b.store.device, b.store.inode}
		call := Reconcile{binding = b}
		err := ins.execution_transact(target, wire_text(b.id[:]), false, &pin, &call, visit_reload_readback)
		if err == .None && call.proven {return {state = .Completed}, true}
	case .None:
	}
	return {}, false
}

@(private)
Reconcile :: struct {
	binding: ^wh.Desktop_Binding,
	proven: bool,
}

@(private)
exited_confirmed :: proc(user: rawptr, run: app.Instance_Run) -> bool {
	record := (^wh.Desktop_Slot_Record)(user)
	return record.phase == .Confirmed && instance_reference(&record.binding) == app.Run_Reference(run) &&
		wh.desktop_gone(record.child, record.child_birth)
}

@(private)
visit_reload_readback :: proc(user: rawptr, view: ^ins.Key_View) -> ins.Change {
	c := (^Reconcile)(user)
	b := c.binding
	c.proven = view.live && view.row.revision == b.revision &&
		view.row.binding.revision == b.birth_revision && view.row.binding.instance == b.birth_instance &&
		view.selection.present && view.selection.revision == b.revision &&
		view.selection.digests.revision == b.replacement_revision &&
		view.selection.digests.instance == b.replacement_instance
	return {}
}

@(private)
observe_run :: proc(home: string, saved: ^wh.Desktop_Slot_Record) -> app.Run_Reference {
	b := &saved.binding
	if (saved.phase == .Acknowledged || saved.phase == .Intent) && b.mode == u8(app.Desktop_Mode.Catalog_Run) {
		buf: [4096]u8
		path, found := runhome.root(home, b.number, buf[:])
		if !found {return {}}
		_, verified := rh.desktop_catalog_receipt(path, b.number, catalog_pin(b))
		if verified {return app.Default_Run{b.number}}
	}
	if saved.phase == .Confirmed {
		buf, run: [4096]u8
		root := instance_root(home, buf[:])
		if root == "" || len(root) > len(run)-26 {return {}}
		fd := wh.open_root(root)
		if fd < 0 {return {}}
		pin, bound := wh.desktop_dir_pin(fd)
		closed := posix.close(posix.FD(fd)) == .OK
		if !closed || !bound || pin != b.store {return {}}
		path := fmt.bprintf(run[:], "%s/run-%d", root, b.number)
		_, verified := rh.desktop_pinned_receipt(path, b.number, {b.plan_revision, b.plan_instance})
		if verified {return instance_reference(b)}
	}
	return {}
}

@(private)
catalog_pin :: proc(b: ^wh.Desktop_Binding) -> rh.Desktop_Catalog_Pin {
	return {b.store.device, b.store.inode,
		{b.authority, wire_text(b.id[:]), i64(b.revision)}, {b.plan_revision, b.plan_instance}}
}
