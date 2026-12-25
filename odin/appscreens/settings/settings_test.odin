#+test
#+build darwin
package settings_screen

import "core:c"
import "core:fmt"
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

@(private = "file")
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
	diagnose_calls: int,
	change_calls:   int,
	op:             lc.Catalog_Op,
	op_revision:    i64,
	op_profile:     lc.Profile_Name,
	op_name:        lc.Profile_Name,
	color_calls:    int,
	color_change:   lc.Appearance_Change,
	color_profile:  lc.Profile_Name,
	command_calls:  int,
	command:        webhost.Workers_Command,
}

@(private = "file")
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
			out.catalog.members[i] = {name = name_of(name)}
		}
		out.catalog.active = name_of(f.active)
	case .Refused:
		appmodel.problem_set(&out.problem, "The profiles folder cannot be read.")
	case .Absent, .Busy:
	}
}

@(private = "file")
fake_diagnose :: proc(user: rawptr, home, profile: string) -> (d: lc.Diagnosis, ok: bool) {
	f := (^Fake)(user)
	f.diagnose_calls += 1
	d.has_settings = true
	d.settings.revision = f.settings
	d.settings.color = f.color
	d.status[.Run_Store] = .Ready
	d.status[.Artifact_Root] = .Missing
	return d, true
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
fake_color :: proc(user: rawptr, home, profile: string, change: lc.Appearance_Change) -> lc.Reason {
	f := (^Fake)(user)
	f.color_calls += 1
	f.color_change = change
	f.color_profile = name_of(profile)
	return .None
}

@(private = "file")
fake_workers :: proc(user: rawptr, home: string, s: ^webhost.Workers_Session) -> (ww.Snapshot, webhost.Workers_Fault) {
	f := (^Fake)(user)
	s.writable = f.writable
	s.profile_n = copy(s.profile[:], "default")
	if f.fault != .None {return {}, f.fault}
	return f.view, .None
}

@(private = "file")
fake_command :: proc(user: rawptr, home: string, s: ^webhost.Workers_Session, c: webhost.Workers_Command) -> webhost.Workers_Fault {
	f := (^Fake)(user)
	f.command_calls += 1
	f.command = c
	return .None
}

@(private = "file")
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

@(private = "file")
fake_make :: proc(names: []string, active := "default") -> Fake {
	f := Fake{state = .Ready, active = active, revision = 5, settings = 7, color = .Dark, fault = .Not_Running}
	for name in names {
		append(&f.names, name)
	}
	return f
}

@(private = "file")
fake_done :: proc(f: ^Fake) {
	delete(f.names)
}

@(private = "file")
Read :: struct {
	status: appmodel.Read_Status,
	data:   ^Data, // nil unless published
}

@(private = "file")
read :: proc(r: ^Reader) -> (out: Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	problem: appmodel.Problem
	out.status = reader_read(r, false, nil, &draft, &problem)
	if out.status == .Published {out.data = (^Data)(draft.data)}
	return
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	testing.expect(t, ok)
	return r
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
	f := fake_make({"default", "work"}, "work")
	defer fake_done(&f)
	f.legacy_present = true
	r := opened(t, &f)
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
	f := fake_make({"default"})
	defer fake_done(&f)
	f.state = .Absent
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	part := &got.data.profiles
	testing.expect_value(t, part.state, screenprofiles.State.Absent)
	testing.expect_value(t, part.count, 1)
	testing.expect_value(t, name_at(part, 0), "default")
	testing.expect(t, !part.has_settings)
	testing.expect_value(t, f.diagnose_calls, 0)
}

@(test)
busy_keeps_profiles :: proc(t: ^testing.T) {
	f := fake_make({"default", "work"})
	defer fake_done(&f)
	f.state = .Busy
	r := opened(t, &f)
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
}

@(test)
refused_keeps_workers :: proc(t: ^testing.T) {
	f := fake_make({"default"})
	defer fake_done(&f)
	f.state = .Refused
	f.fault = .None
	f.view = {enabled = true, count = 2, phase = .Running, live = 2}
	r := opened(t, &f)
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
	f := fake_make({"default"})
	defer fake_done(&f)
	f.fault = .None
	f.view = {count = 1}
	r := opened(t, &f)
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
	f := fake_make({"default", "work"})
	defer fake_done(&f)
	r := opened(t, &f)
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
	f := fake_make({"default", "work"})
	defer fake_done(&f)
	r := opened(t, &f)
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
	f := fake_make({"default"})
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	testing.expect_value(t, act(r, VERB_COLOR, screenfence.key_make(1, 0)), Code.Stale)
	testing.expect_value(t, f.color_calls, 0)
	testing.expect_value(t, act(r, VERB_COLOR, screenfence.key_make(1, int(lc.Color.Light))), Code.Done)
	testing.expect_value(t, f.color_calls, 1)
	testing.expect_value(t, f.color_change, lc.Appearance_Change{color = .Light, expected = 7})
	testing.expect_value(t, lc.name_string(&f.color_profile), "default")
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
}

@(test)
workers_commands :: proc(t: ^testing.T) {
	f := fake_make({"default"})
	defer fake_done(&f)
	r := opened(t, &f)
	defer reader_close(r)
	testing.expect_value(t, workers_key(true, 3), u64(11))
	testing.expect_value(t, act(r, VERB_WORKERS, 11), Code.Done)
	testing.expect_value(t, f.command, webhost.Workers_Command{verb = .Write, setting = {enabled = true, count = 3}})
	for key in ([?]u64{0, 5, 8, 13}) {
		testing.expect_value(t, act(r, VERB_WORKERS, key), Code.Failed)
	}
	testing.expect_value(t, f.command_calls, 1)
	testing.expect_value(t, act(r, VERB_START, 0), Code.Done)
	testing.expect_value(t, f.command.verb, webhost.Workers_Verb.Start)
	testing.expect_value(t, act(r, VERB_STOP, 0), Code.Done)
	testing.expect_value(t, f.command.verb, webhost.Workers_Verb.Stop)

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

@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake) {
	// No worker runs, so the source is never opened; feed does its work.
	hub, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, context.allocator)
	testing.expect(t, made)
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{SCREEN}, hub, desk, context.allocator)
	testing.expect(t, ok)
	r.hub, r.sh = hub, sh
	r.reader = opened(t, f)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
}

