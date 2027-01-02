#+test
#+build darwin
package quota_local_consumer

import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import q "../../../agentquota"
import lc "../../../localconfig"
import qq "../.."
import local ".."

@(private)
select_muse :: proc(t: ^testing.T, profile: string) -> qq.Selector {
	selector, code := qq.selector(profile, .Muse, .Allowance)
	need(t, code == .Ok, "Muse selector")
	return selector
}

@(private)
open_cli :: proc(t: ^testing.T, table: ^local.Table, f: Fixture) {
	text := fmt.tprintf("%s%s", header(f, "cli", "local", 0, 1), record(f, "default", 0, fresh_expiry(t)))
	fd := pipe_text(t, text)
	code := local.open(table, {mode = .CLI, audience = "local", profile_dir = f.profiles, fd = fd})
	need(t, code == .Ok, "open explicit CLI authority")
	testing.expect(t, posix.fcntl(posix.FD(fd), .GETFD) < 0 && posix.errno() == .EBADF, "grant fd closed on entry")
}

@(private)
poll_muse :: proc(t: ^testing.T, table: ^local.Table, profile: string, attempt: local.Attempt = {}) -> qq.Poll {
	poll, code := local.begin(table, select_muse(t, profile), attempt = attempt)
	need(t, code == .Ok, "begin exact binding")
	return poll
}

@(private)
measure :: proc(t: ^testing.T, table: ^local.Table, poll: qq.Poll) -> q.Outcome {
	outcome := local.supervise(table, poll)
	need(t, outcome.code == .Ok, "joined Muse acquisition")
	testing.expect_value(t, outcome.cleanup, q.Cleanup{})
	testing.expect_value(t, outcome.snapshot.window_count, 2)
	testing.expect_value(t, outcome.snapshot.windows[0].used_percent, q.Optional_U64{true, 40_000_000})
	testing.expect_value(t, outcome.snapshot.windows[1].used_percent, q.Optional_U64{true, 75_000_000})
	return outcome
}

@(test)
local_cli_bridge_and_one_shot_publication :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	table: local.Table
	open_cli(t, &table, f)
	defer testing.expect_value(t, local.close(&table), q.Code.Ok)

	selector := select_muse(t, "default")
	_, refused := local.begin(&table, selector, "/ungranted-bridge")
	testing.expect_value(t, refused, q.Code.Denied)
	_, refused = local.begin(&table, select_muse(t, "blue"))
	testing.expect_value(t, refused, q.Code.Denied)
	testing.expect(t, !file_exists(f.marker), "startup and invalid selection have no launch")
	binding, resolved := local.resolve(&table, selector, f.executable)
	testing.expect_value(t, resolved, q.Code.Ok)
	testing.expect_value(t, binding.account, u64(42))
	testing.expect_value(t, binding.member_generation, u64(0))
	testing.expect_value(t, binding.executable, f.executable)

	poll := poll_muse(t, &table, "default")
	invalid := local.supervise(&table, poll, {deadline_ms = 1})
	testing.expect_value(t, invalid.code, q.Code.Denied)
	testing.expect(t, !file_exists(f.marker), "different attempt has no launch")
	outcome := measure(t, &table, poll)
	candidate := local.prepare(&table, poll, outcome)
	need(t, candidate.code == .Ok, "stage the acquired candidate")
	released := local.publish(&table, poll, outcome)
	testing.expect_value(t, released, candidate)
	testing.expect_value(t, released.headroom.remaining_numerator, u64(25_000_000))
	testing.expect_value(t, released.headroom.remaining_denominator, u64(100_000_000))
	testing.expect(t, local.publish(&table, poll, outcome).code != .Ok, "cannot release twice")
	testing.expect(t, local.supervise(&table, poll).code != .Ok, "cannot launch twice")
	bytes: [128]u8
	testing.expect_value(t, strings.count(read_marker(t, f.marker, bytes[:]), "\n"), 1)

	next := poll_muse(t, &table, "default")
	testing.expect(t, next.ticket.serial > poll.ticket.serial && next.ticket.grant_id != poll.ticket.grant_id)
	next_value := measure(t, &table, next)
	testing.expect_value(t, local.publish(&table, next, next_value).code, q.Code.Ok)
	testing.expect_value(t, strings.count(read_marker(t, f.marker, bytes[:]), "\n"), 2)
}

