#+test
#+build darwin
package instances_screen

import "core:c"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import barcheck "../../appshell/barcheck"
import decide "../../appshell/decide"
import execution "../../instanceexecution"
import instances "../../instances"
import lc "../../localconfig"
import screenfence "../fence"
import screenprofiles "../profiles"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private = "file")
Item :: struct {
	profile:  string,
	scope:    instances.Scope,
	identity: string,
	name:     string,
	workflow: string,
	revision: u64,
}

@(private = "file")
Fake :: struct {
	profile:          string,
	place:            Place,
	image:            Stamp,
	items:            [dynamic]Item, // identity order within a profile and scope
	history:          [dynamic]Run, // newest first
	runs_error:       instances.Error,
	remove_result:    instances.Error,
	stop_code:        Code,
	list_calls:       int,
	show_calls:       int,
	remove_calls:     int,
	stop_calls:       int,
	removed_revision: u64,
	stopped:          Run,
}

@(private = "file")
text_of :: proc(s: string) -> instances.Text {
	text, _ := instances.text_make(s)
	return text
}

@(private = "file")
fake_profile :: proc(user: rawptr, home: string, out: ^screenprofiles.Observed) {
	f := (^Fake)(user)
	out^ = {}
	lc.catalog_initial(&out.catalog)
	out.catalog.active, _ = lc.profile_name(f.profile)
}

@(private = "file")
fake_place :: proc(user: rawptr, home: string, problem: ^appmodel.Problem) -> (Place, Stamp) {
	f := (^Fake)(user)
	if f.place == .Refused {appmodel.problem_set(problem, "The instances folder must be private (mode 0700).")}
	return f.place, f.image
}

@(private = "file")
instance_of :: proc(item: Item) -> instances.Instance {
	return {
		identity = text_of(item.identity),
		profile = text_of(item.profile),
		scope = item.scope,
		binding = {workflow = text_of(item.workflow)},
		display_name = text_of(item.name),
		revision = item.revision,
	}
}

@(private = "file")
fake_list :: proc(user: rawptr, home, profile: string, scope: instances.Scope, a: mem.Allocator) -> (result: instances.Result) {
	f := (^Fake)(user)
	f.list_calls += 1
	result.allocator = a
	count := 0
	for item in f.items {
		if item.profile == profile && item.scope == scope {count += 1}
	}
	if count == 0 {return}
	items, err := make([]instances.Instance, count, a)
	if err != nil {
		result.error = .Resource
		return
	}
	at := 0
	for item in f.items {
		if item.profile != profile || item.scope != scope {continue}
		items[at] = instance_of(item)
		at += 1
	}
	result.items = items
	return
}

// The environment form of the store: name, NUL, value, NUL.
@(private = "file")
env_add :: proc(env: ^instances.Env, name, value: string) {
	at := int(env.used)
	at += copy(env.b[at:], name)
	at += 1
	at += copy(env.b[at:], value)
	at += 1
	env.used = u16(at)
	env.count += 1
}

@(private = "file")
fake_show :: proc(user: rawptr, home: string, who: Who, a: mem.Allocator) -> (result: instances.Result) {
	f := (^Fake)(user)
	f.show_calls += 1
	result.allocator = a
	for item in f.items {
		if item.profile != who.profile || item.scope != who.scope || item.identity != who.identity {continue}
		items, err := make([]instances.Instance, 1, a)
		keys, kerr := make([]instances.Item_Keys, 1, a)
		if err != nil || kerr != nil {
			delete(items, a)
			delete(keys, a)
			result.error = .Resource
			return
		}
		items[0] = instance_of(item)
		env_add(&items[0].env, "A", "secret-one")
		env_add(&items[0].env, "B", "secret-two")
		keys[0].defaults.count = 1
		keys[0].defaults.n[0] = u8(copy(keys[0].defaults.b[0][:], "limit"))
		result.items, result.keys = items, keys
		return
	}
	result.error = .Not_Found
	return
}

