#+build darwin
// Native window, local profile owner and foreground desktop workflow custody.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import desktopapp "../../desktopapp"
import jobs "../../desktopjobs"
import helpout "../../helpout"
import topics_screen "../../appscreens/topics"
import settings_screen "../../appscreens/settings"

USAGE :: "usage: noko-app [--help]"
STOP_MS :: 3000
@(private)
LOG_UNCLOSED :: "a log folder could not be closed"
@(private)
NOT_STOPPED :: "a service did not stop"
@(private)
JOBS_UNRELEASED :: "local job resources could not be released cleanly"

main :: proc() {
	os.exit(run(os.args[1:]))
}

// Arguments are checked before anything starts.
run :: proc(args: []string) -> int {
	if len(args) == 1 && args[0] == "--help" {
		return helpout.write_help(USAGE + "\n", "noko-app: error: writing the result failed\n")
	}
	if len(args) != 0 {
		fmt.eprintln(USAGE)
		return 2
	}
	host, launch, fault := generation_open(context.allocator)
	if launch == .Refused {
		fmt.eprintfln("noko-app: desktop launch was refused: %v", fault)
		return 1
	}
	exit, terminal, retained := run_desktop(host)
	return settle_generation(&host, terminal, exit, retained)
}

settle_generation :: proc(host: ^^Generation_Host, terminal: Generation_Terminal, status: int, retained: bool) -> int {
	if retained {return status}
	exit := status
	if terminal != .None && !generation_finish(host^, terminal) {
		fmt.eprintln("noko-app: managed launch settlement failed")
		exit = 1
	}
	if !generation_close(host) {
		fmt.eprintln("noko-app: managed launch custody could not be released cleanly")
		exit = 1
	}
	return exit
}

// The first full cut precedes any profile access. The second uses a fresh
// observation and the actual result of the profile rendezvous.
desktop_elect :: proc(home: string, host: ^Generation_Host, a: mem.Allocator) -> (
	^appservice.Desktop_Owner, appservice.Desktop_Election,
) {
	if host == nil {return appservice.desktop_owner_open(home, a)}
	guard, session := generation_handle(host)
	before, seen := generation_observe(host)
	if !seen || jobs.generation_startup_check(guard, session, .Election, &before).decision != .Accepted {
		return nil, .Refused
	}
	owner, election := appservice.desktop_owner_open(home, a)
	after, _ := generation_observe(host)
	// The current profile rendezvous checks the incumbent's incarnation and
	// reply against the lock and READY record. It supplies no PID/birth pair.
	// An absent process identity keeps incumbent reconciliation fenced.
	decision := jobs.generation_election(guard, session, &after, election)
	switch election {
	case .Refused:
	case .Attached:
		if decision.decision == .Attached {return nil, .Attached}
	case .Elected:
		if decision.decision == .Accepted && owner != nil {return owner, .Elected}
	}
	if owner != nil && !appservice.desktop_owner_close(owner) {
		fmt.eprintln("noko-app: desktop ownership could not be released cleanly")
	}
	return nil, .Refused
}

run_desktop :: proc(host: ^Generation_Host) -> (int, Generation_Terminal, bool) {
	a := context.allocator
	home_text: string
	approved_home: Generation_Path
	if host == nil {
		home_text = string(posix.getenv("HOME"))
	} else {
		path, fits := generation_child_path(&host.run_path, "/home")
		if !fits {return 1, .None, false}
		approved_home = path
		home_text = generation_path_text(&approved_home)
	}
	home, err := strings.clone(home_text, a)
	if err != nil {
		fmt.eprintln("noko-app: not enough memory")
		return 1, .None, false
	}
	owner, election := desktop_elect(home, host, a)
	switch election {
	case .Refused:
		delete(home, a)
		fmt.eprintln("noko-app: desktop ownership or activation could not be confirmed")
		return 1, .None, false
	case .Attached:
		delete(home, a)
		return 0, (.Attached if host != nil else .None), false
	case .Elected:
	}
	runtime, runtime_err := new(appmodel.Desktop_Runtime, a)
	if runtime_err != nil {
		if !appservice.desktop_owner_close(owner) {
			fmt.eprintln("noko-app: desktop ownership could not be released cleanly")
		}
		delete(home, a)
		fmt.eprintln("noko-app: not enough memory")
		return 1, .None, false
	}
	if host != nil {host.profile_owner = owner}
	runtime^ = {
		owner = owner, observe = appservice.desktop_owner_observe,
		selection = appservice.desktop_owner_select, change = appservice.desktop_owner_change_raw,
		managed = host != nil,
	}
	exit, said, bound := run_elected(home, host, owner, runtime)
	if said == NOT_STOPPED {return exit, .None, true}
	free(runtime, a)
	if host != nil {host.profile_owner = nil}
	owner_released := appservice.desktop_owner_close(owner)
	delete(home, a)
	if !owner_released {
		fmt.eprintln("noko-app: desktop ownership could not be released cleanly")
		return 1, .None, false
	}
	terminal := Generation_Terminal.Joined if host != nil && bound && exit == 0 && said == "" else .None
	return exit, terminal, false
}

// The caller owns the profile owner and runtime. The supervisor consumes its
// own log descriptor. The rest of this state is consumed only after join.
Desktop_Services :: struct {
	supervisor: ^appservice.Supervisor,
	table: ^jobs.Jobs,
	hub: ^appmodel.Hub,
	shell: ^appshell.Shell,
	connections: ^settings_screen.Connections,
}

