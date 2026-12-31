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
import appservice "../../appservice"
import appshell "../../appshell"
import barcheck "../../appshell/barcheck"
import decide "../../appshell/decide"
import jobs "../../desktopjobs"
import dl "../../desktoplaunch"
import execution "../../instanceexecution"
import local "../../instanceexecution/local"
import instances "../../instances"
import lc "../../localconfig"
import screenfence "../fence"
import screenprofiles "../profiles"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private = "file")
Item :: struct {
	profile:  string,
	scope:    instances.Scope,
	identity: string,
	name:     string,
	workflow: string,
	revision: u64,
}

// A view that contradicts what was asked or what it lists.
@(private = "file")
Reply :: enum {
	Good,
	Wrong_Profile, // the last row is of another profile
	Out_Of_Range, // found, past the rows
	Other_Row, // found, at another row
	Unfound, // listed, and said not to be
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
	view_calls:       int,
	remove_calls:     int,
	stop_calls:       int,
	removed_revision: u64,
	stopped:          Run,
	place_calls:      int,
	swap_at_view:     bool, // once: the image moves while it is read
	root:             instances.Root_Pin, // the store folder under the path now
	swap_root_at_view: bool, // once: the folder moves before the view opens it
	swap_root_after_view: bool, // once: the folder moves after the view was read
	swap_root_after_runs: bool, // once: the folder moves after the history was read
	// Image B, which one view reads and which is A again at the next look.
	b_once:           bool,
	items_b:          [dynamic]Item,
	history_b:        [dynamic]Run, // newest first
	reply:            Reply,
	runs_calls:       int,
	removed:          int, // instances really removed
	stops_done:       int, // stops that reached the folder they were pinned to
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
fake_place :: proc(user: rawptr, home: string, problem: ^appmodel.Problem) -> (Place, Stamp, instances.Root_Pin) {
	f := (^Fake)(user)
	f.place_calls += 1
	if f.place == .Refused {appmodel.problem_set(problem, "The instances folder must be private (mode 0700).")}
	if f.place != .Ready {return f.place, f.image, {}}
	return f.place, f.image, f.root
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

// Both scopes of one image, user first, with the runs in admission order, as
// instances.read_view gives them. The values are there so that a reader that
// copied one would show it.
@(private = "file")
fake_view :: proc(user: rawptr, home, profile: string, want: instances.View_Want, pin: instances.Root_Pin, a: mem.Allocator) -> (view: instances.View) {
	f := (^Fake)(user)
	f.view_calls += 1
	if f.swap_at_view {
		f.swap_at_view = false
		f.image.inode += 1
	}
	if f.swap_root_at_view {
		f.swap_root_at_view = false
		f.root.inode += 1
	}
	view.allocator = a
	if pin != f.root {
		view.error = .Unsafe
		return
	}
	if f.swap_root_after_view {
		// Nothing below looks at the folder again.
		f.swap_root_after_view = false
		f.root.inode += 1
	}
	listed, history := f.items[:], f.history[:]
	if f.b_once {
		f.b_once = false
		listed, history = f.items_b[:], f.history_b[:]
	}
	count := 0
	for item in listed {
		if item.profile == profile {count += 1}
	}
	if count == 0 {return}
	items, err := make([]instances.Instance, count, a)
	if err != nil {
		view.error = .Resource
		return
	}
	view.items = items
	at := 0
	for scope in ([2]instances.Scope{.User, .Project}) {
		for item in listed {
			if item.profile != profile || item.scope != scope {continue}
			items[at] = instance_of(item)
			if want.set && scope == want.scope && item.identity == want.identity {view.found, view.selected = true, at}
			at += 1
		}
	}
	if view.found {
		env_add(&view.environment, "A", "secret-one")
		env_add(&view.environment, "B", "secret-two")
		view.keys.defaults.count = 1
		view.keys.defaults.n[0] = u8(copy(view.keys.defaults.b[0][:], "limit"))
		runs, rerr := make([]instances.Execution, len(history), a)
		if rerr != nil {
			instances.view_release(&view)
			view.allocator, view.error = a, .Resource
			return
		}
		for run, i in history {
			runs[len(history) - 1 - i].record = {session = run.session, revision = run.revision, phase = run.phase}
		}
		view.history = runs
	}
	switch f.reply {
	case .Good:
	case .Wrong_Profile: items[count - 1].profile = text_of("work")
	case .Out_Of_Range: view.found, view.selected = true, count
	case .Other_Row: view.selected = (view.selected + 1) % count
	case .Unfound: view.found = false
	}
	return
}

@(private = "file")
fake_runs :: proc(user: rawptr, home: string, who: Who, detail: ^Detail, a: mem.Allocator) -> instances.Error {
	f := (^Fake)(user)
	f.runs_calls += 1
	detail.run_count, detail.total = 0, 0
	if who.root != f.root {return .Unsafe}
	if f.runs_error != .None {return f.runs_error}
	for run in f.history {
		detail.total += 1
		if detail.run_count == MAX_RUNS {continue}
		detail.runs[detail.run_count] = run
		detail.run_count += 1
	}
	if f.swap_root_after_runs {
		f.swap_root_after_runs = false
		f.root.inode += 1
	}
	return .None
}

@(private = "file")
fake_remove :: proc(user: rawptr, home: string, who: Who, revision: u64, a: mem.Allocator) -> instances.Error {
	f := (^Fake)(user)
	f.remove_calls += 1
	f.removed_revision = revision
	if who.root != f.root {return .Unsafe}
	if f.remove_result != .None {return f.remove_result}
	for item, i in f.items {
		if item.profile != who.profile || item.scope != who.scope || item.identity != who.identity {continue}
		if item.revision != revision {return .Stale}
		ordered_remove(&f.items, i)
		f.image.size += 1
		f.removed += 1
		return .None
	}
	return .Not_Found
}

@(private = "file")
fake_stop :: proc(user: rawptr, home: string, who: Who, run: Run, a: mem.Allocator) -> Code {
	f := (^Fake)(user)
	f.stop_calls += 1
	if who.root != f.root {return .Failed}
	f.stops_done += 1
	f.stopped = run
	return f.stop_code
}

@(private = "file")
store_of :: proc(f: ^Fake) -> Store {
	return {
		user = f,
		profile = fake_profile,
		place = fake_place,
		view = fake_view,
		runs = fake_runs,
		remove = fake_remove,
		stop = fake_stop,
	}
}

@(private = "file")
fake_make :: proc() -> Fake {
	return {profile = "default", image = {inode = 1, size = 1}, root = {device = 1, inode = 100}}
}

@(private = "file")
fake_done :: proc(f: ^Fake) {
	delete(f.items)
	delete(f.history)
	delete(f.items_b)
	delete(f.history_b)
}

@(private = "file")
add :: proc(f: ^Fake, identity: string, scope := instances.Scope.User, revision: u64 = 1, profile := "default") -> bool {
	n, err := append(&f.items, Item{profile = profile, scope = scope, identity = identity, name = identity, workflow = "daily", revision = revision})
	return err == nil && n == 1
}

@(private = "file")
add_run :: proc(f: ^Fake, run: Run) -> bool {
	n, err := append(&f.history, run)
	return err == nil && n == 1
}

// What the store looks like after somebody else changed it.
@(private = "file")
changed :: proc(f: ^Fake) -> bool {
	if len(f.items) == 0 {return false}
	f.items[0].revision += 1
	f.image.size += 1
	return true
}

@(private = "file")
Read :: struct {
	status:  appmodel.Read_Status,
	data:    ^Data, // nil unless published
	problem: appmodel.Problem,
}

@(private = "file")
read :: proc(r: ^Reader, full := false, drafts := context.temp_allocator) -> (out: Read) {
	draft := appmodel.Draft{allocator = drafts}
	out.status = reader_read(r, full, nil, &draft, &out.problem)
	if out.status == .Published {out.data = (^Data)(draft.data)}
	return
}

// False with nothing to close.
@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> (^Reader, bool) {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	return r, testing.expect(t, ok && r != nil)
}

// The data of a read that must publish this many rows. Nothing of a snapshot
// may be touched before it.
@(private = "file")
must_publish :: proc(t: ^testing.T, r: ^Reader, rows: int, loc := #caller_location) -> (^Data, bool) {
	got := read(r)
	if !testing.expect_value(t, got.status, appmodel.Read_Status.Published, loc = loc) {return nil, false}
	if !testing.expect(t, got.data != nil, loc = loc) {return nil, false}
	if !testing.expect_value(t, len(got.data.rows), rows, loc = loc) {return nil, false}
	return got.data, true
}

// Where the listing of both scopes stopped.
@(private = "file")
Listing :: enum u8 {
	Ok,
	No_Reader,
	Not_Published,
	Wrong_Rows,
}

// Opens a reader, reads once and checks the rows of both scopes. Asserts nothing
// when it cannot open or publish, so that a refusal can be expected.
@(private = "file")
both_scopes :: proc(t: ^testing.T, f: ^Fake, memory, drafts: mem.Allocator) -> Listing {
	r, ok := reader_open(store_of(f), "/home", memory)
	if !ok {return .No_Reader}
	defer reader_close(r)
	got := read(r, drafts = drafts)
	if got.status != .Published || got.data == nil {return .Not_Published}
	if !testing.expect_value(t, len(got.data.rows), 3) {return .Wrong_Rows}
	testing.expect_value(t, got.data.stamp, u64(1))
	testing.expect_value(t, string_of(&got.data.profile), "default")
	want := [3]string{"alpha", "beta", "team"}
	revisions := [3]u64{2, 3, 7}
	for &row, i in got.data.rows {
		testing.expect_value(t, string_of(&row.identity), want[i])
		testing.expect_value(t, string_of(&row.name), want[i])
		testing.expect_value(t, string_of(&row.workflow), "daily")
		testing.expect_value(t, row.revision, revisions[i])
		testing.expect_value(t, row.scope, instances.Scope.Project if i == 2 else instances.Scope.User)
	}
	return .Ok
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
	if !testing.expect(t, add(&f, "alpha", .User, 2)) {return}
	if !testing.expect(t, add(&f, "team", .Project, 7)) {return}
	if !testing.expect(t, add(&f, "beta", .User, 3)) {return}
	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	// lifetime: the budgets and allocators outlive both_scopes, their only user.
	none, plenty := Budget{}, Budget{left = max(int)}
	refused := Failing{budget = &none, backing = mem.tracking_allocator(&tracking)}
	memory := Failing{budget = &plenty, backing = mem.tracking_allocator(&tracking)}

	// A refused reader: nothing is read.
	testing.expect_value(t, both_scopes(t, &f, {failing_proc, &refused}, context.temp_allocator), Listing.No_Reader)
	testing.expect_value(t, f.view_calls, 0)
	testing.expect_value(t, len(tracking.allocation_map), 0)

	// A refused first snapshot: the view is read, and nothing depends on them.
	testing.expect_value(t, both_scopes(t, &f, {failing_proc, &memory}, {failing_proc, &refused}), Listing.Not_Published)
	testing.expect_value(t, f.view_calls, 1)
	testing.expect_value(t, f.runs_calls + f.remove_calls + f.stop_calls, 0)
	testing.expect_value(t, len(tracking.allocation_map), 0)

	testing.expect_value(t, both_scopes(t, &f, {failing_proc, &memory}, context.temp_allocator), Listing.Ok)
	testing.expect_value(t, f.view_calls, 2)
	testing.expect_value(t, len(tracking.allocation_map), 0)
	testing.expect_value(t, len(tracking.bad_free_array), 0)
}

@(test)
image_read_on_change :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 1); !listed {return}
	for _ in 0 ..< 9 {testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)}
	testing.expect_value(t, f.view_calls, 1) // both scopes at once
	f.image.size += 1
	read(r)
	testing.expect_value(t, f.view_calls, 2)
}

@(test)
read_across_images_is_refused :: proc(t: ^testing.T) {
	CHANGED :: "The instances changed while they were read."
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add(&f, "team", .Project)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 2); !listed {return}
	image := r.image

	// Replaced while it was read: nothing is published or kept.
	if !testing.expect(t, add(&f, "beta")) {return}
	f.image.size += 1
	f.swap_at_view = true
	refused := read(r)
	testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&refused.problem), CHANGED)
	testing.expect(t, refused.data == nil)
	testing.expect_value(t, r.stamp, u64(1))
	testing.expect_value(t, len(r.rows), 2)
	testing.expect(t, r.image == image)
	got, recovered := must_publish(t, r, 3)
	if !recovered {return}
	testing.expect_value(t, got.stamp, u64(2))

	// Replaced while the selection was read: no detail of the old image.
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(2, 0)), Code.Done)
	image = r.image
	f.swap_at_view = true
	refused = read(r)
	testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&refused.problem), CHANGED)
	testing.expect(t, refused.data == nil)
	testing.expect(t, !r.detail.present && !r.detail_done)
	testing.expect_value(t, r.stamp, u64(2))
	testing.expect(t, r.image == image)
	shown, again := must_publish(t, r, 3)
	if !again {return}
	testing.expect_value(t, shown.stamp, u64(2))
	testing.expect(t, shown.detail.present)
	testing.expect_value(t, string_of(&shown.detail.identity), "alpha")

	// Another folder under the path: before the view opens it, and after it was
	// read. Nothing is published and the stamp stays.
	for swap in 0 ..< 2 {
		f.image.size += 1
		if swap == 0 {f.swap_root_at_view = true} else {f.swap_root_after_view = true}
		root, stamp := r.root, r.stamp
		refused = read(r)
		testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
		// The view is refused by the pin, which says nothing about the mode. The
		// later swap is found by the second look at the folder.
		told := CHANGED if swap == 1 else "The instances folder changed or is not safe to use."
		testing.expect_value(t, appmodel.problem_text(&refused.problem), told)
		testing.expect(t, refused.data == nil)
		testing.expect_value(t, r.stamp, stamp)
		testing.expect(t, r.root == root && len(r.rows) == 3)
		// The next read is of the new folder, whose equal rows are other rows.
		moved, recovered_again := must_publish(t, r, 3)
		if !recovered_again {return}
		testing.expect_value(t, moved.stamp, stamp + 1)
		testing.expect(t, r.root == f.root)
	}

	// A view that contradicts the profile or the request publishes nothing and
	// keeps the publication, its row stamp and its Stop key.
	if !testing.expect(t, add_run(&f, Run{session = 3, revision = 1, phase = .Running})) {return}
	f.image.size += 1
	if _, running := must_publish(t, r, 3); !running {return}
	testing.expect(t, r.stop != 0)
	for reply in ([?]Reply{.Wrong_Profile, .Out_Of_Range, .Other_Row, .Unfound}) {
		f.reply = reply
		root, stamp, stop, stops, image_before := r.root, r.stamp, r.stop, r.stops, r.image
		refused = read(r, full = true)
		testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
		testing.expect_value(t, appmodel.problem_text(&refused.problem), CHANGED)
		testing.expect(t, refused.data == nil)
		testing.expect_value(t, r.stamp, stamp)
		testing.expect_value(t, r.stop, stop)
		testing.expect_value(t, r.stops, stops)
		testing.expect(t, r.root == root && r.image == image_before && len(r.rows) == 3 && !r.valid)
		// The next read, with a good view, reads again and finds what was kept.
		f.reply = .Good
		views := f.view_calls
		testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
		testing.expect_value(t, f.view_calls, views + 1)
		testing.expect(t, r.valid && r.detail_done)
		testing.expect_value(t, r.stop, stop)
	}
	// No read asks for runs apart from its view.
	testing.expect_value(t, f.runs_calls, 0)

	// An idle read looks at the image once and reads nothing.
	places, views := f.place_calls, f.view_calls
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.place_calls, places + 1)
	testing.expect_value(t, f.view_calls, views)

	images_restored_between_probes(t)
	other_row_changed_between_probes(t)
}

