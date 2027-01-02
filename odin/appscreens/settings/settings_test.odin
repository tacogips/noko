#+test
#+build darwin
package settings_screen

import "core:c"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import barcheck "../../appshell/barcheck"
import decide "../../appshell/decide"
import approot "../../approot"
import lc "../../localconfig"
import webhost "../../webhost"
import ww "../../webworkers"
import screenfence "../fence"
import screenprofiles "../profiles"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
Fake :: struct {
	state:          screenprofiles.State,
	names:          [dynamic]string, // ascending
	active:         string,
	revision:       i64,
	settings:       u64, // settings revision
	color:          lc.Color,
	legacy_present: bool,
	view:           ww.Snapshot,
	fault:          webhost.Workers_Fault,
	writable:       bool,
	down:           bool, // nobody listens: the session is cleared
	port:           u16,
	served:         string, // the profile of the host, "" for default
	generation:     u64, // of every catalog member
	diagnose_calls: int,
	diagnose_raced: bool,
	change_calls:   int,
	op:             lc.Catalog_Op,
	op_revision:    i64,
	op_profile:     lc.Profile_Name,
	op_name:        lc.Profile_Name,
	color_calls:    int,
	color_change:   lc.Appearance_Change,
	color_profile:  lc.Profile_Name,
	color_seen:     lc.Observed_Selection, // active is in color_profile
	color_reply:    lc.Reason, // other than None: what the store answers
	observation:    webhost.Workers_Observation, // of the host on the port
	command_seen:   webhost.Workers_Observation,
	command_calls:  int,
	command:        webhost.Workers_Command,
	after:          After, // what the next commands do to the session
}

@(private)
After :: enum u8 {
	Keep,
	Clear, // the host is gone: the session is cleared
	Replace, // another host answered on the port
	Refuse, // the host is not the observed one
}

@(private)
name_of :: proc(s: string) -> lc.Profile_Name {
	name, _ := lc.profile_name(s)
	return name
}

@(private = "file")
fake_observe :: proc(user: rawptr, home: string, out: ^screenprofiles.Observed) {
	f := (^Fake)(user)
	out^ = {}
	lc.catalog_initial(&out.catalog)
	out.state = f.state
	switch f.state {
	case .Ready:
		out.catalog.revision = f.revision
		out.catalog.count = len(f.names)
		for name, i in f.names {
			out.catalog.members[i] = {name = name_of(name), generation = f.generation}
		}
		out.catalog.active = name_of(f.active)
	case .Refused:
		appmodel.problem_set(&out.problem, "The profiles folder cannot be read.")
	case .Absent, .Busy:
	}
}

@(private = "file")
fake_diagnose :: proc(user: rawptr, home: string, seen: ^screenprofiles.Observed, scratch: ^lc.Catalog) -> (d: lc.Diagnosis, at: lc.Locator, status: Diagnosis_Status) {
	profile := screenprofiles.active_name(seen)
	f := (^Fake)(user)
	f.diagnose_calls += 1
	if f.diagnose_raced {return {}, {}, .Raced}
	d.has_settings = true
	d.settings.revision = f.settings
	d.settings.color = f.color
	d.status[.Run_Store] = .Ready
	d.status[.Artifact_Root] = .Missing
	at.name_n = u8(copy(at.name[:], profile))
	return d, at, .Observed
}

@(private = "file")
fake_legacy :: proc(user: rawptr, home: string) -> bool {
	return (^Fake)(user).legacy_present
}

@(private = "file")
fake_change :: proc(user: rawptr, home: string, input: lc.Catalog_Input) -> lc.Catalog_Reason {
	f := (^Fake)(user)
	f.change_calls += 1
	f.op, f.op_revision = input.op, input.expected_revision
	f.op_profile, f.op_name = name_of(input.expected_profile), name_of(input.name)
	if input.expected_revision != f.revision {return .Conflict}
	f.revision += 1
	for name, i in f.names {
		if name != input.name {continue}
		if input.op == .Switch {f.active = name}
		if input.op == .Remove {ordered_remove(&f.names, i)}
		break
	}
	return .None
}

@(private = "file")
fake_color :: proc(user: rawptr, home: string, seen: lc.Observed_Selection, color: lc.Color) -> lc.Reason {
	f := (^Fake)(user)
	f.color_calls += 1
	f.color_change = {color = color, expected = seen.settings_revision}
	f.color_profile = name_of(seen.active)
	f.color_seen = seen
	f.color_seen.active = ""
	if f.color_reply != .None {return f.color_reply}
	// The active profile, and only at the revision it had.
	if seen.active != f.active || seen.settings_revision != f.settings {return .Stale}
	f.settings += 1
	f.color = color
	return .None
}

@(private = "file")
fake_workers :: proc(user: rawptr, home: string, s: ^webhost.Workers_Session) -> (ww.Snapshot, webhost.Workers_Fault) {
	f := (^Fake)(user)
	if f.down {
		webhost.workers_session_clear(s)
		return {}, .Not_Running
	}
	s.port = f.port
	s.writable = f.writable
	s.profile = {}
	s.profile_n = copy(s.profile[:], f.served if f.served != "" else "default")
	if f.fault != .None {return {}, f.fault}
	s.ready = true
	s.observation = f.observation
	return f.view, .None
}

@(private = "file")
fake_command :: proc(user: rawptr, home: string, s: ^webhost.Workers_Session, c: webhost.Workers_Command, seen: webhost.Workers_Observation) -> webhost.Workers_Fault {
	f := (^Fake)(user)
	f.command_calls += 1
	f.command = c
	f.command_seen = seen
	switch f.after {
	case .Keep:
	case .Clear:
		webhost.workers_session_clear(s)
		return .Not_Running
	case .Replace:
		s.profile = {}
		s.profile_n = copy(s.profile[:], "b")
		return .Conflict
	case .Refuse:
		return .Refused
	}
	return .None
}

@(private)
store_of :: proc(f: ^Fake) -> Store {
	return {
		user = f,
		observe = fake_observe,
		diagnose = fake_diagnose,
		legacy = fake_legacy,
		change = fake_change,
		color = fake_color,
		workers = fake_workers,
		command = fake_command,
	}
}

@(private)
fake_make :: proc(names: []string, active := "default", a := context.allocator) -> (Fake, bool) {
	f := Fake{state = .Ready, active = active, revision = 5, settings = 7, color = .Dark, fault = .Not_Running, observation = 1}
	f.names = make([dynamic]string, a)
	for name in names {
		n, err := append(&f.names, name)
		if err != nil || n != 1 {
			delete(f.names)
			return {}, false
		}
	}
	return f, true
}

// Allocates from backing until left runs out.
@(private)
Limited :: struct {
	backing: mem.Allocator,
	left:    int, // allocations that still succeed
	failed:  bool,
}

@(private = "file")
limited_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	l := (^Limited)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if l.left == 0 {
			l.failed = true
			return nil, .Out_Of_Memory
		}
		l.left -= 1
	}
	return l.backing.procedure(l.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(private)
limited :: proc(l: ^Limited) -> mem.Allocator {
	return {procedure = limited_proc, data = l}
}

@(private)
fake_done :: proc(f: ^Fake) {
	delete(f.names)
}

@(private)
Read :: struct {
	status: appmodel.Read_Status,
	data:   ^Data, // nil unless published
}

@(private)
read :: proc(r: ^Reader) -> (out: Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	problem: appmodel.Problem
	out.status = reader_read(r, false, nil, &draft, &problem)
	if out.status == .Published {out.data = (^Data)(draft.data)}
	return
}

@(private = "file")
no_memory :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// A read whose snapshot cannot be made.
@(private)
read_broken :: proc(r: ^Reader) -> appmodel.Read_Status {
	draft := appmodel.Draft{allocator = {procedure = no_memory}}
	problem: appmodel.Problem
	return reader_read(r, false, nil, &draft, &problem)
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> (^Reader, bool) {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	if !testing.expect(t, ok) {return nil, false}
	return r, true
}

@(private = "file")
act :: proc(r: ^Reader, verb: u8, key: u64) -> Code {
	return Code(reader_act(r, {verb = verb, key = key}))
}

@(private = "file")
problem_of :: proc(part: ^Profile_Part) -> string {
	return string(part.problem.text[:part.problem.n])
}

@(private = "file")
name_at :: proc(part: ^Profile_Part, i: int) -> string {
	return lc.name_string(&part.names[i])
}

@(test)
profiles_read :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work"}, "work")
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.legacy_present = true
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	part := &got.data.profiles
	testing.expect_value(t, got.data.stamp, u64(1))
	testing.expect_value(t, part.state, screenprofiles.State.Ready)
	testing.expect_value(t, part.catalog_revision, i64(5))
	testing.expect_value(t, part.count, 2)
	testing.expect_value(t, part.active, 1)
	testing.expect_value(t, name_at(part, 0), "default")
	testing.expect_value(t, name_at(part, 1), "work")
	testing.expect(t, part.has_settings)
	testing.expect_value(t, part.settings_revision, u64(7))
	testing.expect_value(t, part.color, lc.Color.Dark)
	testing.expect(t, part.legacy)
	testing.expect_value(t, lc.leaf_string(&part.runs.leaf), "runs")
	testing.expect(t, part.runs.standard)
	testing.expect_value(t, part.runs.status, lc.Check_Status.Ready)
	testing.expect_value(t, lc.leaf_string(&part.artifacts.leaf), "artifacts")
	testing.expect_value(t, part.artifacts.status, lc.Check_Status.Missing)
}

@(test)
absent_profiles :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.state = .Absent
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	got := read(r)
	part := &got.data.profiles
	testing.expect_value(t, part.state, screenprofiles.State.Absent)
	testing.expect_value(t, part.count, 1)
	testing.expect_value(t, name_at(part, 0), "default")
	testing.expect(t, !part.has_settings)
	testing.expect_value(t, f.diagnose_calls, 0)
	create_transport_cases(t)
}