run_elected :: proc(home: string, host: ^Generation_Host, owner: ^appservice.Desktop_Owner,
	runtime: ^appmodel.Desktop_Runtime) -> (int, string, bool) {
	logs, why, unreleased := open_logs(home)
	if logs < 0 {
		fmt.eprintfln("noko-app: no service log: %s", why)
	}
	if unreleased {
		fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)
		if host != nil {return 1, LOG_UNCLOSED, false}
	}
	supervisor, opened, released := appservice.open_reported(logs, appservice.DEFAULT_TIMING, context.allocator)
	if !opened {
		fmt.eprintln("noko-app: not enough memory")
		if !released {fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)}
		return 1, "", false
	}
	state := Desktop_Services{supervisor = supervisor}
	// lifetime: the hub may borrow these allocations until it physically joins.
	work := topics_screen.local_work_open(string(posix.getenv("XDG_CONFIG_HOME")), context.allocator)
	topic_detail, detail_err := new(topics_screen.Detail_Host, context.allocator)
	status := 1
	if detail_err != nil {
		fmt.eprintln("noko-app: not enough memory for Topics")
	} else {
		status = desktop_services_run(&state, home, host, owner, runtime, work, topic_detail)
	}
	if state.hub != nil {appmodel.hub_stop(state.hub)}
	appservice.desktop_owner_stop(owner)
	bound := state.table != nil
	// The profile owner still borrows HOME. run_desktop frees it after close.
	exit, said := leave(supervisor, state.shell, state.hub, "", status, STOP_MS, state.connections, state.table)
	if said != NOT_STOPPED {
		topics_screen.local_work_free(work)
		if topic_detail != nil {free(topic_detail, context.allocator)}
	}
	return exit, said, bound
}

desktop_services_run :: proc(state: ^Desktop_Services, home: string, host: ^Generation_Host, owner: ^appservice.Desktop_Owner,
	runtime: ^appmodel.Desktop_Runtime, work: ^topics_screen.Local_Work, topic_detail: ^topics_screen.Detail_Host) -> int {
	a := context.allocator
	if host != nil {
		available: bool
		state.table, available = desktop_jobs_start(state.supervisor, runtime, owner, host, a)
		if !available {
			fmt.eprintln("noko-app: the approved local jobs could not start")
			return 1
		}
	}
	desktopapp.configure()
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(SCREENS[:], &sources)
	made := false
	state.connections = settings_screen.connections_open(home, a)
	if fits {
		for &source in listed {
			if source.id == settings_screen.SCREEN.source.id {source = settings_screen.native_desktop_source(source)}
		}
		state.hub, made = appmodel.hub_create({
			home = home, local_work = work, workflow_authoring = true, connections = state.connections,
			topic_disclosure = topic_detail, desktop = runtime,
		}, listed, a)
	}
	settings_screen.connections_bind(state.connections, state.hub)
	if !made {
		fmt.eprintln("noko-app: the screens could not be registered")
		return 1
	}
	created: bool
	state.shell, created = appshell.shell_create(SCREENS[:], state.hub, appshell.native_desk(), a)
	if !created {
		fmt.eprintln("noko-app: the window could not be prepared")
		return 1
	}
	if !desktopapp.bind(state.shell) {
		fmt.eprintln("noko-app: the desktop screen adapters could not be attached")
		return 1
	}
	appshell.shell_bind_owner(state.shell, owner)
	if host != nil {appshell.shell_bind_stop(state.shell, host, desktop_generation_running)}
	if appservice.spawn(state.supervisor, appservice.desktop_owner_service(owner)) != .None {
		fmt.eprintln("noko-app: desktop activation could not start")
		return 1
	}
	if host == nil {
		available: bool
		state.table, available = desktop_jobs_start(state.supervisor, runtime, owner, nil, a)
		if !available {
			fmt.eprintln("noko-app: local launches are unavailable. Install a matching noko beside noko-app.")
		}
	}
	if appservice.spawn(state.supervisor, appmodel.hub_service(state.hub)) != .None {
		fmt.eprintln("noko-app: the reader could not start")
		return 1
	}
	result := appshell.shell_run(state.shell)
	abandoned := appmodel.hub_stop(state.hub)
	if abandoned > 0 {
		fmt.eprintfln("noko-app: %d requested actions were not run", abandoned)
	}
	if result.failure != .None {
		fmt.eprintfln("noko-app: the window stopped: %v", result.failure)
		if result.diag_len > 0 {fmt.eprintfln("noko-app: %s", string(result.diag[:result.diag_len]))}
	}
	return 1 if result.failure != .None || abandoned > 0 else 0
}

// Joins the services, then frees their owners once: supervisor, shell, hub and
// home, which the caller must not use after a status that is not from
// NOT_STOPPED. said is the cleanup failure that was printed, "" for none; it
// makes the exit fail and is not the answer of the join.
leave :: proc(supervisor: ^appservice.Supervisor, shell: ^appshell.Shell, hub: ^appmodel.Hub, home: string, status, grace_ms: int, connections: ^settings_screen.Connections = nil, table: ^jobs.Jobs = nil) -> (exit: int, said: string) {
	status := status
	jobs.drain(table)
	joined, released := appservice.shutdown_reported(supervisor, grace_ms)
	if !joined {
		// The worker may still use the hub and HOME: free nothing.
		fmt.eprintfln("noko-app: %s", NOT_STOPPED)
		return 1, NOT_STOPPED
	}
	settings_screen.connections_close(connections)
	appshell.shell_destroy(shell)
	appmodel.hub_destroy(hub)
	jobs_released := jobs.destroy(table)
	delete(home)
	if !jobs_released {
		fmt.eprintfln("noko-app: %s", JOBS_UNRELEASED)
	}
	if !released {
		fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)
		return 1, LOG_UNCLOSED
	}
	if !jobs_released {return 1, JOBS_UNRELEASED}
	return status, ""
}