@(private = "file")
fake_runs :: proc(user: rawptr, home: string, who: Who, detail: ^Detail, a: mem.Allocator) -> instances.Error {
	f := (^Fake)(user)
	detail.run_count, detail.total = 0, 0
	if f.runs_error != .None {return f.runs_error}
	for run in f.history {
		detail.total += 1
		if detail.run_count == MAX_RUNS {continue}
		detail.runs[detail.run_count] = run
		detail.run_count += 1
	}
	return .None
}

@(private = "file")
fake_remove :: proc(user: rawptr, home: string, who: Who, revision: u64, a: mem.Allocator) -> instances.Error {
	f := (^Fake)(user)
	f.remove_calls += 1
	f.removed_revision = revision
	if f.remove_result != .None {return f.remove_result}
	for item, i in f.items {
		if item.profile == who.profile && item.scope == who.scope && item.identity == who.identity {
			ordered_remove(&f.items, i)
			f.image.size += 1
			break
		}
	}
	return .None
}

@(private = "file")
fake_stop :: proc(user: rawptr, home: string, who: Who, run: Run, a: mem.Allocator) -> Code {
	f := (^Fake)(user)
	f.stop_calls += 1
	f.stopped = run
	return f.stop_code
}

@(private = "file")
store_of :: proc(f: ^Fake) -> Store {
	return {
		user = f,
		profile = fake_profile,
		place = fake_place,
		list = fake_list,
		show = fake_show,
		runs = fake_runs,
		remove = fake_remove,
		stop = fake_stop,
	}
}

@(private = "file")
fake_make :: proc() -> Fake {
	return {profile = "default", image = {inode = 1, size = 1}}
}

@(private = "file")
fake_done :: proc(f: ^Fake) {
	delete(f.items)
	delete(f.history)
}

@(private = "file")
add :: proc(f: ^Fake, identity: string, scope := instances.Scope.User, revision: u64 = 1, profile := "default") {
	append(&f.items, Item{profile = profile, scope = scope, identity = identity, name = identity, workflow = "daily", revision = revision})
}

// What the store looks like after somebody else changed it.
@(private = "file")
changed :: proc(f: ^Fake) {
	f.items[0].revision += 1
	f.image.size += 1
}

@(private = "file")
Read :: struct {
	status:  appmodel.Read_Status,
	data:    ^Data, // nil unless published
	problem: appmodel.Problem,
}

@(private = "file")
read :: proc(r: ^Reader, full := false) -> (out: Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	out.status = reader_read(r, full, nil, &draft, &out.problem)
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
string_of :: proc(text: ^instances.Text) -> string {
	return instances.text_string(text)
}

@(test)
lists_both_scopes :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha", .User, 2)
	add(&f, "team", .Project, 7)
	add(&f, "beta", .User, 3)
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, got.data.stamp, u64(1))
	testing.expect_value(t, string_of(&got.data.profile), "default")
	testing.expect_value(t, len(got.data.rows), 3)
	want := [3]string{"alpha", "beta", "team"}
	revisions := [3]u64{2, 3, 7}
	for &row, i in got.data.rows {
		testing.expect_value(t, string_of(&row.identity), want[i])
		testing.expect_value(t, string_of(&row.name), want[i])
		testing.expect_value(t, string_of(&row.workflow), "daily")
		testing.expect_value(t, row.revision, revisions[i])
		testing.expect_value(t, row.scope, instances.Scope.Project if i == 2 else instances.Scope.User)
	}
}

@(test)
image_read_on_change :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	r := opened(t, &f)
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.list_calls, 2) // one per scope
	f.image.size += 1
	read(r)
	testing.expect_value(t, f.list_calls, 4)
}

@(test)
absent_and_refused :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	f.place = .Absent
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(got.data.rows), 0)
	testing.expect_value(t, got.data.folder, Folder.Absent)
	testing.expect_value(t, f.list_calls, 0)
	f.place = .Refused
	refused := read(r)
	testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&refused.problem), "The instances folder must be private (mode 0700).")
	f.place = .Ready
	add(&f, "alpha")
	again := read(r)
	testing.expect_value(t, again.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(again.data.rows), 1)
}

