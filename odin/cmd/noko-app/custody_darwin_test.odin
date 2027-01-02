#+test
#+build darwin
package main

import "core:mem"
import "core:testing"
import px "core:sys/posix"

import app "../../appmodel"
import service "../../appservice"
import shell "../../appshell"
import jobs "../../desktopjobs"
import root "../../approot"
import status "../../../vendor/emaki/odin/gekko/status_item"
import window "../../../vendor/emaki/odin/gekko/window"

// These imports are used only by the opt-in test bodies.
@(private = "file")
managed_custody_test_imports :: proc(_: mem.Allocator) {
	_ = app.hub_create
	_ = root.open
}

when #config(NOKO_MANAGED_LAUNCH_TESTS, false) {
	@(test)
	managed_app_refuses_before_opening_the_profile :: proc(t: ^testing.T) {
		home, ok := private_home(t)
		if !ok {return}
		// The handoff has not been acknowledged. A fallback to the ordinary
		// election would acquire this writable, otherwise eligible profile.
		host: Generation_Host
		owner, election := desktop_elect(home, &host, context.allocator)
		if owner != nil {testing.expect(t, service.desktop_owner_close(owner))}
		testing.expect(t, owner == nil && election == .Refused)
		fd, state := root.open(home, .App, false)
		if fd >= 0 {testing.expect(t, px.close(px.FD(fd)) == .OK)}
		testing.expect_value(t, state, root.Status.Absent)
	}

	@(test)
	managed_app_constructor_refusal_publishes_no_jobs_callbacks :: proc(t: ^testing.T) {
		home, ok := private_home(t)
		if !ok {return}
		owner, election := service.desktop_owner_open(home, context.allocator)
		if !testing.expect(t, owner != nil && election == .Elected) do return
		defer testing.expect(t, service.desktop_owner_close(owner))
		supervisor, opened, _ := service.open_reported(-1, service.DEFAULT_TIMING, context.allocator)
		if !testing.expect(t, opened) do return
		defer testing.expect(t, service.shutdown(supervisor, STOP_MS))
		runtime := app.Desktop_Runtime{owner = owner, managed = true}
		table, available := desktop_jobs_start(supervisor, &runtime, owner, nil, context.allocator)
		if !testing.expect(t, table == nil && !available) do return
		host: Generation_Host
		// In Election, the genuine managed constructor refuses before image
		// resolution. The app must leave the runtime unpublished.
		if !custody_guard(t, &host, .Refused) do return
		table, available = desktop_jobs_start(supervisor, &runtime, owner, &host, context.allocator)
		testing.expect(t, table == nil && !available)
		testing.expect(t, runtime.managed && runtime.jobs == nil && runtime.launch == nil && runtime.stop == nil)
		testing.expect(t, runtime.managed_preflight == nil && runtime.managed_select == nil &&
			runtime.managed_before_reserve == nil && runtime.managed_launch == nil && runtime.managed_abandon == nil)
	}

	@(test)
	managed_app_settles_attached_and_joined_once :: proc(t: ^testing.T) {
		for election in ([?]service.Desktop_Election{.Attached, .Elected}) {
			pair: [2]px.FD
			if !testing.expect(t, px.socketpair(.UNIX, .STREAM, px.Protocol(0), &pair) == .OK) do return
			defer testing.expect(t, px.close(pair[0]) == .OK)
			defer testing.expect(t, px.close(pair[1]) == .OK)
			if !testing.expect(t, generation_socket_prepare(pair[0]) && generation_socket_prepare(pair[1])) do return

			host: Generation_Host
			if !custody_guard(t, &host, election) do return
			host.binding[0], host.binding[79] = 7, 12
			terminal := Generation_Terminal.Attached if election == .Attached else Generation_Terminal.Joined
			wrong := Generation_Terminal.Joined if election == .Attached else Generation_Terminal.Attached
			testing.expect(t, !generation_finish_on(&host, wrong, custody_terminal_observation, pair[0]))
			testing.expect(t, generation_channel_idle(pair[1]))

			if election == .Elected {
				// A valid Stop may arrive after local drain has begun. The
				// terminal result still requires its entire bound frame.
				stop: [91]u8
				if !testing.expect(t, generation_pack_record(.Stop, host.binding[:], stop[:])) do return
				if !testing.expect(t, managed_launch_test_write(pair[1], stop[:])) do return
			}
			if !testing.expect(t, generation_finish_on(&host, terminal, custody_terminal_observation, pair[0])) do return
			kind := Generation_Message.Attached if election == .Attached else Generation_Message.Joined
			record: Generation_Record
			if !testing.expect(t, generation_read_record(&host, kind, &record, host.stop_deadline, pair[1])) do return
			testing.expect(t, string(record.bytes[GENERATION_HEADER:record.used]) == string(host.binding[:]))
			guard, _ := generation_handle(&host)
			view := jobs.generation_view(guard)
			testing.expect_value(t, view.attached, election == .Attached)
			testing.expect_value(t, view.life, jobs.Generation_Life.Stopping if election == .Attached else .Available)
			testing.expect_value(t, host.stop_received, election == .Elected)
			testing.expect(t, !generation_finish_on(&host, terminal, custody_terminal_observation, pair[0]))
			testing.expect(t, generation_channel_idle(pair[1]))
		}
	}

	@(test)
	managed_app_stops_offscreen_on_stop_loss_or_jobs_fence :: proc(t: ^testing.T) {
		for cause in Custody_Stop_Case {
			home, ok := private_home(t)
			if !ok {return}
			owner, election := service.desktop_owner_open(home, context.allocator)
			if !testing.expect(t, owner != nil && election == .Elected) do return
			defer testing.expect(t, service.desktop_owner_close(owner))

			host: Generation_Host
			if !custody_guard(t, &host, .Elected) do return
			host.profile_owner = owner
			f := Custody_Desk{t = t, host = &host, cause = cause}
			if !testing.expect(t, px.socketpair(.UNIX, .STREAM, px.Protocol(0), &f.pair) == .OK) do return
			defer testing.expect(t, px.close(f.pair[0]) == .OK)
			defer if f.pair[1] >= 0 do testing.expect(t, px.close(f.pair[1]) == .OK)
			if !testing.expect(t, generation_socket_prepare(f.pair[0])) do return

			screens := [?]shell.Screen{{
				title = "Custody Fixture",
				source = {
					id = "custody", visible_ms = 1000, hidden_ms = 1000,
					open = proc(app.Env, mem.Allocator) -> (rawptr, bool) {return nil, true},
					read = proc(rawptr, bool, ^service.Signal, ^app.Draft, ^app.Problem) -> app.Read_Status {return .Failed},
					close = proc(rawptr) {},
				},
				create = proc(mem.Allocator) -> (rawptr, bool) {return nil, true},
				destroy = proc(rawptr, mem.Allocator) {},
				build = proc(rawptr, ^shell.View, ^shell.Frame) {},
				event = proc(rawptr, ^shell.View, shell.Event) -> bool {return false},
			}}
			sources := [?]app.Source{screens[0].source}
			hub, made := app.hub_create({}, sources[:], context.allocator)
			if !testing.expect(t, made) do return
			defer app.hub_destroy(hub)
			sh, created := shell.shell_create(screens[:], hub, custody_desk(&f), context.allocator)
			if !testing.expect(t, created) do return
			defer shell.shell_destroy(sh)
			shell.shell_bind_owner(sh, owner)
			shell.shell_bind_stop(sh, &f, custody_keep_running)
			result := shell.shell_run(sh)
			testing.expect_value(t, result.failure, window.Failure.None)
			testing.expect(t, f.pumps == 1 && f.polls == 0 && f.detaches == 1)
			testing.expect_value(t, service.desktop_owner_observe(owner), app.Desktop_Stamp{})
			view := jobs.generation_view(&host.guard)
			testing.expect_value(t, view.life, jobs.Generation_Life.Stopping)
			testing.expect_value(t, view.fenced, cause != .Stop)
			testing.expect_value(t, view.lost, cause == .Launcher_Lost || cause == .Profile_Lost)
		}
	}
}

