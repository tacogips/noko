#+build darwin
// Driver of tests/app_instances/gate.py: the production sources of the
// Instances and Settings screens on a real hub and worker thread. It prints one
// JSON object per line and judges nothing: the expected values are in gate.py.
// No window is opened and HOME must lie below the given scratch folder.
//
// usage: driver instances|stop|profiles|workers SCRATCH
//
// workers follows what the first read says. With workers that can be changed it
// sets 3, starts and stops them; otherwise it posts that one change and prints
// its answer.
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import screenfence "../../../odin/appscreens/fence"
import instances_screen "../../../odin/appscreens/instances"
import screenprofiles "../../../odin/appscreens/profiles"
import settings_screen "../../../odin/appscreens/settings"
import appservice "../../../odin/appservice"
import execution "../../../odin/instanceexecution"
import instances "../../../odin/instances"
import lc "../../../odin/localconfig"
import runhost "../../../odin/runhost"

WAIT :: 30 * time.Second
SHUTDOWN_MS :: 3000

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

emit :: proc(value: any) -> bool {
	data, err := json.marshal(value, {}, context.temp_allocator)
	if err != nil {
		fmt.eprintfln("driver: cannot write a line: %v", err)
		return false
	}
	fmt.println(string(data))
	return true
}

// ---- hub ---------------------------------------------------------------------

Session :: struct {
	supervisor: ^appservice.Supervisor, // lifetime: the process
	hub:        ^appmodel.Hub, // lifetime: owned by the session until session_close
	model:      appmodel.Model,
}

session_open :: proc(s: ^Session, home: string, source: appmodel.Source) -> bool {
	supervisor, opened := appservice.open(posix.FD(-1), appservice.DEFAULT_TIMING, context.allocator)
	if !opened {return false}
	sources := [?]appmodel.Source{source}
	hub, made := appmodel.hub_create({home = home}, sources[:], context.allocator)
	if !made {return false}
	// The periods of a visible window.
	appmodel.hub_set_visible(hub, true)
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {
		appmodel.hub_destroy(hub)
		return false
	}
	s.supervisor, s.hub = supervisor, hub
	s.model = {hub = hub}
	return true
}

// False when the worker did not stop: it then keeps the hub.
session_close :: proc(s: ^Session, timeout_ms: int) -> bool {
	if !appservice.shutdown(s.supervisor, timeout_ms) {return false}
	appmodel.model_destroy(&s.model)
	appmodel.hub_destroy(s.hub)
	return true
}

// Takes snapshots until ready accepts one. The result is borrowed until the next
// wait.
wait_data :: proc(s: ^Session, id: string, ready: proc(data: ^$T) -> bool) -> (^T, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(&s.model)
		if data, ok := appmodel.model_data(&s.model, id, T); ok && ready(data) {return data, true}
		time.sleep(10 * time.Millisecond)
	}
	if health := &s.model.health[0]; health.failed {
		fmt.eprintfln("driver: the source failed: %s", appmodel.problem_text(&health.problem))
	}
	return nil, false
}

// Posts one action and returns the code of its outcome.
act :: proc(s: ^Session, verb: u8, key: u64) -> (u8, bool) {
	ticket, posted := appmodel.hub_post(s.hub, 0, verb, key)
	if !posted {return 0, false}
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(&s.model)
		if outcome, ok := appmodel.model_outcome(&s.model); ok && outcome.ticket == ticket {
			return outcome.code, true
		}
		time.sleep(10 * time.Millisecond)
	}
	return 0, false
}

// ---- instances ---------------------------------------------------------------

Row_Line :: struct {
	scope, identity, name, workflow: string,
	revision:                        u64,
}

Rows_Line :: struct {
	profile, folder: string,
	rows:            []Row_Line,
}

Run_Line :: struct {
	session: u64,
	phase:   string,
}

Detail_Line :: struct {
	identity:                      string,
	environment, variables, nodes: string, // names only
	runs:                          []Run_Line,
	total:                         int,
}

Code_Line :: struct {
	action, code: string,
}

rows_line :: proc(data: ^instances_screen.Data) -> bool {
	rows := make([]Row_Line, len(data.rows), context.temp_allocator)
	for &row, i in data.rows {
		rows[i] = {
			scope = "user" if row.scope == .User else "project",
			identity = instances.text_string(&row.identity),
			name = instances.text_string(&row.name),
			workflow = instances.text_string(&row.workflow),
			revision = row.revision,
		}
	}
	return emit(Rows_Line{
		profile = instances.text_string(&data.profile),
		folder = fmt.tprint(data.folder),
		rows = rows,
	})
}

