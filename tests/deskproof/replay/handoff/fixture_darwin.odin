#+build darwin
package handoff

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import app "../../../../odin/appmodel"
import owner "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
import x "../../../../odin/instanceexecution"
import local "../../../../odin/instanceexecution/local"
import store "../../../../odin/instances"
import wh "../../../../odin/workerhost"

@(private)
IDENTITY :: "deskproof"

@(private)
SOURCES :: [2]string{
	`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic A"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
	`{"format":"noko-local-v1","id":"report","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"synthetic B"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`,
}

@(private)
Fixture :: struct {
	owner: ^owner.Desktop_Owner,
	table: jobs.Jobs,
	dir: i32,
	target: local.Target,
	root_buf, definition_buf: [posix.PATH_MAX]byte,
	plans: [2]x.Digests,
	definitions: [2]string,
	definition_b: [posix.PATH_MAX]byte,
	stamp: app.Desktop_Stamp,
	key: app.Desktop_Key,
	slot: int,
	slot_locks: [wh.DESKTOP_SLOTS]i32,
	phase: Phase,
	peer_tickets: u64,
	taken: jobs.Offer_View,
	offer_starts: int,
	binding: Binding,
	review: local.Review,
	approved: bool,
	status: Status,
}

#assert(wh.DESKTOP_SLOTS == 3)

@(private)
make_home :: proc(s: Site, path: ^[posix.PATH_MAX]byte) -> (string, bool) {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 || string(base)[0] != '/' {
		return "", fail(s, "TMPDIR", "absolute private scratch parent", "missing or relative")
	}
	resolved: [posix.PATH_MAX]byte
	if posix.realpath(base, raw_data(resolved[:])) == nil {
		return "", fail(s, "TMPDIR", "resolvable directory", string(base))
	}
	parent := string(cstring(raw_data(resolved[:])))
	suffix :: "/desk-handoff.XXXXXX"
	if len(parent) + len(suffix) >= len(path) {
		return "", fail(s, "home.length", "room for private suffix", parent)
	}
	n := copy(path[:], parent)
	n += copy(path[n:], suffix)
	if posix.mkdtemp(raw_data(path[:])) == nil {
		return "", fail(s, "home.mkdtemp", "private directory", posix.errno())
	}
	return string(path[:n]), true
}

@(private)
read_target :: proc(data: rawptr, v: ^store.Key_View) -> store.Change {
	b := (^app.Desktop_Instance)(data)
	if v.live {
		b.revision = v.row.revision
		b.birth = {v.row.binding.revision, v.row.binding.instance}
		b.digests = {v.selection.digests.revision, v.selection.digests.instance}
		b.selected, b.selection_revision = v.selection.present, v.selection.revision
	}
	return {}
}

@(private)
store_target :: proc(f: ^Fixture) -> store.Target {
	b := &f.target.binding
	return {f.target.root, app.desktop_string(&b.profile), .User}
}

@(private)
refresh_target :: proc(s: Site, f: ^Fixture) -> bool {
	b := &f.target.binding
	pin := store.Root_Pin{b.root.device, b.root.inode}
	b.revision = 0
	err := store.execution_transact(store_target(f), IDENTITY, false, &pin, b, read_target)
	if !same(s, "store.read", store.Error.None, err) {return false}
	b.root = {pin.device, pin.inode}
	return same(s, "store.row.revision", u64(1), b.revision)
}

@(private)
reload_operands :: proc(f: ^Fixture, index: int, out: ^[1]string) -> []string {
	out[0] = f.definitions[index]
	return out[:]
}

@(private)
select_plan :: proc(s: Site, f: ^Fixture, index: int) -> bool {
	digests := f.plans[index]
	b := &f.target.binding
	if b.selected && b.digests == (app.Desktop_Digests{digests.revision, digests.instance}) {return true}
	args: [40]string
	digits: [24]byte
	op: [1]string
	operands := reload_operands(f, index, &op)
	tail := local.command_tail(&f.target, .Instance_Reload, operands, &args, &digits)
	review: local.Review
	why := local.preview(f.target, .Instance_Reload, operands, tail, &review)
	if !same(s, "fixture.select.preview", "", why) ||
	   !same(s, "fixture.select.plan", digests, review.selected) {return false}
	alive :: proc(_: rawptr) -> bool {return true}
	why = local.reload_desktop(f.target, tail, operands[0], &review.choice, nil, alive)
	if !same(s, "fixture.select.commit", "", why) {return false}
	return refresh_target(s, f)
}

@(private)
init_store :: proc(s: Site, f: ^Fixture, home: string) -> bool {
	suffix :: "/.noko/nokoapp/instances"
	if len(home) + len(suffix) >= len(f.root_buf) || len(home) + len("/plan-a.json") >= len(f.definition_buf) {
		return fail(s, "store.path", "fixture paths within PATH_MAX", home)
	}
	root := fmt.bprintf(f.root_buf[:], "%s%s", home, suffix)
	f.definitions[0] = fmt.bprintf(f.definition_buf[:], "%s/plan-a.json", home)
	f.definitions[1] = fmt.bprintf(f.definition_b[:], "%s/plan-b.json", home)
	f.target = {home = home, root = root}
	f.target.binding.profile, _ = app.desktop_text(string(f.stamp.profile[:f.stamp.profile_n]))
	f.target.binding.identity, _ = app.desktop_text(IDENTITY)
	f.target.binding.scope = .User
	if err := os.make_directory(root, {.Read_User, .Write_User, .Execute_User}); err != nil {
		return fail(s, "store.mkdir", nil, err)
	}
	for source, i in SOURCES {
		if err := os.write_entire_file(f.definitions[i], source, {.Read_User, .Write_User}); err != nil {
			return fail(s, "store.write_plan", nil, err)
		}
		binding, err := store.admit_source(transmute([]byte)source, "report")
		if !same(s, "store.admit_source", store.Error.None, err) {return false}
		f.plans[i] = {binding.revision, binding.instance}
	}
	r := store.execute(store_target(f), {verb = .Create, identity = IDENTITY, workflow = "report",
		display_name = "Handoff replay", definition = f.definitions[0]})
	defer store.result_release(&r)
	return same(s, "store.create", store.Error.None, r.error) && refresh_target(s, f) && select_plan(s, f, 0)
}

@(private)
open_fixture :: proc(s: Site, f: ^Fixture, home: string, allocator: mem.Allocator) -> bool {
	f.slot = -1
	f.slot_locks = {-1, -1, -1}
	election: owner.Desktop_Election
	f.owner, election = owner.desktop_owner_open(home, allocator)
	if !same(s, "owner.election", owner.Desktop_Election.Elected, election) {return false}
	f.stamp = owner.desktop_owner_observe(f.owner)
	if !same(s, "owner.stamp.valid", true, owner.desktop_stamp_valid(f.stamp)) {return false}
	resources, ok := owner.desktop_owner_resources(f.owner)
	if !same(s, "owner.resources", true, ok) {return false}
	f.dir = resources.run_fd
	// The service has no public single-turn entry. Own the synchronous
	// enqueue fixture and its copied argv in a caller-owned arena.
	f.table = {ready = true, allocator = allocator, dir = -1, owner = -1,
		authority = {user = f.owner, observe = owner.desktop_owner_observe}}
	f.key = {stamp = f.stamp, section_generation = 1, target = 1, expected_revision = 1}
	for i in 0 ..< wh.DESKTOP_SLOTS {
		fd, made := wh.desktop_slot_open(f.dir, u8(i), true)
		f.slot_locks[i] = fd
		if !same(s, "slot.lock.created", true, made && fd >= 0) {return false}
		name: [40]byte
		pin, pinned := wh.desktop_file_at(f.dir, wh.desktop_slot_name(u8(i), "lock", &name), fd)
		if !same(s, "slot.lock.pinned", true, pinned && wh.desktop_lock(fd)) {return false}
		_, saved := wh.desktop_slot_write(f.dir, {}, {
			magic = wh.DESKTOP_MAGIC, version = wh.DESKTOP_VERSION, slot = u8(i), phase = .Idle, lifetime = pin,
		})
		if !same(s, "slot.idle.write", true, saved) {return false}
	}
	f.binding = PLAN_A
	return init_store(s, f, home)
}

@(private)
close_fixture :: proc(s: Site, f: ^Fixture, home: string) -> bool {
	ok := true
	for fd in f.slot_locks {
		if fd >= 0 {
			closed := posix.close(posix.FD(fd))
			ok = same(s, "slot.lock.close", posix.result.OK, closed) && ok
		}
	}
	if f.owner != nil {
		owner.desktop_owner_stop(f.owner)
		ok = same(s, "owner.close", true, owner.desktop_owner_close(f.owner)) && ok
	}
	return same(s, "home.remove", nil, os.remove_all(home)) && ok
}
