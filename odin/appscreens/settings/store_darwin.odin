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
diagnose :: proc(user: rawptr, home: string, seen: ^screenprofiles.Observed, scratch: ^lc.Catalog) -> (lc.Diagnosis, lc.Locator, Diagnosis_Status) {
	loc, ok := locator(home, screenprofiles.active_name(seen))
	diagnosis: lc.Diagnosis
	if ok {diagnosis = lc.diagnose(&loc)}
	buf: [approot.MAX_PATH]u8
	root, located := screenprofiles.root(home, buf[:])
	if !located || lc.catalog_observe(root, scratch) != .None || scratch^ != seen.catalog {return {}, {}, .Raced}
	if !ok {return {}, {}, .Unavailable}
	return diagnosis, loc, .Observed
}

@(private = "file")
create :: proc(user: rawptr, home: string, bootstrap: bool, input: lc.Catalog_Input, a: mem.Allocator) -> Create_Result {
	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !ok {return {code = .Refused}}
	scratch, err := new(screenprofiles.Observed, a)
	if err != nil {return {code = .Failed}}
	defer free(scratch, a)
	if bootstrap {
		#partial switch screenprofiles.bootstrap(home, scratch, screenprofiles.release_of(user)) {
		case .None:
		case .Exists: return {code = .Stale}
		case .Busy: return {code = .Busy}
		case .Uncertain: return {code = .Uncertain}
		case .Unsafe: return {code = .Refused}
		case: return {code = .Failed}
		}
	}
	catalog := &scratch.catalog
	switch lc.catalog_change(root, input, catalog) {
	case .None:
		index, found := lc.catalog_find(catalog, input.name)
		if !found || catalog.members[index].generation == 0 {return {code = .Failed}}
		return {code = .Done, revision = catalog.revision, generation = catalog.members[index].generation}
	case .Conflict: return {code = .Stale}
	case .Busy: return {code = .Busy}
	case .Uncertain: return {code = .Uncertain}
	case .Invalid_Operation, .Exhausted: return {code = .Refused}
	case .IO: return {code = .Failed}
	}
	return {code = .Failed}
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
		create = create,
		color = color,
		workers = workers,
		command = command,
	}
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := reader_open(native_store(), env.home, a)
	if ok {r.connections = (^Connections)(env.connections)}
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
