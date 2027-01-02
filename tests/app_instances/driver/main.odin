#+build darwin
// Driver of tests/app_instances/gate.py: the production sources of the
// Instances and Settings screens on a real hub and worker thread. It prints one
// JSON object per line and judges nothing: the expected values are in gate.py.
// No window is opened and HOME must be a private folder directly in the given
// scratch folder.
//
// usage: driver instances|stop|profiles|workers|records|session SCRATCH
//
// workers follows what the first read says. With workers that can be changed it
// sets 3, starts and stops them; otherwise it posts that one change and prints
// its answer.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import screenfence "../../../odin/appscreens/fence"
import instances_screen "../../../odin/appscreens/instances"
import screenprofiles "../../../odin/appscreens/profiles"
import settings_screen "../../../odin/appscreens/settings"
import execution "../../../odin/instanceexecution"
import instances "../../../odin/instances"
import lc "../../../odin/localconfig"
import runhost "../../../odin/runhost"
import kit "../../app_shell/kit"

WAIT :: 30 * time.Second
// The live sessions: the periods of a visible window. The workers mode stops
// sooner and says whether the worker was joined.
LIVE :: kit.Config{grace_ms = 10_000, visible = true}
WORKERS :: kit.Config{grace_ms = 3000, visible = true}

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

emit :: proc(value: any) -> bool {
	return kit.emit(value, context.temp_allocator)
}

// ---- hub ---------------------------------------------------------------------

// The live session of one source.
session :: proc(
	home: string,
	config: kit.Config,
	source: appmodel.Source,
	body: proc(s: ^kit.Session, user: rawptr) -> int,
	user: rawptr,
) -> (code: int, end: kit.End) {
	sources := [?]appmodel.Source{source}
	return kit.session_run(kit.production(), config, {home = home}, sources[:], body, user)
}

// Takes snapshots until ready accepts one. The result is borrowed until the next
// wait.
wait_data :: proc(s: ^kit.Session, id: string, ready: proc(data: ^$T) -> bool) -> (^T, bool) {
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
act :: proc(s: ^kit.Session, verb: u8, key: u64) -> (u8, bool) {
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

// The three builders make a whole line or none: its lists are of a, its texts are
// borrowed from data until the next model_take.
rows_line :: proc(data: ^instances_screen.Data, a: mem.Allocator) -> (Rows_Line, bool) {
	rows, err := make([]Row_Line, len(data.rows), a)
	if err != nil {return {}, false}
	for &row, i in data.rows {
		rows[i] = {
			scope = "user" if row.scope == .User else "project",
			identity = instances.text_string(&row.identity),
			name = instances.text_string(&row.name),
			workflow = instances.text_string(&row.workflow),
			revision = row.revision,
		}
	}
	return {profile = instances.text_string(&data.profile), folder = reflect.enum_string(data.folder), rows = rows}, true
}

detail_line :: proc(data: ^instances_screen.Data, a: mem.Allocator) -> (Detail_Line, bool) {
	detail := &data.detail
	runs, err := make([]Run_Line, detail.run_count, a)
	if err != nil {return {}, false}
	for i in 0 ..< detail.run_count {
		runs[i] = {session = detail.runs[i].session, phase = execution.phase_names[detail.runs[i].phase]}
	}
	return {
		identity = instances.text_string(&detail.identity),
		environment = string(detail.environment.text[:detail.environment.n]),
		variables = string(detail.variables.text[:detail.variables.n]),
		nodes = string(detail.nodes.text[:detail.nodes.n]),
		runs = runs,
		total = detail.total,
	}, true
}

// The line of the rows or details, and only then the request that depends on it.
// Nothing is asked for unless the line was written.
rows_then :: proc(data: ^instances_screen.Data, memory: kit.Memory, act: kit.Act, ctx: rawptr, verb: u8, key: u64) -> bool {
	line, ok := rows_line(data, memory.build)
	return ok && kit.emit_step(line, memory) && act(ctx, verb, key)
}

detail_then :: proc(data: ^instances_screen.Data, memory: kit.Memory, act: kit.Act, ctx: rawptr, verb: u8, key: u64) -> bool {
	line, ok := detail_line(data, memory.build)
	return ok && kit.emit_step(line, memory) && act(ctx, verb, key)
}

emit_rows :: proc(data: ^instances_screen.Data) -> bool {
	line, ok := rows_line(data, context.temp_allocator)
	return ok && emit(line)
}

emit_detail :: proc(data: ^instances_screen.Data) -> bool {
	line, ok := detail_line(data, context.temp_allocator)
	return ok && emit(line)
}

instance_code :: proc(s: ^kit.Session, action: string, verb: u8, key: u64) -> bool {
	code, ok := act(s, verb, key)
	if !ok {return false}
	return emit(Code_Line{action = action, code = reflect.enum_string(instances_screen.Code(code))})
}

// ctx: the ^kit.Session. Posts the request, waits for its outcome and prints it.
instance_act :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	action := "stop"
	switch verb {
	case instances_screen.VERB_SHOW: action = "show"
	case instances_screen.VERB_REMOVE: action = "remove"
	}
	if !instance_code((^kit.Session)(ctx), action, verb, key) {
		fmt.eprintfln("driver: no answer to %s", action)
		return false
	}
	return true
}

follow_instances :: proc(s: ^kit.Session, user: rawptr) -> int {
	id := instances_screen.SCREEN.source.id
	data, ok := wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return len(d.rows) == 2})
	if !ok {return fail("the two instances were not listed")}
	// nightly, of the user scope, is the first row.
	show := screenfence.key_make(data.stamp, 0)
	if !rows_then(data, kit.live_memory(), instance_act, s, instances_screen.VERB_SHOW, show) {return 1}
	data, ok = wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return d.detail.present})
	if !ok {return fail("no details")}
	remove := screenfence.key_make(data.stamp, 1)
	if !detail_then(data, kit.live_memory(), instance_act, s, instances_screen.VERB_REMOVE, remove) {return 1}
	data, ok = wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return len(d.rows) == 1})
	if !ok {return fail("the removed instance stayed")}
	if !emit_rows(data) {return 1}
	return 0
}

