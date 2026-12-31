#+build darwin
package handoff

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import app "../../../../odin/appmodel"
import cat "../../../../odin/catalog"
import dl "../../../../odin/desktoplaunch"
import owner "../../../../odin/appservice"
import jobs "../../../../odin/desktopjobs"
import x "../../../../odin/instanceexecution"
import local "../../../../odin/instanceexecution/local"
import store "../../../../odin/instances"
import wh "../../../../odin/workerhost"
import rh "../../../../odin/runhost"
import reg "../../../../odin/workflowregister"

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
	start: Start,
	hub: ^app.Hub,
	runtime: app.Desktop_Runtime,
	ticket: u64,
	admission_key: app.Desktop_Key,
	idle_records: [wh.DESKTOP_SLOTS]wh.Desktop_Slot_Record,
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
	peer_tickets: u64,
	taken: jobs.Offer_View,
	offer_starts: int,
	binding: Binding,
	review: local.Review,
	catalog_root: cat.Verified_Root,
	catalog_owner: cat.Owner,
	catalog_owner_live: bool,
	approved: bool,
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
open_fixture :: proc(s: Site, f: ^Fixture, home: string, allocator: mem.Allocator, start := Start{}) -> bool {
	f.slot = -1
	f.start = start
	f.slot_locks = {-1, -1, -1}
	f.catalog_root = {store_fd = -1, config_fd = -1}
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
		authority = {user = f.owner, observe = owner.desktop_owner_observe},
		offer_serial = start.serial_before}
	f.runtime = {owner = f.owner, observe = owner.desktop_owner_observe}
	f.key = {stamp = f.stamp, section_generation = 1, target = 1, expected_revision = 1}
	for i in 0 ..< wh.DESKTOP_SLOTS {
		fd, made := wh.desktop_slot_open(f.dir, u8(i), true)
		f.slot_locks[i] = fd
		if !same(s, "slot.lock.created", true, made && fd >= 0) {return false}
		name: [40]byte
		pin, pinned := wh.desktop_file_at(f.dir, wh.desktop_slot_name(u8(i), "lock", &name), fd)
		if !same(s, "slot.lock.pinned", true, pinned && wh.desktop_lock(fd)) {return false}
		record, saved := wh.desktop_slot_write(f.dir, {}, {
			magic = wh.DESKTOP_MAGIC, version = wh.DESKTOP_VERSION, slot = u8(i), phase = .Idle, lifetime = pin,
		})
		if !same(s, "slot.idle.write", true, saved) {return false}
		f.idle_records[i] = record
	}
	f.binding = PLAN_A
	return init_store(s, f, home) && (!start.physical || open_hub(s, f, allocator))
}

@(private)
close_fixture :: proc(s: Site, f: ^Fixture, home: string) -> bool {
	ok := true
	if f.catalog_owner_live {
		closed, err := cat.close_checked(&f.catalog_owner)
		ok = same(s, "catalog.cleanup.state", cat.Close_State.Closed, closed) &&
			same(s, "catalog.cleanup.error", cat.Error.None, err)
		f.catalog_owner_live = closed == .Retained
	}
	if !f.catalog_owner_live {
		for fd in ([2]i32{f.catalog_root.store_fd, f.catalog_root.config_fd}) {
			if fd >= 0 {ok = same(s, "catalog.root.close", posix.result.OK, posix.close(posix.FD(fd))) && ok}
		}
	}
	if f.hub != nil {
		ok = same(s, "hub.close.queued", 0, app.hub_stop(f.hub)) && ok
		app.hub_destroy(f.hub)
		f.hub = nil
	}
	ok = release_setup_locks(s, f) && ok
	if f.owner != nil {
		owner.desktop_owner_stop(f.owner)
		ok = same(s, "owner.close", true, owner.desktop_owner_close(f.owner)) && ok
	}
	if f.catalog_owner_live {return false}
	return same(s, "home.remove", nil, os.remove_all(home)) && ok
}

