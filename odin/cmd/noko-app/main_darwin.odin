#+build darwin
// noko-app: a window and a status item over the runs of the default run store.
// Composition only: HOME, the log folder and the exit status.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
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
		fmt.println(USAGE)
		return 0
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
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(SCREENS[:], &sources)
	// lifetime: retain the Topics owner if the feed did not join.
	topic_detail, detail_err := new(topics_screen.Detail_Host, context.allocator)
	if detail_err != nil {return undo(supervisor, nil, nil, home, "not enough memory for Topics")}
	defer {if !retain_work {free(topic_detail, context.allocator)}}
	hub: ^appmodel.Hub
	made := false
	connections := settings_screen.connections_open(home, context.allocator)
	if fits {hub, made = appmodel.hub_create({home = home, local_work = work, workflow_authoring = true, connections = connections, topic_disclosure = topic_detail}, listed, context.allocator)}
	settings_screen.connections_bind(connections, hub)
	if !made {
		return undo(supervisor, nil, nil, home, "the screens could not be registered", connections)
	}
	shell, created := appshell.shell_create(SCREENS[:], hub, appshell.native_desk(), context.allocator)
	if !created {
		return undo(supervisor, nil, hub, home, "the window could not be prepared", connections)
	}
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {
		return undo(supervisor, shell, hub, home, "the reader could not start", connections)
	}
	result := appshell.shell_run(shell)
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
	exit, said := leave(supervisor, shell, hub, home, status, STOP_MS, connections)
	retain_work = said == NOT_STOPPED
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
leave :: proc(supervisor: ^appservice.Supervisor, shell: ^appshell.Shell, hub: ^appmodel.Hub, home: string, status, grace_ms: int, connections: ^settings_screen.Connections = nil) -> (exit: int, said: string) {
	joined, released := appservice.shutdown_reported(supervisor, grace_ms)
	if !joined {
		// The worker may still use the hub and HOME: free nothing.
		fmt.eprintfln("noko-app: %s", NOT_STOPPED)
		return 1, NOT_STOPPED
	}
	settings_screen.connections_close(connections)
	appshell.shell_destroy(shell)
	appmodel.hub_destroy(hub)
	delete(home)
	if !released {
		fmt.eprintfln("noko-app: %s", LOG_UNCLOSED)
		return 1, LOG_UNCLOSED
	}
	return status, ""
}
