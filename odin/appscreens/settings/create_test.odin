#+test
#+build darwin
package settings_screen

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import lc "../../localconfig"
import screenfence "../fence"
import screenprofiles "../profiles"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
create_request :: proc(stamp: u64, name: string, ticket := u64(1)) -> appmodel.Action {
	a := appmodel.Action{ticket = ticket, verb = VERB_CREATE, key = screenfence.key_make(stamp, 0)}
	a.value_n = u8(copy(a.value[:], name))
	return a
}

@(private)
Create_Test :: struct {
	fake: Fake,
	calls: int,
	request: lc.Profile_Name,
	answer: Code,
}

@(private)
test_create :: proc(user: rawptr, home: string, bootstrap: bool, input: lc.Catalog_Input, a: mem.Allocator) -> Create_Result {
	f := (^Create_Test)(user)
	f.calls += 1
	f.request = name_of(input.name)
	if bootstrap != (f.fake.state == .Absent) || input.op != .Create {return {code = .Failed}}
	if f.answer != .Done {return {code = f.answer}}
	f.fake.state = .Ready
	f.fake.revision = input.expected_revision + 1
	f.fake.active = "default"
	f.fake.generation = 9
	_, err := append(&f.fake.names, "work")
	if err != nil {return {code = .Failed}}
	return {code = .Done, revision = f.fake.revision, generation = 9}
}

@(private)
create_reader_cases :: proc(t: ^testing.T) {
	f, made := fake_make({"default"})
	if !testing.expect(t, made) {return}
	f.state = .Absent
	probe := Create_Test{fake = f}
	// The effect may grow the names buffer; the probe owns it from here.
	f = {}
	defer fake_done(&probe.fake)
	store := store_of(&probe.fake)
	store.user, store.create = &probe, test_create
	r, opened := reader_open(store, "/private-test", context.allocator)
	if !testing.expect(t, opened) {return}
	defer reader_close(r)
	testing.expect_value(t, reader_act(r, create_request(1, "work")), u8(Code.Stale))
	initial := read(r)
	if !testing.expect(t, initial.data != nil) {return}
	stamp := initial.data.stamp
	for name in ([?]string{"", "9work", "_work", "a\x00", "aé", "default"}) {
		testing.expect_value(t, reader_act(r, create_request(stamp, name)), u8(Code.Refused))
	}
	testing.expect(t, !lc.valid_name("abcdefghijklmnopqrstuvwxyz0123456"))
	forged := create_request(stamp, "abcdefghijklmnopqrstuvwxyz012345")
	forged.value_n += 1
	testing.expect_value(t, reader_act(r, forged), u8(Code.Refused))
	forged.value_n -= 1
	forged.key |= 1
	testing.expect_value(t, reader_act(r, forged), u8(Code.Stale))
	request := create_request(stamp, "work")
	r.last.count = lc.CATALOG_MAX_PROFILES
	testing.expect_value(t, reader_act(r, request), u8(Code.Refused))
	r.last.count = 1
	r.last.catalog_revision = lc.CATALOG_MAX_REVISION
	testing.expect_value(t, reader_act(r, request), u8(Code.Refused))
	r.last.catalog_revision = 0
	probe.fake.state = .Busy
	testing.expect_value(t, reader_act(r, request), u8(Code.Busy))
	testing.expect_value(t, probe.calls, 0)

	probe.fake.state = .Absent
	probe.answer = .Refused
	maximal := create_request(stamp, "abcdefghijklmnopqrstuvwxyz012345")
	testing.expect_value(t, reader_act(r, maximal), u8(Code.Refused))
	testing.expect_value(t, lc.name_string(&probe.request), "abcdefghijklmnopqrstuvwxyz012345")
	probe.answer = .Done
	testing.expect_value(t, reader_act(r, request), u8(Code.Done))
	testing.expect_value(t, probe.calls, 2)
	testing.expect_value(t, reader_act(r, create_request(stamp, "other", 2)), u8(Code.Busy))
	probe.fake.state = .Busy
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	probe.fake.state = .Ready
	probe.fake.diagnose_raced = true
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	probe.fake.diagnose_raced = false
	testing.expect_value(t, read_broken(r), appmodel.Read_Status.Failed)
	testing.expect_value(t, r.pending_create.ticket, u64(1))
	created := read(r)
	if !testing.expect(t, created.data != nil) {return}
	testing.expect_value(t, created.data.creation, Create_Readback{ticket = 1, match = true})
	testing.expect_value(t, reader_act(r, request), u8(Code.Stale))
	probe.fake.state = .Busy
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	probe.fake.state = .Ready
	probe.fake.revision += 2 // same selection after two catalog switches
	moved := read(r)
	if !testing.expect(t, moved.data != nil) {return}
	testing.expect_value(t, moved.data.creation, Create_Readback{ticket = 1})
	testing.expect_value(t, probe.calls, 2)
	r.stamp = screenfence.MAX_STAMP
	probe.fake.generation += 1
	if exhausted := read(r); exhausted.data != nil {testing.expect_value(t, exhausted.data.stamp, u64(0))}
	testing.expect_value(t, reader_act(r, create_request(screenfence.MAX_STAMP, "other")), u8(Code.Stale))
}