@(test)
profile_change_reloads :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	add(&f, "other", profile = "work")
	r := opened(t, &f)
	defer reader_close(r)
	first := read(r)
	testing.expect_value(t, first.data.stamp, u64(1))
	f.profile = "work"
	second := read(r)
	testing.expect_value(t, second.status, appmodel.Read_Status.Published)
	testing.expect_value(t, second.data.stamp, u64(2))
	testing.expect_value(t, string_of(&second.data.profile), "work")
	testing.expect_value(t, len(second.data.rows), 1)
	testing.expect_value(t, string_of(&second.data.rows[0].identity), "other")
}

@(test)
detail_follows_request :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	for session := u64(7); session >= 1; session -= 1 {
		append(&f.history, Run{session = session, revision = 1, phase = .Completed})
	}
	r := opened(t, &f)
	defer reader_close(r)
	first := read(r)
	testing.expect(t, !first.data.detail.present)
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Done)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, got.data.stamp, u64(1))
	detail := &got.data.detail
	testing.expect(t, detail.present)
	testing.expect_value(t, string(detail.environment.text[:detail.environment.n]), "A, B")
	testing.expect_value(t, detail.environment.count, 2)
	testing.expect_value(t, string(detail.variables.text[:detail.variables.n]), "limit")
	testing.expect_value(t, detail.nodes.count, 0)
	testing.expect_value(t, detail.run_count, 5)
	testing.expect_value(t, detail.total, 7)
	for i in 0 ..< 5 {
		testing.expect_value(t, detail.runs[i].session, u64(7 - i))
	}
	bytes := mem.ptr_to_bytes(detail)
	testing.expect(t, !strings.contains(string(bytes), "secret"))
}

@(test)
show_is_fenced :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	changed(&f)
	testing.expect_value(t, read(r).data.stamp, u64(2))
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Stale)
	testing.expect(t, !r.want.set)
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(2, 0)), Code.Done)
	testing.expect(t, r.want.set)
}

@(test)
remove_is_fenced :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	changed(&f)
	testing.expect_value(t, read(r).data.stamp, u64(2))
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Stale)
	testing.expect_value(t, f.remove_calls, 0)
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(2, 0)), Code.Done)
	testing.expect_value(t, f.remove_calls, 1)
	testing.expect_value(t, f.removed_revision, u64(2))
}

@(test)
remove_refuses_running :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	append(&f.history, Run{session = 3, revision = 1, phase = .Running})
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Running)
	testing.expect_value(t, f.remove_calls, 0)
}

@(test)
stop_is_fenced :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	f.stop_code = .Done
	add(&f, "alpha")
	append(&f.history, Run{session = 4, revision = 9, phase = .Running})
	append(&f.history, Run{session = 3, revision = 8, phase = .Completed})
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	// No detail was published yet.
	testing.expect_value(t, act(r, VERB_STOP, 4), Code.Stale)
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Done)
	read(r)
	testing.expect_value(t, act(r, VERB_STOP, 9), Code.Stale)
	testing.expect_value(t, act(r, VERB_STOP, 3), Code.Stale)
	testing.expect_value(t, f.stop_calls, 0)
	testing.expect_value(t, act(r, VERB_STOP, 4), Code.Done)
	testing.expect_value(t, f.stop_calls, 1)
	testing.expect_value(t, f.stopped, Run{session = 4, revision = 9, phase = .Running})
}

@(test)
remove_needs_runs :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	r := opened(t, &f)
	defer reader_close(r)
	read(r)
	Case :: struct {
		why:  instances.Error,
		code: Code,
	}
	cases := [?]Case{{.Busy, .Busy}, {.Not_Found, .Stale}, {.IO, .Failed}, {.Resource, .Failed}, {.Unsafe, .Failed}, {.Corrupt, .Failed}}
	for c in cases {
		f.runs_error = c.why
		testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), c.code)
		testing.expect_value(t, f.remove_calls, 0)
		calls := f.list_calls
		read(r)
		testing.expect_value(t, f.list_calls, calls + 2)
	}
	f.runs_error = .None
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Done)
	testing.expect_value(t, f.remove_calls, 1)
}