instances_mode :: proc(home: string) -> int {
	code, _ := session(home, LIVE, instances_screen.SCREEN.source, follow_instances, nil)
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

// The instance store below home, copied into a.
unsettled_root :: proc(home: string, a: mem.Allocator) -> (string, bool) {
	root, err := strings.concatenate({home, instances_screen.FOLDER}, a)
	return root, err == nil
}

// The folder of a run below root, as text and as the C string mkdir takes, both
// of a.
run_folder :: proc(root: string, session: u64, a: mem.Allocator) -> (folder: string, path: cstring, ok: bool) {
	digits: [24]u8
	text, err := strings.concatenate({root, "/run-", strconv.write_uint(digits[:], session, 10)}, a)
	if err != nil {return}
	terminated, cerr := strings.clone_to_cstring(text, a)
	if cerr != nil {return}
	return text, terminated, true
}

// Leaves a run that has ended in its journal and is still held as running in the
// instance store: a command killed just before it settled.
leave_unsettled :: proc(home: string) -> (session: u64, ok: bool) {
	root, rooted := unsettled_root(home, context.temp_allocator)
	if !rooted {
		fmt.eprintln("driver: no memory for the store path")
		return 0, false
	}
	target := instances.Target{root = root, profile = "default", scope = .User}
	held: Held
	defer delete(held.source)
	why := instances.execution_transact(target, "nightly", true, nil, &held, reserve_visit)
	if why != .None || held.reason != .None || held.record.session == 0 {
		fmt.eprintfln("driver: no reservation: %v %v", why, held.reason)
		return 0, false
	}
	folder, path, made := run_folder(root, held.record.session, context.temp_allocator)
	if !made {
		fmt.eprintln("driver: no memory for the run folder")
		return 0, false
	}
	if posix.mkdir(path, {.IRUSR, .IWUSR, .IXUSR}) != .OK {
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

// user: the u64 session of the run left unsettled.
follow_stop :: proc(s: ^kit.Session, user: rawptr) -> int {
	held := (^u64)(user)^
	id := instances_screen.SCREEN.source.id
	data, ok := wait_data(s, id, proc(d: ^instances_screen.Data) -> bool {return len(d.rows) == 1})
	if !ok {return fail("the instance was not listed")}
	if !instance_code(s, "show", instances_screen.VERB_SHOW, screenfence.key_make(data.stamp, 0)) {
		return fail("no answer to show")
	}
	data, ok = wait_data(s, id, newest_running)
	if !ok {return fail("the run was not shown as running")}
	if data.detail.runs[0].session != held {return fail("another session was shown")}
	if data.stop == 0 {return fail("no stop was offered")}
	if !detail_then(data, kit.live_memory(), instance_act, s, instances_screen.VERB_STOP, data.stop) {return 1}
	data, ok = wait_data(s, id, newest_ended)
	if !ok {return fail("the run stayed active")}
	if !emit_detail(data) {return 1}
	return 0
}

stop_mode :: proc(home: string) -> int {
	held, made := leave_unsettled(home)
	if !made {return 1}
	code, _ := session(home, LIVE, instances_screen.SCREEN.source, follow_stop, &held)
	return code
}

// ---- profiles ----------------------------------------------------------------

Profiles_Line :: struct {
	step, state, active: string,
	names:               []string,
	has_settings:        bool,
	color:               string,
}

profiles_line :: proc(step: string, data: ^settings_screen.Data, a: mem.Allocator) -> (Profiles_Line, bool) {
	part := &data.profiles
	names, err := make([]string, part.count, a)
	if err != nil {return {}, false}
	for i in 0 ..< part.count {
		names[i] = lc.name_string(&part.names[i])
	}
	return {
		step = step,
		state = reflect.enum_string(part.state),
		active = lc.name_string(&part.names[part.active]),
		names = names,
		has_settings = part.has_settings,
		color = reflect.enum_string(part.color),
	}, true
}

// Like rows_then, for the profiles.
profiles_then :: proc(step: string, data: ^settings_screen.Data, memory: kit.Memory, act: kit.Act, ctx: rawptr, verb: u8, key: u64) -> bool {
	line, ok := profiles_line(step, data, memory.build)
	return ok && kit.emit_step(line, memory) && act(ctx, verb, key)
}

emit_profiles :: proc(step: string, data: ^settings_screen.Data) -> bool {
	line, ok := profiles_line(step, data, context.temp_allocator)
	return ok && emit(line)
}

profile_index :: proc(part: ^settings_screen.Profile_Part, name: string) -> int {
	for i in 0 ..< part.count {
		if lc.name_string(&part.names[i]) == name {return i}
	}
	return -1
}

settings_code :: proc(s: ^kit.Session, action: string, verb: u8, key: u64) -> bool {
	code, ok := act(s, verb, key)
	if !ok {return false}
	return emit(Code_Line{action = action, code = reflect.enum_string(settings_screen.Code(code))})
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

// What the requests of follow_profiles need. Both are borrowed for the session.
Profiles :: struct {
	session: ^kit.Session,
	home:    string,
}

// ctx: the ^Profiles. The first change is made as another command would: key is
// the revision of the catalog. verb 0 names it.
MAKE_WORK :: u8(0)

profiles_act :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	p := (^Profiles)(ctx)
	if verb == MAKE_WORK {return create_work(p.home, i64(key))}
	action := "remove"
	switch verb {
	case settings_screen.VERB_USE: action = "use"
	case settings_screen.VERB_COLOR: action = "color"
	}
	if !settings_code(p.session, action, verb, key) {
		fmt.eprintfln("driver: no answer to %s", action)
		return false
	}
	return true
}

// user: the string of the home.
follow_profiles :: proc(s: ^kit.Session, user: rawptr) -> int {
	p := Profiles{session = s, home = (^string)(user)^}
	id := settings_screen.SCREEN.source.id
	data, ok := wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.state == .Ready})
	if !ok {return fail("the profiles were not read")}
	revision := u64(data.profiles.catalog_revision)
	if !profiles_then("first", data, kit.live_memory(), profiles_act, &p, MAKE_WORK, revision) {return 1}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.count == 2})
	if !ok {return fail("the new profile was not read")}

	index := profile_index(&data.profiles, "work")
	if index < 0 {return fail("no profile work")}
	use := screenfence.key_make(data.stamp, index)
	if !profiles_then("created", data, kit.live_memory(), profiles_act, &p, settings_screen.VERB_USE, use) {return 1}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "work") && d.profiles.has_settings})
	if !ok {return fail("work did not become active")}

	dark := screenfence.key_make(data.stamp, int(lc.Color.Dark))
	if !profiles_then("used", data, kit.live_memory(), profiles_act, &p, settings_screen.VERB_COLOR, dark) {return 1}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.color == .Dark})
	if !ok {return fail("the color was not read")}

	index = profile_index(&data.profiles, lc.CATALOG_DEFAULT_PROFILE)
	if index < 0 {return fail("no default profile")}
	back := screenfence.key_make(data.stamp, index)
	if !profiles_then("dark", data, kit.live_memory(), profiles_act, &p, settings_screen.VERB_USE, back) {return 1}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "default")})
	if !ok {return fail("default did not become active")}

	index = profile_index(&data.profiles, "work")
	if index < 0 {return fail("no profile work")}
	remove := screenfence.key_make(data.stamp, index)
	if !profiles_then("back", data, kit.live_memory(), profiles_act, &p, settings_screen.VERB_REMOVE, remove) {return 1}
	data, ok = wait_data(s, id, proc(d: ^settings_screen.Data) -> bool {return d.profiles.count == 1})
	if !ok {return fail("work stayed")}
	if !emit_profiles("removed", data) {return 1}
	return 0
}

