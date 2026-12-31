#+build darwin
package custody

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

@(test)
custody_record_numbers_follow_installation_wire_order :: proc(t: ^testing.T) {
	testing.expect_value(t, record_number([]u8{0x01, 0x02}), u64(0x0102))
	testing.expect_value(t, record_number([]u8{0, 0, 0x0d, 0x1e}), u64(3358))
	testing.expect_value(t, record_number([]u8{0x80, 1, 2, 3, 4, 5, 6, 7}), u64(0x8001020304050607))
}

@(private = "file")
HEADER :: `{"#meta":{"format":"ITF","format-description":"ITF","source":"tests/deskproof/custody.qnt","status":"ok","description":"native fixture","timestamp":0},"vars":["last","s"],"states":[`
@(private = "file")
ZERO :: `{"#bigint":"0"}`
@(private = "file")
NIL_PIN :: `{"inode":` + ZERO + `,"stamp":{"tag":` + ZERO + `,"digest":` + ZERO + `}}`
@(private = "file")
EMPTY_SET :: `{"#set":[]}`
@(private = "file")
EMPTY_RECORD :: `{"version":` + ZERO + `,"node":` + NIL_PIN + `,"sibling":` + NIL_PIN +
	`,"ready":` + EMPTY_SET + `,"removed":` + EMPTY_SET + `,"pending":` + ZERO + `,"complete":false}`
@(private = "file")
ABSENT_READ :: `{"aclAbsent":true,"names":"none","probe":"ENOATTR","length":` + ZERO + `,"digest":` + ZERO + `}`
@(private = "file")
BLANK_PREFIX :: `{"domain":"None","seal":{"workspace":` + ZERO + `,"bundle":` + ZERO + `,"store":` + ZERO +
	`,"node":` + NIL_PIN + `,"sibling":` + NIL_PIN + `},"source":` + NIL_PIN + `,"sourceSibling":` + NIL_PIN +
	`,"destination":` + NIL_PIN + `,"installedSibling":` + NIL_PIN + `,"slot":"None","stagePublished":false,"placement":[` +
	NIL_PIN + "," + NIL_PIN + `],"stored":` + EMPTY_RECORD + `,"staged":` + EMPTY_RECORD + `,"save":"None","exists":` +
	EMPTY_SET + `,"opened":false,"synced":false,"sawResume":false,"substituted":false,"blocked":`
@(private = "file")
INIT_PREFIX :: `{"#meta":{"index":0},"last":{"op":"init","arg":"","index":` + ZERO + `,"result":"None","first":` +
	ABSENT_READ + `,"second":` + ABSENT_READ + `},"s":` + BLANK_PREFIX

