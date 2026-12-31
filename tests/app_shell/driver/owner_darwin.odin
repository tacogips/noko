#+build darwin
package main

import "core:fmt"
import "core:sys/posix"
import "core:time"

import approot "../../../odin/approot"
import lc "../../../odin/localconfig"
import profiles "../../../odin/appscreens/profiles"

import appmodel "../../../odin/appmodel"
import as "../../../odin/appservice"
import appshell "../../../odin/appshell"
import fence "../../../odin/appscreens/fence"
import settings "../../../odin/appscreens/settings"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../kit"

Owner_Fixture :: struct {
	owner: ^as.Desktop_Owner,
	shell: ^appshell.Shell,
	mutation: u64,
	refresh_sent, ready_reported: bool,
}

owner_fixture :: proc(home: string) -> int {
	owner, election := as.desktop_owner_open(home, context.allocator)
	switch election {
	case .Refused: return fail("owner refused")
	case .Attached:
		fmt.println("attached")
		return 0
	case .Elected:
	}
	runtime := appmodel.Desktop_Runtime{
		owner = owner, observe = as.desktop_owner_observe, selection = as.desktop_owner_select,
		change = as.desktop_owner_change_raw,
	}
	f := Owner_Fixture{owner = owner}
	source := settings.native_desktop_source(settings.SCREEN.source)
	source.read = owner_settings_read
	code, end := kit.session_run(kit.production(), LIVE, {home = home, desktop = &runtime}, {source}, owner_session, &f)
	// A stuck service can still hold the fixture and all of its borrowed
	// data. Exit the process while those owners are still live.
	if end == .Stuck {exit_stuck()}
	appshell.shell_destroy(f.shell)
	if !as.desktop_owner_close(owner) {return fail("owner close failed")}
	if code == 0 {fmt.println("joined")}
	return code
}

exit_stuck :: proc() {
	posix._exit(1)
}

owner_session :: proc(s: ^kit.Session, user: rawptr) -> int {
	f := (^Owner_Fixture)(user)
	if as.spawn(s.supervisor, as.desktop_owner_service(f.owner)) != .None {return fail("owner service refused")}
	defer as.desktop_owner_stop(f.owner)
	desk := appshell.Desk{
		user = f,
		attach = proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {return {}, true},
		detach = proc(user: rawptr, h: status_item.Handle) {},
		update = proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool {return true},
		poll = owner_poll,
		pump = nap,
		run = owner_offscreen,
		config = {title = "Noko", width = 1380, height = 840},
	}
	screen := settings.SCREEN
	screen.event = owner_settings_event
	sh, created := appshell.shell_create({screen}, s.hub, desk, context.allocator)
	if !created {return fail("owner shell refused")}
	f.shell = sh
	appshell.shell_bind_owner(sh, f.owner)
	result := appshell.shell_run(sh)
	return 0 if result.failure == .None else fail("owner shell failed")
}

owner_poll :: proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {
	if posix.access("quit", {}) == .OK {return 3, true}
	return 0, false
}

owner_offscreen :: proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result {
	first := turn({phase = .Idle}, data)
	if first.action != .Open {return {failure = .Init_Rejected}}
	f := (^Owner_Fixture)(user)
	pixels, captured := appshell.shell_capture(f.shell, 1380, 840, 1)
	if captured != .None {return {failure = .Renderer}}
	paint.release(&pixels)
	// The initial request was rendered offscreen. No native window is made.
	_ = turn({phase = .Ended}, data)
	fmt.println("hidden")
	limit := time.tick_add(time.tick_now(), 20 * time.Second)
	held := false
	for time.tick_diff(time.tick_now(), limit) > 0 {
		if posix.access("hold", {}) == .OK && posix.access("quit", {}) != .OK {
			if !held {fmt.println("held"); held = true}
			time.sleep(10 * time.Millisecond)
			continue
		}
		held = false
		request := turn({phase = .Idle}, data)
		if !f.ready_reported && posix.access("observe-settings", {}) == .OK {
			current, ok := appmodel.model_data(&f.shell.model, settings.SCREEN.source.id, settings.Data)
			stamp := as.desktop_owner_observe(f.owner)
			if ok && current.profiles.catalog_revision == stamp.catalog_revision &&
			   f.shell.model.selection == stamp && current.profiles.count == 2 {
				f.ready_reported = true
				fmt.println("settings ready")
			}
		}
		if !f.refresh_sent && posix.access("block", {}) == .OK {
			f.refresh_sent = true
			appmodel.hub_refresh(f.shell.model.hub)
		}
		if f.mutation == 0 && posix.access("post", {}) == .OK {
			current, ok := appmodel.model_data(&f.shell.model, settings.SCREEN.source.id, settings.Data)
			if !ok {return {failure = .Init_Rejected}}
			for i in 0 ..< current.profiles.count {
				if lc.name_string(&current.profiles.names[i]) != "team" {continue}
				key := fence.key_make(current.stamp, i)
				ticket, posted := appmodel.hub_post(f.shell.model.hub, 0, settings.VERB_REMOVE, key)
				if !posted {return {failure = .Init_Rejected}}
				f.mutation = ticket
				fmt.println("mutation queued")
				break
			}
		}
		switch request.action {
		case .Open:
			fmt.println("open")
			_ = turn({phase = .Ended}, data)
		case .Quit: return {}
		case .Wait, .Close:
		}
	}
	return {failure = .Loop_Exited}
}

// Independent catalog writer. Use the actual catalog and a generation
// expectation, exactly as a separate configuration client would.
owner_profile :: proc(home, action: string) -> int {
	see: profiles.Observed
	if action == "init" {
		if profiles.bootstrap(home, &see) != .None {return fail("profile initialization refused")}
		return 0
	}
	profiles.observe(home, &see)
	if see.state != .Ready {return fail("profile catalog missing")}
	root_buf: [approot.MAX_PATH]u8
	root, known := profiles.root(home, root_buf[:])
	if !known {return fail("profiles path refused")}
	input := lc.Catalog_Input{expected_revision = see.catalog.revision, expected_profile = profiles.active_name(&see)}
	switch action {
	case "create": input.op, input.name = .Create, "team"
	case "switch": input.op, input.name = .Switch, "team"
	case "default": input.op, input.name = .Switch, "default"
	case "remove": input.op, input.name = .Remove, "team"
	case: return fail("unknown profile action")
	}
	result: lc.Catalog
	if lc.catalog_change(root, input, &result) != .None {return fail("profile update refused")}
	return 0
}

// Only the read schedule is held. The store read and queued mutation use
// production Settings Source callbacks and inspect the reopened catalog.
owner_settings_read :: proc(state: rawptr, full: bool, stop: ^as.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	if posix.access("block", {}) == .OK {
		fmt.println("mutation held")
		limit := time.tick_add(time.tick_now(), 10 * time.Second)
		for posix.access("block", {}) == .OK {
			if as.signal_stopped(stop) || time.tick_diff(time.tick_now(), limit) <= 0 {return .Failed}
			time.sleep(10 * time.Millisecond)
		}
	}
	source := settings.native_desktop_source(settings.SCREEN.source)
	return source.read(state, full, stop, draft, problem)
}

owner_settings_event :: proc(state: rawptr, v: ^appshell.View, event: appshell.Event) -> bool {
	fixture := (^Owner_Fixture)(v.shell.desk.user)
	if event.kind == .Outcome && event.outcome.ticket == fixture.mutation {
		fmt.println("mutation refused" if event.outcome.code == appmodel.CODE_STOPPED else "mutation reached settings")
	}
	return settings.SCREEN.event(state, v, event)
}
