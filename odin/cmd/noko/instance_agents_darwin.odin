#+build darwin
package main

// Agent workflows of `noko instance reload|run`
// (docs/migration/noko-instance-agents.md). The stored node settings are applied
// by odin/instancepatch or refused by name, the operator's explicit grant is
// parsed by the ordinary `workflow run` grammar, and the run goes through the
// trusted launch path of odin/runhost. This file adds no grant and no driver.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import x "../../instanceexecution"
import il "../../instanceexecution/local"
import lg "../../launchgate"
import rh "../../runhost"

INSTANCE_SETTINGS_ARENA :: il.SETTINGS_ARENA
INSTANCE_GRANT_TOKENS :: il.GRANT_TOKENS
instance_apply_settings :: il.apply_settings
instance_launch_parse :: il.launch_parse
instance_launch_fit :: proc(applied: []u8, document: string, launch: ^rh.Request, has_launch: bool, arena: mem.Allocator) -> string {
	if !has_launch { return "LaunchNotAuthorized" }
	return il.launch_fit(applied, document, launch, arena)
}

@(private = "file")
instance_write_source :: proc(fd: posix.FD, source: []u8) -> bool {
	sent := 0
	for sent < len(source) {
		n := posix.write(fd, raw_data(source[sent:]), c.size_t(len(source[sent:])))
		if n < 0 && posix.errno() == .EINTR { continue }
		if n <= 0 { return false }
		sent += int(n)
	}
	return true
}

// Run one reserved agent session. why explains a run that never started.
instance_launch_execute :: proc(
	store_root, run_root: string, session: u64, source: []u8, selected: x.Digests, launch: rh.Request,
	live: rh.Launch_Live_Proc = nil, live_ctx: rawptr = nil,
) -> (end: rh.Pinned_End, why: string) {
	// lifetime: path, cpath and croot outlive the engine run, which borrows path.
	path := fmt.aprintf("%s/run-%d.json", store_root, session)
	defer delete(path)
	cpath, cpath_err := strings.clone_to_cstring(path)
	if cpath_err != nil { return .Unstarted, "Resource" }
	defer delete(cpath)
	croot, croot_err := strings.clone_to_cstring(run_root)
	if croot_err != nil { return .Unstarted, "Resource" }
	defer delete(croot)
	fd := posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 { return .Unstarted, "IO" }
	defer posix.unlink(cpath)
	written := instance_write_source(fd, source)
	closed := posix.close(fd) == .OK
	if !written || !closed { return .Unstarted, "IO" }

	request := launch
	request.root, request.run_id, request.file = run_root, session, path
	intent, code := rh.launch_prepare(request, context.allocator)
	if code != "" { return .Unstarted, fmt.tprintf("LaunchRefused: %s", code) }
	if intent.legacy || intent.agents <= 0 || intent.plan_revision != selected.revision || intent.plan_instance != selected.instance {
		return .Unstarted, "Corrupt"
	}
	gate: lg.Gate
	lg.lg_init(&gate)
	if !lg.lg_prepare(&gate, true) || !lg.lg_publish(&gate, true) || !lg.lg_begin(&gate) ||
	   !lg.lg_identify(&gate, true) || !lg.lg_admit(&gate, true) {
		return .Unstarted, "Corrupt"
	}
	report := rh.launch_execute(&intent, &gate, live, live_ctx, context.allocator)
	// A refusal before the create leaves the gate published, where settle and
	// release answer false.
	_ = lg.lg_finish(&gate)
	_ = lg.lg_settle(&gate)
	_ = lg.lg_release(&gate)
	// The answer is the saved state, never the report.
	end = rh.pinned_observe(run_root, session, selected.revision, selected.instance)
	if end == .Unstarted {
		text := string(report.code[:report.code_len])
		why = fmt.tprintf("LaunchRefused: %s", text if text != "" else "internal")
		// Succeeds only on an empty folder.
		_ = posix.rmdir(croot)
	}
	return
}