profiles_mode :: proc(home: string) -> int {
	borrowed := home
	code, _ := session(home, LIVE, settings_screen.SCREEN.source, follow_profiles, &borrowed)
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
		fault = reflect.enum_string(part.fault),
		writable = part.writable,
		enabled = part.view.enabled,
		count = int(part.view.count),
		phase = reflect.enum_string(part.view.phase),
		live = int(part.view.live),
		result = part.view.result,
	})
}

// enabled and count 3.
THREE_ENABLED :: u64(1 << 3 | 3)

follow_workers :: proc(s: ^kit.Session, user: rawptr) -> int {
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
	code, end := session(home, WORKERS, settings_screen.SCREEN.source, follow_workers, nil)
	// A session that was not set up printed nothing and prints nothing now.
	if end != .Refused && !emit(Shutdown_Line{shutdown = end == .Stopped}) {return 1}
	return code
}

// ---- records under refused memory --------------------------------------------

Refused_Line :: struct {
	builder: string,
	refused: int,
}

Folder_Line :: struct {
	folder: string,
}

// How many requests for memory a builder makes, each refused in turn without a
// record. gate.py holds the expected lines.
refused_line :: proc(builder: string, ctx: rawptr, build: proc(ctx: rawptr, a: mem.Allocator) -> bool) -> bool {
	count, ok := kit.refusals(ctx, build)
	return ok && emit(Refused_Line{builder, count})
}

