#+build darwin
// The reader behind the screen. It runs on the worker thread only.
package settings_screen

import "core:mem"

import appmodel "../../appmodel"
import appservice "../../appservice"
import lc "../../localconfig"
import lw "../../localweb"
import webhost "../../webhost"
import screenfence "../fence"
import screenprofiles "../profiles"
import ww "../../webworkers"

// The store of the active profile as it was diagnosed.
@(private)
Target :: struct {
	locator:    lc.Locator,
	generation: u64, // of the catalog member
}

// What the worker buttons were last drawn from. A change to any of it gives the
// host a new stamp, so a click on an older button cannot mean something else.
@(private)
Controls :: struct {
	fault:      webhost.Workers_Fault,
	enabled:    bool,
	count:      u8,
	phase:      ww.Phase,
	generation: u64, // of the worker pool
}

// What was last seen of the host, without its token.
@(private)
Served :: struct {
	port:      u16,
	profile:   [lw.PROFILE_MAX]u8,
	profile_n: int,
	writable:  bool,
	controls:  Controls,
	observation: webhost.Workers_Observation, // of the session; 0 without one
}

// Heap allocated; it holds large values and the live token of noko serve.
Reader :: struct {
	store:     Store,
	home:      string, // lifetime: borrowed from Env, which outlives the hub
	allocator: mem.Allocator,
	last:      Profile_Part, // of the last publication
	next:      Profile_Part, // being read
	workers:   Workers_Part, // of the last publication
	stamp:     u64, // of last
	published: bool,
	target:    Target, // of last
	next_target: Target, // of next
	served:    Served,
	served_stamp: u64, // of served, from 1; 0 used up
	controls:  Controls, // of the last read, also one that was not published
	observed:  screenprofiles.Observed,
	bracket:   lc.Catalog,
	pending_create: Create_Attempt,
	readback: Create_Attempt,
	session:   webhost.Workers_Session,
	connections: ^Connections,
	connections_last: Connection_View,
	connections_stamp: u64,
	local: Local_Settings,
	local_last: Local_View,
}

reader_open :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool) {
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.home, r.allocator = store, home, a
	r.served_stamp = 1
	return r, true
}

reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	// Before the memory is freed.
	webhost.workers_session_clear(&r.session)
	free(r, r.allocator)
}

@(private)
WORKER_INDEXES :: 13 // enabled << 3 | count stays below this

@(private)
part_equal :: proc(a, b: ^Profile_Part) -> bool {
	if a.state != b.state || a.problem != b.problem || a.catalog_revision != b.catalog_revision {return false}
	if a.active != b.active || a.count != b.count || a.legacy != b.legacy {return false}
	if a.has_settings != b.has_settings || a.settings_revision != b.settings_revision || a.color != b.color {return false}
	if a.runs != b.runs || a.artifacts != b.artifacts {return false}
	for i in 0 ..< a.count {
		if a.names[i] != b.names[i] || a.generations[i] != b.generations[i] {return false}
	}
	return true
}

@(private)
refused_part :: proc(out: ^Profile_Part, problem: ^appmodel.Problem) {
	out^ = {}
	out.state = .Refused
	out.problem = problem^
}

@(private)
folder_view :: proc(settings: ^lc.Settings, key: lc.Key, status: lc.Check_Status) -> (view: Folder_View) {
	leaf, source := lc.effective(settings, key)
	view.leaf.n = u8(copy(view.leaf.buf[:], leaf))
	view.standard = source == .Default
	view.status = status
	return
}

// Gives what the session now says of the host its stamp.
@(private)
observe_served :: proc(r: ^Reader) {
	now := Served{
		port = r.session.port,
		profile = r.session.profile,
		profile_n = r.session.profile_n,
		writable = r.session.writable,
		controls = r.controls,
		observation = webhost.workers_observation(&r.session),
	}
	when MUTANT == "unbound_worker" {
		now.observation = 0
	}
	if now == r.served {return}
	r.served = now
	// Fails closed: a stamp is never used twice.
	if r.served_stamp != 0 && r.served_stamp < screenfence.MAX_STAMP {
		r.served_stamp += 1
	} else {
		r.served_stamp = 0
	}
}