detail_line :: proc(data: ^instances_screen.Data) -> bool {
	detail := &data.detail
	runs := make([]Run_Line, detail.run_count, context.temp_allocator)
	for i in 0 ..< detail.run_count {
		runs[i] = {session = detail.runs[i].session, phase = execution.phase_names[detail.runs[i].phase]}
	}
	return emit(Detail_Line{
		identity = instances.text_string(&detail.identity),
		environment = string(detail.environment.text[:detail.environment.n]),
		variables = string(detail.variables.text[:detail.variables.n]),
		nodes = string(detail.nodes.text[:detail.nodes.n]),
		runs = runs,
		total = detail.total,
	})
}

instance_code :: proc(s: ^Session, action: string, verb: u8, key: u64) -> bool {
	code, ok := act(s, verb, key)
	if !ok {return false}
	return emit(Code_Line{action = action, code = fmt.tprint(instances_screen.Code(code))})
}

instances_mode :: proc(home: string) -> int {
	s: Session
	if !session_open(&s, home, instances_screen.SCREEN.source) {return fail("no hub")}
	id := instances_screen.SCREEN.source.id
	follow :: proc(s: ^Session, id: string) -> int {
		data, ok := wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return len(d.rows) == 2})
		if !ok {return fail("the two instances were not listed")}
		if !rows_line(data) {return 1}
		// nightly, of the user scope, is the first row.
		if !instance_code(s, "show", instances_screen.VERB_SHOW, screenfence.key_make(data.stamp, 0)) {
			return fail("no answer to show")
		}
		data, ok = wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return d.detail.present})
		if !ok {return fail("no details")}
		if !detail_line(data) {return 1}
		if !instance_code(s, "remove", instances_screen.VERB_REMOVE, screenfence.key_make(data.stamp, 1)) {
			return fail("no answer to remove")
		}
		data, ok = wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return len(d.rows) == 1})
		if !ok {return fail("the removed instance stayed")}
		if !rows_line(data) {return 1}
		return 0
	}
	code := follow(&s, id)
	if !session_close(&s, 10_000) {return fail("the worker did not stop")}
	return code
}

// ---- stop --------------------------------------------------------------------

// A reservation made and started the way `noko instance run` does it.
Held :: struct {
	record: execution.Record,
	source: []u8, // owned
	reason: execution.Reason,
	start:  bool, // the second visit
}

reserve_visit :: proc(ctx: rawptr, p: ^instances.Key_View) -> instances.Change {
	held := (^Held)(ctx)
	c := execution.Context{
		authorized = true,
		live = p.live,
		row = p.row.revision,
		selection = p.selection,
		next = p.next,
		birth = {p.row.binding.revision, p.row.binding.instance},
	}
	for &item in p.history {
		if execution.active(item.record.phase) {c.held = item.record}
		if held.start && item.record.session == held.record.session {c.target = item.record}
	}
	request := execution.Request{op = .Run, expected = p.row.revision}
	if held.start {request = {op = .Start, session = held.record.session}}
	decision := execution.decide(c, request)
	held.reason = decision.reason
	if decision.reason != .None {return {}}
	if !held.start {
		source, err := make([]u8, len(p.source))
		if err != nil {
			held.reason = .Denied
			return {}
		}
		copy(source, p.source)
		held.source, held.record = source, decision.record
	}
	return {effect = decision.effect, record = decision.record}
}

// Leaves a run that has ended in its journal and is still held as running in the
// instance store: a command killed just before it settled.
leave_unsettled :: proc(home: string) -> (session: u64, ok: bool) {
	root := strings.concatenate({home, instances_screen.FOLDER}, context.temp_allocator)
	target := instances.Target{root = root, profile = "default", scope = .User}
	held: Held
	defer delete(held.source)
	why := instances.execution_transact(target, "nightly", true, nil, &held, reserve_visit)
	if why != .None || held.reason != .None || held.record.session == 0 {
		fmt.eprintfln("driver: no reservation: %v %v", why, held.reason)
		return 0, false
	}
	folder := fmt.tprintf("%s/run-%d", root, held.record.session)
	if posix.mkdir(strings.clone_to_cstring(folder, context.temp_allocator), {.IRUSR, .IWUSR, .IXUSR}) != .OK {
		return 0, false
	}
	held.start = true
	why = instances.execution_transact(target, "nightly", true, nil, &held, reserve_visit)
	if why != .None || held.reason != .None {
		fmt.eprintfln("driver: not started: %v %v", why, held.reason)
		return 0, false
	}
	end := runhost.pinned_execute({
		root = folder,
		run_id = held.record.session,
		source = held.source,
		revision = held.record.selected.revision,
		instance = held.record.selected.instance,
	}, context.allocator)
	if end != .Completed {
		fmt.eprintfln("driver: the run ended %v", end)
		return 0, false
	}
	return held.record.session, true
}

