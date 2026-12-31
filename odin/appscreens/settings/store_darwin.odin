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

// Compose the native wrapper when a desktop owner is present. Reader and
// Store stay available to the ordinary offscreen and serve-only fixtures.
native_desktop_source :: proc(source: appmodel.Source) -> appmodel.Source {
	source := source
	source.open = desktop_settings_open
	source.read = desktop_settings_read
	source.act = desktop_settings_act
	source.close = desktop_settings_close
	source.selection_changed = native_selection_changed
	return source
}

@(private = "file")
Desktop_Settings :: struct {
	reader: ^Reader,
	runtime: ^appmodel.Desktop_Runtime,
}

// The native Settings desktop_act binding can recover the reader from its
// wrapped Source state during Process composition.
@(private)
desktop_settings_reader :: proc(state: rawptr) -> ^Reader {
	return (^Desktop_Settings)(state).reader
}

@(private = "file")
desktop_settings_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	r, ok := source_open(env, a)
	if !ok {return nil, false}
	settings, err := new(Desktop_Settings, a)
	if err != nil {
		source_close(r)
		return nil, false
	}
	settings^ = {(^Reader)(r), env.desktop}
	reader_attach_local(settings.reader, {env.desktop})
	return settings, true
}

@(private = "file")
desktop_settings_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	return source_read(desktop_settings_reader(state), full, stop, draft, problem)
}

@(private = "file")
desktop_settings_close :: proc(state: rawptr) {
	settings := (^Desktop_Settings)(state)
	a := settings.reader.allocator
	source_close(settings.reader)
	free(settings, a)
}

@(private = "file")
desktop_settings_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	settings := (^Desktop_Settings)(state)
	r, runtime := settings.reader, settings.runtime
	if runtime == nil || runtime.change == nil {return reader_act(r, action, stop)}
	switch action.verb {
	case VERB_USE, VERB_REMOVE, VERB_CREATE:
		call := Profile_Action{reader = r, runtime = runtime, action = action, code = u8(Code.Stale)}
		_ = runtime.change(runtime.owner, &call, profile_action)
		if appmodel.desktop_observe(runtime) != action.selection {native_selection_changed(settings)}
		return call.code
	case:
		return reader_act(r, action, stop)
	}
}

@(private = "file")
Profile_Action :: struct {reader: ^Reader, runtime: ^appmodel.Desktop_Runtime, action: appmodel.Action, code: u8}

@(private = "file")
profile_action :: proc(data: rawptr) -> bool {
	call := (^Profile_Action)(data)
	if appmodel.desktop_observe(call.runtime) != call.action.selection {return false}
	call.code = reader_act(call.reader, call.action)
	return true
}

// The native composition calls this on the feed thread when the selection
// generation changes. Keep the profile-create readback and fence counters.
@(private = "file")
native_selection_changed :: proc(state: rawptr) {
	r := desktop_settings_reader(state)
	connection_cancel(r.connections, true)
	r.target = {}
	r.last.catalog_revision = -1 // force a publication with a fresh reader fence
}


@(private)
source_close :: proc(state: rawptr) {
	reader_close((^Reader)(state))
}