@(private)
release_setup_locks :: proc(s: Site, f: ^Fixture) -> bool {
	ok := true
	for &fd in f.slot_locks {
		if fd >= 0 {
			closed := posix.close(posix.FD(fd))
			fd = -1
			ok = same(s, "slot.lock.close", posix.result.OK, closed) && ok
		}
	}
	return ok
}

@(private)
open_hub :: proc(s: Site, f: ^Fixture, allocator: mem.Allocator) -> bool {
	// Only synchronous public post/take/finish calls use this Source. There
	// is no feed thread, external provider, or desktop activation.
	source := app.Source{
		id = IDENTITY, visible_ms = app.MIN_PERIOD_MS, hidden_ms = app.MIN_PERIOD_MS,
		open = proc(_: app.Env, _: mem.Allocator) -> (rawptr, bool) {return nil, false},
		read = proc(_: rawptr, _: bool, _: ^owner.Signal, _: ^app.Draft, _: ^app.Problem) -> app.Read_Status {return {}},
		close = proc(_: rawptr) {},
		desktop_act = proc(_: rawptr, action: app.Action, _: ^owner.Signal) -> app.Desktop_Outcome {
			return {key = action.desktop, state = .Refused}
		},
	}
	created: bool
	f.hub, created = app.hub_create({desktop = &f.runtime}, {source}, allocator)
	if !same(s, "hub.create", true, created) {return false}
	for i in 0 ..< f.start.hub_before {
		ticket := post_ticket(s, f, f.key) or_return
		if !same(s, "hub.preimage.ticket", i + 1, ticket) {return false}
	}
	return true
}

@(private)
post_ticket :: proc(s: Site, f: ^Fixture, key: app.Desktop_Key) -> (u64, bool) {
	ticket, posted := app.hub_post_desktop(f.hub, 0, key)
	if !same(s, "hub.post", true, posted) {return 0, false}
	action, begun := app.hub_begin_action(f.hub)
	if !same(s, "hub.begin", true, begun) {return 0, false}
	// This witness only uses the production allocator. Finish the observation
	// without running Source effects or invoking the offer callback.
	app.hub_finish_action(f.hub, action, app.CODE_STOPPED)
	if !same(s, "hub.action.ticket", ticket, action.ticket) ||
	   !same(s, "hub.action.key", key, action.desktop) {return 0, false}
	return ticket, true
}

@(private)
open_catalog_dir :: proc(s: Site, home, name: string, fd: ^i32) -> (wh.Desktop_File, bool) {
	buf: [posix.PATH_MAX]byte
	if len(home) + 1 + len(name) >= len(buf) {return {}, fail(s, "catalog.path", "private path within PATH_MAX", name)}
	path := fmt.bprintf(buf[:], "%s/%s", home, name)
	err := os.make_directory(path, {.Read_User, .Write_User, .Execute_User})
	if !same(s, "catalog.mkdir", os.Error(nil), err) {return {}, false}
	fd^ = wh.open_root(path)
	pin, pinned := wh.desktop_dir_pin(fd^)
	return pin, same(s, "catalog.pin", true, pinned)
}