@(private)
read_profiles :: proc(r: ^Reader, out: ^Profile_Part, target: ^Target) -> (fresh: bool) {
	r.store.observe(r.store.user, r.home, &r.observed)
	out^ = {}
	target^ = {}
	switch r.observed.state {
	case .Busy:
		keep_busy_profiles(r, out, target)
		return false
	case .Refused:
		refused_part(out, &r.observed.problem)
	case .Absent:
		out.state = .Absent
		out.names[0], _ = lc.profile_name(lc.CATALOG_DEFAULT_PROFILE)
		out.count = 1
	case .Ready:
		catalog := &r.observed.catalog
		out.state = .Ready
		out.catalog_revision = catalog.revision
		out.count = catalog.count
		for i in 0 ..< catalog.count {
			out.names[i] = catalog.members[i].name
			out.generations[i] = catalog.members[i].generation
		}
		active := screenprofiles.active_name(&r.observed)
		out.active, _ = lc.catalog_find(catalog, active)
		diagnosis, locator, status := r.store.diagnose(r.store.user, r.home, &r.observed, &r.bracket)
		if status == .Raced {
			if r.published {
				out^ = r.last
				target^ = r.target
			} else {
				problem: appmodel.Problem
				appmodel.problem_set(&problem, "The profiles changed while reading their settings.")
				refused_part(out, &problem)
			}
			return false
		}
		if status == .Observed && diagnosis.has_settings {
			target^ = {locator = locator, generation = catalog.members[out.active].generation}
			out.has_settings = true
			out.settings_revision = diagnosis.settings.revision
			out.color = diagnosis.settings.color
			out.runs = folder_view(&diagnosis.settings, .Run_Store, diagnosis.status[.Run_Store])
			out.artifacts = folder_view(&diagnosis.settings, .Artifact_Root, diagnosis.status[.Artifact_Root])
		}
	}
	return true
}

@(private)
keep_busy_profiles :: proc(r: ^Reader, out: ^Profile_Part, target: ^Target) {
	// Only rows that reached the screen are kept.
	keep := r.published && (r.last.state == .Ready || r.last.state == .Absent)
	when MUTANT == "busy_clears" {
		keep = false
	}
	if keep {
		out^ = r.last
		target^ = r.target
		return
	}
	problem: appmodel.Problem
	appmodel.problem_set(&problem, "The profiles are in use by another command.")
	refused_part(out, &problem)
}

// Fails only without memory: a damaged profile folder must not hide the workers,
// so its problem is in the data.
reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	fresh := read_profiles(r, &r.next, &r.next_target)
	if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
	r.next.legacy = r.store.legacy(r.store.user, r.home)

	view, fault := r.store.workers(r.store.user, r.home, &r.session)
	r.controls = {fault = fault}
	if fault == .None {
		r.controls = {enabled = view.enabled, count = view.count, phase = view.phase, generation = view.generation}
	}
	// Before the snapshot: a change that cannot be published still counts.
	observe_served(r)
	workers := Workers_Part{
		stamp = r.served_stamp,
		fault = fault,
		profile = r.session.profile,
		profile_n = r.session.profile_n,
		writable = r.session.writable,
	}
	if fault == .None {workers.view = view}

	changed := !r.published || r.next_target != r.target || !part_equal(&r.next, &r.last)
	readback := fresh && r.pending_create.ticket != 0
	connections := connection_snapshot(r.connections, connection_profile(&r.next, &r.next_target))
	local := read_local(r)
	if r.published && !changed && !readback && workers == r.workers && connections == r.connections_last && local == r.local_last {return .Unchanged}
	data, made := appmodel.draft_new(draft, Data)
	if !made {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	if changed {
		if !r.published || (r.stamp != 0 && r.stamp < screenfence.MAX_STAMP) {
			r.stamp += 1
		} else {
			r.stamp = 0
		}
		r.last = r.next
		r.target = r.next_target
	}
	r.workers = workers
	data.stamp = r.stamp
	data.profiles = r.last
	data.workers = workers
	data.local, r.local_last = local, local
	if r.connections_stamp == 0 && !r.published {
		r.connections_stamp = 1
	} else if connections != r.connections_last && r.connections_stamp != 0 {
		if r.connections_stamp < screenfence.MAX_STAMP {r.connections_stamp += 1}
		else {r.connections_stamp = 0}
	}
	data.connections, r.connections_last = connections, connections
	data.connections_stamp = r.connections_stamp
	r.published = true
	if readback {
		r.readback = r.pending_create
		r.pending_create = {}
	}
	data.creation = creation_readback(&r.readback, &r.last)
	return .Published
}

@(private)
change_catalog :: proc(r: ^Reader, op: lc.Catalog_Op, key: u64) -> Code {
	if r.last.state != .Ready {return .Stale}
	index, ok := screenfence.key_open(key, r.stamp, r.last.count)
	if !ok {return .Stale}
	if op == .Remove && index == r.last.active {return .Refused}
	input := lc.Catalog_Input{
		op = op,
		expected_revision = r.last.catalog_revision,
		expected_profile = lc.name_string(&r.last.names[r.last.active]),
		name = lc.name_string(&r.last.names[index]),
	}
	switch r.store.change(r.store.user, r.home, input) {
	case .None: return .Done
	case .Conflict: return .Stale
	case .Busy: return .Busy
	case .Uncertain: return .Uncertain
	case .Invalid_Operation, .Exhausted: return .Refused
	case .IO: return .Failed
	}
	return .Failed
}