records :: proc() -> int {
	ok: [3]bool
	rows: [1]instances_screen.Row
	rows[0] = {scope = .User, revision = 2}
	rows[0].identity, ok[0] = instances.text_make("nightly")
	rows[0].name, ok[1] = instances.text_make("Nightly")
	rows[0].workflow, ok[2] = instances.text_make("daily")
	listed := instances_screen.Data{folder = .Ready, rows = rows[:]}
	named: bool
	listed.profile, named = instances.text_make("default")
	if !ok[0] || !ok[1] || !ok[2] || !named {return fail("a synthetic text is too long")}
	listed.detail.identity = rows[0].identity
	listed.detail.environment.n = copy(listed.detail.environment.text[:], "GATE_NAME")
	listed.detail.runs[0] = {session = 1, phase = .Completed}
	listed.detail.run_count, listed.detail.total = 1, 1

	if !refused_line("rows", &listed, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := rows_line((^instances_screen.Data)(ctx), a)
		return ok
	}) || !emit_rows(&listed) {return 1}
	if !refused_line("detail", &listed, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := detail_line((^instances_screen.Data)(ctx), a)
		return ok
	}) || !emit_detail(&listed) {return 1}

	settings := settings_screen.Data{}
	part := &settings.profiles
	part.state, part.count, part.active, part.has_settings, part.color = .Ready, 2, 1, true, .Dark
	first, first_ok := lc.profile_name("default")
	second, second_ok := lc.profile_name("work")
	if !first_ok || !second_ok {return fail("a synthetic profile name was refused")}
	part.names[0], part.names[1] = first, second
	if !refused_line("profiles", &settings, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := profiles_line("used", (^settings_screen.Data)(ctx), a)
		return ok
	}) || !emit_profiles("used", &settings) {return 1}

	// The path copies of leave_unsettled.
	if !refused_line("store path", nil, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := unsettled_root("/synthetic", a)
		return ok
	}) {return 1}
	if !refused_line("run folder", nil, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, _, ok := run_folder("/synthetic/store", 12, a)
		return ok
	}) {return 1}
	folder, path, made := run_folder("/synthetic/store", 12, context.temp_allocator)
	if !made || string(path) != folder || !emit(Folder_Line{folder}) {return 1}

	// A line that cannot be serialized is not written at all.
	none := kit.Refusing{backing = context.temp_allocator}
	written := kit.emit(Folder_Line{folder}, kit.refusing(&none))
	if !emit(Refused_Line{"serialization", 0 if written else 1}) {return 1}
	return 0 if refusals_stop_the_steps(&listed, &settings) else 1
}