// ---- a real store ------------------------------------------------------------

@(private = "file")
PLAN :: `{"format":"noko-local-v1","id":"daily","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
cpath :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
put_file :: proc(t: ^testing.T, path, data: string) {
	fd := posix.open(cpath(path), {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	testing.expect_value(t, int(posix.write(fd, raw_data(data), c.size_t(len(data)))), len(data))
	testing.expect(t, posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK)
	posix.close(fd)
}

@(private = "file")
make_dir :: proc(t: ^testing.T, path: string) {
	testing.expect(t, posix.mkdir(cpath(path), transmute(posix.mode_t)u16(0o700)) == .OK)
	testing.expect(t, posix.chmod(cpath(path), transmute(posix.mode_t)u16(0o700)) == .OK)
}

// The real path, since the store refuses every symbolic link component.
@(private = "file")
new_home :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil {testing.fail_now(t, "TMPDIR is required")}
	resolved: [1024]u8
	if posix.realpath(base, raw_data(resolved[:])) == nil {testing.fail_now(t, "TMPDIR is unresolved")}
	buf: [1100]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/inst.XXXXXX", string(cstring(raw_data(resolved[:])))))
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private directory")}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

@(private = "file")
Step_Call :: struct {
	request: execution.Request,
	source:  []u8,
	reason:  execution.Reason,
	record:  execution.Record,
}

@(private = "file")
step_visit :: proc(ctx: rawptr, p: ^instances.Key_View) -> instances.Change {
	call := (^Step_Call)(ctx)
	view := execution.Context{
		authorized = true,
		live = p.live,
		row = p.row.revision,
		selection = p.selection,
		next = p.next,
		birth = {p.row.binding.revision, p.row.binding.instance},
	}
	for &item in p.history {
		if execution.active(item.record.phase) {view.held = item.record}
		if item.record.session == call.request.session {view.target = item.record}
	}
	decision := execution.decide(view, call.request)
	call.reason = decision.reason
	if decision.reason != .None {return {}}
	if call.request.op == .Reload {
		return {effect = decision.effect, selection = decision.selection, source = call.source}
	}
	call.record = decision.record
	return {effect = decision.effect, record = decision.record}
}

@(private = "file")
read_image_file :: proc(path: string) -> string {
	fd := posix.open(cpath(path), {})
	if fd < 0 {return ""}
	defer posix.close(fd)
	data := make([]u8, 1024 * 1024, context.temp_allocator)
	used := 0
	for used < len(data) {
		rest := data[used:]
		n := posix.read(fd, raw_data(rest), c.size_t(len(rest)))
		if n <= 0 {break}
		used += int(n)
	}
	return string(data[:used])
}

@(test)
native_stop_without_journal :: proc(t: ^testing.T) {
	home := new_home(t)
	store := native_store()
	problem: appmodel.Problem
	place, _ := store.place(store.user, home, &problem)
	testing.expect_value(t, place, Place.Absent)
	make_dir(t, fmt.tprintf("%s/.noko", home))
	make_dir(t, fmt.tprintf("%s/.noko/nokoapp", home))
	place, _ = store.place(store.user, home, &problem)
	testing.expect_value(t, place, Place.Absent)
	root := fmt.tprintf("%s%s", home, FOLDER)
	make_dir(t, root)
	definition := fmt.tprintf("%s/plan.json", home)
	put_file(t, definition, PLAN)
	target := instances.Target{root = root, profile = "default", scope = .User}

	created := instances.execute(target, {verb = .Create, identity = "nightly", workflow = "daily", display_name = "nightly", definition = definition})
	testing.expect_value(t, created.error, instances.Error.None)
	instances.result_release(&created)

	source, binding, why := instances.read_selection(definition, "daily")
	testing.expect_value(t, why, instances.Error.None)
	defer delete(source)
	call := Step_Call{source = source, request = {op = .Reload, expected = 1, candidate = {binding.revision, binding.instance}}}
	testing.expect_value(t, instances.execution_transact(target, "nightly", true, nil, &call, step_visit), instances.Error.None)
	testing.expect_value(t, call.reason, execution.Reason.None)
	call.request = {op = .Run, expected = 1}
	testing.expect_value(t, instances.execution_transact(target, "nightly", true, nil, &call, step_visit), instances.Error.None)
	testing.expect_value(t, call.reason, execution.Reason.None)
	session := call.record.session
	call.request = {op = .Start, session = session}
	testing.expect_value(t, instances.execution_transact(target, "nightly", true, nil, &call, step_visit), instances.Error.None)
	testing.expect_value(t, call.reason, execution.Reason.None)

	image := fmt.tprintf("%s/instances.img", root)
	before := read_image_file(image)
	testing.expect(t, len(before) > 0)
	who := Who{profile = "default", scope = .User, identity = "nightly"}
	place, _ = store.place(store.user, home, &problem)
	testing.expect_value(t, place, Place.Ready)
	listed := store.list(store.user, home, "default", .User, context.allocator)
	testing.expect_value(t, len(listed.items), 1)
	instances.result_release(&listed)
	detail: Detail
	testing.expect_value(t, store.runs(store.user, home, who, &detail, context.allocator), instances.Error.None)
	testing.expect_value(t, detail.run_count, 1)
	testing.expect_value(t, detail.runs[0].session, session)
	testing.expect_value(t, detail.runs[0].phase, execution.Phase.Running)
	nobody := Who{profile = "default", scope = .User, identity = "nobody"}
	other: Detail
	testing.expect_value(t, store.runs(store.user, home, nobody, &other, context.allocator), instances.Error.Not_Found)
	testing.expect_value(t, read_image_file(image), before)

	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	code := store.stop(store.user, home, who, detail.runs[0], virtual.arena_allocator(&arena))
	testing.expect_value(t, code, Code.Unreachable)
	after: Detail
	testing.expect_value(t, store.runs(store.user, home, who, &after, context.allocator), instances.Error.None)
	testing.expect_value(t, after.runs[0].phase, execution.Phase.Running)
	testing.expect_value(t, read_image_file(image), before)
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

// One read of the worker and one turn of the main thread.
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

// The queued actions, then a read.
@(private = "file")
work :: proc(t: ^testing.T, r: ^Rig) {
	for {
		action, ok := appmodel.hub_begin_action(r.hub)
		if !ok {break}
		appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	}
	feed(t, r)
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

// Row 0 covers y = 64 to 108. The right button covers x 1224 to 1364, the one
// left of it 1076 to 1216, both at y 796 to 828.
@(private = "file")
RIGHT_X :: 1294.0
@(private = "file")
LEFT_X :: 1146.0
@(private = "file")
BAR_Y :: 812.0

@(private = "file")
select_first :: proc(t: ^testing.T, r: ^Rig) {
	feed(t, r)
	draw(t, r)
	press(r, 400, 86)
	work(t, r)
	draw(t, r)
}

@(test)
remove_flow :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "nightly")
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	select_first(t, &r)
	testing.expect(t, drawn(&r, "nightly runs daily"))
	testing.expect(t, drawn(&r, "No runs yet."))
	testing.expect(t, drawn(&r, "Remove"))
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Remove instance nightly?"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	refuses_hidden_prompt(t, &r, "Yes, remove")
	// A low window must not print the screen's other text across the question.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Remove instance nightly?", "Yes, remove", "Keep", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.remove_calls, 0)
	draw_narrow(t, &r)
	press(&r, NARROW_RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok && action.verb == VERB_REMOVE)
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(&r)
	draw(t, &r)
	testing.expect_value(t, f.remove_calls, 1)
	testing.expect(t, drawn(&r, "Removed nightly."))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
}

// A stop asks about a session, tagged so that no row key can pass for it.
@(test)
stop_needs_whole_prompt :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	f.stop_code = .Done
	add(&f, "nightly")
	// The run of the panel is the first thing a short window puts under the bar.
	_, appended := append(&f.history, Run{session = 3, revision = 1, phase = .Running})
	if !testing.expect(t, appended == nil) {return}
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	select_first(t, &r)
	testing.expect(t, drawn(&r, "Stop run"))
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Stop run 3 of nightly?"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	refuses_hidden_prompt(t, &r, "Yes, stop")
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Stop run 3 of nightly?", "Yes, stop", "Keep", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.stop_calls, 0)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok && action.verb == VERB_STOP && action.key == 3)
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	testing.expect_value(t, f.stop_calls, 1)
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "nightly")
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	select_first(t, &r)
	// Two clicks before anything is drawn.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	// The same place now keeps the instance.
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Remove instance nightly?"))
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.remove_calls, 0)
}

@(private = "file")
drawn_cost :: proc(t: ^testing.T, count: int) -> (rows, commands, labels: int) {
	f := fake_make()
	defer fake_done(&f)
	names := make([]string, count, context.temp_allocator)
	for i in 0 ..< count {
		names[i] = fmt.tprintf("i%04d", i)
		add(&f, names[i])
	}
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	for command in ui.window_commands(&r.sh.scene) {
		// KIND_ROW is 1.
		if command.kind == .Target && u64(command.id) >> 56 == 1 {rows += 1}
	}
	return rows, len(ui.window_commands(&r.sh.scene)), r.sh.frame.label_count
}

// The list is 840 - 64 - 176 - 56 = 544 points high: 544 / 44 = 12.4, so 13 rows.
@(test)
visible_rows_only :: proc(t: ^testing.T) {
	rows, commands, labels := drawn_cost(t, 4096)
	few_rows, few_commands, few_labels := drawn_cost(t, 100)
	testing.expect_value(t, rows, 13)
	testing.expect_value(t, few_rows, 13)
	testing.expect_value(t, commands, few_commands)
	testing.expect_value(t, labels, few_labels)
}

// ---- allocation failures -----------------------------------------------------

@(private = "file")
Budget :: struct {
	left:   int,
	failed: bool,
}

@(private = "file")
Failing :: struct {
	budget:  ^Budget, // lifetime: the test's, which outlives the allocator
	backing: mem.Allocator,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if size > 0 {
			if f.budget.left == 0 {
				f.budget.failed = true
				return nil, .Out_Of_Memory
			}
			f.budget.left -= 1
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
allocation_failures :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	add(&f, "alpha")
	add(&f, "team", .Project)
	drafts: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&drafts) == nil)
	defer virtual.arena_destroy(&drafts)
	finished := false
	for limit in 0 ..< 64 {
		budget := Budget{left = limit}
		memory := Failing{budget = &budget, backing = context.allocator}
		draft_memory := Failing{budget = &budget, backing = virtual.arena_allocator(&drafts)}
		r, ok := reader_open(store_of(&f), "/home", {failing_proc, &memory})
		if !ok {continue}
		draft := appmodel.Draft{allocator = {failing_proc, &draft_memory}}
		problem: appmodel.Problem
		status := reader_read(r, false, nil, &draft, &problem)
		if status == .Published {
			testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(r.stamp, 0)), Code.Done)
			status = reader_read(r, false, nil, &draft, &problem)
		}
		if budget.failed {
			testing.expect_value(t, status, appmodel.Read_Status.Failed)
			budget.left = max(int)
			testing.expect_value(t, reader_read(r, false, nil, &draft, &problem), appmodel.Read_Status.Published)
		}
		done := !budget.failed
		reader_close(r)
		free_all(virtual.arena_allocator(&drafts))
		if done {
			finished = true
			break
		}
	}
	testing.expect(t, finished)
}