@(test)
busy_keeps_profiles :: proc(t: ^testing.T) {
	create_reader_cases(t)
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.state = .Busy
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	first := read(r)
	testing.expect_value(t, first.data.profiles.state, screenprofiles.State.Refused)
	testing.expect_value(t, problem_of(&first.data.profiles), "The profiles are in use by another command.")
	f.state = .Ready
	second := read(r)
	testing.expect_value(t, second.data.profiles.count, 2)
	f.state = .Busy
	third := read(r)
	testing.expect_value(t, third.status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, r.last.state, screenprofiles.State.Ready)
	testing.expect_value(t, r.last.count, 2)

	// Rows that never reached the screen are not kept: a busy catalog is said.
	for state in ([?]screenprofiles.State{.Ready, .Absent}) {
		f.state = state
		fresh, made := opened(t, &f)
		if !made {continue}
		defer reader_close(fresh)
		testing.expect_value(t, read_broken(fresh), appmodel.Read_Status.Failed)
		f.state = .Busy
		busy := read(fresh)
		if !testing.expect(t, busy.data != nil) {continue}
		testing.expect_value(t, busy.data.profiles.state, screenprofiles.State.Refused)
		testing.expect_value(t, problem_of(&busy.data.profiles), "The profiles are in use by another command.")
		// Published rows are.
		f.state = state
		shown := read(fresh)
		if !testing.expect(t, shown.data != nil) {continue}
		testing.expect_value(t, shown.data.profiles.state, state)
		f.state = .Busy
		testing.expect_value(t, read(fresh).status, appmodel.Read_Status.Unchanged)
		testing.expect_value(t, fresh.last.state, state)
		testing.expect_value(t, fresh.last.count, 2 if state == .Ready else 1)
	}
}

@(test)
refused_keeps_workers :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.state = .Refused
	f.fault = .None
	f.view = {enabled = true, count = 2, phase = .Running, live = 2}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, got.data.profiles.state, screenprofiles.State.Refused)
	testing.expect_value(t, problem_of(&got.data.profiles), "The profiles folder cannot be read.")
	testing.expect_value(t, got.data.workers.fault, webhost.Workers_Fault.None)
	testing.expect_value(t, got.data.workers.view.phase, ww.Phase.Running)
}

@(test)
unchanged_not_published :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.fault = .None
	f.view = {count = 1}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	published := 0
	for _ in 0 ..< 10 {
		if read(r).status == .Published {published += 1}
	}
	testing.expect_value(t, published, 1)
	f.view.phase = .Starting
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, got.data.stamp, u64(1))
}

@(test)
use_is_fenced :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	testing.expect_value(t, read(r).data.stamp, u64(1))
	f.revision = 6
	testing.expect_value(t, read(r).data.stamp, u64(2))
	testing.expect_value(t, act(r, VERB_USE, screenfence.key_make(1, 1)), Code.Stale)
	testing.expect_value(t, f.change_calls, 0)
	testing.expect_value(t, act(r, VERB_USE, screenfence.key_make(2, 1)), Code.Done)
	testing.expect_value(t, f.change_calls, 1)
	testing.expect_value(t, f.op, lc.Catalog_Op.Switch)
	testing.expect_value(t, f.op_revision, i64(6))
	testing.expect_value(t, lc.name_string(&f.op_profile), "default")
	testing.expect_value(t, lc.name_string(&f.op_name), "work")
}

@(test)
remove_active_refused :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	read(r)
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Refused)
	testing.expect_value(t, f.change_calls, 0)
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 1)), Code.Done)
	testing.expect_value(t, f.op, lc.Catalog_Op.Remove)
	testing.expect_value(t, lc.name_string(&f.op_name), "work")
}

@(test)
color_sends_revision :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	read(r)
	testing.expect_value(t, act(r, VERB_COLOR, screenfence.key_make(1, 0)), Code.Stale)
	testing.expect_value(t, f.color_calls, 0)
	// Another command changed the catalog, or remade the profile, since it was
	// drawn: nothing is written.
	light := screenfence.key_make(1, int(lc.Color.Light))
	f.revision = 6
	testing.expect_value(t, act(r, VERB_COLOR, light), Code.Stale)
	f.revision, f.generation = 5, 9
	testing.expect_value(t, act(r, VERB_COLOR, light), Code.Stale)
	f.generation = 0
	f.state = .Busy
	testing.expect_value(t, act(r, VERB_COLOR, light), Code.Busy)
	f.state = .Ready
	testing.expect_value(t, f.color_calls, 0)
	testing.expect_value(t, act(r, VERB_COLOR, light), Code.Done)
	testing.expect_value(t, f.color_calls, 1)
	testing.expect_value(t, f.color_change, lc.Appearance_Change{color = .Light, expected = 7})
	testing.expect_value(t, lc.name_string(&f.color_profile), "default")
}

// The store is told exactly what was on screen, and its answer is the result.
@(test)
color_names_the_shown_profile :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.generation, f.color = 3, .Light
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	read(r)
	light := screenfence.key_make(1, int(lc.Color.Light))
	testing.expect_value(t, act(r, VERB_COLOR, light), Code.Done)
	testing.expect_value(t, f.color_seen, lc.Observed_Selection{catalog_revision = 5, generation = 3, settings_revision = 7})
	testing.expect_value(t, lc.name_string(&f.color_profile), "default")
	testing.expect_value(t, f.color_change.color, lc.Color.Light)
	Answer :: struct {
		reason: lc.Reason,
		code:   Code,
	}
	for answer in ([?]Answer{{.Stale, .Stale}, {.Bad_Profile, .Stale}, {.Missing, .Stale}, {.Unsafe, .Failed}}) {
		f.color_reply = answer.reason
		calls := f.color_calls
		testing.expect_value(t, act(r, VERB_COLOR, light), answer.code)
		testing.expect_value(t, f.color_calls, calls + 1)
	}
}

// A host that was restarted on the same port and profile is another one: a
// button drawn for the first sends nothing.
@(test)
workers_send_names_the_shown_host :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.fault, f.writable, f.port, f.observation = .None, true, 1, 5
	f.view = {enabled = true, count = 1, phase = .Stopped}
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect(t, first.data != nil) {return}
	old := screenfence.key_make(first.data.workers.stamp, 0)
	f.observation = 6
	second := read(r)
	testing.expect_value(t, act(r, VERB_START, old), Code.Stale)
	testing.expect_value(t, f.command_calls, 0)
	if !testing.expect(t, second.data != nil) {return}
	next := screenfence.key_make(second.data.workers.stamp, 0)
	testing.expect_value(t, act(r, VERB_START, next), Code.Done)
	testing.expect_value(t, f.command_calls, 1)
	testing.expect_value(t, f.command_seen, webhost.Workers_Observation(6))
	// The host answers that it is no longer the one: nothing is repeated.
	f.after = .Refuse
	testing.expect_value(t, act(r, VERB_START, next), Code.Stale)
	testing.expect_value(t, f.command_calls, 2)
}

@(test)
workers_lines :: proc(t: ^testing.T) {
	Case :: struct {
		fault:    webhost.Workers_Fault,
		writable: bool,
		view:     ww.Snapshot,
		line:     string,
	}
	cases := [?]Case {
		{.None, true, {count = 3, phase = .Stopped}, "Stopped."},
		{.None, true, {count = 3, phase = .Starting}, "Starting: 0 of 3 ready"},
		{.None, true, {count = 3, phase = .Running, live = 3, completed = 1, result = 6}, "Running: 3 of 3 ready. Self-check result 6."},
		{.None, true, {count = 3, phase = .Running, live = 3}, "Running: 3 of 3 ready."},
		{.None, true, {count = 1, phase = .Stopping}, "Stopping…"},
		{.None, true, {count = 1, failure = .Spawn_Failed}, "Stopped. Last start failed: a worker could not be created"},
		{.None, true, {count = 1, failure = .Ready_Timeout}, "Stopped. Last start failed: a worker did not get ready in time"},
		{.None, true, {count = 1, failure = .Unexpected_Exit}, "Stopped. Last start failed: a worker ended by itself"},
		{.None, false, {count = 1}, "Stopped. Changes need NOKO_WORKERS_WRITE_PROFILE."},
		{.Not_Running, false, {}, "noko serve is not running."},
		{.Not_Enabled, false, {}, "Workers are off. Start noko serve with NOKO_WORKERS_PROFILE set to its profile."},
		{.Timeout, false, {}, "noko serve does not answer."},
		{.Read_Only, false, {}, "noko serve gave an unexpected answer."},
		{.Refused, false, {}, "noko serve gave an unexpected answer."},
		{.Conflict, false, {}, "noko serve gave an unexpected answer."},
		{.Unavailable, false, {}, "noko serve gave an unexpected answer."},
		{.Invalid_Reply, false, {}, "noko serve gave an unexpected answer."},
	}
	for c in cases {
		part := Workers_Part{fault = c.fault, writable = c.writable, view = c.view}
		buf: [256]u8
		testing.expect_value(t, workers_line(&part, buf[:]), c.line)
	}
	// The host's own profile is named.
	served := Workers_Part{view = {count = 1}, writable = true}
	served.profile_n = copy(served.profile[:], "work")
	buf: [256]u8
	testing.expect_value(t, workers_line(&served, buf[:]), "Serves profile work. Stopped.")
}