@(private = "file")
Custody_Stop_Case :: enum {Stop, Launcher_Lost, Profile_Lost, Jobs_Fenced}

@(private = "file")
Custody_Desk :: struct {
	t: ^testing.T,
	host: ^Generation_Host,
	pair: [2]px.FD,
	cause: Custody_Stop_Case,
	pumps, polls, detaches: int,
}

@(private = "file")
custody_keep_running :: proc(data: rawptr) -> bool {
	f := (^Custody_Desk)(data)
	if !generation_receive_control(f.host, f.pair[0]) {generation_fence(f.host)}
	return desktop_generation_continue(f.host, f.host.control)
}

@(private = "file")
custody_desk :: proc(f: ^Custody_Desk) -> shell.Desk {
	return {
		user = f, config = {width = 800, height = 600},
		attach = proc(rawptr, status.Spec) -> (status.Handle, bool) {return {}, true},
		detach = proc(data: rawptr, _: status.Handle) {(^Custody_Desk)(data).detaches += 1},
		poll = proc(data: rawptr, _: status.Handle) -> (u64, bool) {
			(^Custody_Desk)(data).polls += 1
			return 0, false
		},
		run = proc(data: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request,
			user: rawptr) -> window.Result {
			f := (^Custody_Desk)(data)
			testing.expect_value(f.t, turn({phase = .Idle}, user).action, window.Resident_Action.Quit)
			_ = turn({phase = .Ended}, user)
			return {}
		},
		pump = proc(data: rawptr, _: int) -> bool {
			f := (^Custody_Desk)(data)
			f.pumps += 1
			switch f.cause {
			case .Stop:
				record: [91]u8
				testing.expect(f.t, generation_pack_record(.Stop, f.host.binding[:], record[:]))
				testing.expect(f.t, managed_launch_test_write(f.pair[1], record[:4]))
			case .Launcher_Lost:
				testing.expect(f.t, px.close(f.pair[1]) == .OK)
				f.pair[1] = -1
			case .Profile_Lost:
				service.desktop_owner_stop(f.host.profile_owner)
			case .Jobs_Fenced:
				guard, session := generation_handle(f.host)
				_, observed := custody_sample()
				observed.status.receipt.sequence += 1
				result := jobs.generation_preflight(guard, session, &observed)
				testing.expect_value(f.t, result.decision, jobs.Generation_Decision.Refused)
			}
			return true
		},
	}
}