newest_running :: proc(d: ^instances_screen.Data) -> bool {
	return d.detail.present && d.detail.run_count > 0 && d.detail.runs[0].phase == .Running
}

newest_ended :: proc(d: ^instances_screen.Data) -> bool {
	return d.detail.present && d.detail.run_count > 0 && !execution.active(d.detail.runs[0].phase)
}

stop_mode :: proc(home: string) -> int {
	session, made := leave_unsettled(home)
	if !made {return 1}
	s: Session
	if !session_open(&s, home, instances_screen.SCREEN.source) {return fail("no hub")}
	follow :: proc(s: ^Session, session: u64) -> int {
		id := instances_screen.SCREEN.source.id
		data, ok := wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return len(d.rows) == 1})
		if !ok {return fail("the instance was not listed")}
		if !instance_code(s, "show", instances_screen.VERB_SHOW, screenfence.key_make(data.stamp, 0)) {
			return fail("no answer to show")
		}
		data, ok = wait_data(s, id, newest_running)
		if !ok {return fail("the run was not shown as running")}
		if !detail_line(data) {return 1}
		if !instance_code(s, "stop", instances_screen.VERB_STOP, session) {return fail("no answer to stop")}
		data, ok = wait_data(s, id, newest_ended)
		if !ok {return fail("the run stayed active")}
		if !detail_line(data) {return 1}
		return 0
	}
	code := follow(&s, session)
	if !session_close(&s, 10_000) {return fail("the worker did not stop")}
	return code
}

// ---- profiles ----------------------------------------------------------------

Profiles_Line :: struct {
	step, state, active: string,
	names:               []string,
	has_settings:        bool,
	color:               string,
}

profiles_line :: proc(step: string, data: ^settings_screen.Data) -> bool {
	part := &data.profiles
	names := make([]string, part.count, context.temp_allocator)
	for i in 0 ..< part.count {
		names[i] = lc.name_string(&part.names[i])
	}
	return emit(Profiles_Line{
		step = step,
		state = fmt.tprint(part.state),
		active = lc.name_string(&part.names[part.active]),
		names = names,
		has_settings = part.has_settings,
		color = fmt.tprint(part.color),
	})
}

profile_index :: proc(part: ^settings_screen.Profile_Part, name: string) -> int {
	for i in 0 ..< part.count {
		if lc.name_string(&part.names[i]) == name {return i}
	}
	return -1
}

settings_code :: proc(s: ^Session, action: string, verb: u8, key: u64) -> bool {
	code, ok := act(s, verb, key)
	if !ok {return false}
	return emit(Code_Line{action = action, code = fmt.tprint(settings_screen.Code(code))})
}

// What another command of the same home does.
create_work :: proc(home: string, revision: i64) -> bool {
	buf: [1024]u8
	root, ok := screenprofiles.root(home, buf[:])
	if !ok {return false}
	// Large.
	result, err := new(lc.Catalog)
	if err != nil {return false}
	defer free(result)
	input := lc.Catalog_Input{op = .Create, expected_revision = revision, expected_profile = lc.CATALOG_DEFAULT_PROFILE, name = "work"}
	reason := lc.catalog_change(root, input, result)
	if reason != .None {
		fmt.eprintfln("driver: the profile was not made: %v", reason)
		return false
	}
	return true
}

active_is :: proc(d: ^settings_screen.Data, name: string) -> bool {
	part := &d.profiles
	return part.state == .Ready && lc.name_string(&part.names[part.active]) == name
}