@(private)
change_color :: proc(r: ^Reader, key: u64) -> Code {
	index, ok := screenfence.key_open(key, r.stamp, 4)
	if !ok || index < 1 || !r.last.has_settings {return .Stale}
	// The catalog must still be the one the target was diagnosed in: a profile
	// of the same name may be another store.
	r.store.observe(r.store.user, r.home, &r.observed)
	#partial switch r.observed.state {
	case .Ready:
	case .Busy: return .Busy
	case: return .Stale
	}
	name := lc.name_string(&r.last.names[r.last.active])
	catalog := &r.observed.catalog
	if catalog.revision != r.last.catalog_revision || screenprofiles.active_name(&r.observed) != name {return .Stale}
	member, found := lc.catalog_find(catalog, name)
	if !found || catalog.members[member].generation != r.target.generation {return .Stale}
	// lifetime: seen.active borrows from r.last for this call.
	seen := lc.Observed_Selection{catalog_revision = r.last.catalog_revision, active = name, generation = r.target.generation, settings_revision = r.last.settings_revision}
	when MUTANT == "unseen_color" {
		seen.catalog_revision, seen.generation = 0, 0
	}
	#partial switch r.store.color(r.store.user, r.home, seen, lc.Color(index)) {
	case .None: return .Done
	case .Stale, .Bad_Profile, .Missing: return .Stale
	case .Busy: return .Busy
	case .Uncertain: return .Uncertain
	}
	return .Failed
}

@(private)
send :: proc(r: ^Reader, command: webhost.Workers_Command) -> Code {
	// The host of the stamp that the key opened, read before the call.
	seen := r.served.observation
	when MUTANT == "unbound_worker" {
		seen = webhost.workers_observation(&r.session)
	}
	fault := r.store.command(r.store.user, r.home, &r.session, command, seen)
	// The command may have cleared or replaced the session. Stamp that before the
	// next read can put back what was there.
	observe_served(r)
	switch fault {
	case .None: return .Done
	case .Not_Running: return .Not_Running
	case .Not_Enabled, .Read_Only: return .Not_Allowed
	// The host is not the one that was on screen. Nothing was repeated: the next
	// read gives a new stamp.
	case .Refused: return .Stale
	case .Conflict: return .Conflict
	case .Timeout, .Invalid_Reply: return .Uncertain
	case .Unavailable: return .Failed
	}
	return .Failed
}

// A command goes only to the host and controls that were on screen: the key
// carries the stamp of that observation. A read or a command since then may have
// replaced the session or changed what the buttons mean. The command names the
// observed host, so send refuses one that replaced it since.
@(private)
change_workers :: proc(r: ^Reader, verb: u8, key: u64) -> Code {
	observe_served(r)
	index, ok := screenfence.key_open(key, r.served_stamp, WORKER_INDEXES)
	if !ok {return .Stale}
	switch verb {
	case VERB_WORKERS:
		count := u8(index & 7)
		if count < 1 || count > 4 {return .Failed}
		return send(r, {verb = .Write, setting = {enabled = index >> 3 == 1, count = count}})
	case VERB_START:
		if index != 0 {return .Failed}
		return send(r, {verb = .Start})
	}
	if index != 0 {return .Failed}
	return send(r, {verb = .Stop})
}

reader_act :: proc(r: ^Reader, action: appmodel.Action, stop: ^appservice.Signal = nil) -> u8 {
	if result, handled := reader_local_act(r, action, stop); handled {return result}
	if action.verb == VERB_CONNECTION {
		return u8(connection_dispatch(r.connections, action, r.connections_stamp, connection_profile(&r.last, &r.target)))
	}
	switch action.verb {
	case VERB_CREATE:
		when MUTANT != "drop_create" {
			return u8(create_profile(r, action))
		}
	case VERB_USE:
		return u8(change_catalog(r, .Switch, action.key))
	case VERB_REMOVE:
		return u8(change_catalog(r, .Remove, action.key))
	case VERB_COLOR:
		return u8(change_color(r, action.key))
	case VERB_WORKERS, VERB_START, VERB_STOP:
		return u8(change_workers(r, action.verb, action.key))
	}
	return appmodel.CODE_UNSUPPORTED
}