@(private)
create_transport_cases :: proc(t: ^testing.T) {
	h, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, context.allocator)
	if !testing.expect(t, made) {return}
	defer appmodel.hub_destroy(h)
	model := appmodel.Model{hub = h}
	bytes: [lc.MAX_NAME]u8
	copy(bytes[:], "abcdefghijklmnopqrstuvwxyz012345")
	testing.expect(t, !post_value_ok(h, -1, bytes[:]))
	testing.expect(t, !post_value_ok(h, 1, bytes[:]))
	testing.expect(t, !post_value_ok(h, 0, nil))
	too_long: [lc.MAX_NAME + 1]u8
	testing.expect(t, !post_value_ok(h, 0, too_long[:]))
	for cycle in 0 ..< 3 {
		for i in 0 ..< appmodel.MAX_ACTIONS {
			if i % 2 == 0 {
				testing.expect(t, post_value_ok(h, 0, bytes[:]))
			} else {
				_, ok := appmodel.hub_post(h, 0, VERB_COLOR, 1)
				testing.expect(t, ok)
			}
		}
		bytes[0] = 'z' // the queued value must already be independent of the editor
		testing.expect(t, !post_value_ok(h, 0, bytes[:]))
		for i in 0 ..< appmodel.MAX_ACTIONS {
			a, queued := appmodel.hub_begin_action(h)
			if !testing.expect(t, queued) {return}
			testing.expect_value(t, a.ticket, u64(cycle * appmodel.MAX_ACTIONS + i + 1))
			if i % 2 == 0 {
				testing.expect_value(t, a.value_n, u8(lc.MAX_NAME))
				testing.expect_value(t, string(a.value[:]), "abcdefghijklmnopqrstuvwxyz012345")
			} else {
				testing.expect_value(t, a.value_n, u8(0))
			}
			testing.expect(t, !post_value_ok(h, 0, bytes[:])) // running and undelivered count
			appmodel.hub_finish_action(h, a, u8(Code.Done))
		}
		testing.expect(t, !post_value_ok(h, 0, bytes[:]))
		for _ in 0 ..< appmodel.MAX_ACTIONS {
			_, ok := appmodel.model_outcome(&model)
			testing.expect(t, ok)
		}
		bytes[0] = 'a'
	}
	h.next_ticket = max(u64)
	testing.expect(t, !post_value_ok(h, 0, bytes[:]))
	h.next_ticket = 0
	_ = appmodel.hub_stop(h)
	testing.expect(t, !post_value_ok(h, 0, bytes[:]))
}

@(private)
post_value_ok :: proc(h: ^appmodel.Hub, section: int, value: []u8) -> bool {
	_, ok := appmodel.hub_post_value(h, section, VERB_CREATE, 1, value)
	return ok
}