@(test)
workers_commands :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r, ready := opened(t, &f)
	if !ready {return}
	defer reader_close(r)
	testing.expect_value(t, workers_key(true, 3), u64(11))
	// Nothing was read, and the session says nothing: the first stamp is 1.
	testing.expect_value(t, act(r, VERB_WORKERS, screenfence.key_make(1, 11)), Code.Done)
	testing.expect_value(t, f.command, webhost.Workers_Command{verb = .Write, setting = {enabled = true, count = 3}})
	for index in ([?]int{0, 5, 8}) {
		testing.expect_value(t, act(r, VERB_WORKERS, screenfence.key_make(1, index)), Code.Failed)
	}
	for key in ([?]u64{0, 11, screenfence.key_make(1, 13), screenfence.key_make(2, 11)}) {
		testing.expect_value(t, act(r, VERB_WORKERS, key), Code.Stale)
	}
	testing.expect_value(t, f.command_calls, 1)
	testing.expect_value(t, act(r, VERB_START, screenfence.key_make(1, 0)), Code.Done)
	testing.expect_value(t, f.command.verb, webhost.Workers_Verb.Start)
	testing.expect_value(t, act(r, VERB_STOP, screenfence.key_make(1, 0)), Code.Done)
	testing.expect_value(t, f.command.verb, webhost.Workers_Verb.Stop)

	// Another port, another profile, a lost grant, a host that went and came
	// back: a key of what was seen before sends nothing.
	f.port, f.writable = 1, true
	seen: [dynamic]u64
	defer delete(seen)
	Change :: struct {
		port:     u16,
		served:   string,
		writable: bool,
		down:     bool,
	}
	changes := [?]Change {
		{1, "a", true, false},
		{2, "a", true, false},
		{2, "b", true, false},
		{2, "a", true, false}, // back to A is new
		{2, "a", false, false},
		{2, "a", true, true},
		{2, "a", true, false},
	}
	for c in changes {
		f.port, f.served, f.writable, f.down = c.port, c.served, c.writable, c.down
		got := read(r)
		if !testing.expect(t, got.data != nil) {return}
		calls := f.command_calls
		for old in seen {
			for verb in ([?]u8{VERB_START, VERB_STOP}) {
				testing.expect_value(t, act(r, verb, old), Code.Stale)
			}
			testing.expect_value(t, act(r, VERB_WORKERS, old | 11), Code.Stale)
		}
		testing.expect_value(t, f.command_calls, calls)
		key := screenfence.key_make(got.data.workers.stamp, 0)
		_, appended := append(&seen, key)
		if !testing.expect(t, appended == nil) {return}
		testing.expect_value(t, act(r, VERB_START, key), Code.Done)
		testing.expect_value(t, f.command_calls, calls + 1)
	}
	// A command can end the host it was sent to, or meet another one on the port.
	// What was there before comes back before anything else looks.
	Ended :: struct {
		after: After,
		code:  Code,
	}
	current := seen[len(seen) - 1]
	for c in ([?]Ended{{.Clear, .Not_Running}, {.Replace, .Conflict}}) {
		calls := f.command_calls
		f.after = c.after
		testing.expect_value(t, act(r, VERB_START, current), c.code)
		f.after = .Keep
		got := read(r)
		if !testing.expect(t, got.data != nil) {return}
		next := screenfence.key_make(got.data.workers.stamp, 0)
		testing.expect(t, next != current, "the host before the command kept its stamp")
		for verb in ([?]u8{VERB_START, VERB_STOP}) {
			testing.expect_value(t, act(r, verb, current), Code.Stale)
		}
		for index in ([?]u64{3, 11}) {
			testing.expect_value(t, act(r, VERB_WORKERS, current | index), Code.Stale)
		}
		testing.expect_value(t, f.command_calls, calls + 1)
		testing.expect_value(t, act(r, VERB_START, next), Code.Done)
		testing.expect_value(t, f.command_calls, calls + 2)
		current = next
	}

	// Another host seen only by a read whose snapshot could not be made.
	calls := f.command_calls
	f.served = "b"
	testing.expect_value(t, read_broken(r), appmodel.Read_Status.Failed)
	testing.expect_value(t, act(r, VERB_START, current), Code.Stale)
	f.served = "a"
	back := read(r)
	if !testing.expect(t, back.data != nil) {return}
	testing.expect_value(t, act(r, VERB_START, current), Code.Stale)
	testing.expect_value(t, f.command_calls, calls)
	testing.expect_value(t, act(r, VERB_START, screenfence.key_make(back.data.workers.stamp, 0)), Code.Done)
	testing.expect_value(t, f.command_calls, calls + 1)

	// A session replaced between two reads is seen at entry.
	r.session.port = 9
	testing.expect_value(t, act(r, VERB_START, screenfence.key_make(back.data.workers.stamp, 0)), Code.Stale)
	// A used up stamp accepts nothing, ever.
	r.served_stamp = screenfence.MAX_STAMP
	r.session.port = 10
	testing.expect_value(t, act(r, VERB_START, screenfence.key_make(screenfence.MAX_STAMP, 0)), Code.Stale)
	testing.expect_value(t, r.served_stamp, u64(0))
	r.session.port = 11
	testing.expect_value(t, act(r, VERB_START, 0), Code.Stale)
	testing.expect_value(t, r.served_stamp, u64(0))

	Case :: struct {
		phase:   ww.Phase,
		enabled: bool,
		want:    Worker_Buttons,
	}
	cases := [?]Case {
		{.Stopped, false, {settings = true}},
		{.Stopped, true, {settings = true, start = true}},
		{.Starting, true, {stop = true}},
		{.Running, true, {stop = true}},
		{.Stopping, true, {}},
	}
	for c in cases {
		part := Workers_Part{writable = true, view = {phase = c.phase, enabled = c.enabled, count = 1}}
		testing.expect_value(t, worker_buttons(&part), c.want)
		part.writable = false
		testing.expect_value(t, worker_buttons(&part), Worker_Buttons{})
		part.writable = true
		part.fault = .Timeout
		testing.expect_value(t, worker_buttons(&part), Worker_Buttons{})
	}
}

// ---- the screen in a shell ---------------------------------------------------

@(private)
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
}

// False without memory, with nothing left to close. The fake must outlive the rig.
@(private)
rig_open :: proc(r: ^Rig, f: ^Fake, a := context.allocator) -> bool {
	r^ = {}
	// No worker runs, so the source is never opened; feed does its work.
	hub, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, a)
	if !made {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{SCREEN}, hub, desk, a)
	if !ok {
		appmodel.hub_destroy(hub)
		return false
	}
	reader, opened := reader_open(store_of(f), "/home", a)
	if !opened {
		appshell.shell_destroy(sh)
		appmodel.hub_destroy(hub)
		return false
	}
	r^ = {hub = hub, reader = reader, sh = sh}
	return true
}

@(private)
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
}

@(private)
turn :: proc(r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

@(private)
feed :: proc(t: ^testing.T, r: ^Rig, broken := false) {
	observe_read(t, r, broken)
	turn(r)
}

// What the worker does for one read; the screen has not taken it yet.
@(private)
observe_read :: proc(t: ^testing.T, r: ^Rig, broken := false) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok) {return}
	if broken {draft.allocator = {procedure = no_memory}}
	problem: appmodel.Problem
	status := reader_read(r.reader, false, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
}

// The oldest queued action, run by the reader.
// Delivers the results and leaves a published snapshot for later.
@(private)
turn_result_only :: proc(r: ^Rig) {
	for {
		outcome, ok := appmodel.model_outcome(&r.sh.model)
		if !ok {return}
		view := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
		SCREEN.event(r.sh.states[0], &view, {kind = .Outcome, outcome = outcome})
	}
}

@(private)
run_queued :: proc(t: ^testing.T, r: ^Rig) -> Code {
	action, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok) {return .Failed}
	code := reader_act(r.reader, action)
	appmodel.hub_finish_action(r.hub, action, code)
	return Code(code)
}

