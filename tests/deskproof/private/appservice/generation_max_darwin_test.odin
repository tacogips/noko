#+build darwin
package appservice

import "core:fmt"
import "core:os"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:time"
import approot "../approot"
import lc "../localconfig"

@(private = "file")
WITNESS :: "tests/deskproof/private/appservice/generation_max_darwin_test.odin"

@(private = "file")
observe_field :: proc(t: ^testing.T, scenario: string, step: int, field: string, actual, expected: $T) -> bool {
	return testing.expectf(t, actual == expected, "%s/%s step=%d field=%s expected=%v actual=%v",
		WITNESS, scenario, step, field, expected, actual)
}

@(private = "file")
mailbox :: proc(o: ^Desktop_Owner) -> (pending, accepted: Rendezvous) {
	sync.mutex_lock(&o.state)
	defer sync.mutex_unlock(&o.state)
	return o.pending, o.accepted
}

@(private = "file")
count_delivery :: proc(user: rawptr) -> bool {
	(^int)(user)^ += 1
	return true
}

@(private = "file")
generation_case :: proc(t: ^testing.T, scenario: string, accept_request: bool) {
	base := posix.getenv("TMPDIR")
	resolved, path: [posix.PATH_MAX]u8
	if !observe_field(t, scenario, 0, "TMPDIR.present", base != nil, true) {return}
	if !observe_field(t, scenario, 0, "TMPDIR.resolved", posix.realpath(base, raw_data(resolved[:])) != nil, true) {return}
	template := fmt.bprintf(path[:len(path)-1], "%s/deskproof-owner.XXXXXX", string(cstring(raw_data(resolved[:]))))
	if !observe_field(t, scenario, 0, "home.template_fits", len(template) < len(path)-1, true) {return}
	if !observe_field(t, scenario, 0, "home.created", posix.mkdtemp(raw_data(path[:])) != nil, true) {return}
	home := string(cstring(raw_data(path[:])))
	defer observe_field(t, scenario, 9, "home.remove", os.remove_all(home), nil)

	profile_fd, profile_status := approot.open(home, .Profiles, true)
	if !observe_field(t, scenario, 0, "profiles.open", profile_status, approot.Status.Ready) {return}
	profile_stat: posix.stat_t
	stat := posix.fstat(posix.FD(profile_fd), &profile_stat)
	closed := posix.close(posix.FD(profile_fd))
	if !observe_field(t, scenario, 0, "profiles.stat", stat, posix.result.OK) ||
	   !observe_field(t, scenario, 0, "profiles.close", closed, posix.result.OK) {return}
	profile_pin := Desktop_Pin{u64(profile_stat.st_dev), u64(profile_stat.st_ino)}
	profile_path: [approot.MAX_PATH]u8
	profiles, located := approot.locate(home, .Profiles, profile_path[:])
	if !observe_field(t, scenario, 0, "profiles.located", located, true) {return}
	locator, located_default := lc.resolve(profiles, "default")
	if !observe_field(t, scenario, 0, "catalog.default_locator", located_default, lc.Reason.None) {return}
	_, initialized := lc.init(&locator)
	if !observe_field(t, scenario, 0, "catalog.init_default", initialized, lc.Reason.None) {return}
	catalog: lc.Catalog
	created := lc.catalog_change(profiles, {op = .Create, expected_revision = 0, expected_profile = "default", name = "other"}, &catalog)
	if !observe_field(t, scenario, 0, "catalog.create", created, lc.Catalog_Reason.None) {return}

	owner, election := desktop_owner_open(home, context.allocator)
	defer if owner != nil {
		observe_field(t, scenario, 9, "owner.close", desktop_owner_close(owner), true)
	}
	if !observe_field(t, scenario, 1, "election", election, Desktop_Election.Elected) ||
	   !observe_field(t, scenario, 1, "owner.present", owner != nil, true) {return}
	// Scope the selection lock inside the owner's lifetime so close runs unlocked.
	{
		sync.mutex_lock(&owner.selection)
		defer sync.mutex_unlock(&owner.selection)

		initial := desktop_owner_observe(owner)
		default_profile: [32]u8
		copy(default_profile[:], "default")
		expected := Desktop_Stamp{owner = owner.owner_id, root = owner.pin, profile = default_profile,
			profile_n = 7, catalog_revision = 1, selection_generation = 1}
		observe_field(t, scenario, 1, "stamp", initial, expected)
		observe_field(t, scenario, 1, "generation", owner.generation, u64(1))
		observe_field(t, scenario, 1, "profiles.pin", owner.profiles, profile_pin)
		observe_field(t, scenario, 1, "profiles.materialized", owner.materialized, true)
		observe_field(t, scenario, 1, "ready.memory", owner.ready, Rendezvous{})
		pending, accepted := mailbox(owner)
		observe_field(t, scenario, 1, "pending", pending, Rendezvous{})
		observe_field(t, scenario, 1, "accepted", accepted, Rendezvous{})
		_, ready_state := read_rendezvous(owner.dir, READY_FILE, 1)
		observe_field(t, scenario, 1, "ready.file", ready_state, File_State.Missing)
		_, reply_state := read_rendezvous(owner.dir, REPLY_FILE, 3)
		observe_field(t, scenario, 1, "reply.file", reply_state, File_State.Missing)

		desktop_owner_attached(owner, true)
		owner.generation = max(u64)
		// The injected boundary changes only the generation in the live stamp.
		boundary := initial
		boundary.selection_generation = max(u64)
		set_stamp(owner, boundary)
		observe_field(t, scenario, 2, "update.unchanged", update_selection(owner), true)
		expected.selection_generation = max(u64)
		observe_field(t, scenario, 2, "stamp", desktop_owner_observe(owner), expected)
		observe_field(t, scenario, 2, "generation", owner.generation, max(u64))
		if !observe_field(t, scenario, 3, "poll.publish", poll_owner(owner), true) {return}
		ready, status := read_rendezvous(owner.dir, READY_FILE, 1)
		if !observe_field(t, scenario, 3, "ready.file", status, File_State.Private) {return}
		observe_field(t, scenario, 3, "ready.memory", owner.ready, ready)
		observe_field(t, scenario, 3, "ready.stamp", ready.stamp, expected)
		observe_field(t, scenario, 3, "ready.lock", ready.lock, owner.lock_pin)
		observe_field(t, scenario, 3, "ready.incarnation", ready.incarnation, owner.incarnation)
		observe_field(t, scenario, 3, "ready.challenge.present", ready.challenge != {}, true)
		observe_field(t, scenario, 3, "ready.profiles", ready.profiles, profile_pin)
		observe_field(t, scenario, 3, "ready.materialized", ready.materialized, true)
		observe_field(t, scenario, 3, "ready.nonce", ready.nonce, [32]u8{})
		observe_field(t, scenario, 3, "ready.expiry", ready.expiry, i64(0))

		// Construct the client request from the ready record read from disk.
		request := ready
		request.nonce[0] = 1
		request.expiry = time.tick_add(time.tick_now(), OPEN_LIMIT)._nsec
		if !observe_field(t, scenario, 4, "request.publish", publish_rendezvous(owner.dir, OPEN_FILE, 2, request), true) ||
		   !observe_field(t, scenario, 4, "poll.consume", poll_owner(owner), true) {return}
		pending, accepted = mailbox(owner)
		if !observe_field(t, scenario, 4, "pending", pending, request) {return}
		observe_field(t, scenario, 4, "accepted", accepted, Rendezvous{})
		rotated, rotated_state := read_rendezvous(owner.dir, READY_FILE, 1)
		observe_field(t, scenario, 4, "ready.file", rotated_state, File_State.Private)
		observe_field(t, scenario, 4, "ready.challenge.rotated", rotated.challenge != {} && rotated.challenge != ready.challenge, true)
		rotated.challenge = ready.challenge
		observe_field(t, scenario, 4, "ready.other_fields", rotated, ready)

		deliveries := 0
		before_deliveries := 0
		want_pending, want_accepted := request, Rendezvous{}
		if accept_request {
			desktop_owner_deliver(owner, &deliveries, count_delivery)
			before_deliveries = 1
			want_pending, want_accepted = {}, request
		}
		observe_field(t, scenario, 5, "update.unchanged_with_mail", update_selection(owner), true)
		observe_field(t, scenario, 5, "stamp", desktop_owner_observe(owner), expected)
		pending, accepted = mailbox(owner)
		if !observe_field(t, scenario, 5, "pending", pending, want_pending) ||
		   !observe_field(t, scenario, 5, "accepted", accepted, want_accepted) {return}
		observe_field(t, scenario, 5, "deliveries", deliveries, before_deliveries)
		_, reply_state = read_rendezvous(owner.dir, REPLY_FILE, 3)
		observe_field(t, scenario, 5, "reply.file", reply_state, File_State.Missing)

		// Change only the private on-disk selection. The mailbox is unlocked.
		switched := lc.catalog_change(profiles, {op = .Switch, expected_revision = 1, expected_profile = "default", name = "other"}, &catalog)
		if !observe_field(t, scenario, 6, "catalog.switch", switched, lc.Catalog_Reason.None) {return}
		selected: lc.Catalog
		status_catalog := lc.catalog_observe(profiles, &selected)
		observe_field(t, scenario, 6, "catalog.observe", status_catalog, lc.Catalog_Reason.None)
		observe_field(t, scenario, 6, "catalog.active", lc.name_string(&selected.active), "other")
		observe_field(t, scenario, 6, "catalog.revision", selected.revision, i64(2))
		if !observe_field(t, scenario, 6, "request.live", open_live(request.expiry), true) {return}

		observe_field(t, scenario, 7, "update.changed", update_selection(owner), false)
		observe_field(t, scenario, 7, "stamp", desktop_owner_observe(owner), Desktop_Stamp{})
		observe_field(t, scenario, 7, "generation", owner.generation, max(u64))
		pending, accepted = mailbox(owner)
		observe_field(t, scenario, 7, "pending", pending, Rendezvous{})
		observe_field(t, scenario, 7, "accepted", accepted, Rendezvous{})

		observe_field(t, scenario, 8, "poll.retire", poll_owner(owner), true)
		desktop_owner_deliver(owner, &deliveries, count_delivery)
		observe_field(t, scenario, 8, "deliveries", deliveries, before_deliveries)
		observe_field(t, scenario, 8, "ready.memory", owner.ready, Rendezvous{})
		_, ready_state = read_rendezvous(owner.dir, READY_FILE, 1)
		observe_field(t, scenario, 8, "ready.file", ready_state, File_State.Missing)
		_, reply_state = read_rendezvous(owner.dir, REPLY_FILE, 3)
		observe_field(t, scenario, 8, "reply.file", reply_state, File_State.Missing)
		_, open_state := read_rendezvous(owner.dir, OPEN_FILE, 2)
		observe_field(t, scenario, 8, "open.file", open_state, File_State.Missing)
		_, process_state := read_rendezvous(owner.dir, PROCESS_FILE, 2)
		observe_field(t, scenario, 8, "processing.file", process_state, File_State.Missing)
		pending, accepted = mailbox(owner)
		observe_field(t, scenario, 8, "pending", pending, Rendezvous{})
		observe_field(t, scenario, 8, "accepted", accepted, Rendezvous{})
		observe_field(t, scenario, 8, "stamp", desktop_owner_observe(owner), Desktop_Stamp{})
		observe_field(t, scenario, 8, "generation", owner.generation, max(u64))
	}
	fmt.printf("%s/%s observed through step=8\n", WITNESS, scenario)
}

@(test)
deskproof_owner_generation_max :: proc(t: ^testing.T) {
	generation_case(t, "live_pending", false)
	generation_case(t, "live_accepted", true)
}