// Image B is there only while one view reads it, so both looks at the file are
// equal. A publication is of one image whole, or nothing is published.
@(private = "file")
images_restored_between_probes :: proc(t: ^testing.T) {
	CHANGED :: "The instances changed while they were read."
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add(&f, "team", .Project)) {return}
	if !testing.expect(t, add_run(&f, Run{session = 3, revision = 1, phase = .Running})) {return}
	n, err := append(&f.items_b,
		Item{profile = "default", scope = .User, identity = "alpha", name = "alpha", workflow = "daily", revision = 1},
		Item{profile = "default", scope = .Project, identity = "team", name = "team-b", workflow = "daily", revision = 1},
	)
	if !testing.expect(t, err == nil && n == 2) {return}
	m, herr := append(&f.history_b, Run{session = 9, revision = 1, phase = .Running})
	if !testing.expect(t, herr == nil && m == 1) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 2); !listed {return}

	// Only the selection changes: B's detail is not put beside A's rows.
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 1)), Code.Done)
	f.b_once = true
	views := f.view_calls
	refused := read(r)
	testing.expect_value(t, f.view_calls, views + 1)
	testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&refused.problem), CHANGED)
	testing.expect(t, refused.data == nil && !r.detail.present && r.stop == 0 && r.stamp == 1)
	got, recovered := must_publish(t, r, 2)
	if !recovered {return}
	testing.expect_value(t, string_of(&got.rows[1].name), "team")
	if !testing.expect_value(t, got.detail.run_count, 1) {return}
	testing.expect_value(t, got.detail.runs[0].session, u64(3))

	// A whole refresh takes rows and runs of B together.
	f.b_once = true
	views = f.view_calls
	whole := read(r, full = true)
	testing.expect_value(t, f.view_calls, views + 1)
	testing.expect_value(t, whole.status, appmodel.Read_Status.Published)
	if !testing.expect(t, whole.data != nil) {return}
	if !testing.expect_value(t, len(whole.data.rows), 2) {return}
	testing.expect_value(t, string_of(&whole.data.rows[1].name), "team-b")
	if !testing.expect_value(t, whole.data.detail.run_count, 1) {return}
	testing.expect_value(t, whole.data.detail.runs[0].session, u64(9))
}

// The requested alpha row and its history agree in both reads. The changed
// team row alone must prevent publishing alpha's detail beside the kept list.
@(private = "file")
other_row_changed_between_probes :: proc(t: ^testing.T) {
	for changed in ([2]bool{true, false}) {
		f := fake_make()
		defer fake_done(&f)
		if !testing.expect(t, add(&f, "alpha") && add(&f, "team", .Project)) {return}
		if !testing.expect(t, add_run(&f, Run{session = 3, revision = 1, phase = .Running})) {return}
		team := f.items[1]
		team.name = "team-b"
		n, err := append(&f.items_b, f.items[0], team)
		if !testing.expect(t, err == nil && n == 2) {return}
		m, history_err := append(&f.history_b, f.history[0])
		if !testing.expect(t, history_err == nil && m == 1) {return}
		testing.expect_value(t, f.items_b[0], f.items[0])
		testing.expect_value(t, f.history_b[0], f.history[0])
		testing.expect(t, f.items_b[1] != f.items[1])
		team.name = f.items[1].name
		testing.expect_value(t, team, f.items[1])

		r, opened_ok := opened(t, &f)
		if !opened_ok {return}
		defer reader_close(r)
		if _, listed := must_publish(t, r, 2); !listed {return}
		kept := [2]Row{r.rows[0], r.rows[1]}
		testing.expect_value(t, r.stamp, u64(1))
		testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Done)
		f.b_once = changed
		views := f.view_calls
		answer := read(r)
		testing.expect_value(t, f.view_calls, views + 1)
		if changed {
			testing.expect_value(t, answer.status, appmodel.Read_Status.Failed)
			testing.expect_value(t, appmodel.problem_text(&answer.problem), "The instances changed while they were read.")
			testing.expect(t, answer.data == nil && !r.detail.present && r.stop == 0)
			testing.expect_value(t, r.stamp, u64(1))
			if !testing.expect_value(t, len(r.rows), 2) {return}
			testing.expect_value(t, r.rows[0], kept[0])
			testing.expect_value(t, r.rows[1], kept[1])
			answer = read(r)
		}
		testing.expect_value(t, answer.status, appmodel.Read_Status.Published)
		if !testing.expect(t, answer.data != nil && len(answer.data.rows) == 2 && answer.data.detail.present) {return}
		testing.expect_value(t, answer.data.stamp, u64(1))
		testing.expect_value(t, instances.text_string(&answer.data.detail.identity), "alpha")
		testing.expect_value(t, string_of(&answer.data.rows[0].name), "alpha")
		testing.expect_value(t, string_of(&answer.data.rows[1].name), "team")
		if !testing.expect_value(t, answer.data.detail.run_count, 1) {return}
		testing.expect_value(t, answer.data.detail.runs[0].session, u64(3))
	}
}

@(test)
absent_and_refused :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	f.place = .Absent
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got, listed := must_publish(t, r, 0)
	if !listed {return}
	testing.expect_value(t, got.folder, Folder.Absent)
	testing.expect_value(t, f.view_calls, 0)
	f.place = .Refused
	refused := read(r)
	testing.expect_value(t, refused.status, appmodel.Read_Status.Failed)
	testing.expect_value(t, appmodel.problem_text(&refused.problem), "The instances folder must be private (mode 0700).")
	f.place = .Ready
	if !testing.expect(t, add(&f, "alpha")) {return}
	_, again := must_publish(t, r, 1)
	testing.expect(t, again)
}

@(test)
profile_change_reloads :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add(&f, "other", profile = "work")) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	first, listed := must_publish(t, r, 1)
	if !listed {return}
	testing.expect_value(t, first.stamp, u64(1))
	f.profile = "work"
	second, switched := must_publish(t, r, 1)
	if !switched {return}
	testing.expect_value(t, second.stamp, u64(2))
	testing.expect_value(t, string_of(&second.profile), "work")
	testing.expect_value(t, string_of(&second.rows[0].identity), "other")
}

@(test)
detail_follows_request :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	for session := u64(7); session >= 1; session -= 1 {
		if !testing.expect(t, add_run(&f, Run{session = session, revision = 1, phase = .Completed})) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	first, listed := must_publish(t, r, 1)
	if !listed {return}
	testing.expect(t, !first.detail.present)
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Done)
	got, shown := must_publish(t, r, 1)
	if !shown {return}
	testing.expect_value(t, f.view_calls, 2) // one for the selection
	testing.expect_value(t, f.runs_calls, 0)
	testing.expect_value(t, got.stamp, u64(1))
	detail := &got.detail
	testing.expect(t, detail.present)
	testing.expect_value(t, string(detail.environment.text[:detail.environment.n]), "A, B")
	testing.expect_value(t, detail.environment.count, 2)
	testing.expect_value(t, string(detail.variables.text[:detail.variables.n]), "limit")
	testing.expect_value(t, detail.nodes.count, 0)
	if !testing.expect_value(t, detail.run_count, 5) {return}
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
	if !testing.expect(t, add(&f, "alpha")) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 1); !listed {return}
	if !testing.expect(t, changed(&f)) {return}
	again, relisted := must_publish(t, r, 1)
	if !relisted {return}
	testing.expect_value(t, again.stamp, u64(2))
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Stale)
	testing.expect(t, !r.want.set)
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(2, 0)), Code.Done)
	testing.expect(t, r.want.set)
}

@(test)
remove_is_fenced :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 1); !listed {return}
	if !testing.expect(t, changed(&f)) {return}
	again, relisted := must_publish(t, r, 1)
	if !relisted {return}
	testing.expect_value(t, again.stamp, u64(2))
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Stale)
	testing.expect_value(t, f.remove_calls, 0)

	// The same folder read again keeps the stamp and with it the key.
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, r.stamp, u64(2))

	// Another folder with an equal row, identity and revision, and an equal image.
	f.root.inode += 1
	moved, published := must_publish(t, r, 1)
	if !published {return}
	testing.expect_value(t, moved.stamp, u64(3))
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(2, 0)), Code.Stale)
	testing.expect_value(t, f.remove_calls, 0)

	// The folder is replaced after the last publication: before the history is
	// read, and between it and the removal. Nothing is removed.
	for swap in 0 ..< 2 {
		if swap == 0 {f.root.inode += 1} else {f.swap_root_after_runs = true}
		stamp := r.stamp
		testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(stamp, 0)), Code.Failed)
		testing.expect_value(t, f.removed, 0)
		testing.expect_value(t, len(f.items), 1)
		again_moved, relisted_moved := must_publish(t, r, 1)
		if !relisted_moved {return}
		testing.expect_value(t, again_moved.stamp, stamp + 1)
	}
	calls := f.remove_calls
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(r.stamp, 0)), Code.Done)
	testing.expect_value(t, f.remove_calls, calls + 1)
	testing.expect_value(t, f.removed, 1)
	testing.expect_value(t, f.removed_revision, u64(2))

	// The store changes after the publication and nothing polls: the stamped key
	// still opens, and the store refuses the row it names.
	for race in 0 ..< 2 {
		clear(&f.items)
		if !testing.expect(t, add(&f, "alpha", revision = u64(3 + 2 * race))) {return}
		f.image.size += 1
		if _, fresh := must_publish(t, r, 1); !fresh {return}
		if race == 0 {
			if !testing.expect(t, changed(&f)) {return}
		} else {
			clear(&f.items)
			f.image.size += 1
		}
		image, left, asked := f.image, len(f.items), f.remove_calls
		testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(r.stamp, 0)), Code.Stale)
		testing.expect_value(t, f.remove_calls, asked + 1)
		testing.expect_value(t, f.removed, 1)
		testing.expect_value(t, len(f.items), left)
		testing.expect(t, f.image == image)
	}
	// Published again, the current row is removed once.
	if !testing.expect(t, add(&f, "alpha", revision = 6)) {return}
	f.image.size += 1
	if _, current := must_publish(t, r, 1); !current {return}
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(r.stamp, 0)), Code.Done)
	testing.expect_value(t, f.removed, 2)
	testing.expect_value(t, f.removed_revision, u64(6))
	testing.expect_value(t, len(f.items), 0)
}

@(test)
remove_refuses_running :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add_run(&f, Run{session = 3, revision = 1, phase = .Running})) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 1); !listed {return}
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Running)
	testing.expect_value(t, f.remove_calls, 0)
}

@(test)
stop_is_fenced :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	f.stop_code = .Done
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add_run(&f, Run{session = 4, revision = 9, phase = .Running})) {return}
	if !testing.expect(t, add_run(&f, Run{session = 3, revision = 8, phase = .Completed})) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 1); !listed {return}
	// No detail was published yet, so no key was issued.
	testing.expect_value(t, act(r, VERB_STOP, 0), Code.Stale)
	testing.expect_value(t, act(r, VERB_STOP, 1), Code.Stale)
	testing.expect_value(t, act(r, VERB_SHOW, screenfence.key_make(1, 0)), Code.Done)
	first, shown := must_publish(t, r, 1)
	if !shown {return}
	on_a := first.stop
	testing.expect(t, on_a != 0 && on_a <= appshell.MAX_TARGET_KEY)
	testing.expect_value(t, act(r, VERB_STOP, 0), Code.Stale)
	testing.expect_value(t, act(r, VERB_STOP, on_a + 1), Code.Stale)
	testing.expect_value(t, f.stop_calls, 0)
	testing.expect_value(t, act(r, VERB_STOP, on_a), Code.Done)
	testing.expect_value(t, f.stop_calls, 1)
	testing.expect_value(t, f.stopped, Run{session = 4, revision = 9, phase = .Running})

	// Replaced after the publication: the key still opens, the folder does not.
	f.root.inode += 1
	testing.expect_value(t, act(r, VERB_STOP, on_a), Code.Failed)
	testing.expect_value(t, f.stops_done, 1)

	// Published: B has the same session and run revision, and another key.
	second, replaced := must_publish(t, r, 1)
	if !replaced {return}
	on_b := second.stop
	testing.expect(t, on_b != 0 && on_b != on_a)
	calls := f.stop_calls
	testing.expect_value(t, act(r, VERB_STOP, on_a), Code.Stale)
	// Back to A: neither earlier key is issued again.
	f.root.inode -= 1
	third, returned := must_publish(t, r, 1)
	if !returned {return}
	testing.expect(t, third.stop != 0 && third.stop != on_a && third.stop != on_b)
	testing.expect_value(t, act(r, VERB_STOP, on_a), Code.Stale)
	testing.expect_value(t, act(r, VERB_STOP, on_b), Code.Stale)
	testing.expect_value(t, f.stop_calls, calls)

	// A new run revision is a new key, and the last one is the limit.
	r.stops = MAX_STOP_KEY - 1
	f.history[0].revision = 10
	f.image.size += 1
	last, limit := must_publish(t, r, 1)
	if !limit {return}
	testing.expect_value(t, last.stop, MAX_STOP_KEY)
	f.history[0].revision = 11
	f.image.size += 1
	none, exhausted := must_publish(t, r, 1)
	if !exhausted {return}
	testing.expect_value(t, none.stop, u64(0))
	testing.expect_value(t, act(r, VERB_STOP, MAX_STOP_KEY), Code.Stale)
	testing.expect_value(t, act(r, VERB_STOP, 0), Code.Stale)
	testing.expect_value(t, f.stop_calls, calls)
}