@(private)
draw :: proc(t: ^testing.T, r: ^Rig, width: f64 = 1380) {
	pixels, err := appshell.shell_capture(r.sh, width, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

@(private)
press :: proc(r: ^Rig, x, y: f64) {
	appshell.shell_pointer(r.sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(r.sh, {kind = .Up, x = x, y = y})
}

@(private)
state_of :: proc(r: ^Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[0])
}

@(private)
drawn :: proc(r: ^Rig, text: string) -> bool {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

// The list starts at 64 + 44 + 56 + 76 + 36 = 276, so row 1 covers y = 312 to
// 348. The right button covers x 1224 to 1364, the one left of it 1076 to 1216,
// both at y 796 to 828.
@(private = "file")
RIGHT_X :: 1294.0
@(private = "file")
LEFT_X :: 1146.0
@(private = "file")
BAR_Y :: 812.0

@(private = "file")
select_second :: proc(t: ^testing.T, r: ^Rig) {
	feed(t, r)
	draw(t, r)
	press(r, 400, 330)
	draw(t, r)
}

@(test)
remove_flow :: proc(t: ^testing.T) {
	create_view_cases(t)
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	select_second(t, &r)
	testing.expect(t, drawn(&r, "Use this profile"))
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Remove profile work? Its settings are no longer reachable."))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect_value(t, barcheck.hidden(r.sh, r.hub, &state_of(&r).confirm.phase, "Yes, remove"), "")
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	// A low window must not print the screen's other text across the question.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Remove profile work? Its settings are no longer reachable.", "Yes, remove", "Keep", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.change_calls, 0)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok && action.verb == VERB_REMOVE)
	// Yes again while that ticket is out, on the same scene.
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	// The read publishes the list without the profile.
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, f.change_calls, 1)
	testing.expect_value(t, lc.name_string(&f.op_name), "work")
	testing.expect(t, drawn(&r, "Removed profile work."))
	testing.expect(t, !drawn(&r, "work"))
	testing.expect(t, !drawn(&r, "Use this profile"))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
}

// Two profiles whose names share a long prefix: narrow, neither can be told
// apart, so neither can be confirmed.
@(test)
narrow_prompt_keeps :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work-team-alpha", "work-team-beta"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	select_second(t, &r)
	// Armed while narrow: the right button is "Remove" until then.
	testing.expect(t, barcheck.narrow(r.sh))
	barcheck.click(r.sh, barcheck.NARROW_RIGHT_X, BAR_Y)
	testing.expect(t, barcheck.narrow(r.sh))
	testing.expect(t, drawn(&r, "Enlarge the window to confirm."))
	testing.expect(t, !drawn(&r, "Yes, remove"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Armed)
	barcheck.click(r.sh, barcheck.NARROW_YES_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Remove profile work-team-alpha? Its settings are no longer reachable."))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect(t, barcheck.keep_narrow(r.sh))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.change_calls, 0)
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	select_second(t, &r)
	// Two clicks before anything is drawn.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	// The same place now keeps the profile.
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.change_calls, 0)

	// Remove, then Use on the scene that still shows it.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).write_ticket, u64(0))
	testing.expect_value(t, r.hub.queued, 0)
	// Drawn, a Use that names the right row is still refused while asked.
	draw(t, &r)
	send_click(&r, {KIND_USE, screenfence.key_make(r.reader.stamp, 1)})
	testing.expect_value(t, r.hub.queued, 0)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.change_calls, 1)

	unpresented_writes_nothing(t)
}

// A click on another row leaves the frame to be drawn again: no write is taken
// from it.
@(private = "file")
unpresented_writes_nothing :: proc(t: ^testing.T) {
	Case :: struct {
		x, y: f64,
		verb: u8,
	}
	for c in ([?]Case{{LIGHT_X, COLOR_Y, VERB_COLOR}, {RUN_X, WORKER_Y, VERB_START}, {TWO_X, WORKER_Y, VERB_WORKERS}}) {
		f, built := fake_make({"default", "work"})
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
		f.view = {enabled = true, count = 1, phase = .Stopped}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		draw(t, &r)
		press(&r, 400, 330)
		press(&r, c.x, c.y)
		testing.expect_value(t, r.hub.queued, 0)
		draw(t, &r)
		press(&r, c.x, c.y)
		testing.expect_value(t, r.hub.queued, 1)
		action, ok := appmodel.hub_begin_action(r.hub)
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, action.verb, c.verb)
		appmodel.hub_finish_action(r.hub, action, u8(Code.Done))
	}
}

// The list is 840 - 64 - 212 - 56 = 508 points high: 508 / 36 = 14.1, so 15 rows.
@(test)
visible_rows_only :: proc(t: ^testing.T) {
	arrow_at_an_end_redraws(t)
	names: [256]string
	for i in 0 ..< 256 {
		names[i] = fmt.tprintf("p%03d", i)
	}
	f, built := fake_make(names[:], "p000")
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	rows := 0
	for command in ui.window_commands(&r.sh.scene) {
		// KIND_ROW is 1.
		if command.kind == .Target && u64(command.id) >> 56 == 1 {rows += 1}
	}
	testing.expect_value(t, rows, 15)

	// Without ~/.riela the header says nothing about it; with it, both lines are
	// drawn whole, which a label that does not fit would not be. The view of a
	// window 1380 wide starts at x = 200; beside the title the lines start at
	// 200 + 1180 - 344 = 1036. In 580 and 568 they stand below the profile.
	header_drawn(t, &r, 1380, false, false)
	header_drawn(t, &r, 580, false, false)
	header_drawn(t, &r, 568, false, false)
	f.legacy_present = true
	feed(t, &r)
	header_drawn(t, &r, 580, true, true)
	header_drawn(t, &r, 568, true, true)
	header_drawn(t, &r, 1380, true, false)
	rows = 0
	for command in ui.window_commands(&r.sh.scene) {
		if command.kind == .Target && u64(command.id) >> 56 == 1 {rows += 1}
	}
	testing.expect_value(t, rows, 15)

	// A refused folder has its problem below both lines and above the controls.
	f.state = .Refused
	feed(t, &r)
	draw(t, &r, 568)
	text_at(t, &r, "Registry lookup can still use ~/.riela.", 224, 90)
	text_at(t, &r, "The profiles folder cannot be read.", 224, 125)
	text_at(t, &r, "Web console colors", 224, 163)

	colors_stay_reachable(t)
}

// The list is 840 - 64 - 80 - 168 - 56 = 472 points high stacked without
// ~/.riela (13.1 rows of 36, so 14), and 432 under its two lines (exactly 12).
// Stacked, the buttons are at x = 224, 328 and 432 and 40 below the section;
// wide, at 424, 528 and 632 and 6 below it.
@(private = "file")
colors_stay_reachable :: proc(t: ^testing.T) {
	names: [64]string
	for i in 0 ..< 64 {
		names[i] = fmt.tprintf("p%03d", i)
	}
	Case :: struct {
		width:  f64,
		legacy: bool,
		x, y:   f64, // of the System button
		list:   f64, // the top of the list
		rows:   int,
	}
	cases := [?]Case {
		{1380, false, 424, 70, 276, 15},
		{1380, true, 424, 70, 276, 15},
		{580, false, 224, 104, 312, 14},
		{580, true, 224, 144, 352, 12},
		{568, false, 224, 104, 312, 14},
		{568, true, 224, 144, 352, 12},
	}
	titles := [3]string{"System", "Light", "Dark"}
	colors := [3]lc.Color{.System, .Light, .Dark}
	for c in cases {
		for title, i in titles {
			// A fresh fixture for each click: one write is open at a time.
			f, built := fake_make(names[:], "p000")
			if !testing.expect(t, built) {return}
			defer fake_done(&f)
			f.legacy_present = c.legacy
			r: Rig
			if !testing.expect(t, rig_open(&r, &f)) {return}
			defer rig_close(&r)
			feed(t, &r)
			draw(t, &r, c.width)

			x := c.x + f64(i) * 104
			testing.expectf(t, drawn(&r, title), "%s is cut at %f", title, c.width)
			whole := 0
			rows := 0
			first_row: f32
			for command in ui.window_commands(&r.sh.scene) {
				if command.kind != .Target {continue}
				kind := u64(command.id) >> 56
				// KIND_ROW is 1, KIND_COLOR 2.
				if kind == 1 {
					if rows == 0 {first_row = command.rect.top}
					rows += 1
				}
				if kind != 2 || f64(command.rect.left) != x || f64(command.rect.top) != c.y {continue}
				clip := command.clip.b
				if command.rect.width == 96 && command.rect.height == 32 && !command.clip.empty &&
				   f64(clip.x0) <= x && f64(clip.x1) >= x + 96 && x + 96 <= c.width &&
				   f64(clip.y0) <= c.y && f64(clip.y1) >= c.y + 32 {
					whole += 1
				}
			}
			testing.expect_value(t, whole, 1)
			testing.expect_value(t, rows, c.rows)
			testing.expect_value(t, f64(first_row), c.list)

			press(&r, x + 48, c.y + 16)
			testing.expect_value(t, r.hub.queued, 1)
			action, ok := appmodel.hub_begin_action(r.hub)
			if !testing.expect(t, ok) {return}
			testing.expect_value(t, action.verb, VERB_COLOR)
			testing.expect_value(t, action.key, screenfence.key_make(r.reader.stamp, int(colors[i])))
			appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
			testing.expect_value(t, f.color_calls, 1)
			testing.expect_value(t, f.color_change.color, colors[i])

			// Down scrolls the shifted list only as far as the new row needs.
			for _ in 0 ..= c.rows {appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_DOWN})}
			draw(t, &r, c.width)
			chosen := state_of(&r).index
			testing.expect_value(t, chosen, c.rows)
			height := f64(840 - 56) - c.list
			testing.expect_value(t, f64(state_of(&r).list.offset) / f64(decide.UNIT), f64(chosen + 1) * 36 - height)
		}
	}
}

// The whole text is drawn once right of the sidebar, with its pen at x, y.
@(private = "file")
text_at :: proc(t: ^testing.T, r: ^Rig, text: string, x, y: f64, loc := #caller_location) {
	found := 0
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		// The sidebar names the screen too.
		if label.text != text || label.baseline.x < 200 {continue}
		found += 1
		testing.expect_value(t, label.baseline.x, x, loc = loc)
		testing.expect_value(t, label.baseline.y, y, loc = loc)
	}
	testing.expectf(t, found == 1, "%q drawn %d times", text, found, loc = loc)
}

// The header of the profile p000 in a window of this width. The colors, the
// first control, come below it: 64 + 27, and 40 more under stacked lines.
@(private = "file")
header_drawn :: proc(t: ^testing.T, r: ^Rig, width: f64, legacy, stacked: bool, loc := #caller_location) {
	draw(t, r, width)
	text_at(t, r, "Settings", 224, 30, loc = loc)
	text_at(t, r, "Profile p000, revision 7", 224, 50, loc = loc)
	text_at(t, r, "Web console colors", 224, 131 if stacked else 91, loc = loc)
	if !legacy {
		testing.expect(t, !drawn(r, LEGACY_SETTINGS) && !drawn(r, LEGACY_REGISTRIES), loc = loc)
		return
	}
	x, y := f64(224), f64(70)
	if !stacked {x, y = 1036, 30}
	text_at(t, r, "~/.riela: its profile settings are ignored.", x, y, loc = loc)
	text_at(t, r, "Registry lookup can still use ~/.riela.", x, y + 20, loc = loc)
}

// ---- health and writes -------------------------------------------------------