// ---- the steps of the live modes under refused memory ------------------------

// What the three steps with a dependent request run on in a control. Every
// pointer is owned by the caller of traced.
Control :: struct {
	listed:   ^instances_screen.Data,
	settings: ^settings_screen.Data,
	rows:     kit.Memory,
	detail:   kit.Memory,
	profiles: kit.Memory,
	steps:    ^kit.Steps,
}

// ctx: the ^kit.Steps. The requests of the three steps, in the order of control_steps.
note_remove :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	kit.note_request((^kit.Steps)(ctx), "remove", key)
	return true
}

note_show :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	kit.note_request((^kit.Steps)(ctx), "show", key)
	return true
}

note_use :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	kit.note_request((^kit.Steps)(ctx), "use", key)
	return true
}

control_steps :: proc(s: ^kit.Session, user: rawptr) -> int {
	c := (^Control)(user)
	if !rows_then(c.listed, c.rows, note_show, c.steps, instances_screen.VERB_SHOW, 1) {return 1}
	if !detail_then(c.listed, c.detail, note_remove, c.steps, instances_screen.VERB_REMOVE, 2) {return 1}
	if !profiles_then("used", c.settings, c.profiles, note_use, c.steps, settings_screen.VERB_USE, 3) {return 1}
	return 0
}