@(private)
review_catalog :: proc(s: Site, f: ^Fixture, input: Binding) -> (result: Result, success: bool) {
	config := open_catalog_dir(s, f.target.home, "catalog-config", &f.catalog_root.config_fd) or_return
	store_pin := open_catalog_dir(s, f.target.home, "catalog-store", &f.catalog_root.store_fd) or_return
	f.catalog_root.config_device, f.catalog_root.config_inode = config.device, config.inode
	f.catalog_root.device, f.catalog_root.inode = store_pin.device, store_pin.inode
	why: cat.Error
	f.catalog_owner, why = cat.open(f.catalog_root, .Init, context.allocator)
	if !same(s, "catalog.open", cat.Error.None, why) {return {}, false}
	f.catalog_owner_live = true
	f.catalog_root.authority = f.catalog_owner.root.authority
	caller := cat.Caller{principal = rh.NATIVE_CATALOG_OWNER, author = true, read = true, source = true}
	item := [1]cat.Change_Item{{id = "report", bytes = transmute([]byte)SOURCES[0]}}
	receipt, imported := cat.apply(&f.catalog_owner, caller, {0 = 1}, {
		intent = .Import, items = item[:], reason = "Offline handoff replay",
	}, context.allocator)
	if !same(s, "catalog.apply", cat.Error.None, imported) {return {}, false}
	defer cat.release_receipt(&receipt)
	key := cat.Snapshot{f.catalog_root.authority, "report", 1}
	digests := f.plans[0]
	detail, read_detail := cat.detail(&f.catalog_owner, caller, key.id, key, false, context.allocator)
	if !same(s, "catalog.detail", cat.Error.None, read_detail) {return {}, false}
	defer cat.release_detail(&detail)
	if !same(s, "catalog.active_head", true, detail.current && detail.active) ||
	   !same(s, "catalog.head.digests", digests, x.Digests{detail.revision, detail.instance}) {return {}, false}
	selected, read := cat.select_durable(&f.catalog_owner, caller, key,
		cat.Digest_Pair{digests.revision, digests.instance}, {}, context.allocator)
	if !same(s, "catalog.select", cat.Error.None, read) {return {}, false}
	checked := same(s, "catalog.source", SOURCES[0], string(selected.bytes)) &&
		same(s, "catalog.selection.key", key, cat.durable_key(&selected)) &&
		same(s, "catalog.selection.live", cat.Error.None, cat.durable_check(&selected))
	choice: app.Desktop_Choice
	if checked {choice, checked = catalog_choice(s, f, &selected)}
	closed, released := cat.durable_release_checked(&selected)
	f.catalog_owner_live = closed == .Retained
	if !same(s, "catalog.release.state", cat.Close_State.Closed, closed) ||
	   !same(s, "catalog.release.error", cat.Error.None, released) || !checked {return {}, false}
	f.review.choice = choice
	f.binding = PLAN_A
	f.binding.stamp = f.stamp.selection_generation
	f.binding.consent = input.consent
	f.approved = input.consent
	return .Affirmative if f.approved else .Refused, true
}

@(private)
catalog_choice :: proc(s: Site, f: ^Fixture, selected: ^cat.Durable_Selection) -> (app.Desktop_Choice, bool) {
	key := cat.durable_key(selected)
	hex: [32]byte
	buf: [128]byte
	token := fmt.bprintf(buf[:], "%s/%s/%d", reg.hex_text(hex[:], key.authority[:]), key.id, key.sequence)
	req, parsed := rh.parse_request("run", {"--store", "/preview", "--run-id", "1", rh.CATALOG_OPTION, token})
	if !same(s, "catalog.parse", rh.Parse_Kind.Ok, parsed) ||
	   !same(s, "catalog.request", rh.Catalog_Coord{key.authority, key.id, key.sequence}, req.snapshot) {return {}, false}
	req.root, req.run_id = "", 0
	preflight, valid := rh.catalog_launch_preflight(req, {
		req.snapshot, selected.bytes, selected.revision, selected.instance,
	}, context.allocator)
	grant, granted := dl.catalog_grant(f.target.home, f.stamp, req, context.allocator)
	preview := rh.desktop_catalog_preview(req, &preflight)
	id, bounded := app.desktop_text(key.id)
	if !same(s, "catalog.preview.valid", true, valid && granted && bounded && preview != {}) ||
	   !same(s, "catalog.preview.access.count", 0, preflight.count) {return {}, false}
	root := f.catalog_root
	return {
		mode = .Catalog_Run, grant = grant.digest, preview = preview, catalog = {
			root = {root.device, root.inode}, config = {root.config_device, root.config_inode},
			authority = key.authority, id = id, sequence = key.sequence,
			digests = {preflight.revision, preflight.instance},
		},
	}, true
}