// The list starts at 276. The color buttons are 32 high at y = 70, Light at x
// 528 to 624 and Dark at 632 to 728.
@(private = "file")
LIGHT_X :: 576.0
@(private = "file")
DARK_X :: 680.0
@(private = "file")
COLOR_Y :: 86.0

@(test)
health_keeps_rows :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.fault = .None
	f.view = {count = 1}

	// Setup that runs out of memory, for the names, the hub, the shell or the
	// reader, says so and leaves nothing behind.
	none := Limited{backing = context.allocator}
	_, grown := fake_make({"default"}, a = limited(&none))
	testing.expect(t, !grown && none.failed)
	for limit in 0 ..< 256 {
		short := Limited{backing = context.allocator, left = limit}
		partial: Rig
		made := rig_open(&partial, &f, limited(&short))
		if made {
			rig_close(&partial)
		} else {
			testing.expect(t, short.failed && partial.hub == nil && partial.sh == nil && partial.reader == nil)
		}
		if !short.failed {break}
		testing.expect(t, limit < 255, "setup never had enough memory")
	}
	testing.expect_value(t, f.diagnose_calls, 0) // nothing was read
	testing.expect_value(t, f.change_calls + f.color_calls + f.command_calls, 0)

	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "work") && !drawn(&r, "Not enough memory."))
	f.view.count = 2
	feed(t, &r, broken = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && drawn(&r, "work"))
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Not enough memory.") && drawn(&r, "work"))
	f.view.count = 3
	feed(t, &r, broken = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory."))
	// Back to what was last published: recovery brings no new rows.
	f.view.count = 2
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Not enough memory.") && drawn(&r, "work"))
}

@(test)
one_write_at_a_time :: proc(t: ^testing.T) {
	f, built := fake_make({"default", "work"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.color = .System
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, DARK_X, COLOR_Y)
	press(&r, LIGHT_X, COLOR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	// The result comes first: still closed until the read after it.
	turn(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Colors changed."))
	press(&r, LIGHT_X, COLOR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	feed(t, &r)
	draw(t, &r)
	press(&r, LIGHT_X, COLOR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	// The data and the result come in one turn.
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, f.color_calls, 2)
	testing.expect_value(t, f.color, lc.Color.Light)

	// Use, then a color before it is done: the color cannot go to the profile
	// that was in use when it was clicked.
	press(&r, 400, 330)
	draw(t, &r)
	press(&r, LEFT_X, BAR_Y)
	press(&r, DARK_X, COLOR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Profile work is in use."))
	press(&r, DARK_X, COLOR_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, lc.name_string(&f.color_profile), "work")
	feed(t, &r)
	draw(t, &r)

	// A full queue opens nothing.
	for _ in 0 ..< appmodel.MAX_ACTIONS {
		_, posted := appmodel.hub_post(r.hub, 0, 0, 0)
		testing.expect(t, posted)
	}
	press(&r, LIGHT_X, COLOR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Too many requests are waiting. Try again."))
	testing.expect_value(t, state_of(&r).write_ticket, u64(0))
	for _ in 0 ..< appmodel.MAX_ACTIONS {
		action, ok := appmodel.hub_begin_action(r.hub)
		testing.expect(t, ok)
		appmodel.hub_finish_action(r.hub, action, u8(Code.Done))
	}
	turn(&r)
	draw(t, &r)

	// The read after a change fails: the screen opens again, the old data is
	// refused by the store, and the next good read lets the change through.
	press(&r, LIGHT_X, COLOR_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	feed(t, &r, broken = true)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).write_ticket, u64(0))
	press(&r, DARK_X, COLOR_Y + 32) // the problem line moved the colors down
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Stale)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "The settings changed. Look again and repeat."))
	press(&r, DARK_X, COLOR_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.color, lc.Color.Dark)
	feed(t, &r)
	draw(t, &r)

	// A read of the workers fails before a write. Its failure, still on screen,
	// does not stand for the read after the write.
	f.fault, f.view = .None, {count = 2}
	feed(t, &r, broken = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && drawn(&r, "work"))
	writes := f.color_calls
	press(&r, DARK_X, COLOR_Y + 32)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	turn(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Colors changed.") && drawn(&r, "Not enough memory."))
	press(&r, LIGHT_X, COLOR_Y + 32)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.color_calls, writes + 1)
	testing.expect(t, drawn(&r, "Colors changed."))
	// The same failure again, from the read after the write: that read ends the
	// wait, though it brought nothing. The rows are still the old ones.
	feed(t, &r, broken = true)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).write_ticket, u64(0))
	testing.expect(t, drawn(&r, "work"))
	press(&r, LIGHT_X, COLOR_Y + 32)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Stale)
	feed(t, &r)
	draw(t, &r)
	press(&r, LIGHT_X, COLOR_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.color, lc.Color.Light)
	feed(t, &r)
	draw(t, &r)

	// A read finished before the write and taken with its result ends nothing,
	// though it brings a new stamp.
	f.revision += 1
	observe_read(t, &r)
	press(&r, DARK_X, COLOR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Stale)
	turn(&r)
	draw(t, &r)
	testing.expect(t, state_of(&r).write_ticket != 0)
	press(&r, DARK_X, COLOR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).write_ticket, u64(0))

	// A refused change whose read finds nothing new also ends the wait, and the
	// poll after it is quiet.
	press(&r, DARK_X, COLOR_Y)
	f.state = .Busy
	testing.expect_value(t, run_queued(t, &r), Code.Busy)
	turn(&r)
	draw(t, &r)
	testing.expect(t, state_of(&r).write_ticket != 0)
	stamp := r.reader.stamp
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, r.reader.stamp, stamp)
	testing.expect_value(t, state_of(&r).write_ticket, u64(0))
	observe_read(t, &r)
	testing.expect_value(t, appmodel.model_take(&r.sh.model), appmodel.Sections{})
}

// The workers section starts at 164: its buttons cover y = 198 to 230, the
// counts from x 224, "Start" and "Stop" from x 528 to 624.
@(private = "file")
WORKER_Y :: 214.0
@(private = "file")
RUN_X :: 576.0
@(private = "file")
TWO_X :: 292.0

@(private = "file")
send_click :: proc(r: ^Rig, target: appshell.Target) {
	view := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
	SCREEN.event(r.sh.states[0], &view, {kind = .Click, target = target})
}

@(test)
workers_bound_to_host :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
	f.view = {enabled = true, count = 1, phase = .Stopped}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Serves profile a. Stopped."))
	old := screenfence.key_make(r.reader.served_stamp, 0)
	// Another host, seen by the reader and not yet by the screen.
	f.served = "b"
	observe_read(t, &r)
	for x in ([?]f64{RUN_X, TWO_X}) {
		draw(t, &r) // the same old host: no snapshot is taken by a draw
		press(&r, x, WORKER_Y)
		testing.expect_value(t, r.hub.queued, 1)
		testing.expect_value(t, run_queued(t, &r), Code.Stale)
		testing.expect_value(t, f.command_calls, 0)
		// The result frees the buttons; the screen still shows the old host.
		turn_result_only(&r)
	}
	turn(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Serves profile b. Stopped."))
	// A click aimed at the host before is refused on the main thread.
	send_click(&r, {KIND_START, old})
	testing.expect_value(t, r.hub.queued, 0)
	press(&r, RUN_X, WORKER_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.command_calls, 1)
	// The same for Stop.
	f.view.phase = .Running
	feed(t, &r)
	draw(t, &r)
	f.port = 2
	observe_read(t, &r)
	press(&r, RUN_X, WORKER_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Stale)
	testing.expect_value(t, f.command_calls, 1)
	turn(&r)
	draw(t, &r)
	press(&r, RUN_X, WORKER_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.command.verb, webhost.Workers_Verb.Stop)
	turn(&r)

	// The button is held down while the host changes: letting go does nothing.
	feed(t, &r)
	draw(t, &r)
	calls := f.command_calls
	appshell.shell_pointer(r.sh, {kind = .Down, x = RUN_X, y = WORKER_Y})
	f.port = 3
	feed(t, &r)
	draw(t, &r)
	appshell.shell_pointer(r.sh, {kind = .Up, x = RUN_X, y = WORKER_Y})
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.command_calls, calls)
	press(&r, RUN_X, WORKER_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.command_calls, calls + 1)

	stale_controls(t)
	stale_stop(t)
	open_worker_command(t)
}

// Disabled, the button "2" sends {enabled = false, count = 2}. Enabled with two
// workers that is what Disable sends, so the observation must change the stamp.
@(private = "file")
stale_controls :: proc(t: ^testing.T) {
	for broken in ([?]bool{false, true}) {
		f, built := fake_make({"default"})
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
		f.view = {count = 1, phase = .Stopped}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		draw(t, &r)
		f.view = {enabled = true, count = 2, phase = .Stopped}
		observe_read(t, &r, broken)
		press(&r, TWO_X, WORKER_Y)
		testing.expect_value(t, r.hub.queued, 1)
		testing.expect_value(t, run_queued(t, &r), Code.Stale)
		testing.expect_value(t, f.command_calls, 0)

		// The result and the next good read bring the buttons of what is there now.
		turn(&r)
		feed(t, &r)
		draw(t, &r)
		press(&r, TWO_X, WORKER_Y)
		testing.expect_value(t, run_queued(t, &r), Code.Done)
		testing.expect_value(t, f.command_calls, 1)
		testing.expect_value(t, f.command, webhost.Workers_Command{verb = .Write, setting = {enabled = true, count = 2}})
	}
}