@(private)
add_blue :: proc(t: ^testing.T, f: Fixture, adopted: bool) -> lc.Catalog {
	catalog: lc.Catalog
	if adopted {
		txn: lc.Owner_Txn
		need(t, lc.owner_begin(f.profiles, &txn) == .Admit, "owner transaction")
		created := lc.owner_create(&txn, "blue") == .Admit
		committed := created && lc.owner_commit(&txn) == .Admit
		lc.owner_end(&txn)
		need(t, committed, "adopt and create delegated member")
	} else {
		input := lc.Catalog_Input{op = .Create, expected_profile = "default", name = "blue"}
		need(t, lc.catalog_change(f.profiles, input, &catalog) == .None, "create legacy member")
	}
	need(t, lc.catalog_observe(f.profiles, &catalog) == .None, "observe catalog")
	return catalog
}

@(private)
open_service :: proc(t: ^testing.T, table: ^local.Table, f: Fixture, catalog: ^lc.Catalog) {
	i, found := lc.catalog_find(catalog, "blue")
	need(t, found, "explicit delegated membership")
	image := fmt.tprintf("%s%s", header(f, "serve", "local", catalog.revision, 1),
	                     record(f, "blue", catalog.members[i].generation, fresh_expiry(t)))
	fd := pipe_text(t, image)
	need(t, local.open(table, {mode = .Serve, audience = "local", profile_dir = f.profiles, fd = fd}) == .Ok, "open service delegation")
}

@(test)
local_service_delegates_in_both_catalog_forms :: proc(t: ^testing.T) {
	for scenario in 0 ..< 4 {
		f := make_fixture(t)
		defer cleanup_fixture(t, f)
		catalog := add_blue(t, f, scenario != 0)
		if scenario >= 2 {
			if scenario == 3 {
				txn: lc.Owner_Txn
				need(t, lc.owner_begin(f.profiles, &txn) == .Admit, "open adopted owner")
				created := lc.owner_create(&txn, "local") == .Admit
				committed := created && lc.owner_commit(&txn) == .Admit
				lc.owner_end(&txn)
				need(t, committed && lc.catalog_observe(f.profiles, &catalog) == .None, "add service partition")
			}
			switched: lc.Catalog
			input := lc.Catalog_Input{
				op = .Switch, expected_revision = catalog.revision,
				expected_profile = "default", name = "blue" if scenario == 2 else "local",
			}
			need(t, lc.catalog_change(f.profiles, input, &switched) == .None, "make delegated member active")
			catalog = switched
		}
		table: local.Table
		open_service(t, &table, f, &catalog)
		defer testing.expect_value(t, local.close(&table), q.Code.Ok)
		testing.expect(t, !file_exists(f.marker), "no acquisition at service startup")
		_, denied := local.begin(&table, select_muse(t, "local"))
		testing.expect_value(t, denied, q.Code.Denied)
		_, denied = local.begin(&table, select_muse(t, "blue"), f.executable)
		testing.expect_value(t, denied, q.Code.Denied)
		poll := poll_muse(t, &table, "blue")
		outcome := measure(t, &table, poll)
		testing.expect_value(t, local.publish(&table, poll, outcome).code, q.Code.Ok)
		testing.expect_value(t, local.validate(&table, poll), q.Code.Ok)
		after: lc.Catalog
		need(t, lc.catalog_observe(f.profiles, &after) == .None, "read-only catalog observation")
		testing.expect_value(t, after, catalog)
	}
}