follow_profiles :: proc(s: ^Session, home: string) -> int {
	id := settings_screen.SCREEN.source.id
	data, ok := wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.state == .Ready})
	if !ok {return fail("the profiles were not read")}
	if !profiles_line("first", data) {return 1}
	if !create_work(home, data.profiles.catalog_revision) {return 1}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.count == 2})
	if !ok {return fail("the new profile was not read")}
	if !profiles_line("created", data) {return 1}

	index := profile_index(&data.profiles, "work")
	if index < 0 {return fail("no profile work")}
	if !settings_code(s, "use", settings_screen.VERB_USE, screenfence.key_make(data.stamp, index)) {return fail("no answer to use")}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "work") && d.profiles.has_settings})
	if !ok {return fail("work did not become active")}
	if !profiles_line("used", data) {return 1}

	if !settings_code(s, "color", settings_screen.VERB_COLOR, screenfence.key_make(data.stamp, int(lc.Color.Dark))) {
		return fail("no answer to color")
	}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.color == .Dark})
	if !ok {return fail("the color was not read")}
	if !profiles_line("dark", data) {return 1}

	index = profile_index(&data.profiles, lc.CATALOG_DEFAULT_PROFILE)
	if index < 0 {return fail("no default profile")}
	if !settings_code(s, "use", settings_screen.VERB_USE, screenfence.key_make(data.stamp, index)) {return fail("no answer to use")}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "default")})
	if !ok {return fail("default did not become active")}
	if !profiles_line("back", data) {return 1}

	index = profile_index(&data.profiles, "work")
	if index < 0 {return fail("no profile work")}
	if !settings_code(s, "remove", settings_screen.VERB_REMOVE, screenfence.key_make(data.stamp, index)) {
		return fail("no answer to remove")
	}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.count == 1})
	if !ok {return fail("work stayed")}
	if !profiles_line("removed", data) {return 1}
	return 0
}

profiles_mode :: proc(home: string) -> int {
	s: Session
	if !session_open(&s, home, settings_screen.SCREEN.source) {return fail("no hub")}
	code := follow_profiles(&s, home)
	if !session_close(&s, 10_000) {return fail("the worker did not stop")}
	return code
}

// ---- workers -----------------------------------------------------------------

Workers_Line :: struct {
	fault:    string,
	writable: bool,
	enabled:  bool,
	count:    int,
	phase:    string,
	live:     int,
	result:   u32,
}

Shutdown_Line :: struct {
	shutdown: bool,
}

workers_line :: proc(data: ^settings_screen.Data) -> bool {
	part := &data.workers
	return emit(Workers_Line{
		fault = fmt.tprint(part.fault),
		writable = part.writable,
		enabled = part.view.enabled,
		count = int(part.view.count),
		phase = fmt.tprint(part.view.phase),
		live = int(part.view.live),
		result = part.view.result,
	})
}

// enabled and count 3.
THREE_ENABLED :: u64(1 << 3 | 3)

follow_workers :: proc(s: ^Session) -> int {
	id := settings_screen.SCREEN.source.id
	data, ok := wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return true})
	if !ok {return fail("nothing was read")}
	if !workers_line(data) {return 1}
	change := data.workers.fault == .None && data.workers.writable
	write := screenfence.key_make(data.workers.stamp, int(THREE_ENABLED))
	if !settings_code(s, "write", settings_screen.VERB_WORKERS, write) {return fail("no answer to the change")}
	if !change {return 0}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {
		return d.workers.fault == .None && d.workers.view.enabled && d.workers.view.count == 3
	})
	if !ok {return fail("the setting was not read")}
	if !workers_line(data) {return 1}
	if !settings_code(s, "start", settings_screen.VERB_START, screenfence.key_make(data.workers.stamp, 0)) {return fail("no answer to start")}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {
		return d.workers.fault == .None && d.workers.view.phase == .Running && d.workers.view.completed == 1
	})
	if !ok {return fail("the workers did not run")}
	if !workers_line(data) {return 1}
	if !settings_code(s, "stop", settings_screen.VERB_STOP, screenfence.key_make(data.workers.stamp, 0)) {return fail("no answer to stop")}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {
		return d.workers.fault == .None && d.workers.view.phase == .Stopped
	})
	if !ok {return fail("the workers did not stop")}
	if !workers_line(data) {return 1}
	return 0
}

workers_mode :: proc(home: string) -> int {
	s: Session
	if !session_open(&s, home, settings_screen.SCREEN.source) {return fail("no hub")}
	code := follow_workers(&s)
	stopped := session_close(&s, SHUTDOWN_MS)
	if !emit(Shutdown_Line{shutdown = stopped}) {return 1}
	return code if stopped else 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver instances|stop|profiles|workers SCRATCH")}
	home := string(posix.getenv("HOME"))
	below := strings.concatenate({args[1], "/"}, context.temp_allocator)
	if !strings.has_prefix(home, below) {return fail("HOME is not below the scratch folder")}
	switch args[0] {
	case "instances": return instances_mode(home)
	case "stop": return stop_mode(home)
	case "profiles": return profiles_mode(home)
	case "workers": return workers_mode(home)
	}
	return fail("unknown mode")
}
