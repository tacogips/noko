#+build darwin
package main

import app "../../appmodel"
import desk "../../desktopjobs"
import x "../../instanceexecution"
import wh "../../workerhost"

@(private)
desktop_instance_prepare :: proc(user: rawptr, record: x.Record) -> bool {
	child := (^desk.Child)(user)
	if !desk.child_prepare(child, record.session, record.revision, {record.selected.revision, record.selected.instance}) {return false}
	when DESKTOP_ADMISSION_FIXTURE {
		desktop_fixture_hold(child, "desktop-test-prepare", "desktop-observed-prepare")
	}
	return desk.child_admission_live(child)
}

@(private)
desktop_instance_reserved :: proc(user: rawptr, record: x.Record) -> bool {
	child := (^desk.Child)(user)
	when DESKTOP_ADMISSION_FIXTURE {
		desktop_fixture_hold(child, "desktop-test-reserve", "desktop-observed-reserve")
	}
	if !desk.child_start(child, record.session, record.revision, {record.selected.revision, record.selected.instance}) {return false}
	when DESKTOP_ADMISSION_FIXTURE {
		desktop_fixture_hold(child, "desktop-test-start-ack", "desktop-observed-start-ack")
	}
	return desk.child_admission_live(child)
}

@(private)
desktop_instance_entry :: proc(child: ^desk.Child, cmd: Instance_Command, args: []string) -> int {
	b := &child.record.binding
	id, named := app.desktop_text(desk.wire_text(b.id[:]))
	profile, profiled := app.desktop_text(desk.wire_text(b.profile[:]))
	if !named || !profiled || b.selected > 1 || b.active_count > len(b.active) {return 2}
	invocation := Instance_Desktop_Run{
		home = child.home, user = child, alive = desk.child_admission_live, cooperative = desk.child_live,
		prepare = desktop_instance_prepare, reserved = desktop_instance_reserved,
		choice = {
			mode = app.Desktop_Mode(b.mode), preview = child.record.preview,
			grant = child.record.grant, operation = b.operation, next_session = b.number,
			active_sessions = b.active, active_count = b.active_count,
			instance = {
				root = {b.store.device, b.store.inode}, profile = profile, identity = id,
				scope = app.Desktop_Scope(b.scope), revision = b.revision, selection_revision = b.selection,
				selected = b.selected == 1, birth = {b.birth_revision, b.birth_instance},
				digests = {b.plan_revision, b.plan_instance},
			},
		},
	}
	hooks: Instance_Hooks
	when DESKTOP_ADMISSION_FIXTURE {hooks = {ctx = child, before = desktop_fixture_before}}
	result := instance_desktop_execute(cmd.target, args, &invocation, hooks)
	if invocation.choice.mode == .Instance_Reload {
		if result.failure == "" {
			if desk.child_notice(child, .Admitted) {
				_ = desk.child_notice(child, .Finished)
				return 0
			}
		}
		switch result.failure {
		case "Busy", "Denied", "InvalidInput", "NotFound", "SelectionMismatch", "Stale":
			_ = desk.child_notice(child, .Refused)
		}
		// Publication and readback errors leave the outcome for recovery.
		return 1
	}
	if !result.owned && child.phase == wh.Desktop_Phase.Intent {
		_ = desk.child_notice(child, .Refused)
	}
	if result.failure != "" {return 1}
	_ = desk.child_notice(child, .Finished)
	return 0 if result.record.phase == .Completed else 1
}