@(test)
local_publish_refuses_selection_aba_and_restart_ticket :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	catalog := add_blue(t, f, false)
	table: local.Table
	open_service(t, &table, f, &catalog)
	defer testing.expect_value(t, local.close(&table), q.Code.Ok)
	poll := poll_muse(t, &table, "blue")
	outcome := measure(t, &table, poll)
	need(t, local.prepare(&table, poll, outcome).code == .Ok, "private stage before catalog change")
	switched, restored: lc.Catalog
	input := lc.Catalog_Input{op = .Switch, expected_revision = catalog.revision, expected_profile = "default", name = "blue"}
	need(t, lc.catalog_change(f.profiles, input, &switched) == .None, "first switch")
	input = {op = .Switch, expected_revision = switched.revision, expected_profile = "blue", name = "default"}
	need(t, lc.catalog_change(f.profiles, input, &restored) == .None, "switch back")
	rejected := local.publish(&table, poll, outcome)
	testing.expect_value(t, rejected.code, q.Code.Denied)
	testing.expect_value(t, rejected.snapshot.window_count, 0)
	_, stale := local.begin(&table, select_muse(t, "blue"))
	testing.expect_value(t, stale, q.Code.Denied)
	need(t, local.close(&table) == .Ok, "close old authority")

	open_service(t, &table, f, &restored)
	fresh := poll_muse(t, &table, "blue")
	testing.expect(t, fresh.owner_epoch != poll.owner_epoch)
	testing.expect_value(t, local.publish(&table, poll, outcome).code, q.Code.Superseded)
	new_value := measure(t, &table, fresh)
	testing.expect_value(t, local.publish(&table, fresh, new_value).code, q.Code.Ok)
}

@(private)
Stop_State :: struct { stopped: bool, marker: string }

@(private)
stop_check :: proc(raw: rawptr) -> q.Code {
	state := (^Stop_State)(raw)
	if state.stopped || (state.marker != "" && file_exists(state.marker)) {return .Cancelled}
	return .Ok
}

@(test)
local_stop_before_launch_and_during_owned_child :: proc(t: ^testing.T) {
	f := make_fixture(t, true)
	defer cleanup_fixture(t, f)
	table: local.Table
	open_cli(t, &table, f)
	defer testing.expect_value(t, local.close(&table), q.Code.Ok)
	state: Stop_State
	attempt := local.Attempt{ctx = &state, check = stop_check}
	pending := poll_muse(t, &table, "default", attempt)
	state.stopped = true
	suppressed := local.supervise(&table, pending, attempt)
	testing.expect_value(t, suppressed.code, q.Code.Cancelled)
	testing.expect(t, !file_exists(f.marker), "cancelled before acquisition")
	state.stopped = false

	waiting := poll_muse(t, &table, "default", attempt)
	state.marker = f.marker
	stopped := local.supervise(&table, waiting, attempt)
	testing.expect_value(t, stopped.code, q.Code.Cancelled)
	testing.expect_value(t, stopped.cleanup, q.Cleanup{})
	bytes: [128]u8
	pid, parsed := strconv.parse_i64(strings.trim_space(read_marker(t, f.marker, bytes[:])))
	need(t, parsed && pid > 0 && pid <= i64(max(i32)), "recorded child PID")
	no_signal := transmute(posix.Signal)i32(0)
	testing.expect(t, posix.kill(posix.pid_t(pid), no_signal) != .OK && posix.errno() == .ESRCH, "leader was reaped before return")
}

@(test)
local_cancel_after_join_keeps_successor_independent :: proc(t: ^testing.T) {
	f := make_fixture(t)
	defer cleanup_fixture(t, f)
	table: local.Table
	open_cli(t, &table, f)
	defer testing.expect_value(t, local.close(&table), q.Code.Ok)
	first := poll_muse(t, &table, "default")
	old_value := measure(t, &table, first)
	need(t, local.prepare(&table, first, old_value).code == .Ok, "private stage before stop")
	testing.expect(t, local.cancel(&table, first))
	testing.expect_value(t, local.validate(&table, first), q.Code.Cancelled)
	testing.expect_value(t, local.publish(&table, first, old_value).code, q.Code.Cancelled)

	second := poll_muse(t, &table, "default")
	testing.expect(t, !local.cancel(&table, first), "old cancellation cannot reach the successor")
	new_value := measure(t, &table, second)
	testing.expect_value(t, local.publish(&table, first, old_value).code, q.Code.Superseded)
	testing.expect_value(t, local.publish(&table, second, new_value).code, q.Code.Ok)
}
