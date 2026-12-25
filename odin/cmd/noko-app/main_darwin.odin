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

USAGE :: "usage: noko-app [--help]"
STOP_MS :: 3000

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
	logs, why := open_logs(home)
	if logs < 0 {
		// The app still runs; every log event then counts as a failure.
		fmt.eprintfln("noko-app: no service log: %s", why)
	}
	// Owns logs from here on, also on failure.
	supervisor, opened := appservice.open(logs, appservice.DEFAULT_TIMING, context.allocator)
	if !opened {
		delete(home)
		fmt.eprintln("noko-app: not enough memory")
		return 1
	}
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(SCREENS[:], &sources)
	hub: ^appmodel.Hub
	made := false
	if fits {hub, made = appmodel.hub_create({home = home}, listed, context.allocator)}
	if !made {
		return undo(supervisor, nil, nil, home, "the screens could not be registered")
	}
	shell, created := appshell.shell_create(SCREENS[:], hub, appshell.native_desk(), context.allocator)
	if !created {
		return undo(supervisor, nil, hub, home, "the window could not be prepared")
	}
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {
		return undo(supervisor, shell, hub, home, "the reader could not start")
	}
	result := appshell.shell_run(shell)
	// Nothing queued starts from here on; a running action may still finish.
	abandoned := appmodel.hub_stop(hub)
	if abandoned > 0 {
		fmt.eprintfln("noko-app: %d requested actions were not run", abandoned)
	}
	if !appservice.shutdown(supervisor, STOP_MS) {
		// The worker may still use the hub and HOME: free nothing.
		fmt.eprintln("noko-app: a service did not stop")
		return 1
	}
	appshell.shell_destroy(shell)
	appmodel.hub_destroy(hub)
	delete(home)
	if result.failure != .None {
		fmt.eprintfln("noko-app: the window stopped: %v", result.failure)
		if result.diag_len > 0 {fmt.eprintfln("noko-app: %s", string(result.diag[:result.diag_len]))}
		return 1
	}
	return 1 if abandoned > 0 else 0
}

// Creation stopped half way. No worker runs, so there is nothing to join.
undo :: proc(supervisor: ^appservice.Supervisor, shell: ^appshell.Shell, hub: ^appmodel.Hub, home: string, why: string) -> int {
	fmt.eprintfln("noko-app: %s", why)
	_ = appservice.shutdown(supervisor, STOP_MS)
	appshell.shell_destroy(shell)
	appmodel.hub_destroy(hub)
	delete(home)
	return 1
}