@(test)
custody_itf_rejects_bad_init_and_malformed_later_row :: proc(t: ^testing.T) {
	s := Site{"custody ITF test", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	defer testing.expect(t, os.remove_all(string(dir)) == nil)
	path := fmt.tprintf("%s/input.itf.json", string(dir))
	cases := [?]struct{data: string, valid: bool}{
		{HEADER + INIT_PREFIX + `false}}]}`, true},
		{HEADER + INIT_PREFIX + `true}}]}`, false},
		{HEADER + INIT_PREFIX + `false}},{"#meta":{"index":1}}]}`, false},
		{HEADER + INIT_PREFIX + `false,"blocked":false}}]}`, false},
		{HEADER + INIT_PREFIX + `false}}]} {}`, false},
	}
	for entry in cases {
		err := os.write_entire_file(path, entry.data, {.Read_User, .Write_User})
		if !testing.expect(t, err == nil) do return
		testing.expect_value(t, check_trace(path, context.allocator), entry.valid)
	}
}

@(test)
custody_native_reopen_preserves_retired_inode_and_rejects_bad_record :: proc(t: ^testing.T) {
	s := Site{"custody native retirement test", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}}
	defer testing.expect(t, close_fixture(&d.fs, dir))
	if !testing.expect(t, init_fixture(&d.fs, dir)) do return
	_, ready, installed := inventory(&d, 3)
	if !testing.expect(t, installed) do return
	testing.expect_value(t, ready, Result.Ready)
	testing.expect_value(t, d.state.exists, u16(0x1ff))

	_, result, retired := retire(&d)
	if !testing.expect(t, retired) do return
	testing.expect_value(t, result, Result.Retired)
	_, closed, closed_ok := advance(&d, {op = .crash})
	if !testing.expect(t, closed_ok) do return
	testing.expect_value(t, closed, Result.Closed)

	_, reopened, reopened_ok := reopen(&d, "exact")
	if !testing.expect(t, reopened_ok) do return
	testing.expect_value(t, reopened, Result.Reopened)
	testing.expect_value(t, d.state.exists, u16(0x1ff))
	testing.expect_value(t, d.fs.consumes, 2)

	_, _, closed_ok = advance(&d, {op = .crash})
	if !testing.expect(t, closed_ok) do return
	controls := [?]struct{codec: string, want: Result}{
		{"truncated", .Record}, {"trailing", .Record}, {"oversized", .Bounds},
	}
	for control in controls {
		_, refusal, refused := reopen(&d, control.codec)
		if !testing.expect(t, refused) do return
		testing.expect_value(t, refusal, control.want)
		testing.expect_value(t, d.event.primary, dd.Error.Bounds if control.want == .Bounds else dd.Error.Record)
		testing.expect_value(t, d.event.codec, Codec.NotRead if control.want == .Bounds else Codec.Record)
		testing.expect_value(t, d.event.bytes, 4097 if control.want == .Bounds else 0)
		testing.expect_value(t, d.fs.consumes, 2)
	}
	_, result, reopened_ok = reopen(&d, "exact")
	if !testing.expect(t, reopened_ok) do return
	testing.expect_value(t, result, Result.Reopened)
	status := local.apply(&d.fs.root, &d.fs.workspace, {verb = .Status}, nil)
	testing.expect_value(t, status.primary, dd.Error.Recovery_Required)
	testing.expect_value(t, status.cleanup, dd.Error.None)
	testing.expect_value(t, status.state, d.committed)
	testing.expect_value(t, d.state.exists, u16(0x1ff))
	testing.expect(t, check_lease(&d.fs))

	_, inverse, restored := inverse_move(&d)
	if !testing.expect(t, restored) do return
	testing.expect_value(t, inverse, Result.Restored)
	testing.expect_value(t, d.state.slot, Slot.Installed)
	testing.expect_value(t, d.state.exists, u16(0x1ff))
	testing.expect_value(t, d.fs.consumes, 3)
}

@(test)
custody_current_itf_rejects_corrupted_native_observations :: proc(t: ^testing.T) {
	s := Site{"custody current ITF test", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	defer testing.expect(t, os.remove_all(string(dir)) == nil)
	path := fmt.tprintf("%s/input.itf.json", string(dir))
	header, header_allocated := strings.replace(HEADER, `"vars":["last","s"]`, `"vars":["last","s","dispatched"]`, 1)
	if !testing.expect(t, header_allocated) do return
	defer delete(header)
	inv :: `{"control":` + NIL_PIN + `,"state":` + NIL_PIN + `,"root":` + NIL_PIN +
		`,"sibling":` + NIL_PIN + `,"members":[]}`
	event :: `,"primary":"None","cleanup":"None","codec":"None","bytes":` + ZERO +
		`,"observed":` + inv + `,"observedStamp":{"tag":` + ZERO + `,"digest":` + ZERO + `}`
	init, init_allocated := strings.replace(INIT_PREFIX, `},"s":`, event + `},"dispatched":true,"s":`, 1)
	if !testing.expect(t, init_allocated) do return
	defer delete(init)
	suffix :: `false,"physical":true,"installed":` + inv + `,"creations":` + ZERO + `,"leaseAcquires":` + ZERO +
		`,"leaseReleases":` + ZERO + `,"retirementReceipt":` + ZERO + `,"applyTried":false,"legacyConverted":false}}]}`
	good := fmt.tprintf("%s%s%s", header, init, suffix)
	if !testing.expect(t, os.write_entire_file(path, good, {.Read_User, .Write_User}) == nil) do return
	testing.expect(t, check_trace(path, context.allocator))
	one :: `{"#bigint":"1"}`
	cases := [?][2]string{
		{`"dispatched":true`, `"dispatched":false`},
		{`"primary":"None"`, `"primary":"Identity"`},
		{`"cleanup":"None"`, `"cleanup":"IO"`},
		{`"codec":"None"`, `"codec":"NotRead"`},
		{`"bytes":` + ZERO, `"bytes":` + one},
		{`"observed":` + inv, `"observed":` + EMPTY_RECORD},
		{`"observedStamp":{"tag":` + ZERO, `"observedStamp":{"tag":` + one},
		{`"installed":` + inv, `"installed":` + EMPTY_RECORD},
		{`"creations":` + ZERO, `"creations":` + one},
		{`"leaseAcquires":` + ZERO, `"leaseAcquires":` + one},
		{`"leaseReleases":` + ZERO, `"leaseReleases":` + one},
		{`"retirementReceipt":` + ZERO, `"retirementReceipt":` + one},
		{`"applyTried":false`, `"applyTried":true`},
		{`"legacyConverted":false`, `"legacyConverted":true`},
	}
	for change in cases {
		bad, allocated := strings.replace(good, change[0], change[1], 1)
		if !testing.expect(t, allocated) do return
		defer delete(bad)
		if !testing.expect(t, os.write_entire_file(path, bad, {.Read_User, .Write_User}) == nil) do return
		testing.expect(t, !check_trace(path, context.allocator))
	}
}

@(test)
custody_native_legacy_status_preserves_live_inventory_and_encoded_version :: proc(t: ^testing.T) {
	for version in ([2]int{1, 2}) {
		s := Site{"custody native legacy Status test", version}
		buffer: [1024]u8
		dir, ok := scratch_path(s, &buffer)
		if !testing.expect(t, ok) do return
		d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
			store_fd = -1, install_fd = -1, stage_fd = -1}}
		defer testing.expect(t, close_fixture(&d.fs, dir))
		d.state.physical = true
		if !testing.expect(t, init_fixture(&d.fs, dir)) do return
		_, _, ok = install_v3(&d)
		if !testing.expect(t, ok) do return
		before, read := read_inventory(&d.fs, .Current)
		if !testing.expect(t, read) do return
		absent := before.control.stamp.tag == 1 && before.state.stamp.tag == 1 && before.root.stamp.tag == 1
		for member in before.members do absent = absent && member.stamp.tag == 1

		index, result, checked := legacy_status(&d, version)
		if !testing.expect(t, checked) do return
		testing.expect_value(t, index, version)
		testing.expect_value(t, result, Result.Ready if absent else Result.Identity)
		testing.expect_value(t, d.event.primary, dd.Error.None if absent else dd.Error.Identity)
		testing.expect_value(t, d.state.stored.version, version)
		testing.expect_value(t, d.state.stored.node.stamp, Stamp{1, 0})
		testing.expect_value(t, d.state.installed, d.event.observed)
		testing.expect_value(t, d.state.lease_acquires, 2)
		testing.expect_value(t, d.state.lease_releases, 2)
		testing.expect_value(t, d.fs.consumes, 1)
	}
}