@(private = "file")
custody_terminal_observation :: proc(_: ^Generation_Host, allow_stop: bool) -> (jobs.Generation_Observation, bool) {
	_, observed := custody_sample()
	return observed, allow_stop
}

// Synthetic installed evidence for the real guard and terminal writer.
// The physical installer, parent and executable checks are exercised by
// the coordinator's separate OfflineRun acceptance.
@(private = "file")
custody_sample :: proc() -> (jobs.Generation_Handoff, jobs.Generation_Observation) {
	handoff := jobs.Generation_Handoff{
		owner = {{125, 4300}, {0 = 1}, {0 = 2}, u32(px.geteuid())},
		session = {0 = 9}, issued = 100, deadline = 300,
	}
	p := &handoff.pin
	p.roots = {{1, 10}, {1, 11}, {1, 12}, {1, 13}}
	p.status = {
		result = .Clean, cleanup_ok = true, sidecars_ok = true,
		receipt = {root = p.roots.install, sequence = 1, current = {{0 = 1}, {0 = 2}}, transaction = {0 = 3}},
		current = {file = {1, 14}, contents = {1, 15}, macos = {1, 16}, digest = {0 = 4}},
	}
	for &member, i in p.status.current.members {member = {kind = jobs.Generation_Member_Kind(i + 1), mode = 0o755}}
	for i in ([?]int{1, 5, 7}) {
		p.status.current.members[i].digest = {0 = u8(i)}
		p.status.current.members[i].length = 20
	}
	p.status.current.members[1].mode, p.status.current.members[7].mode = 0o644, 0o644
	p.app.file = {{1, 17}, {size = 20, mode = 0o100755, uid = handoff.owner.uid}}
	p.cli.file = {{1, 18}, {size = 20, mode = 0o100755, uid = handoff.owner.uid}}
	p.app.image.path_len = copy(p.app.image.path[:], "/private/managed/Noko.app/Contents/MacOS/noko-app")
	p.cli.image.path_len = copy(p.cli.image.path[:], "/private/managed/Noko.app/Contents/MacOS/noko")
	p.app.image.dev, p.app.image.ino, p.app.image.sha = 1, 17, {0 = 10}
	p.cli.image.dev, p.cli.image.ino, p.cli.image.sha = 1, 18, {0 = 11}
	p.status.current.members[4].length, p.status.current.members[4].digest = 20, p.app.image.sha
	p.status.current.members[3].length, p.status.current.members[3].digest = 20, p.cli.image.sha
	return handoff, {
		status = p.status, app = p.app.image, cli = p.cli.image,
		names = {
			opened = p.roots, named = p.roots, tree = p.status.current.file,
			contents = p.status.current.contents, macos = p.status.current.macos,
			app_named = p.app.file, app_held = p.app.file, cli_named = p.cli.file, cli_held = p.cli.file,
			owner = handoff.owner, lease_contended = true, channel_live = true,
		},
	}
}

@(private = "file")
custody_guard :: proc(t: ^testing.T, host: ^Generation_Host, election: service.Desktop_Election) -> bool {
	handoff, observed := custody_sample()
	proof := jobs.Generation_Challenge{
		entry = .Managed, handoff = true, exact_frame = true,
		frame_session = handoff.session, reply_session = handoff.session,
		frame_owner = handoff.owner, peer = handoff.owner,
		frame_child = {126, 4400}, spawned = {126, 4400}, self = {126, 4400},
		frame_issued = handoff.issued, frame_deadline = handoff.deadline, now = 110,
		resolved_app = observed.app, names = observed.names, full = &observed,
	}
	accepted := jobs.generation_accept_handoff(&host.guard, &handoff, &observed, &proof)
	if !testing.expect_value(t, accepted.decision, jobs.Generation_Decision.Accepted) do return false
	host.acknowledged, host.control = true, .Live
	if election == .Refused {return true}
	elected := jobs.generation_election(&host.guard, handoff.session, &observed, election, {127, 4500})
	if election == .Attached {return testing.expect_value(t, elected.decision, jobs.Generation_Decision.Attached)}
	if !testing.expect_value(t, elected.decision, jobs.Generation_Decision.Accepted) do return false
	selected := observed.cli
	copy(selected.path[selected.path_len+1:], "app")
	bound := jobs.generation_sibling(&host.guard, handoff.session, &observed, &selected, true)
	return testing.expect_value(t, bound.decision, jobs.Generation_Decision.Accepted)
}