@(test)
remove_needs_runs :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	if _, listed := must_publish(t, r, 1); !listed {return}
	Case :: struct {
		why:  instances.Error,
		code: Code,
	}
	cases := [?]Case{{.Busy, .Busy}, {.Not_Found, .Stale}, {.IO, .Failed}, {.Resource, .Failed}, {.Unsafe, .Failed}, {.Corrupt, .Failed}}
	for c in cases {
		f.runs_error = c.why
		testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), c.code)
		testing.expect_value(t, f.remove_calls, 0)
		calls := f.view_calls
		read(r)
		testing.expect_value(t, f.view_calls, calls + 1)
	}
	f.runs_error = .None
	testing.expect_value(t, act(r, VERB_REMOVE, screenfence.key_make(1, 0)), Code.Done)
	testing.expect_value(t, f.remove_calls, 1)
}

// ---- a real store ------------------------------------------------------------

@(private = "file")
PLAN :: `{"format":"noko-local-v1","id":"daily","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

// What the private store of a case is made through, so that a test can refuse
// one call and count the others.
@(private = "file")
Files :: struct {
	paths:  mem.Allocator, // of every path of the setup
	user:   rawptr, // lifetime: the caller's, for one setup
	mkdir:  proc(user: rawptr, path: cstring) -> posix.result,
	chmod:  proc(user: rawptr, path: cstring) -> posix.result,
	open:   proc(user: rawptr, path: cstring) -> posix.FD, // a new file, to write
	write:  proc(user: rawptr, fd: posix.FD, data: []u8) -> int,
	fchmod: proc(user: rawptr, fd: posix.FD) -> posix.result,
	close:  proc(user: rawptr, fd: posix.FD) -> posix.result,
	create: proc(user: rawptr, target: instances.Target, definition: string) -> instances.Error,
	// The operands of rename, spelled apart from every other path.
	spell:    proc(user: rawptr, path: string, a: mem.Allocator) -> (cstring, mem.Allocator_Error),
	rename:   proc(user: rawptr, from, to: cstring) -> c.int,
	transact: proc(user: rawptr, target: instances.Target, call: ^Step_Call) -> instances.Error,
}

@(private = "file")
native_mkdir :: proc(user: rawptr, path: cstring) -> posix.result {
	return posix.mkdir(path, transmute(posix.mode_t)u16(0o700))
}

@(private = "file")
native_chmod :: proc(user: rawptr, path: cstring) -> posix.result {
	return posix.chmod(path, transmute(posix.mode_t)u16(0o700))
}

@(private = "file")
native_open :: proc(user: rawptr, path: cstring) -> posix.FD {
	return posix.open(path, {.WRONLY, .CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600))
}

@(private = "file")
native_write :: proc(user: rawptr, fd: posix.FD, data: []u8) -> int {
	return int(posix.write(fd, raw_data(data), c.size_t(len(data))))
}

@(private = "file")
native_fchmod :: proc(user: rawptr, fd: posix.FD) -> posix.result {
	return posix.fchmod(fd, transmute(posix.mode_t)u16(0o600))
}

@(private = "file")
native_close :: proc(user: rawptr, fd: posix.FD) -> posix.result {
	return posix.close(fd)
}

// The instance nightly of the plan at definition.
@(private = "file")
native_create :: proc(user: rawptr, target: instances.Target, definition: string) -> instances.Error {
	created := instances.execute(target, {verb = .Create, identity = "nightly", workflow = "daily", display_name = "nightly", definition = definition})
	defer instances.result_release(&created)
	return created.error
}

@(private = "file")
native_spell :: proc(user: rawptr, path: string, a: mem.Allocator) -> (cstring, mem.Allocator_Error) {
	return strings.clone_to_cstring(path, a)
}

@(private = "file")
native_rename :: proc(user: rawptr, from, to: cstring) -> c.int {
	return posix.rename(from, to)
}

@(private = "file")
native_transact :: proc(user: rawptr, target: instances.Target, call: ^Step_Call) -> instances.Error {
	return instances.execution_transact(target, "nightly", true, nil, call, step_visit)
}

@(private = "file")
native_files :: proc() -> Files {
	return {
		paths = context.temp_allocator,
		mkdir = native_mkdir,
		chmod = native_chmod,
		open = native_open,
		write = native_write,
		fchmod = native_fchmod,
		close = native_close,
		create = native_create,
		spell = native_spell,
		rename = native_rename,
		transact = native_transact,
	}
}

// A new private folder. One that exists is refused and left as it is.
@(private = "file")
make_dir :: proc(files: ^Files, path: string) -> bool {
	spelled, err := strings.clone_to_cstring(path, files.paths)
	if err != nil {return false}
	return files.mkdir(files.user, spelled) == .OK && files.chmod(files.user, spelled) == .OK
}

// Writes a new private file whole. A short write is continued, an interrupted
// one repeated at most MOST_INTERRUPTS times in a row, and an opened file is
// closed once, whatever failed.
@(private = "file")
put_file :: proc(files: ^Files, path, data: string) -> bool {
	spelled, err := strings.clone_to_cstring(path, files.paths)
	if err != nil {return false}
	fd := files.open(files.user, spelled)
	if fd < 0 {return false}
	left := transmute([]u8)data
	interrupts := 0
	for len(left) > 0 {
		n := files.write(files.user, fd, left)
		if n > 0 && n <= len(left) {
			left = left[n:]
			interrupts = 0
			continue
		}
		if n >= 0 || posix.errno() != .EINTR || interrupts == MOST_INTERRUPTS {break}
		interrupts += 1
	}
	written := len(left) == 0 && files.fchmod(files.user, fd) == .OK
	closed := files.close(files.user, fd) == .OK
	return written && closed
}

// The folders `leaves` below home, in order. Nothing is tried after a path or a
// folder that could not be made.
@(private = "file")
make_dirs :: proc(files: ^Files, home: string, leaves: []string) -> bool {
	for leaf in leaves {
		path, err := strings.concatenate({home, leaf}, files.paths)
		if err != nil || !make_dir(files, path) {return false}
	}
	return true
}

// The folders `leaves` below home, then the plan and the instance nightly in the
// store folder. made false: a step failed and nothing after it was tried. The
// strings are of files.paths.
@(private = "file")
private_store :: proc(files: ^Files, home: string, leaves: []string) -> (target: instances.Target, definition: string, made: bool) {
	if !make_dirs(files, home, leaves) {return {}, "", false}
	root, root_err := strings.concatenate({home, FOLDER}, files.paths)
	if root_err != nil {return {}, "", false}
	plan, plan_err := strings.concatenate({home, "/plan.json"}, files.paths)
	if plan_err != nil || !put_file(files, plan, PLAN) {return {}, "", false}
	built := instances.Target{root = root, profile = "default", scope = .User}
	if files.create(files.user, built, plan) != .None {return {}, "", false}
	return built, plan, true
}

// Moves the store folder of target to its name with ".a" and makes another one,
// with the same instance, under the old path. Nothing is tried after a step
// that failed.
@(private = "file")
replace_store :: proc(files: ^Files, target: instances.Target, definition: string) -> bool {
	from, from_err := files.spell(files.user, target.root, files.paths)
	if from_err != nil {return false}
	moved, moved_err := strings.concatenate({target.root, ".a"}, files.paths)
	if moved_err != nil {return false}
	to, to_err := files.spell(files.user, moved, files.paths)
	if to_err != nil {return false}
	if files.rename(files.user, from, to) != 0 {return false}
	return make_dir(files, target.root) && files.create(files.user, target, definition) == .None
}

// Reload, Run and Start of nightly. Nothing is tried after a step that failed or
// was refused. started false: session is zero.
@(private = "file")
start_session :: proc(files: ^Files, target: instances.Target, source: []u8, binding: instances.Binding) -> (session: u64, started: bool) {
	call := Step_Call{source = source, request = {op = .Reload, expected = 1, candidate = {binding.revision, binding.instance}}}
	if files.transact(files.user, target, &call) != .None || call.reason != .None {return}
	call.request = {op = .Run, expected = 1}
	if files.transact(files.user, target, &call) != .None || call.reason != .None || call.record.session == 0 {return}
	reserved := call.record.session
	call.request = {op = .Start, session = reserved}
	if files.transact(files.user, target, &call) != .None || call.reason != .None {return}
	if call.record.session != reserved || call.record.phase != .Running {return}
	return reserved, true
}

// True only when the lookup shows that nothing is at path: it failed and said
// ENOENT. Every other failure says nothing about the path.
@(private = "file")
shown_absent :: proc(lookup: proc(path: cstring, into: ^posix.stat_t) -> posix.result, path: string, a: mem.Allocator) -> bool {
	spelled, err := strings.clone_to_cstring(path, a)
	if err != nil {return false}
	st: posix.stat_t
	if lookup(spelled, &st) == .OK {return false}
	return posix.errno() == .ENOENT
}

@(private = "file")
entry_lookup :: proc(path: cstring, into: ^posix.stat_t) -> posix.result {
	return posix.lstat(path, into)
}

@(private = "file")
Fault :: enum {
	None,
	Paths, // no path can be allocated
	Second_Folder,
	Write,
	One_Interrupt,
	Endless_Interrupts,
	Short_Writes,
	Close, // reported after the whole plan was written
	Source_Spelling,
	Destination_Spelling,
}

// Counts the calls of one setup and refuses as `fault` says.
@(private = "file")
Probe :: struct {
	fault:                                        Fault,
	mkdirs, chmods, opens, writes, closes, creates: int,
	spells, renames:                                int,
	from, to:                                       string, // lifetime: the case's, for one replacement
}

@(private = "file")
probe_files :: proc(p: ^Probe) -> Files {
	files := native_files()
	files.user = p
	if p.fault == .Paths {files.paths = mem.Allocator{procedure = no_memory}}
	files.mkdir = proc(user: rawptr, path: cstring) -> posix.result {
		p := (^Probe)(user)
		p.mkdirs += 1
		if p.fault == .Second_Folder && p.mkdirs == 2 {
			posix.errno(.EACCES)
			return .FAIL
		}
		return native_mkdir(nil, path)
	}
	files.chmod = proc(user: rawptr, path: cstring) -> posix.result {
		(^Probe)(user).chmods += 1
		return native_chmod(nil, path)
	}
	files.open = proc(user: rawptr, path: cstring) -> posix.FD {
		(^Probe)(user).opens += 1
		return native_open(nil, path)
	}
	files.write = proc(user: rawptr, fd: posix.FD, data: []u8) -> int {
		p := (^Probe)(user)
		p.writes += 1
		#partial switch p.fault {
		case .Write:
			posix.errno(.EIO)
			return -1
		case .One_Interrupt, .Endless_Interrupts:
			if p.fault == .Endless_Interrupts || p.writes == 1 {
				posix.errno(.EINTR)
				return -1
			}
		case .Short_Writes:
			return native_write(nil, fd, data[:min(len(data), 7)])
		}
		return native_write(nil, fd, data)
	}
	files.close = proc(user: rawptr, fd: posix.FD) -> posix.result {
		p := (^Probe)(user)
		p.closes += 1
		closed := native_close(nil, fd)
		if p.fault == .Close {return .FAIL}
		return closed
	}
	files.create = proc(user: rawptr, target: instances.Target, definition: string) -> instances.Error {
		(^Probe)(user).creates += 1
		return native_create(nil, target, definition)
	}
	files.spell = proc(user: rawptr, path: string, a: mem.Allocator) -> (cstring, mem.Allocator_Error) {
		p := (^Probe)(user)
		p.spells += 1
		if p.fault == .Source_Spelling && p.spells == 1 || p.fault == .Destination_Spelling && p.spells == 2 {
			return nil, .Out_Of_Memory
		}
		return native_spell(nil, path, a)
	}
	files.rename = proc(user: rawptr, from, to: cstring) -> c.int {
		p := (^Probe)(user)
		p.renames += 1
		// Only the two operands the control expects reach the system.
		if from == nil || to == nil || string(from) != p.from || string(to) != p.to {return -1}
		return native_rename(nil, from, to)
	}
	return files
}

@(private = "file")
Setup_Case :: struct {
	t:     ^testing.T, // lifetime: the test's, through the synchronous with_home
	fault: Fault,
	made:  bool,
	want:  Probe,
}

@(private = "file")
setup_fault_case :: proc(user: rawptr, home: string) {
	of := (^Setup_Case)(user)
	t := of.t
	probe := Probe{fault = of.fault}
	files := probe_files(&probe)
	_, _, made := private_store(&files, home, {"/.noko", "/.noko/nokoapp", FOLDER})
	testing.expect_value(t, made, of.made)
	want := of.want
	want.fault = of.fault
	testing.expect_value(t, probe, want)
	// The plan is whole wherever every write was let through.
	if of.made || of.fault == .Close {
		path, err := strings.concatenate({home, "/plan.json"}, context.temp_allocator)
		if !testing.expect(t, err == nil, "the plan has no path") {return}
		plan, whole := read_image_file(path)
		testing.expect(t, whole && plan == PLAN, "not the whole plan")
	}
}

@(private = "file")
setup_faults :: proc(t: ^testing.T) {
	short := (len(PLAN) + 6) / 7
	cases := [?]Setup_Case{
		{t, .None, true, {mkdirs = 3, chmods = 3, opens = 1, writes = 1, closes = 1, creates = 1}},
		{t, .Short_Writes, true, {mkdirs = 3, chmods = 3, opens = 1, writes = short, closes = 1, creates = 1}},
		{t, .One_Interrupt, true, {mkdirs = 3, chmods = 3, opens = 1, writes = 2, closes = 1, creates = 1}},
		{t, .Endless_Interrupts, false, {mkdirs = 3, chmods = 3, opens = 1, writes = MOST_INTERRUPTS + 1, closes = 1}},
		{t, .Write, false, {mkdirs = 3, chmods = 3, opens = 1, writes = 1, closes = 1}},
		{t, .Close, false, {mkdirs = 3, chmods = 3, opens = 1, writes = 1, closes = 1}},
		{t, .Second_Folder, false, {mkdirs = 2, chmods = 1}},
		{t, .Paths, false, {}},
	}
	for &each in cases {
		testing.expect(t, with_home(context.temp_allocator, &each, setup_fault_case), "no private home")
	}
}

@(private = "file")
Replace_Case :: struct {
	t:     ^testing.T, // lifetime: the test's, through the synchronous with_home
	fault: Fault,
	made:  bool,
	want:  Probe,
}

@(private = "file")
replace_fault_case :: proc(user: rawptr, home: string) {
	of := (^Replace_Case)(user)
	t := of.t
	files := native_files()
	target, definition, made := private_store(&files, home, {"/.noko", "/.noko/nokoapp", FOLDER})
	if !testing.expect(t, made, "no private store") {return}
	moved, err := strings.concatenate({target.root, ".a"}, context.temp_allocator)
	if !testing.expect(t, err == nil, "the moved folder has no path") {return}
	probe := Probe{fault = of.fault, from = target.root, to = moved}
	faulted := probe_files(&probe)
	testing.expect_value(t, replace_store(&faulted, target, definition), of.made)
	want := of.want
	want.fault, want.from, want.to = of.fault, target.root, moved
	testing.expect_value(t, probe, want)
}

// A spelling that is refused reaches no rename and no replacement.
@(private = "file")
replace_faults :: proc(t: ^testing.T) {
	cases := [?]Replace_Case{
		{t, .None, true, {spells = 2, renames = 1, mkdirs = 1, chmods = 1, creates = 1}},
		{t, .Source_Spelling, false, {spells = 1}},
		{t, .Destination_Spelling, false, {spells = 2}},
	}
	for &each in cases {
		testing.expect(t, with_home(context.temp_allocator, &each, replace_fault_case), "no private home")
	}
}

// One step of a session, by number, that goes wrong.
@(private = "file")
Session_Fault :: enum {
	None,
	Error,
	Refused,
	No_Session,
	Other_Session,
	Not_Running,
}

@(private = "file")
Session_Probe :: struct {
	fault:     Session_Fault,
	at, calls: int,
}

// No step follows one that failed, was refused or gave the wrong record.
@(private = "file")
session_faults :: proc(t: ^testing.T) {
	cases := [?]Session_Probe{
		{.None, 0, 3},
		{.Error, 1, 1},
		{.Refused, 1, 1},
		{.Error, 2, 2},
		{.Refused, 2, 2},
		{.No_Session, 2, 2},
		{.Error, 3, 3},
		{.Refused, 3, 3},
		{.Other_Session, 3, 3},
		{.Not_Running, 3, 3},
	}
	for each, i in cases {
		probe := Session_Probe{fault = each.fault, at = each.at}
		files := Files{user = &probe}
		files.transact = proc(user: rawptr, target: instances.Target, call: ^Step_Call) -> instances.Error {
			p := (^Session_Probe)(user)
			p.calls += 1
			call.reason = .None
			#partial switch call.request.op {
			case .Run:
				call.record = {session = 4, phase = .Starting}
			case .Start:
				call.record = {session = call.request.session, phase = .Running}
			}
			if p.calls != p.at {return .None}
			switch p.fault {
			case .None:
			case .Error:
				return .IO
			case .Refused:
				call.reason = .Stale
			case .No_Session:
				call.record.session = 0
			case .Other_Session:
				call.record.session += 1
			case .Not_Running:
				call.record.phase = .Starting
			}
			return .None
		}
		session, started := start_session(&files, {}, nil, {})
		testing.expectf(t, started == (each.fault == .None) && session == (4 if started else 0), "session %d", i)
		testing.expectf(t, probe.calls == each.calls, "%d calls in case %d", probe.calls, i)
	}
}

// Only a lookup that says ENOENT shows that a path is not there.
@(private = "file")
absence_control :: proc(t: ^testing.T) {
	Case :: struct {
		lookup: proc(path: cstring, into: ^posix.stat_t) -> posix.result,
		absent: bool,
	}
	cases := [?]Case{
		{proc(path: cstring, into: ^posix.stat_t) -> posix.result {posix.errno(.ENOENT); return .FAIL}, true},
		{proc(path: cstring, into: ^posix.stat_t) -> posix.result {posix.errno(.EIO); return .FAIL}, false},
		{proc(path: cstring, into: ^posix.stat_t) -> posix.result {posix.errno(.EACCES); return .FAIL}, false},
		// A present entry, with an old ENOENT still in errno.
		{proc(path: cstring, into: ^posix.stat_t) -> posix.result {posix.errno(.ENOENT); return .OK}, false},
	}
	for each, i in cases {
		testing.expectf(t, shown_absent(each.lookup, "/absent", context.temp_allocator) == each.absent, "lookup %d", i)
	}
	// No path, so nothing is looked up and nothing is shown.
	testing.expect(t, !shown_absent(cases[0].lookup, "/absent", mem.Allocator{procedure = no_memory}))
}

// A new private folder below TMPDIR, by its real path since the store refuses
// every symbolic link component. made false: there is no path, and none may be
// built from it.
@(private = "file")
make_home :: proc(a: mem.Allocator) -> (home: string, made: bool) {
	base := posix.getenv("TMPDIR")
	resolved: [posix.PATH_MAX]u8
	if base == nil || posix.realpath(base, raw_data(resolved[:])) == nil {return "", false}
	buf: [posix.PATH_MAX]u8
	spelled := fmt.bprintf(buf[:len(buf) - 1], "%s/inst.XXXXXX", string(cstring(raw_data(resolved[:]))))
	// A spelling that fills the buffer may be cut.
	if len(spelled) >= len(buf) - 1 || posix.mkdtemp(raw_data(buf[:])) == nil {return "", false}
	copied, err := strings.clone(string(cstring(raw_data(buf[:]))), a)
	if err != nil || copied == "" {return "", false}
	return copied, true
}

// Runs with a new home, or not at all.
@(private = "file")
with_home :: proc(a: mem.Allocator, user: rawptr, run: proc(user: rawptr, home: string)) -> bool {
	home, made := make_home(a)
	if !made {return false}
	run(user, home)
	return true
}

@(private = "file")
no_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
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
IMAGE_LIMIT :: 1024 * 1024
// The most times in a row that a read or a write of a test is interrupted before
// it gives up.
@(private = "file")
MOST_INTERRUPTS :: 16

// The file being compared. The native form and the faults of the control below
// share read_whole.
@(private = "file")
Image_Source :: struct {
	user:  rawptr, // lifetime: the caller's, for the length of read_whole
	read:  proc(user: rawptr, into: []u8) -> (n: int, interrupted: bool),
	close: proc(user: rawptr) -> bool,
}

// The whole file of at most limit bytes, or nothing. A short read is continued,
// an interrupted one retried at most MOST_INTERRUPTS times in a row, and one
// byte past the limit is asked for, so a cut file is never taken for a whole one.
// The source is closed on every path. a is an arena: nothing is freed here.
@(private = "file")
read_whole :: proc(src: Image_Source, limit: int, a: mem.Allocator) -> (string, bool) {
	data, err := make([]u8, limit + 1, a)
	used := 0
	ended := false
	interrupts := 0
	for err == nil && used < len(data) {
		n, interrupted := src.read(src.user, data[used:])
		if interrupted {
			interrupts += 1
			if interrupts > MOST_INTERRUPTS {break}
			continue
		}
		if n < 0 || n > len(data) - used {break}
		if n == 0 {
			ended = true
			break
		}
		interrupts = 0
		used += n
	}
	closed := src.close(src.user)
	if !closed || !ended || used == 0 || used > limit {return "", false}
	return string(data[:used]), true
}

@(private = "file")
read_image_file :: proc(path: string) -> (string, bool) {
	spelled, err := strings.clone_to_cstring(path, context.temp_allocator)
	if err != nil {return "", false}
	fd := posix.open(spelled, {})
	if fd < 0 {return "", false}
	held := fd
	return read_whole({
		user = &held,
		read = proc(user: rawptr, into: []u8) -> (int, bool) {
			n := posix.read((^posix.FD)(user)^, raw_data(into), c.size_t(len(into)))
			if n < 0 {return -1, posix.errno() == .EINTR}
			return int(n), false
		},
		close = proc(user: rawptr) -> bool {return posix.close((^posix.FD)(user)^) == .OK},
	}, IMAGE_LIMIT, context.temp_allocator)
}

// A file of size bytes, all 'a' but the last, served chunk bytes at a time.
@(private = "file")
Fake_Image :: struct {
	size, chunk: int,
	last:        u8,
	fail_at:     int, // a read from this offset on fails; negative: never
	interrupts:  int, // reads interrupted before the first one served
	close_fails: bool,
	offset:      int,
	closes:      int,
}

@(private = "file")
read_fake_image :: proc(f: ^Fake_Image, limit: int) -> (string, bool) {
	return read_whole({
		user = f,
		read = proc(user: rawptr, into: []u8) -> (int, bool) {
			f := (^Fake_Image)(user)
			if f.interrupts > 0 {
				f.interrupts -= 1
				return -1, true
			}
			if f.fail_at >= 0 && f.offset >= f.fail_at {return -1, false}
			n := min(len(into), f.size - f.offset, f.chunk)
			for i in 0 ..< n {into[i] = 'a'}
			f.offset += n
			if n > 0 && f.offset == f.size {into[n - 1] = f.last}
			return n, false
		},
		close = proc(user: rawptr) -> bool {
			f := (^Fake_Image)(user)
			f.closes += 1
			return !f.close_fails
		},
	}, limit, context.temp_allocator)
}

@(test)
only_whole_images_compare :: proc(t: ^testing.T) {
	whole := Fake_Image{size = 10, chunk = 4, last = 'z', fail_at = -1}
	refused := [?]Fake_Image {
		{size = 10, chunk = 4, last = 'z', fail_at = 4}, // a prefix, then an error
		{size = 10, chunk = 4, last = 'z', fail_at = -1, interrupts = MOST_INTERRUPTS + 1},
		{size = 10, chunk = 4, last = 'z', fail_at = -1, close_fails = true},
		{size = 0, chunk = 4, fail_at = -1},
		{size = IMAGE_LIMIT + 1, chunk = IMAGE_LIMIT + 1, last = 'z', fail_at = -1},
	}
	for &image in refused {
		data, ok := read_fake_image(&image, IMAGE_LIMIT)
		testing.expect(t, !ok && data == "")
		testing.expect_value(t, image.closes, 1)
	}
	short := whole
	first, ok := read_fake_image(&short, IMAGE_LIMIT)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, first, "aaaaaaaaaz")
	testing.expect_value(t, short.closes, 1)
	retried := whole
	retried.interrupts = MOST_INTERRUPTS
	again, again_ok := read_fake_image(&retried, IMAGE_LIMIT)
	testing.expect(t, again_ok && again == first)
	changed := whole
	changed.last = 'y'
	other, other_ok := read_fake_image(&changed, IMAGE_LIMIT)
	testing.expect(t, other_ok && other != first)
	// Exactly the capacity, then the end.
	full := Fake_Image{size = IMAGE_LIMIT, chunk = IMAGE_LIMIT, last = 'z', fail_at = -1}
	all, all_ok := read_fake_image(&full, IMAGE_LIMIT)
	testing.expect(t, all_ok && len(all) == IMAGE_LIMIT && all[IMAGE_LIMIT - 1] == 'z')
}

@(test)
native_stop_without_journal :: proc(t: ^testing.T) {
	// A home whose copy fails starts nothing: no store and no child path.
	calls := 0
	count :: proc(user: rawptr, home: string) {(^int)(user)^ += 1}
	testing.expect(t, !with_home(mem.Allocator{procedure = no_memory}, &calls, count))
	testing.expect_value(t, calls, 0)
	testing.expect(t, with_home(context.temp_allocator, &calls, count))
	testing.expect_value(t, calls, 1)

	setup_faults(t)
	replace_faults(t)
	session_faults(t)
	absence_control(t)
	testing.expect(t, with_home(context.temp_allocator, t, native_stop_case), "no private home")
}

@(private = "file")
native_stop_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	store := native_store()
	problem: appmodel.Problem
	place, _, _ := store.place(store.user, home, &problem)
	if !testing.expect_value(t, place, Place.Absent) {return}
	files := native_files()
	if !testing.expect(t, make_dirs(&files, home, {"/.noko", "/.noko/nokoapp"}), "no app folders") {return}
	place, _, _ = store.place(store.user, home, &problem)
	if !testing.expect_value(t, place, Place.Absent) {return}
	target, definition, made := private_store(&files, home, {FOLDER})
	if !testing.expect(t, made, "no private store") {return}
	root := target.root

	source, binding, why := instances.read_selection(definition, "daily")
	if !testing.expect_value(t, why, instances.Error.None) {return}
	defer delete(source)
	session, started := start_session(&files, target, source, binding)
	if !testing.expect(t, started, "no running session") {return}

	image, image_err := strings.concatenate({root, "/instances.img"}, files.paths)
	if !testing.expect(t, image_err == nil, "the image has no path") {return}
	before, whole := read_image_file(image)
	if !testing.expect(t, whole, "cannot read the whole image") {return}
	pin: instances.Root_Pin
	place, _, pin = store.place(store.user, home, &problem)
	if !testing.expect_value(t, place, Place.Ready) {return}
	if !testing.expect(t, pin.inode != 0) {return}
	who := Who{profile = "default", scope = .User, identity = "nightly", root = pin}
	listed := store.view(store.user, home, "default", {set = true, scope = .User, identity = "nightly"}, pin, context.allocator)
	listed_error, rows, found, selected, history := listed.error, len(listed.items), listed.found, listed.selected, len(listed.history)
	shown_session: u64
	if history == 1 {shown_session = listed.history[0].record.session}
	instances.view_release(&listed)
	if !testing.expect_value(t, listed_error, instances.Error.None) {return}
	testing.expect_value(t, rows, 1)
	testing.expect(t, found && selected == 0)
	testing.expect_value(t, history, 1)
	testing.expect_value(t, shown_session, session)
	unwanted := store.view(store.user, home, "default", {set = true, scope = .User, identity = "nobody"}, pin, context.allocator)
	testing.expect(t, unwanted.error == .None && len(unwanted.items) == 1 && !unwanted.found && len(unwanted.history) == 0)
	instances.view_release(&unwanted)
	detail: Detail
	if !testing.expect_value(t, store.runs(store.user, home, who, &detail, context.allocator), instances.Error.None) {return}
	if !testing.expect_value(t, detail.run_count, 1) {return}
	testing.expect_value(t, detail.runs[0].session, session)
	testing.expect_value(t, detail.runs[0].phase, execution.Phase.Running)
	nobody := Who{profile = "default", scope = .User, identity = "nobody", root = pin}
	other: Detail
	testing.expect_value(t, store.runs(store.user, home, nobody, &other, context.allocator), instances.Error.Not_Found)
	read_back, again := read_image_file(image)
	if !testing.expect(t, again, "cannot read the whole image") {return}
	testing.expect_value(t, read_back, before)

	arena: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
	defer virtual.arena_destroy(&arena)
	code := store.stop(store.user, home, who, detail.runs[0], virtual.arena_allocator(&arena))
	testing.expect_value(t, code, Code.Unreachable)
	after: Detail
	if !testing.expect_value(t, store.runs(store.user, home, who, &after, context.allocator), instances.Error.None) {return}
	if !testing.expect_value(t, after.run_count, 1) {return}
	testing.expect_value(t, after.runs[0].phase, execution.Phase.Running)
	left, last := read_image_file(image)
	if !testing.expect(t, last, "cannot read the whole image") {return}
	testing.expect_value(t, left, before)

	// Another folder under the same path, with the same instance and the same
	// running session: A's pin names none of it.
	if !testing.expect(t, replace_store(&files, target, definition), "no second store") {return}
	second, restarted := start_session(&files, target, source, binding)
	if !testing.expect(t, restarted, "no second running session") {return}
	if !testing.expect_value(t, second, session) {return}
	replaced, readable := read_image_file(image)
	if !testing.expect(t, readable, "cannot read the whole image") {return}

	run_path: [posix.PATH_MAX]u8
	run_folder := fmt.bprintf(run_path[:], "%s/run-%d", root, session)
	// A spelling that fills the buffer may be cut.
	if !testing.expect(t, len(run_folder) < len(run_path), "the run folder has no path") {return}
	testing.expect(t, shown_absent(entry_lookup, run_folder, context.temp_allocator), "a run folder before Stop")

	refused_view := store.view(store.user, home, "default", {set = true, scope = .User, identity = "nightly"}, pin, context.allocator)
	testing.expect_value(t, refused_view.error, instances.Error.Unsafe)
	testing.expect(t, len(refused_view.items) == 0 && len(refused_view.history) == 0 && !refused_view.found)
	instances.view_release(&refused_view)
	// A zero pin is filled by no read.
	blind := store.view(store.user, home, "default", {}, {}, context.allocator)
	testing.expect_value(t, blind.error, instances.Error.Unsafe)
	instances.view_release(&blind)
	unread: Detail
	testing.expect_value(t, store.runs(store.user, home, who, &unread, context.allocator), instances.Error.Unsafe)
	testing.expect_value(t, unread.run_count, 0)
	testing.expect_value(t, store.remove(store.user, home, who, 1, context.allocator), instances.Error.Unsafe)
	testing.expect_value(t, store.stop(store.user, home, who, detail.runs[0], virtual.arena_allocator(&arena)), Code.Failed)
	// A zero pin is filled by no transaction.
	unpinned := Who{profile = "default", scope = .User, identity = "nightly"}
	testing.expect_value(t, store.runs(store.user, home, unpinned, &unread, context.allocator), instances.Error.Unsafe)
	testing.expect_value(t, store.remove(store.user, home, unpinned, 1, context.allocator), instances.Error.Unsafe)
	testing.expect_value(t, store.stop(store.user, home, unpinned, detail.runs[0], virtual.arena_allocator(&arena)), Code.Stale)
	untouched, still := read_image_file(image)
	if !testing.expect(t, still, "cannot read the whole image") {return}
	testing.expect_value(t, untouched, replaced)
	testing.expect(t, shown_absent(entry_lookup, run_folder, context.temp_allocator), "a stop marker")
	_, _, pin_b := store.place(store.user, home, &problem)
	testing.expect(t, pin_b != pin && pin_b.inode != 0)
}

// ---- the screen in a shell ---------------------------------------------------

@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
	// Not zero: the read this many reads from now is refused its snapshot.
	refuse_in: int,
	// Supply a configured model row in the draft for button rendering.
	desktop_model: bool,
}

// A second section that only fills the shared action queue.
@(private = "file")
OTHER :: appshell.Screen {
	title = "Other",
	source = {
		id = "other",
		open = proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true},
		read = proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {return .Unchanged},
		close = proc(state: rawptr) {},
		visible_ms = 1000,
		hidden_ms = 1000,
	},
	create = proc(a: mem.Allocator) -> (rawptr, bool) {return nil, true},
	destroy = proc(state: rawptr, a: mem.Allocator) {},
	build = proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {},
	event = proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {return false},
}

// False with nothing left to close.
@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake, second := false) -> bool {
	r^ = {}
	screens := [2]appshell.Screen{SCREEN, OTHER}
	sources := [2]appmodel.Source{SCREEN.source, OTHER.source}
	count := 2 if second else 1
	// No worker runs, so no source is opened; feed does its work.
	hub, made := appmodel.hub_create({}, sources[:count], context.allocator)
	if !testing.expect(t, made) {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create(screens[:count], hub, desk, context.allocator)
	if !testing.expect(t, ok) {
		appmodel.hub_destroy(hub)
		return false
	}
	reader, read_ok := opened(t, f)
	if !read_ok {
		appshell.shell_destroy(sh)
		appmodel.hub_destroy(hub)
		return false
	}
	r^ = {hub = hub, reader = reader, sh = sh}
	return true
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

// One read of the worker, completed as the worker completes it, and one turn of
// the main thread. False with nothing read when the snapshot cannot be begun.
// broken: the snapshot cannot be filled.
@(private = "file")
feed :: proc(r: ^Rig, broken := false) -> (status: appmodel.Read_Status, ok: bool) {
	// lifetime: none and refusing outlive snapshot_begin, their only user.
	none: Budget
	held := r.hub.allocator
	refusing := Failing{budget = &none, backing = held}
	if r.refuse_in > 0 {
		r.refuse_in -= 1
		if r.refuse_in == 0 {r.hub.allocator = {failing_proc, &refusing}}
	}
	snapshot, draft, begun := appmodel.snapshot_begin(r.hub)
	r.hub.allocator = held
	if !begun {return .Unchanged, false}
	memory := Failing{budget = &none, backing = draft.allocator}
	if broken {draft.allocator = {failing_proc, &memory}}
	problem: appmodel.Problem
	status = reader_read(r.reader, false, nil, &draft, &problem)
	if r.desktop_model && status == .Published {
		data := (^Data)(draft.data)
		if len(data.models) == 0 {
			models, err := make([]dl.Choice, 1, draft.allocator)
			if err == nil {
				data.models = models
			} else {
				status = .Failed
			}
		}
	}
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	turn(r)
	return status, true
}

// One read that must end as want.
@(private = "file")
fed :: proc(t: ^testing.T, r: ^Rig, want: appmodel.Read_Status, broken := false, loc := #caller_location) -> bool {
	status, ok := feed(r, broken)
	if !testing.expect(t, ok, loc = loc) {return false}
	return testing.expect_value(t, status, want, loc = loc)
}

// The queued actions, then a read.
@(private = "file")
work :: proc(r: ^Rig) -> (status: appmodel.Read_Status, ok: bool) {
	for {
		action, queued := appmodel.hub_begin_action(r.hub)
		if !queued {break}
		appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	}
	return feed(r)
}

@(private = "file")
worked :: proc(t: ^testing.T, r: ^Rig, want: appmodel.Read_Status, loc := #caller_location) -> bool {
	status, ok := work(r)
	if !testing.expect(t, ok, loc = loc) {return false}
	return testing.expect_value(t, status, want, loc = loc)
}

// The data of the model, nil before the first publication.
@(private = "file")
model_data_of :: proc(r: ^Rig) -> ^Data {
	data, ok := appmodel.model_data(&r.sh.model, ID, Data)
	return data if ok else nil
}

// A read that published this many rows. A retained snapshot alone is no proof.
@(private = "file")
rows_fed :: proc(t: ^testing.T, r: ^Rig, count: int, loc := #caller_location) -> bool {
	if !fed(t, r, .Published, loc = loc) {return false}
	data := model_data_of(r)
	return testing.expect(t, data != nil && len(data.rows) == count, loc = loc)
}

// The model holds the details of this instance.
@(private = "file")
detail_is :: proc(r: ^Rig, identity: string) -> bool {
	data := model_data_of(r)
	return data != nil && data.detail.present && instances.text_string(&data.detail.identity) == identity
}

// The oldest queued action when it is the expected one. Any other is neither run
// nor finished.
@(private = "file")
take :: proc(r: ^Rig, verb: u8, key: u64) -> (appmodel.Action, bool) {
	action, ok := appmodel.hub_begin_action(r.hub)
	return action, ok && action.verb == verb && action.key == key
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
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

// Where the selection of the first row stopped.
@(private = "file")
Setup :: enum u8 {
	Ok,
	No_Snapshot,
	No_Rows,
	No_Click,
	No_Detail,
}

// Publishes the rows, clicks the first and publishes its details. Asserts
// nothing of its own, so that a refusal can be expected.
@(private = "file")
select_first :: proc(t: ^testing.T, r: ^Rig) -> Setup {
	status, ok := feed(r)
	if !ok {return .No_Snapshot}
	data := model_data_of(r)
	if status != .Published || data == nil || len(data.rows) == 0 {return .No_Rows}
	draw(t, r)
	press(r, 400, 86)
	if r.hub.queued != 1 {return .No_Click}
	status, ok = work(r)
	if !ok {return .No_Snapshot}
	data = model_data_of(r)
	if status != .Published || data == nil || len(data.rows) == 0 || !detail_is(r, instances.text_string(&data.rows[0].identity)) {
		return .No_Detail
	}
	draw(t, r)
	return .Ok
}

@(test)
remove_flow :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "nightly")) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect_value(t, select_first(t, &r), Setup.Ok) {return}
	testing.expect(t, drawn(&r, "nightly runs daily"))
	testing.expect(t, drawn(&r, "No runs yet."))
	testing.expect(t, drawn(&r, "Remove"))
	// A strip 16 points high has no whole button and so none at all.
	if !testing.expect(t, barcheck.draw(r.sh, 16)) {return}
	{
		kinds: [barcheck.MOST_BAR_TARGETS]u8
		n, fits := barcheck.bar_targets(r.sh, kinds[:])
		testing.expect(t, fits)
		for kind in kinds[:n] {testing.expect(t, kind != KIND_REMOVE, "a trigger on the strip")}
	}
	press(&r, RIGHT_X, 14)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Remove user instance nightly?"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect_value(t, barcheck.hidden(r.sh, r.hub, &state_of(&r).confirm.phase, "Yes, remove"), "")
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	// A low window must not print the screen's other text across the question.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Remove user instance nightly?", "Yes, remove", "Keep", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.remove_calls, 0)
	testing.expect(t, barcheck.keep_narrow(r.sh))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := take(&r, VERB_REMOVE, screenfence.key_make(1, 0))
	if !testing.expect(t, ok) {return}
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(&r)
	draw(t, &r)
	testing.expect_value(t, f.remove_calls, 1)
	testing.expect(t, drawn(&r, "Removed nightly."))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)

	// Two instances of one name never ask the same question, in the lowest
	// window where only the bar is left either.
	removal_names_one(t, {
		{profile = "default", scope = .User, identity = "nightly", name = "nightly", workflow = "daily", revision = 1},
		{profile = "default", scope = .Project, identity = "nightly", name = "nightly", workflow = "daily", revision = 1},
	}, {"Remove user instance nightly?", "Remove project instance nightly?"})
	removal_names_one(t, {
		{profile = "default", scope = .User, identity = "a1", name = "Nightly", workflow = "daily", revision = 1},
		{profile = "default", scope = .User, identity = "b1", name = "Nightly", workflow = "daily", revision = 1},
	}, {`Remove user instance "Nightly" (a1)?`, `Remove user instance "Nightly" (b1)?`})
	long_subject_waits(t)
	panel_stays_below(t)
}

// Selects each of the two rows in turn, asks to remove it in a window 73 points
// high and answers Yes in a whole one.
@(private = "file")
removal_names_one :: proc(t: ^testing.T, items: [2]Item, questions: [2]string) {
	// Rows cover y = 64 to 108 and 108 to 152.
	ROWS_Y := [2]f64{86, 130}
	for question, i in questions {
		f := fake_make()
		defer fake_done(&f)
		n, err := append(&f.items, items[0], items[1])
		if !testing.expect(t, err == nil && n == 2) {return}
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !rows_fed(t, &r, 2) {return}
		draw(t, &r)
		press(&r, 400, ROWS_Y[i])
		if !worked(t, &r, .Published) {return}
		draw(t, &r)
		press(&r, RIGHT_X, BAR_Y)
		if !testing.expect(t, barcheck.draw(r.sh, 73)) {return}
		testing.expect(t, drawn(&r, question), question)
		testing.expect(t, !drawn(&r, questions[1 - i]))
		draw(t, &r)
		press(&r, LEFT_X, BAR_Y)
		action, ok := take(&r, VERB_REMOVE, screenfence.key_make(model_data_of(&r).stamp, i))
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, Code(reader_act(r.reader, action)), Code.Done)
		testing.expect_value(t, f.removed, 1)
		if !testing.expect_value(t, len(f.items), 1) {return}
		testing.expect_value(t, f.items[0], items[1 - i])
	}
}

// The longest label and identity: no Yes, and nothing posted, until the whole
// question fits.
@(private = "file")
long_subject_waits :: proc(t: ^testing.T) {
	name_bytes, identity_bytes: [instances.TEXT_BYTES]u8
	for i in 0 ..< instances.TEXT_BYTES {name_bytes[i], identity_bytes[i] = 'w', 'm'}
	f := fake_make()
	defer fake_done(&f)
	n, err := append(&f.items, Item{profile = "default", identity = string(identity_bytes[:]), name = string(name_bytes[:]), workflow = "daily", revision = 1})
	if !testing.expect(t, err == nil && n == 1) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect_value(t, select_first(t, &r), Setup.Ok) {return}
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Enlarge the window to confirm."))
	testing.expect(t, !drawn(&r, "Yes, remove"))
	press(&r, LEFT_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	// Wide enough for two lines of it. Yes keeps its place from the right.
	if !testing.expect(t, barcheck.draw(r.sh, 840, 3800)) {return}
	testing.expect(t, drawn(&r, "Yes, remove"))
	press(&r, 3800 - 1380 + LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
}

// The detail panel gives way to the header and to a read error. With the error
// its top is 96, so from 152 points down nothing of it is left above the bar.
@(private = "file")
panel_stays_below :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "nightly")) {return}
	if !testing.expect(t, add_run(&f, {session = 3, revision = 1, phase = .Completed})) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect_value(t, select_first(t, &r), Setup.Ok) {return}
	if !testing.expect(t, barcheck.draw(r.sh, 232)) {return}
	expect_panel_below(t, &r, "nightly runs daily", 64)
	// Before the detail is here.
	data := model_data_of(&r)
	if !testing.expect(t, data != nil) {return}
	data.detail.present = false
	r.sh.dirty = true
	if !testing.expect(t, barcheck.draw(r.sh, 232)) {return}
	expect_panel_below(t, &r, "Loading…", 64)
	data.detail.present = true
	// A read error adds its line, and the snapshot stays.
	f.place = .Refused
	if !fed(t, &r, .Failed) {return}
	for height in ([?]f64{232, 176}) {
		if !testing.expect(t, barcheck.draw(r.sh, height)) {return}
		testing.expect(t, drawn(&r, PRIVATE_FOLDER))
		expect_panel_below(t, &r, "nightly runs daily", 96)
	}
	// One point of panel holds no line of it; none is left below that.
	for height in ([?]f64{153, 152, 151}) {
		if !testing.expect(t, barcheck.draw(r.sh, height)) {return}
		testing.expect(t, !drawn(&r, "nightly runs daily") && !drawn(&r, "Run 3  completed"))
	}
	draw(t, &r)
	testing.expect(t, drawn(&r, "nightly runs daily") && drawn(&r, "Run 3  completed"))
	testing.expect_value(t, state_of(&r).index, 0)
}

// text is on screen, and nothing of the panel reaches above top.
@(private = "file")
expect_panel_below :: proc(t: ^testing.T, r: ^Rig, text: string, top: f32, loc := #caller_location) {
	found := false
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {found = true}
		if label.text == text || strings.has_prefix(label.text, "Run ") || label.text == "No runs yet." {
			testing.expect(t, label.clip.top >= top, label.text, loc = loc)
			testing.expect(t, f32(label.baseline.y - label.size_pt) >= top, label.text, loc = loc)
		}
	}
	testing.expect(t, found, text, loc = loc)
}

// A stop asks about a session, tagged so that no row key can pass for it.
@(test)
stop_needs_whole_prompt :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	f.stop_code = .Done
	if !testing.expect(t, add(&f, "nightly")) {return}
	// The run of the panel is the first thing a short window puts under the bar.
	if !testing.expect(t, add_run(&f, {session = 3, revision = 1, phase = .Running})) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect_value(t, select_first(t, &r), Setup.Ok) {return}
	testing.expect(t, drawn(&r, "Stop run"))
	// A strip 16 points high has no whole button and so none at all.
	if !testing.expect(t, barcheck.draw(r.sh, 16)) {return}
	{
		kinds: [barcheck.MOST_BAR_TARGETS]u8
		n, fits := barcheck.bar_targets(r.sh, kinds[:])
		testing.expect(t, fits)
		for kind in kinds[:n] {testing.expect(t, kind != KIND_STOP, "a trigger on the strip")}
	}
	press(&r, RIGHT_X, 14)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Stop run 3 of nightly?"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect_value(t, barcheck.hidden(r.sh, r.hub, &state_of(&r).confirm.phase, "Yes, stop"), "")
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Stop run 3 of nightly?", "Yes, stop", "Keep", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.stop_calls, 0)
	// Keep in a narrow window keeps the run.
	testing.expect(t, barcheck.keep_narrow(r.sh))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)

	// Another folder is published with the same active session before Yes: the
	// question is withdrawn and the old Yes does nothing.
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	f.root.inode += 1
	if !rows_fed(t, &r, 1) {return}
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Stop run 3 of nightly?"))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)

	// Yes is queued, and the reader has published another folder before it gets
	// to it. Replaced again or back to the first: nothing is called.
	for step_back in ([2]bool{false, true}) {
		press(&r, RIGHT_X, BAR_Y)
		draw(t, &r)
		press(&r, LEFT_X, BAR_Y)
		if !testing.expect_value(t, r.hub.queued, 1) {return}
		sent := model_data_of(&r).stop
		f.root.inode += 1
		if !rows_fed(t, &r, 1) {return}
		if step_back {
			f.root.inode -= 1
			if !rows_fed(t, &r, 1) {return}
		}
		action, ok := take(&r, VERB_STOP, sent)
		if !testing.expect(t, ok) {return}
		code := reader_act(r.reader, action)
		testing.expect_value(t, Code(code), Code.Stale)
		appmodel.hub_finish_action(r.hub, action, code)
		turn(&r)
		draw(t, &r)
		testing.expect_value(t, f.stop_calls, 0)
	}

	// A fresh confirmation sends once, with the key on screen.
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Stop run 3 of nightly?"))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := take(&r, VERB_STOP, model_data_of(&r).stop)
	if !testing.expect(t, ok) {return}
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	testing.expect_value(t, f.stop_calls, 1)
	testing.expect_value(t, f.stops_done, 1)
	testing.expect_value(t, f.stopped.session, u64(3))
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "nightly")) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect_value(t, select_first(t, &r), Setup.Ok) {return}
	// Two clicks before anything is drawn.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	// The same place now keeps the instance.
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Remove user instance nightly?"))
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.remove_calls, 0)
}

@(private = "file")
drawn_cost :: proc(t: ^testing.T, count: int) -> (rows, commands, labels: int) {
	f := fake_make()
	defer fake_done(&f)
	for i in 0 ..< count {
		if !testing.expect(t, add(&f, fmt.tprintf("i%04d", i))) {return}
	}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !rows_fed(t, &r, count) {return}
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
	arrow_at_an_end_redraws(t)
	rows, commands, labels := drawn_cost(t, 4096)
	few_rows, few_commands, few_labels := drawn_cost(t, 100)
	testing.expect_value(t, rows, 13)
	testing.expect_value(t, few_rows, 13)
	testing.expect_value(t, commands, few_commands)
	testing.expect_value(t, labels, few_labels)
}

// ---- health, a full queue and row searches ------------------------------------

@(private = "file")
PRIVATE_FOLDER :: "The instances folder must be private (mode 0700)."

@(test)
failed_reads_are_told :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	f.place = .Refused
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	health := &r.sh.model.health[0]

	// Before the first publication: the problem and nothing else.
	if !fed(t, &r, .Failed) {return}
	draw(t, &r)
	testing.expect(t, health.failed)
	testing.expect_value(t, appmodel.problem_text(&health.problem), PRIVATE_FOLDER)
	testing.expect(t, r.sh.model.current[0] == nil)
	testing.expect(t, drawn(&r, PRIVATE_FOLDER) && !drawn(&r, "Loading instances…"))

	f.place = .Ready
	if !rows_fed(t, &r, 1) {return}
	draw(t, &r)
	testing.expect(t, !health.failed)
	press(&r, 400, 86)
	if !worked(t, &r, .Published) || !testing.expect(t, detail_is(&r, "alpha")) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "alpha runs daily"))
	held := r.sh.model.current[0]
	revision := held.revision

	// A later failure keeps the rows that are on screen.
	f.place = .Refused
	if !fed(t, &r, .Failed) {return}
	draw(t, &r)
	testing.expect(t, health.failed)
	testing.expect_value(t, appmodel.problem_text(&health.problem), PRIVATE_FOLDER)
	testing.expect(t, r.sh.model.current[0] == held && held.revision == revision)
	testing.expect(t, drawn(&r, PRIVATE_FOLDER) && drawn(&r, "alpha runs daily"))
	// In a short window the title stays below the error, not across it.
	if !testing.expect(t, barcheck.draw(r.sh, 232)) {return}
	testing.expect(t, drawn(&r, PRIVATE_FOLDER))
	expect_panel_below(t, &r, "alpha runs daily", 96)
	draw(t, &r)

	// Recovery with the same rows publishes nothing and still clears it.
	f.place = .Ready
	views := f.view_calls
	if !fed(t, &r, .Unchanged) {return}
	draw(t, &r)
	testing.expect_value(t, f.view_calls, views + 1)
	testing.expect(t, !health.failed)
	testing.expect(t, r.sh.model.current[0] == held && held.revision == revision)
	testing.expect(t, !drawn(&r, PRIVATE_FOLDER) && drawn(&r, "alpha runs daily"))
}

// A result of the other section, with nothing refused here, builds nothing.
@(test)
unrelated_outcome_draws_nothing :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	r: Rig
	if !rig_open(t, &r, &f, second = true) {return}
	defer rig_close(&r)
	if !rows_fed(t, &r, 1) {return}
	draw(t, &r)
	_, posted := appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) {return}
	other, took := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, took) {return}
	appmodel.hub_finish_action(r.hub, other, 0)
	turn(&r)
	testing.expect(t, !r.sh.dirty)
}

// The other section holds the only slot. Its result frees the slot, and this
// screen, which was refused, is drawn once more.
@(test)
refused_detail_is_asked_again :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add(&f, "beta")) {return}
	r: Rig
	if !rig_open(t, &r, &f, second = true) {return}
	defer rig_close(&r)
	r.hub.room = 1
	if !rows_fed(t, &r, 2) {return}
	draw(t, &r)
	_, posted := appmodel.hub_post(r.hub, 1, 0, 0)
	if !testing.expect(t, posted) {return}
	// Rows cover y = 64 to 108 and 108 to 152.
	press(&r, 400, 86)
	draw(t, &r)
	press(&r, 400, 130)
	draw(t, &r)
	s := state_of(&r)
	testing.expect(t, s.ask_refused && s.ask.ticket == 0)
	testing.expect_value(t, instances.text_string(&s.identity), "beta")
	// Frames shown while the queue is full queue nothing and ask for no other.
	for _ in 0 ..< 3 {
		r.sh.dirty = true
		draw(t, &r)
		testing.expect(t, !r.sh.dirty)
		turn(&r)
		testing.expect(t, !r.sh.dirty)
	}
	testing.expect_value(t, r.hub.queued, 1)

	other, took := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, took && other.section == 1) {return}
	appmodel.hub_finish_action(r.hub, other, 0)
	turn(&r)
	testing.expect(t, r.sh.dirty)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 1)
	testing.expect(t, !s.ask_refused)
	r.sh.dirty = true
	draw(t, &r)
	turn(&r)
	testing.expect_value(t, r.hub.queued, 1)

	show, shown := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, shown && show.section == 0 && show.verb == VERB_SHOW) {return}
	testing.expect_value(t, show.key, screenfence.key_make(1, 1))
	appmodel.hub_finish_action(r.hub, show, reader_act(r.reader, show))
	// Done, and the detail not here yet: nothing is asked twice.
	turn(&r)
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 0)
	if !fed(t, &r, .Published) || !testing.expect(t, detail_is(&r, "beta")) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "beta runs daily"))
	testing.expect_value(t, f.view_calls, 2) // the rows, then the selection
	r.sh.dirty = true
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 0)
}

@(private = "file")
click_row :: proc(r: ^Rig, stamp: u64, index: int) {
	view := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
	SCREEN.event(r.sh.states[0], &view, {kind = .Click, target = {KIND_ROW, screenfence.key_make(stamp, index)}})
}

@(private = "file")
no_visits :: proc(r: ^Rig) {
	state_of(r).visits, r.reader.visits = 0, 0
}

@(private = "file")
expect_visits :: proc(t: ^testing.T, r: ^Rig, screen, reader: int, loc := #caller_location) {
	testing.expect_value(t, state_of(r).visits, screen, loc = loc)
	testing.expect_value(t, r.reader.visits, reader, loc = loc)
	no_visits(r)
}

// The selection at either end of 4096 rows: reads that keep the list compare no row.
@(test)
detail_searches_no_rows :: proc(t: ^testing.T) {
	for end in ([?]int{0, 4095}) {
		f := fake_make()
		defer fake_done(&f)
		for i in 0 ..< 4096 {
			if !testing.expect(t, add(&f, fmt.tprintf("i%04d", i))) {return}
		}
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !rows_fed(t, &r, 4096) {return}
		click_row(&r, 1, end)
		no_visits(&r)
		// The first details: the show index was decoded once.
		if !worked(t, &r, .Published) || !testing.expect(t, detail_is(&r, fmt.tprintf("i%04d", end))) {return}
		expect_visits(t, &r, 0, 0)

		// Details only.
		if !testing.expect(t, add_run(&f, Run{session = 5, revision = 1, phase = .Completed})) {return}
		testing.expect_value(t, act(r.reader, VERB_SHOW, screenfence.key_make(1, end)), Code.Done)
		if !fed(t, &r, .Published) || !testing.expect(t, detail_is(&r, fmt.tprintf("i%04d", end))) {return}
		expect_visits(t, &r, 0, 0)
		testing.expect_value(t, model_data_of(&r).detail.run_count, 1)

		// Health only, both ways.
		f.place = .Refused
		if !fed(t, &r, .Failed) {return}
		f.place = .Ready
		if !fed(t, &r, .Unchanged) {return}
		expect_visits(t, &r, 0, 0)
		testing.expect_value(t, state_of(&r).index, end)
	}
}

@(test)
moved_rows_are_found :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	if !testing.expect(t, add(&f, "b")) {return}
	if !testing.expect(t, add(&f, "c")) {return}
	if !testing.expect(t, add(&f, "d")) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !rows_fed(t, &r, 3) {return}
	click_row(&r, 1, 2)
	if !worked(t, &r, .Published) || !testing.expect(t, detail_is(&r, "d")) {return}
	s := state_of(&r)
	no_visits(&r)

	// Moved down by one: the old place, then the list to it.
	_, err := inject_at(&f.items, 0, Item{profile = "default", identity = "a", name = "a", workflow = "daily", revision = 1})
	if !testing.expect(t, err == nil && len(f.items) == 4) {return}
	f.image.size += 1
	// A snapshot that cannot be made commits nothing.
	want := r.reader.want
	if !fed(t, &r, .Failed, broken = true) {return}
	testing.expect(t, r.sh.model.health[0].failed)
	testing.expect(t, r.reader.want == want && r.reader.stamp == 1)
	expect_visits(t, &r, 0, 5)
	if !rows_fed(t, &r, 4) {return}
	expect_visits(t, &r, 5, 5)
	testing.expect_value(t, s.index, 3)
	testing.expect_value(t, r.reader.want.index, 3)

	// Gone: known to be gone until the list changes again.
	if !testing.expect_value(t, len(f.items), 4) {return}
	gone := f.items[3]
	ordered_remove(&f.items, 3)
	f.image.size += 1
	if !rows_fed(t, &r, 3) {return}
	expect_visits(t, &r, 3, 3)
	testing.expect_value(t, s.index, -1)
	f.place = .Refused
	if !fed(t, &r, .Failed) {return}
	f.place = .Ready
	if !fed(t, &r, .Unchanged) {return}
	expect_visits(t, &r, 0, 0)
	testing.expect(t, s.has && s.index == -1)

	// Back again.
	restored: int
	restored, err = append(&f.items, gone)
	if !testing.expect(t, err == nil && restored == 1) {return}
	f.image.size += 1
	if !rows_fed(t, &r, 4) {return}
	expect_visits(t, &r, 4, 4)
	testing.expect_value(t, s.index, 3)
	draw(t, &r)
	testing.expect(t, drawn(&r, "d runs daily"))
}

// ---- refused setup -----------------------------------------------------------

// The first read, then the read after a real Show, is refused its snapshot.
@(test)
refused_setup_stops :: proc(t: ^testing.T) {
	for refused in ([?]int{1, 2}) {
		f := fake_make()
		defer fake_done(&f)
		if !testing.expect(t, add(&f, "alpha")) {return}
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		r.refuse_in = refused
		testing.expect_value(t, select_first(t, &r), Setup.No_Snapshot)
		// A Show that was begun is finished once; nothing else was asked or done.
		shows := u64(refused - 1)
		testing.expect_value(t, r.hub.next_ticket, shows)
		testing.expect_value(t, r.hub.outcome_count, int(shows))
		testing.expect_value(t, r.hub.queued, 0)
		testing.expect_value(t, r.hub.running, 0)
		testing.expect_value(t, f.view_calls, refused - 1)
		testing.expect_value(t, f.remove_calls + f.stop_calls, 0)
	}
	// An empty queue gives no action to run or finish.
	f := fake_make()
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	_, ok := take(&r, VERB_REMOVE, 0)
	testing.expect(t, !ok)
	testing.expect_value(t, r.hub.running, 0)
	testing.expect_value(t, r.hub.outcome_count, 0)
}

// A seed or a run that cannot be added leaves the fixture as it was.
@(test)
fixture_growth_refuses :: proc(t: ^testing.T) {
	// lifetime: budget and memory outlive the fixture, which is released first.
	budget := Budget{left = 2}
	memory := Failing{budget = &budget, backing = context.allocator}
	f := fake_make()
	defer fake_done(&f)
	items, ierr := make([dynamic]Item, 0, 1, mem.Allocator{failing_proc, &memory})
	f.items = items
	history, herr := make([dynamic]Run, 0, 1, mem.Allocator{failing_proc, &memory})
	f.history = history
	if !testing.expect(t, ierr == nil && herr == nil) {return}
	testing.expect(t, add(&f, "alpha"))
	testing.expect(t, add_run(&f, {session = 1}))
	testing.expect(t, !add(&f, "beta"))
	testing.expect(t, !add_run(&f, {session = 2}))
	testing.expect_value(t, len(f.items), 1)
	testing.expect_value(t, len(f.history), 1)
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
	if !testing.expect(t, add(&f, "alpha")) {return}
	if !testing.expect(t, add(&f, "team", .Project)) {return}
	if !testing.expect(t, add_run(&f, Run{session = 3, revision = 1, phase = .Completed})) {return}
	drafts: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&drafts) == nil)
	defer virtual.arena_destroy(&drafts)
	finished := false
	for limit in 0 ..< 64 {
		budget := Budget{left = limit}
		// lifetime: outlives the reader, which is closed before the next turn.
		tracking: mem.Tracking_Allocator
		mem.tracking_allocator_init(&tracking, context.allocator)
		defer mem.tracking_allocator_destroy(&tracking)
		memory := Failing{budget = &budget, backing = mem.tracking_allocator(&tracking)}
		draft_memory := Failing{budget = &budget, backing = virtual.arena_allocator(&drafts)}
		r, ok := reader_open(store_of(&f), "/home", {failing_proc, &memory})
		if !ok {
			testing.expect_value(t, len(tracking.allocation_map), 0)
			continue
		}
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
		// Every view and the reader were released, once each.
		testing.expect_value(t, len(tracking.allocation_map), 0)
		testing.expect_value(t, len(tracking.bad_free_array), 0)
		free_all(virtual.arena_allocator(&drafts))
		if done {
			finished = true
			break
		}
	}
	testing.expect(t, finished)
}

// Folder releases of the native store: each one made, the `refuse`th reported as
// failed.
@(private = "file")
Releases :: struct {
	count, refuse, failures: int,
}

@(private = "file")
release_counted :: proc(user: rawptr, fd: i32) -> bool {
	r := (^Releases)(user)
	r.count += 1
	if posix.close(posix.FD(fd)) != .OK {r.failures += 1}
	return r.count != r.refuse
}

@(test)
refused_folder_release :: proc(t: ^testing.T) {
	testing.expect(t, with_home(context.temp_allocator, t, refused_release_case), "no private home")
}

@(private = "file")
refused_release_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	files := native_files()
	_, _, made := private_store(&files, home, {"/.noko", "/.noko/nokoapp", "/.noko/nokoapp/profiles", FOLDER})
	if !testing.expect(t, made, "no private store") {return}

	releases: Releases
	release := screenprofiles.Release{user = &releases, close = release_counted}
	store := native_store()
	store.user = &release
	r, ok := reader_open(store, home, context.allocator)
	if !testing.expect(t, ok) {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect(t, first.data != nil) {return}
	testing.expect_value(t, len(first.data.rows), 1)
	// The profile observation, the place before the list and the place after it.
	testing.expect_value(t, releases.count, 3)
	PROBLEMS := [3]string{
		"The profiles folder could not be closed.",
		"The instances folder could not be closed.",
		"The instances folder could not be closed.",
	}
	for want, i in PROBLEMS {
		releases = {refuse = i + 1}
		got := read(r, full = true)
		testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
		testing.expect_value(t, appmodel.problem_text(&got.problem), want)
		// Nothing is looked at after the refused release.
		testing.expect_value(t, releases.count, i + 1)
		testing.expect_value(t, releases.failures, 0)
		testing.expect_value(t, len(r.rows), 1)
		releases = {}
		again := read(r)
		testing.expect_value(t, again.status, appmodel.Read_Status.Unchanged)
		testing.expect_value(t, releases.count, 3)
		testing.expect_value(t, len(r.rows), 1)
	}
}

// An arrow at an end of the list brings its row back into view without moving
// the selection, so it has to redraw. 100 rows of 44 in a list 544 high: the
// offset of the last row is 4400 - 544 = 3856.
@(private = "file")
arrow_at_an_end_redraws :: proc(t: ^testing.T) {
	f := fake_make()
	defer fake_done(&f)
	for i in 0 ..< 100 {
		if !testing.expect(t, add(&f, fmt.tprintf("i%04d", i))) {return}
	}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !rows_fed(t, &r, 100) {return}
	draw(t, &r)
	s := state_of(&r)
	for last in ([2]bool{false, true}) {
		code: u16 = window.KEY_DOWN if last else window.KEY_UP
		near := i64(3856 * 64) if last else 0
		far := i64(0) if last else i64(3856 * 64)
		for _ in 0 ..< 100 {appshell.shell_key(r.sh, {kind = .Down, key_code = code})}
		appshell.shell_scroll(r.sh, {x = 600, y = 500, dy = 100000 if last else -100000, precise = true})
		draw(t, &r)
		testing.expect(t, !r.sh.dirty)
		testing.expect_value(t, s.list.offset, far)
		index := s.index
		appshell.shell_key(r.sh, {kind = .Down, key_code = code})
		testing.expect(t, r.sh.dirty)
		testing.expect_value(t, s.index, index)
		testing.expect_value(t, s.list.offset, near)
		draw(t, &r)
		appshell.shell_key(r.sh, {kind = .Down, key_code = code})
		testing.expect(t, !r.sh.dirty)
	}
}

@(private = "file")
Desktop_Desk_Probe :: struct {
	stamp: appmodel.Desktop_Stamp,
	home, path: string,
	choose: bool,
	picks, launches: int,
}

@(private = "file")
desktop_source_work :: proc(r: ^Rig) -> (state: appmodel.Desktop_State) {
	for {
		action, queued := appmodel.hub_begin_action(r.hub)
		if !queued {break}
		if action.desktop == {} {
			appmodel.hub_finish_action(r.hub, action, SCREEN.source.act(r.reader, action, nil))
		} else {
			out := SCREEN.source.desktop_act(r.reader, action, nil)
			state = out.state
			appmodel.hub_finish_action(r.hub, action, appmodel.CODE_UNSUPPORTED, out)
		}
	}
	return
}

@(private = "file")
desktop_source_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	files := native_files()
	target, definition, made := private_store(&files, home, {"/.noko", "/.noko/nokoapp", FOLDER})
	if !testing.expect(t, made) {return}
	probe := Desktop_Desk_Probe{home = home, path = definition,
		stamp = {selection_generation = 1, member_generation = 1, profile_n = 7}}
	copy(probe.stamp.profile[:], "default")
	probe.stamp.owner[0] = 1
	app_dir, path_err := strings.clone_to_cstring(fmt.tprintf("%s/.noko/nokoapp", home), context.temp_allocator)
	if !testing.expect(t, path_err == nil) {return}
	facts: posix.stat_t
	if !testing.expect(t, posix.lstat(app_dir, &facts) == .OK) {return}
	probe.stamp.root = {u64(u32(facts.st_dev)), u64(facts.st_ino)}
	// lifetime: the local owner and fake desk outlive the test's synchronous
	// shell turns and source operations.
	runtime := appmodel.Desktop_Runtime{
		owner = &probe, jobs = &probe,
		observe = proc(user: rawptr) -> appmodel.Desktop_Stamp {return (^Desktop_Desk_Probe)(user).stamp},
		selection = proc(user: rawptr, stamp: appmodel.Desktop_Stamp, ctx: rawptr, commit: appmodel.Desktop_Commit) -> bool {
			return (^Desktop_Desk_Probe)(user).stamp == stamp && commit(ctx)
		},
		launch = proc(user: rawptr, admission: appmodel.Desktop_Admission, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
			p := (^Desktop_Desk_Probe)(user)
			p.launches += 1
			if len(admission.args) != 14 || admission.args[1] != "reload" || admission.args[13] != p.path {
				return {state = .Refused}
			}
			choice := admission.choice
			to := local.Target{root = admission.args[3], binding = choice.instance, home = p.home}
			alive :: proc(user: rawptr) -> bool {return (^Desktop_Desk_Probe)(user).stamp.selection_generation == 1}
			why := local.reload_desktop(to, admission.args, p.path, &choice, p, alive)
			return {state = .Completed if why == "" else .Refused}
		},
	}
	hub, made_hub := appmodel.hub_create({home = home, desktop = &runtime}, {SCREEN.source}, context.allocator)
	if !testing.expect(t, made_hub) {return}
	defer appmodel.hub_destroy(hub)
	// This fixture drives the feed synchronously. hub_publish stamps snapshots
	// with the worker's observed selection, which model_take requires.
	hub.worker_selection = appmodel.desktop_observe(hub.env.desktop)
	reader, opened_source := SCREEN.source.open(hub.env, context.allocator)
	if !testing.expect(t, opened_source) {return}
	defer SCREEN.source.close(reader)
	desk := appshell.Desk{
		user = &probe, config = {title = "Noko", width = 1380, height = 840},
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		author_panel = proc(user: rawptr, panel: appshell.Author_Panel, a: mem.Allocator) -> (string, bool) {
			return "", panel.title == "Run concurrently" && panel.accept == "Authorize launch once"
		},
		choose_file = proc(user: rawptr, purpose: appshell.File_Purpose, allocator: mem.Allocator) -> (string, bool) {
			p := (^Desktop_Desk_Probe)(user)
			if purpose != .Definition {return "", false}
			p.picks += 1
			if !p.choose {return "", false}
			path, err := strings.clone(p.path, allocator)
			return path, err == nil
		},
	}
	sh, made_shell := appshell.shell_create({SCREEN}, hub, desk, context.allocator)
	if !testing.expect(t, made_shell) {return}
	defer appshell.shell_destroy(sh)
	r := Rig{hub = hub, reader = (^Reader)(reader), sh = sh}
	if !testing.expect(t, bind_desktop(sh, {
		choose_definition = proc(user: rawptr, view: ^appshell.View, allocator: mem.Allocator) -> (string, bool) {
			return appshell.view_choose_file(view, .Definition, allocator)
		},
	})) {return}
	if !rows_fed(t, &r, 1) {return}
	draw(t, &r)
	press(&r, 400, 86)
	desktop_source_work(&r)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	data := model_data_of(&r)
	if !testing.expect(t, data != nil && data.desktop.generation != 0 && drawn(&r, "Reload for future runs")) {return}

	// Centers of Reload and Apply in the offscreen 1380 x 840 layout.
	RELOAD_X :: 547.0
	RELOAD_Y :: 662.0
	APPLY_X :: 567.0
	APPLY_Y :: 753.0
	press(&r, RELOAD_X, RELOAD_Y)
	testing.expect(t, probe.picks == 1 && hub.queued == 0 && probe.launches == 0)
	probe.choose = true
	press(&r, RELOAD_X, RELOAD_Y)
	testing.expect_value(t, desktop_source_work(&r), appmodel.Desktop_State.Committed)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	data = model_data_of(&r)
	if !testing.expect(t, data != nil && data.desktop.preview_id != 0 && probe.launches == 0) {return}
	testing.expect(t, drawn(&r, "Apply for future runs"))
	first_preview := data.desktop.preview_id

	spelled, spell_err := strings.clone_to_cstring(definition, context.temp_allocator)
	existing, keep_err := strings.clone_to_cstring(fmt.tprintf("%s.keep", definition), context.temp_allocator)
	if !testing.expect(t, spell_err == nil && keep_err == nil) {return}
	if !testing.expect(t, posix.rename(spelled, existing) == 0 && put_file(&files, definition, PLAN)) {return}
	press(&r, APPLY_X, APPLY_Y)
	testing.expect_value(t, desktop_source_work(&r), appmodel.Desktop_State.Stale)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	data = model_data_of(&r)
	if !testing.expect(t, data != nil && probe.launches == 0 && data.desktop.preview_id == 0 && !data.desktop.binding.selected) {return}

	press(&r, RELOAD_X, RELOAD_Y)
	testing.expect_value(t, desktop_source_work(&r), appmodel.Desktop_State.Committed)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	data = model_data_of(&r)
	if !testing.expect(t, data != nil && data.desktop.preview_id > first_preview && probe.launches == 0) {return}
	testing.expect(t, drawn(&r, "Apply for future runs"))
	reviewed := data.desktop.review.selected
	press(&r, APPLY_X, APPLY_Y)
	press(&r, APPLY_X, APPLY_Y)
	testing.expect_value(t, hub.queued, 1)
	testing.expect_value(t, desktop_source_work(&r), appmodel.Desktop_State.Completed)
	r.desktop_model = true
	if !fed(t, &r, .Published) {return}
	data = model_data_of(&r)
	testing.expect_value(t, probe.launches, 1)
	if !testing.expect(t, data != nil) {return}
	testing.expect(t, data.desktop.binding.selected && data.desktop.binding.selection_revision == 1)
	testing.expect_value(t, data.desktop.binding.digests.revision, reviewed.revision)
	testing.expect_value(t, data.desktop.binding.digests.instance, reviewed.instance)
	testing.expect_value(t, data.desktop.preview_id, 0)
	testing.expect_value(t, target.root, fmt.tprintf("%s%s", home, FOLDER))
	instance_generation_actions(t, &r)
}

@(test)
desktop_source_picker_preview_and_single_consent :: proc(t: ^testing.T) {
	testing.expect(t, with_home(context.temp_allocator, t, desktop_source_case))
}

@(private = "file")
Instance_Generation_Cut :: enum {Preflight_Refused, Missing, Select_Refused, Bad_Request, Selection_Stale, Stopped, Launch_Refused, Settings, Concurrent, Reload}

@(private = "file")
Instance_Generation_Probe :: struct {
	t: ^testing.T, // lifetime: the synchronous test and its Source actions
	stamp: appmodel.Desktop_Stamp,
	cut: Instance_Generation_Cut,
	mode: appmodel.Desktop_Mode,
	request: appmodel.Desktop_Generation_Request,
	review: appmodel.Desktop_Choice,
	ticket: u64,
	stop: ^appservice.Signal, // lifetime: one posted action and its callbacks
	previews, selects, commits, launches, abandons: int,
	in_commit: bool,
}

@(private = "file")
instance_generation_probe :: proc(user: rawptr) -> ^Instance_Generation_Probe {
	return (^Instance_Generation_Probe)((^jobs.Jobs)(user).authority.user)
}

@(private = "file")
instance_generation_post :: proc(t: ^testing.T, r: ^Rig, p: ^Instance_Generation_Probe, key: appmodel.Desktop_Key,
	input: []u8 = nil, offer: jobs.Offer = {}, from_view := false) -> appmodel.Desktop_State {
	posted: bool
	if from_view {
		posted = true
	} else if offer.start != nil {
		p.ticket, posted = appmodel.hub_post(r.hub, 0, 30, offer.view.serial, key.stamp)
	} else {
		p.ticket, posted = appmodel.hub_post_desktop(r.hub, 0, key, input = input)
	}
	if !testing.expect(t, posted) {return .None}
	action, queued := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, queued && (from_view || action.ticket == p.ticket)) {return .None}
	p.ticket = action.ticket
	if from_view {testing.expect_value(t, action.desktop, key)}
	out := offer.start(offer.user, action.ticket, key, p.stop) if offer.start != nil else
		SCREEN.source.desktop_act(r.reader, action, p.stop)
	appmodel.hub_finish_action(r.hub, action, appmodel.CODE_UNSUPPORTED, out)
	turn(r)
	return out.state
}

@(private = "file")
instance_generation_target :: proc(r: ^Rig, kind: u8, key: u64) -> (ui.Rect, bool) {
	for command in ui.window_commands(&r.sh.scene) {
		if command.kind == .Target && u64(command.id) == (u64(kind)<<56 | key) {
			return command.rect, true
		}
	}
	return {}, false
}

@(private = "file")
instance_generation_click :: proc(t: ^testing.T, r: ^Rig, kind: u8, key: u64) -> bool {
	rect, found := instance_generation_target(r, kind, key)
	if !testing.expectf(t, found, "missing target %d / %d", kind, key) {return false}
	press(r, f64(rect.left + rect.width/2), f64(rect.top + rect.height/2))
	return true
}

// Reuse the real private instance selected by the ordinary desktop test.
// The offer callback is the same one Settings uses after its review.
@(private = "file")
instance_generation_actions :: proc(t: ^testing.T, r: ^Rig) {
	d := &r.reader.desktop
	runtime := d.runtime
	saved := runtime^
	p := Instance_Generation_Probe{t = t, stamp = d.published.stamp, cut = .Preflight_Refused}
	observe :: proc(user: rawptr) -> appmodel.Desktop_Stamp {return (^Instance_Generation_Probe)(user).stamp}
	registry := jobs.Jobs{ready = true, authority = {user = &p, observe = observe}}
	runtime^ = {owner = &p, jobs = &registry, observe = observe, managed = true,
		selection = proc(user: rawptr, stamp: appmodel.Desktop_Stamp, ctx: rawptr, commit: appmodel.Desktop_Commit) -> bool {
			p := (^Instance_Generation_Probe)(user)
			p.commits += 1
			testing.expect(p.t, p.selects == 1 && stamp == p.stamp)
			p.in_commit = true
			defer p.in_commit = false
			return p.cut != .Selection_Stale && commit(ctx)
		},
		launch = proc(user: rawptr, admission: appmodel.Desktop_Admission, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
			testing.expect(instance_generation_probe(user).t, false, "managed launch used the ordinary callback")
			return {state = .Failed}
		},
		managed_preflight = proc(user: rawptr, stamp: appmodel.Desktop_Stamp, stop: ^appservice.Signal) -> bool {
			p := instance_generation_probe(user)
			p.previews += 1
			testing.expect(p.t, !p.in_commit && stamp == p.stamp && stop == p.stop)
			return p.cut != .Preflight_Refused
		},
		managed_select = proc(user: rawptr, mode: appmodel.Desktop_Mode, stamp: appmodel.Desktop_Stamp, stop: ^appservice.Signal) -> (appmodel.Desktop_Generation_Request, bool) {
			p := instance_generation_probe(user)
			p.selects += 1
			testing.expect(p.t, !p.in_commit && p.commits == 0 && mode == p.mode && stamp == p.stamp && stop == p.stop)
			if p.cut == .Stopped {appservice.signal_stop(stop)}
			return p.request, p.cut != .Select_Refused
		},
		managed_before_reserve = proc(user: rawptr, _: appmodel.Desktop_Generation_Request, _: ^appservice.Signal) -> bool {
			testing.expect(instance_generation_probe(user).t, false, "Source used the Catalog reservation cut")
			return false
		},
		managed_launch = proc(user: rawptr, admission: appmodel.Desktop_Admission, request: appmodel.Desktop_Generation_Request, stop: ^appservice.Signal) -> appmodel.Desktop_Outcome {
			p := instance_generation_probe(user)
			p.launches += 1
			testing.expect(p.t, p.in_commit && request == p.request && stop == p.stop && admission.ticket == p.ticket &&
				admission.key.stamp == p.stamp && admission.choice == p.review && admission.choice.mode == p.mode &&
				admission.catalog_config_fd == -1 && admission.catalog_store_fd == -1 && admission.default_root == {})
			return {state = .Refused if p.cut == .Launch_Refused else .Pending}
		},
		managed_abandon = proc(user: rawptr, request: appmodel.Desktop_Generation_Request) {
			p := instance_generation_probe(user)
			p.abandons += 1
			testing.expect(p.t, !p.in_commit && request == p.request)
		},
	}
	defer {
		desktop_review_clear(d, r.reader.allocator)
		runtime^ = saved
	}

	// The bound grant picker and the draft model make both agent controls
	// eligible without starting a provider or supplying a grant.
	state_of(r).desktop.ui.choose_grant = proc(user: rawptr, v: ^appshell.View, stamp: appmodel.Desktop_Stamp, a: mem.Allocator) -> ([]u8, bool) {
		return nil, false
	}
	ordinary, before_reserve := runtime.launch, runtime.managed_before_reserve
	wiring := [?]struct {managed, complete, ordinary, want: bool}{
		{true, false, true, false},
		{false, true, true, true},
		{false, true, false, false},
		{true, true, false, true},
	}
	for mode, i in wiring {
		runtime.managed = mode.managed
		runtime.managed_before_reserve = before_reserve if mode.complete else nil
		runtime.launch = ordinary if mode.ordinary else nil
		r.sh.dirty = true
		draw(t, r)
		for kind in ([?]u8{DESK_RUN, DESK_CONCURRENT, DESK_RELOAD, DESK_AGENT_RUN, DESK_AGENT_CONCURRENT}) {
			_, found := instance_generation_target(r, kind, d.published.generation)
			testing.expectf(t, found == mode.want, "Instances launch readiness case %d for target %d", i, kind)
		}
	}
	runtime.launch = ordinary

	key := desktop_key(&d.published, DESKTOP_PREVIEW_RUN, d.published.generation, d.published.binding.revision)
	{
		stop: appservice.Signal
		p.stop = &stop
		testing.expect_value(t, instance_generation_post(t, r, &p, key), appmodel.Desktop_State.Refused)
		testing.expect(t, p.previews == 1 && p.selects == 0 && d.preview_id == 0)
		p.stop = nil
	}
	cases := [?]struct {
		cut: Instance_Generation_Cut,
		want: appmodel.Desktop_State,
		counts: [4]int, // select, selection commit, managed launch, abandon
	}{
		{.Missing, .Refused, {0, 0, 0, 0}},
		{.Select_Refused, .Refused, {1, 0, 0, 1}},
		{.Bad_Request, .Refused, {1, 0, 0, 1}},
		{.Selection_Stale, .Stale, {1, 1, 0, 1}},
		{.Stopped, .Stale, {1, 0, 0, 1}},
		{.Launch_Refused, .Refused, {1, 1, 1, 1}},
		{.Settings, .Pending, {1, 1, 1, 1}},
		{.Concurrent, .Pending, {1, 1, 1, 1}},
		{.Reload, .Pending, {1, 1, 1, 1}},
	}
	for c, i in cases {
		stop: appservice.Signal
		p.stop = &stop
		defer p.stop = nil
		p.cut, p.request = c.cut, {session = {0 = 73}, serial = u64(i+1)}
		if c.cut == .Bad_Request {p.request.serial = 0}
		p.previews, p.selects, p.commits, p.launches, p.abandons = 0, 0, 0, 0, 0
		verb, kind := DESKTOP_PREVIEW_RUN, DESK_RUN
		p.mode = .Instance_Run
		if c.cut == .Concurrent {verb, kind, p.mode = DESKTOP_PREVIEW_CONCURRENT, DESK_CONCURRENT, .Instance_Concurrent}
		if c.cut == .Reload {
			verb, kind, p.mode = DESKTOP_PREVIEW_RELOAD, DESK_RELOAD, .Instance_Reload
		}
		key = desktop_key(&d.published, verb, d.published.generation, d.published.binding.revision)
		from_view := c.cut == .Settings || c.cut == .Concurrent || c.cut == .Reload
		if from_view {
			runtime.launch = nil
			r.sh.dirty = true
			draw(t, r)
			if !instance_generation_click(t, r, kind, d.published.generation) {return}
		}
		if !testing.expect_value(t, instance_generation_post(t, r, &p, key, from_view = from_view), appmodel.Desktop_State.Committed) {return}
		if !fed(t, r, .Published) {return}
		testing.expect_value(t, p.previews, 1)
		key = desktop_key(&d.published, DESKTOP_AUTHORIZE, d.published.preview_id, d.published.binding.revision)
		p.review = d.published.review.choice
		if from_view {
			draw(t, r)
			_, authorize := instance_generation_target(r, DESK_AUTHORIZE, key.target)
			_, dismiss := instance_generation_target(r, DESK_DISMISS, key.target)
			testing.expect(t, authorize && dismiss && p.launches == 0)
		}
		offer: jobs.Offer
		if c.cut == .Settings {
			seen := jobs.offer_snapshot(&registry, p.stamp)
			taken: bool
			offer, taken = jobs.offer_take(&registry, seen.serial, key)
			if !testing.expect(t, taken) {return}
		}
		if c.cut == .Missing {
			draw(t, r)
			runtime.managed_before_reserve = nil
			if !instance_generation_click(t, r, DESK_AUTHORIZE, key.target) {return}
			testing.expect_value(t, r.hub.queued, 0)
			r.sh.dirty = true
			draw(t, r)
			_, authorize := instance_generation_target(r, DESK_AUTHORIZE, key.target)
			_, dismiss := instance_generation_target(r, DESK_DISMISS, key.target)
			testing.expect(t, !authorize && dismiss)
		}
		authorize_from_view := c.cut == .Concurrent || c.cut == .Reload
		if authorize_from_view && !instance_generation_click(t, r, DESK_AUTHORIZE, key.target) {return}
		out := instance_generation_post(t, r, &p, key, offer = offer, from_view = authorize_from_view)
		runtime.managed_before_reserve = before_reserve
		testing.expect_value(t, out, c.want)
		testing.expect_value(t, [4]int{p.selects, p.commits, p.launches, p.abandons}, c.counts)
		testing.expect(t, d.preview_id == 0 && d.payload == nil && d.offer == 0 && jobs.offer_snapshot(&registry, p.stamp).serial == 0)
		testing.expect_value(t, instance_generation_post(t, r, &p, key, offer = offer), appmodel.Desktop_State.Stale)
		if !fed(t, r, .Published) {return}
	}
}