@(private = "file")
turn :: proc(r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	problem: appmodel.Problem
	status := reader_read(r.reader, false, nil, &draft, &problem)
	if status == .Published {
		appmodel.hub_publish(r.hub, 0, snapshot, draft)
	} else {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
	}
	turn(r)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

// 580 points wide: 36 points are left for a question beside the two buttons.
// Keep then covers x 424 to 564 and Yes would cover 276 to 416.
@(private = "file")
NARROW_RIGHT_X :: 494.0
@(private = "file")
NARROW_LEFT_X :: 346.0

@(private = "file")
draw_narrow :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 580, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

// With the confirmation Ready: nothing is posted while the question is not on
// screen whole, by Return or by a Yes left over from the earlier frame.
@(private = "file")
refuses_hidden_prompt :: proc(t: ^testing.T, r: ^Rig, yes: string) {
	// A frame that was not replaced yet: the old Yes is still in the scene.
	r.sh.dirty = true
	press(r, LEFT_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	draw_narrow(t, r)
	testing.expect(t, drawn(r, "Widen the window to confirm."))
	testing.expect(t, !drawn(r, yes))
	press(r, NARROW_LEFT_X, BAR_Y)
	press(r, LEFT_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, state_of(r).confirm.phase, decide.Confirm_Phase.Ready)
	draw(t, r)
	testing.expect(t, drawn(r, yes))
}

@(private = "file")
press :: proc(r: ^Rig, x, y: f64) {
	appshell.shell_pointer(r.sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(r.sh, {kind = .Up, x = x, y = y})
}

@(private = "file")
state_of :: proc(r: ^Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[0])
}

@(private = "file")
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
	f := fake_make({"default", "work"})
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	select_second(t, &r)
	testing.expect(t, drawn(&r, "Use this profile"))
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Remove profile work? Its settings are no longer reachable."))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	refuses_hidden_prompt(t, &r, "Yes, remove")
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
	f := fake_make({"default", "work-team-alpha", "work-team-beta"})
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	select_second(t, &r)
	draw_narrow(t, &r)
	press(&r, NARROW_RIGHT_X, BAR_Y)
	draw_narrow(t, &r)
	testing.expect(t, drawn(&r, "Widen the window to confirm."))
	testing.expect(t, !drawn(&r, "Yes, remove"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Armed)
	press(&r, NARROW_LEFT_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Remove profile work-team-alpha? Its settings are no longer reachable."))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	draw_narrow(t, &r)
	press(&r, NARROW_RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.change_calls, 0)
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f := fake_make({"default", "work"})
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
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
}

// The list is 840 - 64 - 212 - 56 = 508 points high: 508 / 36 = 14.1, so 15 rows.
@(test)
visible_rows_only :: proc(t: ^testing.T) {
	names: [256]string
	for i in 0 ..< 256 {
		names[i] = fmt.tprintf("p%03d", i)
	}
	f := fake_make(names[:], "p000")
	defer fake_done(&f)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	rows := 0
	for command in ui.window_commands(&r.sh.scene) {
		// KIND_ROW is 1.
		if command.kind == .Target && u64(command.id) >> 56 == 1 {rows += 1}
	}
	testing.expect_value(t, rows, 15)
}

// ---- a real profile folder ---------------------------------------------------

@(private = "file")
cpath :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
make_dir :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(cpath(path), transmute(posix.mode_t)u16(0o700)) == .OK)
	testing.expect(t, posix.chmod(cpath(path), transmute(posix.mode_t)u16(0o700)) == .OK)
}

// The real path, since localconfig refuses linked spellings.
@(private = "file")
new_home :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil {testing.fail_now(t, "TMPDIR is required")}
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil {testing.fail_now(t, "TMPDIR is unresolved")}
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/set.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private directory")}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(test)
native_profiles :: proc(t: ^testing.T) {
	home := new_home(t)
	observed := new(screenprofiles.Observed)
	defer free(observed)
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Absent)
	make_dir(t, fmt.tprintf("%s/.noko", home))
	make_dir(t, fmt.tprintf("%s/.noko/nokoapp", home))
	make_dir(t, fmt.tprintf("%s/.noko/nokoapp/profiles", home))
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Absent)

	buf: [approot.MAX_PATH]u8
	root, ok := screenprofiles.root(home, buf[:])
	testing.expect(t, ok)
	loc, reason := lc.resolve(root, "default")
	testing.expect_value(t, reason, lc.Reason.None)
	_, made := lc.init(&loc)
	testing.expect_value(t, made, lc.Reason.None)
	screenprofiles.observe(home, observed)
	testing.expect_value(t, observed.state, screenprofiles.State.Ready)
	testing.expect_value(t, observed.catalog.count, 1)
	testing.expect_value(t, screenprofiles.active_name(observed), "default")

	result := new(lc.Catalog)
	defer free(result)
	input := lc.Catalog_Input{op = .Create, expected_revision = 0, expected_profile = "default", name = "work"}
	testing.expect_value(t, lc.catalog_change(root, input, result), lc.Catalog_Reason.None)

	r, opened_ok := reader_open(native_store(), home, context.allocator)
	testing.expect(t, opened_ok)
	defer reader_close(r)
	first := read(r)
	testing.expect_value(t, first.status, appmodel.Read_Status.Published)
	testing.expect_value(t, first.data.profiles.count, 2)
	testing.expect_value(t, name_at(&first.data.profiles, 1), "work")
	testing.expect_value(t, first.data.profiles.active, 0)
	testing.expect(t, first.data.profiles.has_settings)
	testing.expect_value(t, act(r, VERB_USE, screenfence.key_make(first.data.stamp, 1)), Code.Done)
	second := read(r)
	testing.expect_value(t, second.data.profiles.active, 1)
	testing.expect_value(t, lc.catalog_observe(root, result), lc.Catalog_Reason.None)
	testing.expect_value(t, lc.name_string(&result.active), "work")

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
