#+build darwin
// Native window, local profile owner and foreground desktop workflow custody.
package main

import "core:fmt"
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
	home, herr := strings.clone(string(posix.getenv("HOME")), context.allocator)
	if herr != nil {
		fmt.eprintln("noko-app: not enough memory")
		return 1
	}
	owner, election := appservice.desktop_owner_open(home, context.allocator)
	switch election {
	case .Refused:
		delete(home)
		fmt.eprintln("noko-app: desktop ownership or activation could not be confirmed")
		return 1
	case .Attached:
		delete(home)
		return 0
	case .Elected:
	}
	runtime, runtime_err := new(appmodel.Desktop_Runtime)
	if runtime_err != nil {
		_ = appservice.desktop_owner_close(owner)
		delete(home)
		fmt.eprintln("noko-app: not enough memory")
		return 1
	}
	runtime^ = {
		owner = owner, observe = appservice.desktop_owner_observe,
		selection = appservice.desktop_owner_select, change = appservice.desktop_owner_change_raw,
	}
	retain_owner := false
	defer {
		if !retain_owner {
			free(runtime)
			_ = appservice.desktop_owner_close(owner)
		}
	}
	logs, why, unreleased := open_logs(home)
	if logs < 0 {
		// The app still runs; every log event then counts as a failure.
		fmt.eprintfln("noko-app: no service log: %s", why)
	}
	if unreleased {fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)}
	// Owns logs from here on, also on failure.
	supervisor, opened, released := appservice.open_reported(logs, appservice.DEFAULT_TIMING, context.allocator)
	if !opened {
		delete(home)
		fmt.eprintln("noko-app: not enough memory")
		if !released {fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)}
		return 1
	}
	work := topics_screen.local_work_open(string(posix.getenv("XDG_CONFIG_HOME")), context.allocator)
	retain_work := false
	defer {if !retain_work {topics_screen.local_work_free(work)}}
	desktopapp.configure()
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(SCREENS[:], &sources)
	// lifetime: retain the Topics owner if the feed did not join.
	topic_detail, detail_err := new(topics_screen.Detail_Host, context.allocator)
	if detail_err != nil {return undo(supervisor, nil, nil, home, "not enough memory for Topics")}
	defer {if !retain_work {free(topic_detail, context.allocator)}}
	hub: ^appmodel.Hub
	made := false
	connections := settings_screen.connections_open(home, context.allocator)
	if fits {
		for &source in listed {
			if source.id == settings_screen.SCREEN.source.id {source = settings_screen.native_desktop_source(source)}
		}
		hub, made = appmodel.hub_create({
			home = home, local_work = work, workflow_authoring = true, connections = connections,
			topic_disclosure = topic_detail, desktop = runtime,
		}, listed, context.allocator)
	}
	settings_screen.connections_bind(connections, hub)
	if !made {
		return undo(supervisor, nil, nil, home, "the screens could not be registered", connections)
	}
	shell, created := appshell.shell_create(SCREENS[:], hub, appshell.native_desk(), context.allocator)
	if !created {
		return undo(supervisor, nil, hub, home, "the window could not be prepared", connections)
	}
	if !desktopapp.bind(shell) {return undo(supervisor, shell, hub, home, "the desktop screen adapters could not be attached", connections)}
	appshell.shell_bind_owner(shell, owner)
	if appservice.spawn(supervisor, appservice.desktop_owner_service(owner)) != .None {
		return undo(supervisor, shell, hub, home, "desktop activation could not start", connections)
	}
	table, available := desktop_jobs_start(supervisor, runtime, owner, context.allocator)
	if !available {fmt.eprintln("noko-app: local launches are unavailable. Install a matching noko beside noko-app.")}
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {
		appservice.desktop_owner_stop(owner)
		exit, said := leave(supervisor, shell, hub, home, 1, STOP_MS, connections, table)
		retain_owner, retain_work = said == NOT_STOPPED, said == NOT_STOPPED
		fmt.eprintln("noko-app: the reader could not start")
		return exit
	}
	result := appshell.shell_run(shell)
	appservice.desktop_owner_stop(owner)
	// Nothing queued starts from here on; a running action may still finish.
	abandoned := appmodel.hub_stop(hub)
	if abandoned > 0 {
		fmt.eprintfln("noko-app: %d requested actions were not run", abandoned)
	}
	if result.failure != .None {
		fmt.eprintfln("noko-app: the window stopped: %v", result.failure)
		if result.diag_len > 0 {fmt.eprintfln("noko-app: %s", string(result.diag[:result.diag_len]))}
	}
	status := 1 if result.failure != .None || abandoned > 0 else 0
	exit, said := leave(supervisor, shell, hub, home, status, STOP_MS, connections, table)
	retain_owner, retain_work = said == NOT_STOPPED, said == NOT_STOPPED
	if !retain_owner {
		retain_owner = true
		free(runtime)
		if !appservice.desktop_owner_close(owner) {
			fmt.eprintln("noko-app: desktop ownership could not be released cleanly")
			return 1
		}
	}
	return exit
}

// Creation stopped half way. No worker runs, so there is nothing to join.
undo :: proc(supervisor: ^appservice.Supervisor, shell: ^appshell.Shell, hub: ^appmodel.Hub, home: string, why: string, connections: ^settings_screen.Connections = nil) -> int {
	fmt.eprintfln("noko-app: %s", why)
	status, _ := leave(supervisor, shell, hub, home, 1, STOP_MS, connections)
	return status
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
		fmt.eprintln("noko-app: local job resources could not be released cleanly")
		status = 1
	}
	if !released {
		fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)
		return 1, LOG_UNCLOSED
	}
	return status, ""
}