// Stop held down while the pool is replaced under the same host.
@(private = "file")
stale_stop :: proc(t: ^testing.T) {
	for taken in ([?]bool{false, true}) {
		f, built := fake_make({"default"})
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
		f.view = {enabled = true, count = 1, phase = .Running, generation = 1, live = 1}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		draw(t, &r)
		appshell.shell_pointer(r.sh, {kind = .Down, x = RUN_X, y = WORKER_Y})
		f.view.generation = 2
		if taken {
			// The new buttons are drawn before the release.
			feed(t, &r)
			draw(t, &r)
			appshell.shell_pointer(r.sh, {kind = .Up, x = RUN_X, y = WORKER_Y})
			testing.expect_value(t, r.hub.queued, 0)
		} else {
			observe_read(t, &r)
			appshell.shell_pointer(r.sh, {kind = .Up, x = RUN_X, y = WORKER_Y})
			testing.expect_value(t, r.hub.queued, 1)
			testing.expect_value(t, run_queued(t, &r), Code.Stale)
			turn(&r)
		}
		testing.expect_value(t, f.command_calls, 0)
		draw(t, &r)
		press(&r, RUN_X, WORKER_Y)
		testing.expect_value(t, run_queued(t, &r), Code.Done)
		testing.expect_value(t, f.command_calls, 1)
		testing.expect_value(t, f.command.verb, webhost.Workers_Verb.Stop)
	}
}

// Enable is at x = 424 to 520.
@(private = "file")
ENABLE_X :: 472.0

// Done opens nothing until a good read after the command: the screen still says
// one worker, and Enable drawn from that would overwrite the chosen two.
@(private = "file")
open_worker_command :: proc(t: ^testing.T) {
	f, built := fake_make({"default"})
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
	f.view = {count = 1, phase = .Stopped}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	old_enable := screenfence.key_make(r.reader.served_stamp, int(workers_key(true, 1)))

	// A read that finished before the command and is taken with its result.
	f.revision += 1
	observe_read(t, &r)
	press(&r, TWO_X, WORKER_Y)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.command, webhost.Workers_Command{verb = .Write, setting = {enabled = false, count = 2}})
	turn(&r) // Done, with the older snapshot
	draw(t, &r)
	testing.expect(t, state_of(&r).workers_ticket != 0)
	press(&r, ENABLE_X, WORKER_Y)
	send_click(&r, {KIND_WORKERS, old_enable})
	testing.expect_value(t, r.hub.queued, 0)

	// The read after it cannot be published: its failure settles nothing.
	f.view = {count = 2, phase = .Stopped}
	feed(t, &r, broken = true)
	draw(t, &r)
	testing.expect(t, state_of(&r).workers_ticket != 0)
	press(&r, ENABLE_X, WORKER_Y + f64(PROBLEM_HEIGHT))
	send_click(&r, {KIND_WORKERS, old_enable})
	testing.expect_value(t, r.hub.queued, 0)

	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).workers_ticket, u64(0))
	press(&r, ENABLE_X, WORKER_Y)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	testing.expect_value(t, f.command_calls, 2)
	testing.expect_value(t, f.command, webhost.Workers_Command{verb = .Write, setting = {enabled = true, count = 2}})

	// The fake host did not change: a poll that finds nothing new settles.
	turn(&r)
	testing.expect(t, state_of(&r).workers_ticket != 0)
	stamp := r.reader.served_stamp
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, r.reader.served_stamp, stamp)
	testing.expect_value(t, state_of(&r).workers_ticket, u64(0))
	press(&r, ENABLE_X, WORKER_Y)
	testing.expect_value(t, r.hub.queued, 1)

	// The other order: the read is taken before the result is handled.
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	observe_read(t, &r)
	turn(&r)
	testing.expect_value(t, state_of(&r).workers_ticket, u64(0))
}

// The workers section starts at 64 + 44 + 56 = 164, at 200 in a window too narrow
// for the colors beside their label and 40 lower under stacked ~/.riela lines.
// Its buttons are 34 below that. Below 448 points of view (a 580 or 568 window)
// Start stands below the counts, and Stop, which has no counts, in their place.
// The list is 840 - 56 - its top high, in rows of 36.
@(test)
worker_action_fits :: proc(t: ^testing.T) {
	Case :: struct {
		width:  f64,
		legacy: bool,
		phase:  ww.Phase,
		x, y:   f64, // of Start or Stop
		list:   f64, // the top of the list
		rows:   int,
	}
	cases := [?]Case {
		{1380, false, .Stopped, 528, 198, 276, 15},
		{1380, true, .Stopped, 528, 198, 276, 15},
		{1380, false, .Starting, 528, 198, 276, 15},
		{1380, true, .Running, 528, 198, 276, 15},
		{580, false, .Stopped, 224, 274, 352, 12},
		{580, true, .Stopped, 224, 314, 392, 11},
		{580, false, .Starting, 224, 234, 312, 14},
		{580, true, .Running, 224, 274, 352, 12},
		{568, false, .Stopped, 224, 274, 352, 12},
		{568, true, .Stopped, 224, 314, 392, 11},
		{568, false, .Running, 224, 234, 312, 14},
		{568, true, .Starting, 224, 274, 352, 12},
	}
	names: [64]string
	for i in 0 ..< 64 {
		names[i] = fmt.tprintf("p%03d", i)
	}
	for c in cases {
		f, built := fake_make(names[:], "p000")
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.legacy_present = c.legacy
		f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
		f.view = {enabled = true, count = 1, phase = c.phase}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		draw(t, &r, c.width)

		start := c.phase == .Stopped
		kind, title := u64(4) if start else u64(5), "Start" if start else "Stop"
		testing.expectf(t, action_targets(&r, c.width) == 1, "%s at %f", title, c.width)
		at, found := target_at(&r, kind)
		if !testing.expect(t, found) {return}
		testing.expect_value(t, at, [4]f64{c.x, c.y, 96, 32})
		text_at(t, &r, title, c.x + 12, c.y + 21)
		first, has_row := target_at(&r, 1)
		testing.expect(t, has_row)
		testing.expect_value(t, first.y, c.list)
		testing.expect_value(t, row_targets(&r), c.rows)

		press(&r, c.x + 48, c.y + 16)
		testing.expect_value(t, r.hub.queued, 1)
		action, ok := appmodel.hub_begin_action(r.hub)
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, action.verb, VERB_START if start else VERB_STOP)
		testing.expect_value(t, action.key, screenfence.key_make(r.reader.served_stamp, 0))
		appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
		testing.expect_value(t, f.command_calls, 1)

		// The open command hides the buttons and leaves the list where it was.
		for _ in 0 ..= c.rows {appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_DOWN})}
		draw(t, &r, c.width)
		chosen := state_of(&r).index
		testing.expect_value(t, chosen, c.rows)
		testing.expect_value(t, f64(state_of(&r).list.offset) / f64(decide.UNIT), f64(chosen + 1) * 36 - (784 - c.list))
	}

	// What may not be done has no target and takes no room: 276 wide, 312 narrow.
	Absent :: struct {
		enabled, writable: bool,
		phase:             ww.Phase,
	}
	for c in ([?]Absent{{false, true, .Stopped}, {true, true, .Stopping}, {true, false, .Stopped}, {true, false, .Running}}) {
		f, built := fake_make(names[:], "p000")
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.fault, f.writable, f.port, f.served = .None, c.writable, 1, "a"
		f.view = {enabled = c.enabled, count = 1, phase = c.phase}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		for width in ([?]f64{1380, 568}) {
			draw(t, &r, width)
			testing.expect_value(t, action_targets(&r, width), 0)
			first, has_row := target_at(&r, 1)
			testing.expect(t, has_row)
			testing.expect_value(t, first.y, f64(276) if width == 1380 else f64(312))
		}
	}

	cut_buttons_take_no_click(t)
}

// A button cut by the window or reaching under the sidebar shows no title, so it
// takes no click.
@(private = "file")
cut_buttons_take_no_click :: proc(t: ^testing.T) {
	Case :: struct {
		width, height: f64,
		x, y:          f64, // on the visible strip
		kind:          u64,
		selected:      bool,
	}
	cases := [?]Case {
		{1380, 258, RUN_X, 200, u64(KIND_STOP), false},
		{1380, 130, DARK_X, 72, u64(KIND_COLOR), false},
		{370, 840, 203, BAR_Y, u64(KIND_USE), true},
	}
	for c in cases {
		f, built := fake_make({"default", "work"})
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.fault, f.writable, f.port, f.served = .None, true, 1, "a"
		f.view = {enabled = true, count = 1, phase = .Running, live = 1}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		draw(t, &r)
		if c.selected {
			press(&r, 400, 330)
			draw(t, &r)
		}
		capture(t, &r, c.width, c.height)
		_, found := target_at(&r, c.kind)
		testing.expectf(t, !found, "kind %d at %f by %f", c.kind, c.width, c.height)
		press(&r, c.x, c.y)
		testing.expect_value(t, r.hub.queued, 0)
		draw(t, &r)
		_, back := target_at(&r, c.kind)
		testing.expectf(t, back, "kind %d is not back", c.kind)
	}
}