@(private)
create_view_cases :: proc(t: ^testing.T) {
	f, made := fake_make({"default"})
	if !testing.expect(t, made) {return}
	probe := Create_Test{fake = f}
	f = {}
	defer fake_done(&probe.fake)
	probe.fake.state = .Absent
	r: Rig
	if !testing.expect(t, rig_open(&r, &probe.fake)) {return}
	defer rig_close(&r)
	r.reader.store.create = test_create
	feed(t, &r)
	draw(t, &r)
	press(&r, 345, 256) // New, beside the Profiles title
	draw(t, &r)
	if !testing.expect_value(t, state_of(&r).creation.editor, u64(1)) {return}

	view := appshell.View{shell = r.sh, section = 0, theme = &r.sh.theme}
	s := state_of(&r)
	editor := screenfence.key_make(s.creation.editor, 0)
	for _ in 0 ..< lc.MAX_NAME {
		testing.expect(t, clicked(s, &view, {KIND_BYTE, editor}))
	}
	testing.expect(t, clicked(s, &view, {KIND_BYTE, editor}))
	testing.expect(t, !clicked(s, &view, {KIND_REVIEW, editor}))
	testing.expect(t, s.creation.overflow)
	testing.expect(t, clicked(s, &view, {KIND_CANCEL_DRAFT, editor}))
	r.sh.dirty = true

	draw(t, &r)
	press(&r, 345, 256)
	draw(t, &r)
	editor = screenfence.key_make(s.creation.editor, 0)
	s.creation.draft = name_of("work")
	testing.expect(t, clicked(s, &view, {KIND_REVIEW, editor}))
	first := s.confirm.run
	testing.expect(t, !confirm_create(s, &view, first))
	r.sh.dirty = true
	draw(t, &r, 560)
	testing.expect(t, !confirm_create(s, &view, first))
	testing.expect_value(t, r.hub.queued, 0)
	_ = screen_event(s, &view, {kind = .Key, key = window.KEY_ESCAPE})
	r.sh.dirty = true

	draw(t, &r)
	press(&r, 345, 256)
	draw(t, &r)
	editor = screenfence.key_make(s.creation.editor, 0)
	s.creation.draft = name_of("work")
	testing.expect(t, clicked(s, &view, {KIND_REVIEW, editor}))
	r.sh.dirty = true
	draw(t, &r)
	testing.expect(t, !confirm_create(s, &view, first))
	testing.expect(t, !screen_event(s, &view, {kind = .Key, key = window.KEY_RETURN, repeat = true}))
	testing.expect(t, confirm_create(s, &view, s.confirm.run))
	ticket := s.creation.ticket
	testing.expect(t, ticket != 0)
	testing.expect(t, !confirm_create(s, &view, s.confirm.run))
	testing.expect(t, !screen_event(s, &view, {kind = .Outcome, outcome = {ticket = ticket, key = 1}}))
	testing.expect(t, !s.creation.answered)
	testing.expect_value(t, run_queued(t, &r), Code.Done)
	turn_result_only(&r)
	testing.expect_value(t, s.creation.ticket, ticket)
	feed(t, &r, true)
	testing.expect_value(t, s.creation.ticket, ticket)
	feed(t, &r)
	testing.expect_value(t, s.creation.ticket, u64(0))
	draw(t, &r)
	testing.expect(t, drawn(&r, "Created profile work."))
}

@(private)
native_create_case :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	for folder in ([?]string{".noko", ".noko/nokoapp", ".noko/nokoapp/profiles"}) {
		if !make_dir(t, fmt.tprintf("%s/%s", home, folder)) {return}
	}
	releases: Releases
	release := screenprofiles.Release{user = &releases, close = release_counted}
	store := native_store()
	store.user = &release
	for limit in 0 ..= 2 {
		memory := Limited{backing = context.allocator, left = limit}
		r, opened := reader_open(store, home, limited(&memory))
		if limit == 0 {
			testing.expect(t, !opened && r == nil && memory.failed)
			continue
		}
		if !testing.expect(t, opened) {return}
		defer reader_close(r)
		got := read(r)
		if !testing.expect(t, got.data != nil && got.data.profiles.state == .Absent) {return}
		action := create_request(got.data.stamp, "work")
		testing.expect_value(t, reader_act(r, action), u8(Code.Failed if limit == 1 else Code.Done))
		if limit == 1 {
			screenprofiles.observe(home, &r.observed)
			testing.expect_value(t, r.observed.state, screenprofiles.State.Absent)
		} else {
			state := read(r)
			if !testing.expect(t, state.data != nil) {return}
			testing.expect_value(t, state.data.profiles.count, 2)
			testing.expect(t, state.data.creation.match)
		}
	}
}