@(test)
custody_native_record_stamp_validation_distinguishes_zero_digest_from_live_mismatch :: proc(t: ^testing.T) {
	s := Site{"custody native stamp validation test", 0}
	cases := [?]struct{tag, digest: int, want: Result}{
		{2, 0, .Record}, {1, 0, .Valid}, {2, 1, .Valid},
	}
	for entry in cases {
		d := Driver{fs = Fixture{site = s}}
		_, result, ok := validate_stamp(&d, {
			op = .validateStamp, index = entry.tag, first = {true, "provenance", "value", 1, entry.digest},
		})
		if !testing.expect(t, ok) do return
		testing.expect_value(t, result, entry.want)
	}
}

@(test)
custody_native_stage_copy_checks_exact_seal_store_and_bundle :: proc(t: ^testing.T) {
	s := Site{"custody native seal control test", 0}
	for evidence in ([3]string{"exact", "staleStore", "bundle"}) {
		result, ok := probe_stage(s, {op = .sealRead, arg = evidence})
		if !testing.expect(t, ok) do return
		testing.expect_value(t, result, Result.Pinned if evidence == "exact" else Result.Identity)
	}
}

@(test)
custody_native_dispatches_equal_reopen_operands_and_preserves_terminal_stutter :: proc(t: ^testing.T) {
	s := Site{"custody native repeated reopen test", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}}
	defer testing.expect(t, close_fixture(&d.fs, dir))
	if !testing.expect(t, init_fixture(&d.fs, dir)) do return
	_, _, installed := install_v3(&d)
	if !testing.expect(t, installed) do return
	_, _, closed := advance(&d, {op = .crash})
	if !testing.expect(t, closed) do return

	expected := d.state
	expected.blocked = true
	row := State{
		event = {{op = .reopen, arg = "truncated", first = NO_READ, second = NO_READ}, 0, .Record,
			{primary = .Record, codec = .Record}},
		projection = expected, current = true, dispatched = true,
	}
	stutter := row
	stutter.dispatched = false
	acquires, releases, consumes := d.fs.acquires, d.fs.releases, d.fs.consumes
	if !testing.expect(t, replay_steps(&d, s.path, []State{row, stutter, row})) do return
	testing.expect_value(t, d.fs.acquires - acquires, 2)
	testing.expect_value(t, d.fs.releases - releases, 2)
	testing.expect_value(t, d.fs.consumes, consumes)
}