@(private = "file")
capture :: proc(t: ^testing.T, r: ^Rig, width, height: f64) {
	pixels, err := appshell.shell_capture(r.sh, width, height, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

// x, y, width and height of the first drawn target of this kind.
@(private = "file")
target_at :: proc(r: ^Rig, kind: u64) -> (at: [4]f64, ok: bool) {
	for command in ui.window_commands(&r.sh.scene) {
		if command.kind != .Target || u64(command.id) >> 56 != kind {continue}
		return {f64(command.rect.left), f64(command.rect.top), f64(command.rect.width), f64(command.rect.height)}, true
	}
	return {}, false
}

@(private = "file")
row_targets :: proc(r: ^Rig) -> (rows: int) {
	for command in ui.window_commands(&r.sh.scene) {
		if command.kind == .Target && u64(command.id) >> 56 == 1 {rows += 1}
	}
	return
}

// The number of Start and Stop targets. Every worker target is whole within the
// margins and none covers another. KIND_WORKERS is 3, KIND_START 4, KIND_STOP 5.
@(private = "file")
action_targets :: proc(r: ^Rig, width: f64) -> (actions: int) {
	seen: [8][4]f64
	n := 0
	for command in ui.window_commands(&r.sh.scene) {
		kind := u64(command.id) >> 56
		if command.kind != .Target || kind < 3 || kind > 5 {continue}
		x, y := f64(command.rect.left), f64(command.rect.top)
		w, h := f64(command.rect.width), f64(command.rect.height)
		clip := command.clip.b
		inside := !command.clip.empty && x >= 224 && x + w <= width - 24 &&
		          f64(clip.x0) <= x && f64(clip.x1) >= x + w && f64(clip.y0) <= y && f64(clip.y1) >= y + h
		for other in seen[:n] {
			if x < other.x + other.z && other.x < x + w && y < other.y + other.w && other.y < y + h {inside = false}
		}
		// A target that does not fit makes the count wrong.
		if !inside || n == len(seen) {return -1}
		seen[n] = {x, y, w, h}
		n += 1
		if kind != 3 {actions += 1}
	}
	return
}

// The fixture's name at index, false when it has none there.
@(private = "file")
fixture_name :: proc(f: ^Fake, index: int) -> (string, bool) {
	if index < 0 || index >= len(f.names) {return "", false}
	return f.names[index], true
}

// The selection at either end of 256 profiles, with the profile in use between.
// Worker and health updates compare no name; a changed list compares the old
// place and, only when the name left it, the names up to it.
@(test)
profile_selection_searches_once :: proc(t: ^testing.T) {
	names: [256]string
	for i in 0 ..< 256 {
		names[i] = fmt.tprintf("p%03d", i)
	}
	// Names compared after p001 leaves, after the selected one leaves and after
	// it returns, for the first row and the last.
	Case :: struct {
		end, moved, gone, back: int,
	}
	for c in ([?]Case{{0, 1, 255, 1}, {255, 255, 254, 255}}) {
		f, built := fake_make(names[:], "p100")
		if !testing.expect(t, built) {return}
		defer fake_done(&f)
		f.fault, f.view = .None, {count = 1}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		feed(t, &r)
		send_click(&r, {KIND_ROW, screenfence.key_make(1, c.end)})
		s := state_of(&r)
		if !testing.expect_value(t, s.index, c.end) {return}
		visits :: proc(t: ^testing.T, s: ^Screen_State, want: int, loc := #caller_location) {
			testing.expect_value(t, s.visits, want, loc = loc)
			s.visits = 0
		}
		s.visits = 0

		f.view.count = 2
		feed(t, &r)
		f.view.count = 3
		feed(t, &r, broken = true)
		feed(t, &r)
		visits(t, s, 0)

		if !testing.expect_value(t, len(f.names), 256) {return}
		ordered_remove(&f.names, 1) // p001
		// A snapshot that cannot be made changes nothing here.
		feed(t, &r, broken = true)
		visits(t, s, 0)
		// Until a read recovers, the last row's index names nothing.
		_, usable := fixture_name(&f, s.index)
		testing.expect_value(t, usable, c.end == 0)
		feed(t, &r)
		visits(t, s, c.moved)
		if !testing.expect_value(t, s.index, max(c.end - 1, 0)) {return}

		name, named := fixture_name(&f, s.index)
		if !testing.expect(t, named) {return}
		ordered_remove(&f.names, s.index)
		feed(t, &r)
		visits(t, s, c.gone)
		testing.expect_value(t, s.index, -1)
		f.view.count = 4
		feed(t, &r)
		visits(t, s, 0)

		_, err := inject_at(&f.names, 0 if c.end == 0 else len(f.names), name)
		if !testing.expect(t, err == nil) {return}
		feed(t, &r)
		visits(t, s, c.back)
		testing.expect_value(t, s.index, 0 if c.end == 0 else 254)
	}
}

// ---- a real profile folder ---------------------------------------------------

@(private)
cpath :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private)
make_dir :: proc(t: ^testing.T, path: string) -> bool {
	spelled, err := strings.clone_to_cstring(path, context.temp_allocator)
	if !testing.expect(t, err == nil && path != "") {return false}
	if !testing.expect(t, posix.mkdir(spelled, transmute(posix.mode_t)u16(0o700)) == .OK) {return false}
	return testing.expect(t, posix.chmod(spelled, transmute(posix.mode_t)u16(0o700)) == .OK)
}

// The settings file of the store this locator names, read whole through its end.
// False when it cannot be read, is empty or is longer than a settings file.
@(private = "file")
settings_bytes :: proc(loc: ^lc.Locator, buf: ^[lc.MAX_SETTINGS_BYTES + 1]u8) -> (n: int, ok: bool) {
	path: [1200]u8
	text := fmt.bprintf(path[:len(path) - 1], "%s/%s/%s", lc.locator_root(loc), lc.locator_name(loc), lc.SETTINGS_NAME)
	if len(text) >= len(path) - 1 {return 0, false}
	fd := posix.open(cstring(&path[0]), {.NOFOLLOW, .CLOEXEC})
	if fd < 0 {return 0, false}
	ended := false
	for n < len(buf) {
		got := posix.read(fd, raw_data(buf[n:]), c.size_t(len(buf) - n))
		if got == 0 {
			ended = true
			break
		}
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			break
		}
		n += int(got)
	}
	closed := posix.close(fd) == .OK
	return n, ended && closed && n >= 1 && n <= lc.MAX_SETTINGS_BYTES
}

// A new private folder below TMPDIR, by its real path since localconfig refuses
// linked spellings. made false: there is no path, and none may be built from it.
@(private = "file")
make_home :: proc(a: mem.Allocator) -> (home: string, made: bool) {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	if base == nil || posix.realpath(base, raw_data(resolved[:])) == nil {return "", false}
	buf: [posix.PATH_MAX]u8
	spelled := fmt.bprintf(buf[:len(buf) - 1], "%s/set.XXXXXX", string(cstring(raw_data(resolved[:]))))
	// A spelling that fills the buffer may be cut.
	if len(spelled) >= len(buf) - 1 || posix.mkdtemp(raw_data(buf[:])) == nil {return "", false}
	copied, err := strings.clone(string(cstring(raw_data(buf[:]))), a)
	if err != nil || copied == "" {return "", false}
	return copied, true
}

// Runs with a new home, or not at all.
@(private)
with_home :: proc(a: mem.Allocator, user: rawptr, run: proc(user: rawptr, home: string)) -> bool {
	home, made := make_home(a)
	if !made {return false}
	run(user, home)
	return true
}

@(test)
native_profiles :: proc(t: ^testing.T) {
	testing.expect(t, with_home(context.temp_allocator, t, native_create_case), "no private create HOME")
	testing.expect(t, with_home(context.temp_allocator, t, native_create_race), "no private race HOME")
	testing.expect(t, with_home(context.temp_allocator, t, native_create_close_refused), "no private close HOME")
	testing.expect(t, with_home(context.temp_allocator, t, native_create_invalid_roots), "no private refused HOME")
	// A home whose copy fails starts nothing.
	calls := 0
	count :: proc(user: rawptr, home: string) {(^int)(user)^ += 1}
	testing.expect(t, !with_home(mem.Allocator{procedure = no_memory}, &calls, count))
	testing.expect_value(t, calls, 0)
	testing.expect(t, with_home(context.temp_allocator, &calls, count))
	testing.expect_value(t, calls, 1)

	testing.expect(t, with_home(context.temp_allocator, t, native_case), "no private home")
}