// The competing reader keeps its publication while the real catalog writer
// holds the lock at the prepare boundary. No scheduling or timeout is needed.
@(private)
Create_Competitor :: struct {
	reader: ^Reader,
	action: appmodel.Action,
	code:   u8,
	calls:  int,
}

@(private)
compete_create :: proc(ctx: rawptr, catalog: ^lc.Catalog) -> bool {
	c := (^Create_Competitor)(ctx)
	c.calls += 1
	c.code = reader_act(c.reader, c.action)
	return true
}

@(private)
native_create_race :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	r, opened := reader_open(native_store(), home, context.allocator)
	if !testing.expect(t, opened) {return}
	defer reader_close(r)
	first := read(r)
	if !testing.expect(t, first.data != nil && first.data.profiles.state == .Absent) {return}
	if !testing.expect_value(t, reader_act(r, create_request(first.data.stamp, "work")), u8(Code.Done)) {return}

	buf: [1024]u8
	root, located := screenprofiles.root(home, buf[:])
	if !testing.expect(t, located) {return}
	result, err := new(lc.Catalog, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer free(result, context.allocator)
	for collision in ([?][2]string{{"same", "same"}, {"first", "second"}}) {
		seen := read(r)
		if !testing.expect(t, seen.data != nil) {return}
		revision := seen.data.profiles.catalog_revision
		c := Create_Competitor{reader = r, action = create_request(seen.data.stamp, collision[1], 2)}
		input := lc.Catalog_Input{.Create, revision, "default", collision[0]}
		testing.expect_value(t, lc.catalog_change(root, input, result, compete_create, &c), lc.Catalog_Reason.None)
		testing.expect_value(t, c.calls, 1)
		testing.expect_value(t, c.code, u8(Code.Busy))
		testing.expect_value(t, reader_act(r, c.action), u8(Code.Stale))
		testing.expect_value(t, result.revision, revision + 1)
		testing.expect_value(t, lc.name_string(&result.active), "default")
	}

	// Switch away and back without refreshing the Settings reader.
	seen := read(r)
	if !testing.expect(t, seen.data != nil) {return}
	old := create_request(seen.data.stamp, "stale", 3)
	for target in ([?]string{"work", "default"}) {
		input := lc.Catalog_Input{.Switch, result.revision, lc.name_string(&result.active), target}
		testing.expect_value(t, lc.catalog_change(root, input, result), lc.Catalog_Reason.None)
	}
	testing.expect_value(t, reader_act(r, old), u8(Code.Stale))

	// Remove and recreate a profile with the same spelling; the new store has
	// the same initial settings revision. Generation identity still changes.
	index, found := lc.catalog_find(result, "work")
	if !testing.expect(t, found) {return}
	before := result.members[index].generation
	if !testing.expect(t, read(r).data != nil) {return}
	old = create_request(r.stamp, "stale", 4)
	for op in ([?]lc.Catalog_Op{.Remove, .Create}) {
		testing.expect_value(t, lc.catalog_change(root, {op, result.revision, "default", "work"}, result), lc.Catalog_Reason.None)
	}
	index, found = lc.catalog_find(result, "work")
	testing.expect(t, found && before != result.members[index].generation)
	testing.expect_value(t, reader_act(r, old), u8(Code.Stale))

	// Adopt the Ready root using its existing owner. The owner's projection
	// shares its counter and inherits the active profile's appearance on Create.
	txn: lc.Owner_Txn
	if !testing.expect_value(t, lc.owner_begin(root, &txn), lc.Owner_Outcome.Admit) {return}
	adopted := lc.owner_create(&txn, "adopt")
	committed := lc.owner_commit(&txn)
	lc.owner_end(&txn)
	if !testing.expect(t, adopted == .Admit && committed == .Admit && lc.root_adopted(root)) {return}
	after := read(r)
	if !testing.expect(t, after.data != nil && after.data.profiles.state == .Ready) {return}
	testing.expect_value(t, reader_act(r, create_request(after.data.stamp, "shared", 5)), u8(Code.Done))
	final := read(r)
	if !testing.expect(t, final.data != nil) {return}
	testing.expect_value(t, final.data.profiles.catalog_revision, after.data.profiles.catalog_revision + 1)
	testing.expect(t, final.data.creation.match)
}