@(test)
custody_native_committed_retirement_recovers_under_the_exact_receipt :: proc(t: ^testing.T) {
	s := Site{"custody native committed retirement test", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}}
	f := &d.fs
	defer testing.expect(t, close_fixture(f, dir))
	if !testing.expect(t, init_fixture(f, dir)) do return
	_, _, installed := install_v3(&d)
	if !testing.expect(t, installed) do return
	before, observed := read_inventory(f, .Current)
	if !testing.expect(t, observed) do return

	request := dd.Request{verb = .Uninstall, expect = d.committed}
	grant, previewed := preview_grant(f, &request, 2)
	if !testing.expect(t, previewed) do return
	f.stop_receipt = grant.transaction
	cut := local.apply(&f.root, &f.workspace, request, &grant)
	f.stop_receipt = {}
	if !testing.expect(t, check_outcome(s, cut, .Cancelled, .Unauthorized, .Recovery_Required)) do return
	testing.expect_value(t, f.seen_receipt, grant.transaction)
	testing.expect_value(t, f.consumes, 2)
	vacant := dd.State{root = f.root_id, sequence = d.committed.sequence + 1}
	testing.expect_value(t, cut.state, vacant)
	retired, retired_read := read_inventory(f, .Retired_Current)
	if !testing.expect(t, retired_read) do return
	testing.expect_value(t, retired.root, before.root)
	testing.expect_value(t, retired.members, before.members)
	durable: Record_Bytes
	if !testing.expect(t, read_record(f, &durable)) do return
	testing.expect_value(t, durable.data[RECORD_REMOVING], u8(0))

	if !testing.expect_value(t, local.root_close(&f.root), dd.Error.None) do return
	if !testing.expect(t, open_root(f)) do return
	recover_request := dd.Request{verb = .Recover, expect = vacant, transaction = {0 = 9}}
	_, wrong := local.install_preview(&f.root, &f.workspace, recover_request)
	testing.expect(t, check_outcome(s, wrong, .Stale, .Stale, .Recovery_Required))
	after: Record_Bytes
	if !testing.expect(t, read_record(f, &after)) do return
	testing.expect_value(t, after, durable)
	testing.expect_value(t, f.consumes, 2)

	recover_request.transaction = grant.transaction
	step, preview := local.install_preview(&f.root, &f.workspace, recover_request)
	if !testing.expect(t, check_outcome(s, preview, .None, .Allow, .Recovery_Required)) do return
	if !testing.expect_value(t, step.change.effect, dd.Effect.Preview) do return
	if !testing.expect_value(t, step.preview[0].effect, dd.Effect.Start_Cleanup) do return
	if !testing.expect_value(t, step.preview[0].source, dd.Slot.Retired_Current) do return
	recover_request.review = step.review
	recovery := dd.Grant{
		caller = CALLER, run = RUN, nonce = {0 = 3}, root = f.root_id,
		verb = .Recover, sequence = vacant.sequence, transaction = grant.transaction,
		review = step.review, deadline = max(u64), verified = true,
	}
	out := local.apply(&f.root, &f.workspace, recover_request, &recovery)
	if !testing.expect(t, check_outcome(s, out, .None, .Allow, .Committed)) do return
	testing.expect_value(t, out.state, vacant)
	testing.expect_value(t, out.transaction, grant.transaction)
	testing.expect_value(t, f.consumes, 3)
	testing.expect_value(t, out.remaining, bit_set[dd.Slot]{})
	status := local.apply(&f.root, &f.workspace, {verb = .Status}, nil)
	testing.expect(t, check_outcome(s, status, .None, .Allow, .Committed))
	testing.expect_value(t, status.state, vacant)
	testing.expect_value(t, status.remaining, bit_set[dd.Slot]{})
	testing.expect(t, check_lease(f))
}

@(test)
custody_native_foreign_control_refuses_before_consumption_or_copy :: proc(t: ^testing.T) {
	s := Site{"custody native foreign control test", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}}
	defer testing.expect(t, close_fixture(&d.fs, dir))
	if !testing.expect(t, init_fixture(&d.fs, dir)) do return
	_, result, refused := foreign_control(&d)
	if !testing.expect(t, refused) do return
	testing.expect_value(t, result, Result.Identity)
	testing.expect_value(t, d.event.primary, dd.Error.Identity)
	testing.expect_value(t, d.event.observed, Inventory{})
	testing.expect_value(t, d.state.lease_acquires, 1)
	testing.expect_value(t, d.state.lease_releases, 1)
}
