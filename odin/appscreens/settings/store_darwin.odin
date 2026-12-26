#+build darwin
// The production store: the profiles of ~/.noko/nokoapp and the workers of the
// running noko serve, over loopback.
package settings_screen

import "core:mem"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import lc "../../localconfig"
import webhost "../../webhost"
import ww "../../webworkers"
import screenprofiles "../profiles"

@(private = "file")
observe :: proc(user: rawptr, home: string, out: ^screenprofiles.Observed) {
	screenprofiles.observe(home, out, screenprofiles.release_of(user))
}

@(private = "file")
locator :: proc(home, profile: string) -> (lc.Locator, bool) {
	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !ok {return {}, false}
	loc, reason := lc.catalog_locator(root, profile)
	return loc, reason == .None
}

@(private = "file")
diagnose :: proc(user: rawptr, home, profile: string) -> (lc.Diagnosis, lc.Locator, bool) {
	loc, ok := locator(home, profile)
	if !ok {return {}, {}, false}
	return lc.diagnose(&loc), loc, true
}

@(private = "file")
legacy :: proc(user: rawptr, home: string) -> bool {
	path: [approot.MAX_PATH + 16]u8
	SUFFIX :: "/.riela"
	if len(home) + len(SUFFIX) >= len(path) {return false}
	n := copy(path[:], home)
	n += copy(path[n:], SUFFIX)
	path[n] = 0
	st: posix.stat_t
	return posix.stat(cstring(&path[0]), &st) == .OK && posix.S_ISDIR(st.st_mode)
}

@(private = "file")
change :: proc(user: rawptr, home: string, input: lc.Catalog_Input) -> lc.Catalog_Reason {
	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !ok {return .IO}
	result: lc.Catalog
	return lc.catalog_change(root, input, &result)
}

@(private = "file")
color :: proc(user: rawptr, home: string, seen: lc.Observed_Selection, color: lc.Color) -> lc.Reason {
	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !ok {return .Unsafe}
	_, reason := lc.set_observed_appearance(root, seen, color)
	return reason
}

@(private = "file")
workers :: proc(user: rawptr, home: string, s: ^webhost.Workers_Session) -> (ww.Snapshot, webhost.Workers_Fault) {
	return webhost.workers_read(home, s)
}

@(private = "file")
command :: proc(user: rawptr, home: string, s: ^webhost.Workers_Session, c: webhost.Workers_Command, seen: webhost.Workers_Observation) -> webhost.Workers_Fault {
	return webhost.workers_send_bound(home, s, c, seen)
}

native_store :: proc() -> Store {
	return Store{
		observe = observe,
		diagnose = diagnose,
		legacy = legacy,
		change = change,
		color = color,
		workers = workers,
		command = command,
	}
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := reader_open(native_store(), env.home, a)
	return r, ok
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return reader_read((^Reader)(state), full, stop, draft, problem)
}

@(private)
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	return reader_act((^Reader)(state), action)
}

@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
