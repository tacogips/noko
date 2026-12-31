#+build darwin
package desktopjobs

import "core:fmt"
import "core:sys/posix"
import app "../appmodel"
import x "../instanceexecution"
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
		receipt, exact := rh.desktop_catalog_receipt(path, b.number, {
			b.store.device, b.store.inode,
			{b.authority, wire_text(b.id[:]), i64(b.revision)}, {b.plan_revision, b.plan_instance},
		})
		state := terminal_state(receipt.end)
		if !exact || state == .Indeterminate {return {}, false}
		return {state = state, run = app.Default_Run{number = b.number}}, true
	case .Instance_Run, .Instance_Concurrent:
		if record.phase == .Intent {return {state = .Refused}, true}
		if record.phase != .Confirmed {return {}, false}
		ref := instance_reference(b)
		if ref == {} {return {}, false}
		dir: [4096]u8
		root := instance_root(home, dir[:])
		run_buf: [4096]u8
		if root == "" || len(root) > len(run_buf) - 26 {return {}, false}
		run_root := fmt.bprintf(run_buf[:], "%s/run-%d", root, b.number)
		target := ins.Target{root, wire_text(b.profile[:]), ins.Scope(b.scope)}
		pin := ins.Root_Pin{b.store.device, b.store.inode}
		call := Reconcile{binding = b, root = run_root}
		err := ins.execution_transact(target, wire_text(b.id[:]), true, &pin, &call, visit_reconcile)
		if err != .None || !call.proven {return {}, false}
		return {state = call.state, run = ref if call.state != .Refused else {}}, true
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
	root: string,
	state: app.Desktop_State,
	proven: bool,
}

@(private)
visit_reconcile :: proc(user: rawptr, view: ^ins.Key_View) -> ins.Change {
	c := (^Reconcile)(user)
	b := c.binding
	if !view.live || view.row.scope != ins.Scope(b.scope) ||
	   ins.text_string(&view.row.identity) != wire_text(b.id[:]) ||
	   ins.text_string(&view.row.profile) != wire_text(b.profile[:]) ||
	   view.row.binding.revision != b.birth_revision || view.row.binding.instance != b.birth_instance {
		return {}
	}
	for &entry in view.history {
		r := entry.record
		if r.session != b.number {continue}
		if entry.retired || r.revision != b.revision || r.selected.revision != b.plan_revision ||
		   r.selected.instance != b.plan_instance {return {}}
		terminal := rh.pinned_terminal(c.root, r.session, r.selected.revision, r.selected.instance)
		if terminal.end == .Unstarted {
			if !x.active(r.phase) {return {}}
			d := x.decide({authorized = true, target = r}, {op = .Abandon, session = r.session})
			c.proven, c.state = d.effect == .Release, .Refused
			return {effect = d.effect, record = d.record}
		}
		state := terminal_state(terminal.end)
		if state == .Indeterminate {return {}}
		phase := x.Phase.Failed
		if state == .Completed {phase = .Completed}
		if state == .Cancelled {phase = .Cancelled}
		d := x.decide({authorized = true, target = r}, {op = .Settle, session = r.session, outcome = phase})
		c.proven, c.state = d.reason == .None, state
		return {effect = d.effect, record = d.record}
	}
	// With durable Confirmed, an advanced counter and definite journal
	// absence can also verify that this exact reservation was abandoned.
	if view.next == 0 || view.next > b.number {
		terminal := rh.pinned_terminal(c.root, b.number, b.plan_revision, b.plan_instance)
		c.proven, c.state = terminal.end == .Unstarted, .Refused
	}
	return {}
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
		_, verified := rh.desktop_catalog_receipt(path, b.number, {
			b.store.device, b.store.inode,
			{b.authority, wire_text(b.id[:]), i64(b.revision)}, {b.plan_revision, b.plan_instance},
		})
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