// Refused memory at every place of the three steps, then all of them whole.
// gate.py holds what each must have done.
refusals_stop_the_steps :: proc(listed: ^instances_screen.Data, settings: ^settings_screen.Data) -> bool {
	cases := [?]struct {
		name:                                                     string,
		rows_build, rows_write, detail_build, detail_write, profiles_build, profiles_write: int,
	}{
		{"rows array", 0, kit.ALL, kit.ALL, kit.ALL, kit.ALL, kit.ALL},
		{"rows line", kit.ALL, 0, kit.ALL, kit.ALL, kit.ALL, kit.ALL},
		{"runs array", kit.ALL, kit.ALL, 0, kit.ALL, kit.ALL, kit.ALL},
		{"detail line", kit.ALL, kit.ALL, kit.ALL, 0, kit.ALL, kit.ALL},
		{"names array", kit.ALL, kit.ALL, kit.ALL, kit.ALL, 0, kit.ALL},
		{"profiles line", kit.ALL, kit.ALL, kit.ALL, kit.ALL, kit.ALL, 0},
		{"nothing refused", kit.ALL, kit.ALL, kit.ALL, kit.ALL, kit.ALL, kit.ALL},
	}
	for c in cases {
		rows, detail, profiles: kit.Short
		noted: kit.Steps
		control := Control{
			listed = listed,
			settings = settings,
			rows = kit.short_memory(&rows, c.rows_build, c.rows_write),
			detail = kit.short_memory(&detail, c.detail_build, c.detail_write),
			profiles = kit.short_memory(&profiles, c.profiles_build, c.profiles_write),
			steps = &noted,
		}
		if !kit.traced(c.name, LIVE, control_steps, &control, &noted) {return false}
	}
	return output_faults_stop_the_steps(listed, settings)
}

// A line that is not written whole, after a prefix or at its LF, stops the steps
// before the request that depends on it. Short writes that go on do not.
// at: the faulted line, 0 rows, 1 details and 2 profiles; -1: none.
output_faults_stop_the_steps :: proc(listed: ^instances_screen.Data, settings: ^settings_screen.Data) -> bool {
	cases := [?]struct {
		name:       string,
		at, prefix: int,
	}{
		{"rows cut", 0, 5},
		{"rows unended", 0, kit.ALL},
		{"detail cut", 1, 5},
		{"detail unended", 1, kit.ALL},
		{"profiles cut", 2, 5},
		{"profiles unended", 2, kit.ALL},
		{"short writes", -1, 0},
	}
	for c in cases {
		writers: [3]kit.Faulty
		for &w in writers {w = kit.short_writes()}
		if c.at >= 0 {writers[c.at] = {prefix = c.prefix, step = max(int)}}
		noted: kit.Steps
		control := Control{
			listed = listed,
			settings = settings,
			rows = kit.live_memory(),
			detail = kit.live_memory(),
			profiles = kit.live_memory(),
			steps = &noted,
		}
		control.rows.out = kit.faulty(&writers[0])
		control.detail.out = kit.faulty(&writers[1])
		control.profiles.out = kit.faulty(&writers[2])
		if !kit.traced(c.name, LIVE, control_steps, &control, &noted) {return false}
	}
	return true
}

run :: proc(args: []string) -> int {
	if len(args) < 2 || len(args) > 3 {return fail("usage: driver MODE SCRATCH [DESKTOP_OPTION]")}
	options := args[0] == "desktop-configure" || args[0] == "desktop-overlap" || args[0] == "desktop-cut" ||
		args[0] == "desktop-catalog-stop" || args[0] == "desktop-running"
	if options != (len(args) == 3) {return fail("wrong number of arguments for this driver mode")}
	home := string(posix.getenv("HOME"))
	if why := kit.check_home(home, args[1], context.temp_allocator); why != .None {
		fmt.eprintfln("driver: HOME refused: %v", why)
		return 1
	}
	switch args[0] {
	case "desktop-configure": return desktop_configure_fixture(home, args[2])
	case "desktop-overlap", "desktop-cut", "desktop-catalog-stop", "desktop-running": return desktop_case(home, args[1], args[0], args[2])
	case "desktop-recover", "desktop-reopen": return desktop_case(home, args[1], args[0], "")
	case "instances": return instances_mode(home)
	case "stop": return stop_mode(home)
	case "profiles": return profiles_mode(home)
	case "profile_bootstrap_reopen", "profile_reopen", "profile_ready_create", "profile_rename", "profile_sync":
		return profile_mode(home, args[0])
	case "profile_read": return profile_read(home)
	case "profile_records": return profile_records()
	case "workers": return workers_mode(home)
	case "records": return records()
	case "session": return kit.session_control({LIVE, WORKERS}, home, args[1])
	}
	return fail("unknown mode")
}