@(private)
native_create_close_refused :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	for folder in ([?]string{".noko", ".noko/nokoapp", ".noko/nokoapp/profiles"}) {
		if !make_dir(t, fmt.tprintf("%s/%s", home, folder)) {return}
	}
	releases: Releases
	release := screenprofiles.Release{user = &releases, close = release_counted}
	store := native_store()
	store.user = &release
	r, opened := reader_open(store, home, context.allocator)
	if !testing.expect(t, opened) {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect(t, got.data != nil && got.data.profiles.state == .Absent) {return}
	releases = {refuse = 2} // entry reobservation closes first, explicit open second
	testing.expect_value(t, reader_act(r, create_request(got.data.stamp, "work")), u8(Code.Failed))
	testing.expect_value(t, releases.count, 2)
	screenprofiles.observe(home, &r.observed)
	testing.expect_value(t, r.observed.state, screenprofiles.State.Absent)
}

@(private)
native_create_invalid_roots :: proc(user: rawptr, home: string) {
	t := (^testing.T)(user)
	store := native_store()
	scratch, err := new(screenprofiles.Observed, context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer free(scratch, context.allocator)
	testing.expect_value(t, screenprofiles.bootstrap("", scratch), lc.Reason.Unsafe)

	// An untrusted component must not be repaired or replaced on Create.
	noko := fmt.tprintf("%s/.noko", home)
	if !make_dir(t, noko) {return}
	if !testing.expect(t, posix.chmod(cpath(noko), transmute(posix.mode_t)u16(0o777)) == .OK) {return}
	testing.expect_value(t, screenprofiles.bootstrap(home, scratch), lc.Reason.Unsafe)
	st: posix.stat_t
	if !testing.expect(t, posix.lstat(cpath(noko), &st) == .OK) {return}
	testing.expect_value(t, (transmute(posix._mode_t)st.st_mode) & 0o777, posix._mode_t(0o777))
	if !testing.expect(t, posix.chmod(cpath(noko), transmute(posix.mode_t)u16(0o700)) == .OK) {return}
	for folder in ([?]string{".noko/nokoapp", ".noko/nokoapp/profiles"}) {
		if !make_dir(t, fmt.tprintf("%s/%s", home, folder)) {return}
	}
	index := cpath(fmt.tprintf("%s/.noko/nokoapp/profiles/%s", home, lc.CATALOG_NAME))
	fd := posix.open(index, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return}
	// A zero-byte index is invalid.
	if !testing.expect(t, posix.close(fd) == .OK) {return}
	r, opened := reader_open(store, home, context.allocator)
	if !testing.expect(t, opened) {return}
	defer reader_close(r)
	got := read(r)
	if !testing.expect(t, got.data != nil && got.data.profiles.state == .Refused) {return}
	testing.expect_value(t, reader_act(r, create_request(got.data.stamp, "work")), u8(Code.Refused))
	testing.expect_value(t, screenprofiles.bootstrap(home, scratch), lc.Reason.Unsafe)
	if !testing.expect(t, posix.lstat(index, &st) == .OK) {return}
	testing.expect(t, st.st_size == 0)
}