@(private = "file")
native_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	observed, observed_err := new(screenprofiles.Observed)
	if !testing.expect(t, observed_err == nil) {return}
	defer free(observed)
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Absent)
	for folder in ([?]string{".noko", ".noko/nokoapp", ".noko/nokoapp/profiles"}) {
		if !make_dir(t, fmt.tprintf("%s/%s", home, folder)) {return}
	}
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Absent)

	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !testing.expect(t, ok) {return}
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) {return}
	_, made := lc.init(&loc)
	if !testing.expect_value(t, made, lc.Reason.None) {return}
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Ready)
	testing.expect_value(t, observed.catalog.count, 1)
	testing.expect_value(t, screenprofiles.active_name(observed), "default")

	result, result_err := new(lc.Catalog)
	if !testing.expect(t, result_err == nil) {return}
	defer free(result)
	input := lc.Catalog_Input{op = .Create, expected_revision = 0, expected_profile = "default", name = "work"}
	if !testing.expect_value(t, lc.catalog_change(root, input, result), lc.Catalog_Reason.None) {return}

	r, opened_ok := reader_open(native_store(), home, context.allocator)
	if !testing.expect(t, opened_ok) {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect(t, first.data != nil) {return}
	testing.expect_value(t, first.status, appmodel.Read_Status.Published)
	testing.expect_value(t, first.data.profiles.count, 2)
	testing.expect_value(t, name_at(&first.data.profiles, 1), "work")
	testing.expect_value(t, first.data.profiles.active, 0)
	testing.expect(t, first.data.profiles.has_settings)
	testing.expect_value(t, act(r, VERB_USE, screenfence.key_make(first.data.stamp, 1)), Code.Done)
	second := read(r)
	if !testing.expect(t, second.data != nil) {return}
	testing.expect_value(t, second.data.profiles.active, 1)
	if !testing.expect_value(t, lc.catalog_observe(root, result), lc.Catalog_Reason.None) {return}
	testing.expect_value(t, lc.name_string(&result.active), "work")

	// The profile on screen is removed and made again under its name, at the
	// same settings revision: the color drawn for the first one is not written
	// into the second.
	change :: proc(t: ^testing.T, root: string, result: ^lc.Catalog, op: lc.Catalog_Op, active, name: string) -> bool {
		input := lc.Catalog_Input{op = op, expected_revision = result.revision, expected_profile = active, name = name}
		return testing.expect_value(t, lc.catalog_change(root, input, result), lc.Catalog_Reason.None)
	}
	if !change(t, root, result, .Create, "work", "p") {return}
	if !change(t, root, result, .Switch, "work", "p") {return}
	drawn_p := read(r)
	if !testing.expect(t, drawn_p.data != nil) {return}
	testing.expect_value(t, drawn_p.data.profiles.settings_revision, u64(1))
	stale := screenfence.key_make(drawn_p.data.stamp, int(lc.Color.Dark))
	if !change(t, root, result, .Switch, "p", "work") {return}
	if !change(t, root, result, .Remove, "work", "p") {return}
	if !change(t, root, result, .Create, "work", "p") {return}
	if !change(t, root, result, .Switch, "work", "p") {return}
	remade, located := lc.catalog_locator(root, "p")
	if !testing.expect_value(t, located, lc.Catalog_Reason.None) {return}
	before, inspected := lc.inspect(&remade)
	if !testing.expect_value(t, inspected, lc.Reason.None) {return}
	testing.expect_value(t, before.revision, u64(1))
	// Settings that decode alike can differ on disk, so the bytes are compared.
	bytes_before, bytes_after: [lc.MAX_SETTINGS_BYTES + 1]u8
	before_n, read_before := settings_bytes(&remade, &bytes_before)
	if !testing.expect(t, read_before, "the replacement settings cannot be read") {return}
	testing.expect_value(t, act(r, VERB_COLOR, stale), Code.Stale)
	after_n, read_after := settings_bytes(&remade, &bytes_after)
	if !testing.expect(t, read_after, "the replacement settings cannot be read") {return}
	testing.expect_value(t, after_n, before_n)
	testing.expect(t, string(bytes_after[:after_n]) == string(bytes_before[:before_n]), "the replacement was written")
	after, again := lc.inspect(&remade)
	if !testing.expect_value(t, again, lc.Reason.None) {return}
	testing.expect(t, after == before)
	// Once it is on screen, the write goes through.
	shown := read(r)
	if !testing.expect(t, shown.data != nil) {return}
	testing.expect_value(t, act(r, VERB_COLOR, screenfence.key_make(shown.data.stamp, int(lc.Color.Dark))), Code.Done)
	written, last := lc.inspect(&remade)
	testing.expect_value(t, last, lc.Reason.None)
	testing.expect_value(t, written.color, lc.Color.Dark)
	testing.expect_value(t, written.revision, u64(2))

	index := cpath(fmt.tprintf("%s/%s", root, lc.CATALOG_NAME))
	testing.expect(t, posix.unlink(index) == .OK)
	fd := posix.open(index, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	brace := "{"
	testing.expect_value(t, int(posix.write(fd, raw_data(brace), c.size_t(1))), 1)
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK)
	posix.close(fd)
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Refused)
	testing.expect_value(
		t,
		appmodel.problem_text(&observed.problem),
		"The profile settings are damaged or not private. Look in ~/.noko/nokoapp/profiles or run: noko doctor",
	)
	testing.expect(t, posix.chmod(cpath(root), transmute(posix.mode_t)u16(0o755)) == .OK)
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Refused)
	testing.expect(t, strings.contains(appmodel.problem_text(&observed.problem), "must be private (mode 0700)"))
	testing.expect(t, posix.chmod(cpath(root), transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private)
Releases :: struct {
	count, refuse, failures: int,
}

@(private)
release_counted :: proc(user: rawptr, fd: i32) -> bool {
	r := (^Releases)(user)
	r.count += 1
	if posix.close(posix.FD(fd)) != .OK {r.failures += 1}
	return r.count != r.refuse
}

// A profile folder that was not released makes the whole observation refused,
// with a catalog that is still a valid one, until the next read.
@(test)
refused_profile_release :: proc(t: ^testing.T) {
	testing.expect(t, with_home(context.temp_allocator, t, refused_release_case), "no private home")
}

@(private = "file")
refused_release_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	for folder in ([?]string{".noko", ".noko/nokoapp", ".noko/nokoapp/profiles"}) {
		if !make_dir(t, fmt.tprintf("%s/%s", home, folder)) {return}
	}
	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !testing.expect(t, ok) {return}
	loc, reason := lc.resolve(root, "default")
	if !testing.expect_value(t, reason, lc.Reason.None) {return}
	_, made := lc.init(&loc)
	if !testing.expect_value(t, made, lc.Reason.None) {return}

	releases: Releases
	release := screenprofiles.Release{user = &releases, close = release_counted}
	observed, err := new(screenprofiles.Observed)
	if !testing.expect(t, err == nil) {return}
	defer free(observed)
	releases = {refuse = 1}
	screenprofiles.observe(home, observed, release)
	testing.expect_value(t, observed.state, screenprofiles.State.Refused)
	testing.expect_value(t, appmodel.problem_text(&observed.problem), "The profiles folder could not be closed.")
	testing.expect_value(t, releases.count, 1)

	store := native_store()
	store.user = &release
	releases = {}
	r, opened_ok := reader_open(store, home, context.allocator)
	if !testing.expect(t, opened_ok) {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect(t, first.data != nil) {return}
	testing.expect_value(t, first.data.profiles.state, screenprofiles.State.Ready)
	testing.expect_value(t, releases.count, 1)
	releases = {refuse = 1}
	refused := read(r)
	if !testing.expect(t, refused.data != nil) {return}
	testing.expect_value(t, refused.data.profiles.state, screenprofiles.State.Refused)
	testing.expect_value(t, releases.count, 1)
	testing.expect_value(t, releases.failures, 0)
	releases = {}
	recovered := read(r)
	if !testing.expect(t, recovered.data != nil) {return}
	testing.expect_value(t, recovered.data.profiles.state, screenprofiles.State.Ready)
}

// An arrow at an end of the list brings its row back into view without moving
// the selection, so it has to redraw. 64 rows of 36 in a list 508 high: the
// offset of the last row is 2304 - 508 = 1796.
@(private = "file")
arrow_at_an_end_redraws :: proc(t: ^testing.T) {
	names: [64]string
	for i in 0 ..< 64 {
		names[i] = fmt.tprintf("p%03d", i)
	}
	f, built := fake_make(names[:], "p000")
	if !testing.expect(t, built) {return}
	defer fake_done(&f)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	s := state_of(&r)
	for last in ([2]bool{false, true}) {
		code: u16 = window.KEY_DOWN if last else window.KEY_UP
		near := i64(1796 * 64) if last else 0
		far := i64(0) if last else i64(1796 * 64)
		for _ in 0 ..< len(names) {appshell.shell_key(r.sh, {kind = .Down, key_code = code})}
		appshell.shell_scroll(r.sh, {x = 600, y = 600, dy = 100000 if last else -100000, precise = true})
		draw(t, &r)
		testing.expect(t, !r.sh.dirty)
		testing.expect_value(t, s.list.offset, far)
		name := s.name
		index := len(names) - 1 if last else 0
		view := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
		data, ok := data_of(&view)
		if !testing.expect(t, ok && data != nil) {return}
		key := screenfence.key_make(data.stamp, index)
		label := names[index]
		testing.expect_value(t, s.index, index)
		testing.expect_value(t, lc.name_string(&name), label)
		endpoint_frame(t, &r, KIND_ROW, key, label, index, far, false)
		appshell.shell_key(r.sh, {kind = .Down, key_code = code})
		testing.expect(t, r.sh.dirty)
		testing.expect(t, s.name == name)
		testing.expect_value(t, s.list.offset, near)
		draw(t, &r)
		endpoint_frame(t, &r, KIND_ROW, key, label, index, near, true)
		appshell.shell_key(r.sh, {kind = .Down, key_code = code})
		testing.expect(t, !r.sh.dirty)
	}
}

// Check the committed frame against the viewport, fixture row and expected offset.
@(private = "file")
endpoint_frame :: proc(t: ^testing.T, r: ^Rig, kind: u8, key: u64, text: string, index: int, offset: i64, visible: bool) {
	left, top, right, bottom := f64(200), f64(276), f64(1380), f64(784)
	y := top + f64(index * 36) - f64(offset) / 64
	targets := 0
	for command in ui.window_commands(&r.sh.scene) {
		id := u64(command.id)
		if command.kind != .Target || u8(id >> 56) != kind || id & appshell.MAX_TARGET_KEY != key {continue}
		targets += 1
		if !visible {continue}
		rect, clip := command.rect, command.clip.b
		actual := [4]f64{
			max(left, f64(rect.left), f64(clip.x0)),
			max(top, f64(rect.top), f64(clip.y0)),
			min(right, f64(rect.left + rect.width), f64(clip.x1)),
			min(bottom, f64(rect.top + rect.height), f64(clip.y1)),
		}
		testing.expect(t, !command.clip.empty, "endpoint target clip is empty")
		testing.expect_value(t, actual, [4]f64{left, y, right, y + 36})
	}
	testing.expectf(t, targets == (1 if visible else 0), "endpoint %s has %d targets, visible: %v", text, targets, visible)
	if !visible {return}
	testing.expect(t, y == top if index == 0 else y + 36 == bottom)
	labels := 0
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text && label.baseline.x == left + 24 && label.baseline.y == y + 23 {labels += 1}
	}
	testing.expectf(t, labels == 1, "endpoint %s row label drawn %d times", text, labels)
}
