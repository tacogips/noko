#+build darwin
package custody

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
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

	custody_refusal_driver_control(t)
	custody_refusal_public_control(t)
	custody_installed_comparison_control(t)
	custody_frozen_refusal_controls(t)
}

@(private = "file")
REFUSAL_INPUT :: Input{op = .installV3, arg = "foreignControl", first = NO_READ, second = NO_READ}

@(private = "file")
custody_check_refusal :: proc(t: ^testing.T, s: Site, event: Event, state: Projection) -> bool {
	want_event := Event{REFUSAL_INPUT, 3, .Identity, {primary = .Identity}}
	want_state := Projection{physical = true, apply_tried = true, lease_acquires = 1, lease_releases = 1}
	return testing.expect(t, compare_event(s, want_event, event, true)) &&
		testing.expect(t, compare_state(s, want_state, state, true))
}

@(private = "file")
custody_refusal_driver_control :: proc(t: ^testing.T) {
	s := Site{"custody-refusal-driver", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}, state = {physical = true}}
	defer testing.expect(t, close_fixture(&d.fs, dir))
	if !testing.expect(t, init_fixture(&d.fs, dir)) do return
	init := Input{op = .init, first = NO_READ, second = NO_READ}
	index, result, initialized := advance(&d, init)
	if !testing.expect(t, initialized) ||
	   !testing.expect(t, compare_event(s, {init, 0, .None, {}}, {init, index, result, d.event}, true)) ||
	   !testing.expect(t, compare_state(s, {physical = true}, d.state, true)) {return}

	s.step = 1
	d.fs.site = s
	d.event = {}
	index, result, ok = advance(&d, REFUSAL_INPUT)
	if !testing.expect(t, ok) do return
	event := Event{REFUSAL_INPUT, index, result, d.event}
	if !custody_check_refusal(t, s, event, d.state) do return
	custody_refusal_comparisons(t, s, event, d.state)
}

// The production comparator reports the first difference to stderr. The
// coordinator checks the field and both values for each labeled operand.
@(private = "file")
custody_refusal_comparisons :: proc(t: ^testing.T, s: Site, event: Event, state: Projection) {
	changes := [?]struct{label: string, change: proc(^Event)}{
		{"result", proc(e: ^Event) {e.result = .Installed}},
		{"primary", proc(e: ^Event) {e.native.primary = .None}},
		{"cleanup", proc(e: ^Event) {e.native.cleanup = .IO}},
		{"codec", proc(e: ^Event) {e.native.codec = .NotRead}},
		{"bytes", proc(e: ^Event) {e.native.bytes = 1}},
		{"control", proc(e: ^Event) {e.native.observed.control = {20, {1, 0}}}},
		{"state", proc(e: ^Event) {e.native.observed.state = {21, {1, 0}}}},
		{"root", proc(e: ^Event) {e.native.observed.root = {1, {1, 0}}}},
		{"sibling", proc(e: ^Event) {e.native.observed.sibling = {2, {1, 0}}}},
		{"members-length", proc(e: ^Event) {
			// Substitute the whole typed members vector. Count and entries agree.
			e.native.observed.count = len(e.native.observed.members)
			for &pin, i in e.native.observed.members do pin = {31 + i, {1, 0}}
		}},
		{"observed-stamp", proc(e: ^Event) {e.native.observed_stamp = {1, 0}}},
	}
	for entry in changes {
		withheld := event
		entry.change(&withheld)
		testing.expect(t, !compare_event({entry.label, s.step}, withheld, event, true), entry.label)
	}
	state_changes := [?]struct{label: string, change: proc(^Projection)}{
		{"apply-tried", proc(p: ^Projection) {p.apply_tried = false}},
		{"creations", proc(p: ^Projection) {p.creations = 1}},
		{"installed", proc(p: ^Projection) {p.installed.state = {21, {1, 0}}}},
		{"lease-acquires", proc(p: ^Projection) {p.lease_acquires = 0}},
		{"lease-releases", proc(p: ^Projection) {p.lease_releases = 0}},
	}
	for entry in state_changes {
		withheld := state
		entry.change(&withheld)
		testing.expect(t, !compare_state({entry.label, s.step}, withheld, state, true), entry.label)
	}
}

@(private = "file")
Custody_Observed_Node :: struct {
	stat: posix.stat_t,
	stamp: Disk_Stamp,
	size: int,
	bytes: [1024]u8,
}

@(private = "file")
Custody_Refusal_Snapshot :: struct {
	root, workspace, source, store, seal, control: Custody_Observed_Node,
	tree: [len(LEAVES)]Custody_Observed_Node,
	foreign_names: [len(FOREIGN_ATTR) + 1 + len(PROVENANCE)]u8,
	foreign_name_size: int,
	foreign_value: u8,
	foreign_provenance: [4096]u8,
	foreign_provenance_size: int,
}

foreign import custody_test_libc "system:c"
@(default_calling_convention = "c")
foreign custody_test_libc {
	@(private = "file", link_name = "acl_get_fd_np")
	custody_acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private = "file", link_name = "acl_get_entry")
	custody_acl_entry :: proc(acl: rawptr, selector: i32, entry: ^rawptr) -> i32 ---
	@(private = "file", link_name = "acl_free")
	custody_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private = "file")
custody_acl_absent :: proc(s: Site, fd: posix.FD) -> bool {
	acl := custody_acl_get(i32(fd), 0x100) // ACL_TYPE_EXTENDED
	if acl == nil do return same(s, "acl.lookup", posix.Errno.ENOENT, posix.errno())
	entry: rawptr
	result := custody_acl_entry(acl, 0, &entry) // ACL_FIRST_ENTRY
	why := posix.errno()
	closed := same(s, "acl.free", i32(0), custody_acl_free(acl))
	return closed && same(s, "acl.entry", i32(-1), result) &&
		same(s, "acl.errno", posix.Errno.EINVAL, why) && same(s, "acl.empty", rawptr(nil), entry)
}

@(private = "file")
custody_observed_stat :: proc(s: Site, fd: posix.FD) -> (st: posix.stat_t, ok: bool) {
	if !same(s, "descriptor.fstat", posix.result.OK, posix.fstat(fd, &st)) do return {}, false
	// Reading file contents and enumerating directories can update atime.
	st.st_atim = {}
	return st, true
}

@(private = "file")
custody_named_observation :: proc(s: Site, parent: posix.FD, leaf: cstring, fd: posix.FD) -> (st: posix.stat_t, ok: bool) {
	st = custody_observed_stat(s, fd) or_return
	named: posix.stat_t
	if !same(s, string(leaf), posix.result.OK, posix.fstatat(parent, leaf, &named, {.SYMLINK_NOFOLLOW})) do return {}, false
	named.st_atim = {}
	return st, same(s, string(leaf), st, named)
}

@(private = "file")
custody_directory_entries :: proc(t: ^testing.T, s: Site, fd: posix.FD, expected: []cstring) -> bool {
	list_fd := posix.openat(fd, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, list_fd >= 0) do return false
	stream := posix.fdopendir(list_fd)
	if !testing.expect(t, stream != nil) {
		testing.expect_value(t, posix.close(list_fd), posix.result.OK)
		return false
	}
	defer testing.expect_value(t, posix.closedir(stream), posix.result.OK)
	seen: u16
	for {
		posix.set_errno({})
		entry := posix.readdir(stream)
		if entry == nil {
			if !testing.expect_value(t, posix.errno(), posix.Errno(0)) do return false
			break
		}
		name := string(cstring(rawptr(&entry.d_name[0])))
		if name == "." || name == ".." do continue
		bit: u16
		for leaf, i in expected {
			if leaf != nil && name == string(leaf) do bit = u16(1) << uint(i)
		}
		if bit == 0 || (seen & bit) != 0 do return fail(s, "directory.entry", expected, name)
		seen |= bit
	}
	want: u16
	for leaf, i in expected {
		if leaf != nil do want |= u16(1) << uint(i)
	}
	return same(s, "directory.entries", want, seen)
}

@(private = "file")
custody_observe_node :: proc(t: ^testing.T, s: Site, parent: posix.FD, leaf: cstring, fd: posix.FD,
	children: []cstring, size: int) -> (node: Custody_Observed_Node, ok: bool) {
	first := custody_named_observation(s, parent, leaf, fd) or_return
	if !custody_acl_absent(s, fd) do return {}, false
	observed := Custody_Observed_Node{stat = first, size = size}
	observed.stamp = read_stamp(s, fd, string(leaf)) or_return
	if size == 0 {
		if !custody_directory_entries(t, s, fd, children) do return {}, false
	} else {
		if !same(s, string(leaf), posix.off_t(size), first.st_size) do return {}, false
		offset := 0
		for offset < size {
			n := posix.pread(fd, &observed.bytes[offset], uint(size - offset), posix.off_t(offset))
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 do return {}, fail(s, string(leaf), size - offset, n)
			offset += int(n)
		}
	}
	last := custody_named_observation(s, parent, leaf, fd) or_return
	return observed, same(s, string(leaf), first, last)
}

@(private = "file")
custody_observe_source :: proc(t: ^testing.T, f: ^Fixture, snapshot: ^Custody_Refusal_Snapshot) -> bool {
	fds: [len(LEAVES)]posix.FD
	for &fd in fds do fd = -1
	defer {
		for fd in fds {
			if fd >= 0 do testing.expect_value(t, posix.close(fd), posix.result.OK)
		}
	}
	leaves, parents, members := LEAVES, PARENTS, MEMBERS
	for leaf, i in leaves {
		parent := f.stage_fd if i == 0 else fds[parents[i]]
		directory := i == 0 || members[i - 1].kind == .Directory
		flags := posix.O_Flags{.NOFOLLOW, .NONBLOCK, .CLOEXEC}
		if directory do flags += {.DIRECTORY}
		fd := posix.openat(parent, leaf, flags)
		if !testing.expectf(t, fd >= 0, "open source %s", leaf) do return false
		fds[i] = fd
		children: [len(LEAVES)]cstring
		for parent_index, j in parents {
			if parent_index == i do children[j] = leaves[j]
		}
		size := 0 if directory else 1
		snapshot.tree[i] = custody_observe_node(t, f.site, parent, leaf, fd, children[:], size) or_return
		if !same(f.site, string(leaf), f.creation.nodes[i].id, fd_identity(fd)) ||
		   (!directory && !same(f.site, string(leaf), u8(i), snapshot.tree[i].bytes[0])) {return false}
	}
	return true
}

@(private = "file")
custody_absent_name :: proc(s: Site, fd: posix.FD, leaf: cstring) -> bool {
	st: posix.stat_t
	if posix.fstatat(fd, leaf, &st, {.SYMLINK_NOFOLLOW}) == .OK {
		return fail(s, string(leaf), posix.Errno.ENOENT, "name exists")
	}
	return same(s, string(leaf), posix.Errno.ENOENT, posix.errno())
}

@(private = "file")
custody_observe_foreign :: proc(t: ^testing.T, f: ^Fixture, root, original: posix.FD, snapshot: ^Custody_Refusal_Snapshot) -> bool {
	s := f.site
	leaf: cstring = ".delivery-control"
	fd := posix.openat(root, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return false
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	st := custody_named_observation(s, root, leaf, fd) or_return
	retained := custody_observed_stat(s, original) or_return
	if !same(s, "foreign.retained", retained, st) || !custody_acl_absent(s, fd) do return false
	snapshot.control.stat = st

	names := &snapshot.foreign_names
	n := list_xattr(i32(fd), raw_data(names[:]), len(names), 0)
	foreign_name :: FOREIGN_ATTR + "\x00"
	if !testing.expect(t, n == len(foreign_name) || n == len(names)) do return false
	listed := string(names[:n])
	has_provenance := n == len(names)
	if !testing.expect(t, listed == foreign_name || listed == foreign_name + PROVENANCE || listed == PROVENANCE + foreign_name) do return false
	snapshot.foreign_name_size = n
	n = get_xattr(i32(fd), FOREIGN_ATTR, &snapshot.foreign_value, 1, 0, 0)
	if !same(s, "foreign.value.length", 1, n) || !same(s, "foreign.value", u8(1), snapshot.foreign_value) do return false
	n = get_xattr(i32(fd), "com.apple.provenance", nil, 0, 0, 0)
	if has_provenance {
		value := &snapshot.foreign_provenance
		if !testing.expect(t, n > 0 && n <= len(value)) ||
		   !same(s, "foreign.provenance.length", n, get_xattr(i32(fd), "com.apple.provenance", raw_data(value[:]), uint(n), 0, 0)) {return false}
		snapshot.foreign_provenance_size = n
	} else if !same(s, "foreign.provenance.absence", [2]int{-1, 93}, {n, int(posix.errno())}) {
		return false
	}
	if !custody_absent_name(s, fd, "state") || !custody_absent_name(s, fd, ".pending") ||
	   !custody_directory_entries(t, s, fd, nil) {return false}
	last := custody_named_observation(s, root, leaf, fd) or_return
	return same(s, "foreign.descriptor", st, last)
}

@(private = "file")
custody_refusal_snapshot :: proc(t: ^testing.T, f: ^Fixture, control: posix.FD) -> (snapshot: Custody_Refusal_Snapshot, ok: bool) {
	s := f.site
	root, id, err := local.root_descriptor(&f.root)
	if !same(s, "root.descriptor", dd.Error.None, err) || !same(s, "root.pin", f.root_id, id) do return {}, false
	for slot in ([?]dd.Slot{.Current, .Previous, .Candidate, .Retired_Current, .Retired_Previous}) {
		if !custody_absent_name(s, root, local.slot_leaf(slot)) do return {}, false
	}
	image: Custody_Refusal_Snapshot
	image.root = custody_observe_node(t, s, f.scratch, "install", root, {".delivery-control"}, 0) or_return
	image.workspace = custody_observe_node(t, s, f.scratch, "workspace", f.workspace_fd, {"source"}, 0) or_return
	image.source = custody_observe_node(t, s, f.workspace_fd, "source", f.stage_fd, {"Noko.app"}, 0) or_return
	if !custody_observe_foreign(t, f, root, control, &image) || !custody_observe_source(t, f, &image) do return {}, false

	prefix :: "stage-metadata-"
	name: [len(prefix) + 2 * len(dd.ID{}) + 1]u8
	copy(name[:], prefix)
	digits := "0123456789abcdef"
	for byte, i in BUNDLE.generation {
		name[len(prefix) + 2 * i] = digits[byte >> 4]
		name[len(prefix) + 2 * i + 1] = digits[byte & 15]
	}
	leaf := cstring(raw_data(name[:]))
	image.store = custody_observe_node(t, s, f.scratch, "store", f.store_fd, {leaf}, 0) or_return
	fd := posix.openat(f.store_fd, leaf, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return {}, false
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	seal_magic :: "NOKO-STAGE-METADATA\x00\x01"
	seal_size :: len(seal_magic) + 16 + 48 + len(LEAVES) * 49 + len(dd.Digest{})
	image.seal = custody_observe_node(t, s, f.store_fd, leaf, fd, nil, seal_size) or_return
	if !testing.expect_value(t, string(image.seal.bytes[:len(seal_magic)]), seal_magic) do return {}, false
	payload_end :: seal_size - len(dd.Digest{})
	checksum := dd.digest_bytes(image.seal.bytes[:payload_end])
	if !same(s, "seal.checksum", string(checksum[:]), string(image.seal.bytes[payload_end:seal_size])) do return {}, false
	return image, true
}

@(private = "file")
custody_refusal_public_control :: proc(t: ^testing.T) {
	s := Site{"custody-refusal-public", 1}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	f := Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}
	defer testing.expect(t, close_fixture(&f, dir))
	if !testing.expect(t, init_fixture(&f, dir) && stage_tree(&f) && bind_and_seal(&f)) do return
	initial := dd.State{root = f.root_id}
	request := dd.Request{verb = .Install, expect = initial, bundle = BUNDLE}
	grant, previewed := preview_grant(&f, &request, 1)
	if !testing.expect(t, previewed) do return
	acquires, releases := f.acquires, f.releases
	testing.expect_value(t, acquires, 1)
	testing.expect_value(t, releases, 1)
	testing.expect(t, check_lease(&f))
	testing.expect_value(t, f.used_nonces, [256]bool{})

	control, created := new_dir(s, f.install_fd, ".delivery-control")
	if !testing.expect(t, created) do return
	defer testing.expect_value(t, posix.close(control), posix.result.OK)
	pin := fd_identity(control)
	if !testing.expect(t, pin.inode != 0 && pin.device == f.root_id.device) ||
	   !testing.expect(t, set_foreign(s, control)) {return}
	before, observed := custody_refusal_snapshot(t, &f, control)
	if !testing.expect(t, observed) || !testing.expect_value(t, fd_identity(control), pin) do return
	effects := [6]int{f.consumes, f.inspected, f.controls, f.pendings, f.candidates, f.members}
	testing.expect_value(t, effects, [6]int{})

	out := local.apply(&f.root, &f.workspace, request, &grant)
	testing.expect(t, check_outcome(s, out, .Identity, .Recovery_Required, .Recovery_Required))
	testing.expect_value(t, out.remaining, bit_set[dd.Slot]{})
	testing.expect_value(t, out.state, initial)
	testing.expect_value(t, out.transaction, dd.ID{})
	testing.expect(t, check_lease(&f))
	testing.expect_value(t, f.acquires - acquires, 1)
	testing.expect_value(t, f.releases - releases, 1)
	testing.expect_value(t, f.used_nonces, [256]bool{})
	testing.expect_value(t, [6]int{f.consumes, f.inspected, f.controls, f.pendings, f.candidates, f.members}, effects)

	after, reread := custody_refusal_snapshot(t, &f, control)
	if !testing.expect(t, reread) do return
	testing.expect_value(t, fd_identity(control), pin)
	testing.expect(t, before == after, "refusal changed root, workspace, source, store, seal or control evidence")
}

@(private = "file")
custody_installed_comparison_control :: proc(t: ^testing.T) {
	s := Site{"custody-installed-driver", 0}
	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}, state = {physical = true}}
	defer testing.expect(t, close_fixture(&d.fs, dir))
	if !testing.expect(t, init_fixture(&d.fs, dir)) do return
	_, _, ok = advance(&d, {op = .init, first = NO_READ, second = NO_READ})
	if !testing.expect(t, ok) do return
	s.step = 1
	d.fs.site = s
	d.event = {}
	input := Input{op = .installV3, arg = "absent", first = NO_READ, second = NO_READ}
	index, result, installed := advance(&d, input)
	if !testing.expect(t, installed) do return
	live, observed := read_inventory(&d.fs, .Current)
	if !testing.expect(t, observed) do return
	reread, reread_ok := read_inventory(&d.fs, .Current)
	if !testing.expect(t, reread_ok) || !testing.expect(t, compare_live_inventory(s, "live", live, reread)) do return
	projected, classified := project_inventory(&d, live)
	if !testing.expect(t, classified) do return
	event := Event{input, index, result, d.event}
	want := Event{input, 3, .Installed, {observed = projected}}
	if !testing.expect(t, compare_event(s, want, event, true)) ||
	   !testing.expect(t, compare_inventory(s, "s.installed", projected, d.state.installed)) {return}
	if !testing.expect_value(t, d.root_pin, live.root.id.inode) ||
	   !testing.expect_value(t, d.sibling_pin, live.members[0].id.inode) ||
	   !testing.expect_value(t, projected.sibling.stamp, projected.members[0].stamp) ||
	   !testing.expect(t, live.root.id != live.members[0].id) {return}

	labels := [?]string{"control", "state", "root", "sibling", "members[0]", "members[1]", "members[2]",
		"members[3]", "members[4]", "members[5]", "members[6]", "members[7]"}
	inodes := [?]int{20, 21, 1, 2, 31, 32, 33, 34, 35, 36, 37, 38}
	for label, i in labels {
		withheld := want
		inv := &withheld.native.observed
		roles := [?]^Pin{&inv.control, &inv.state, &inv.root, &inv.sibling,
			&inv.members[0], &inv.members[1], &inv.members[2], &inv.members[3],
			&inv.members[4], &inv.members[5], &inv.members[6], &inv.members[7]}
		if !testing.expect_value(t, roles[i].inode, inodes[i]) do return
		roles[i].inode = 22
		testing.expect(t, !compare_event({fmt.tprintf("installed-inode.%s", label), s.step}, withheld, event, true), label)
	}

	withheld := want
	// Replace the entire stamp with the other valid tag/digest form.
	stamp := projected.state.stamp
	withheld.native.observed.state.stamp = {2, 1} if stamp.tag == 1 else {1, 0}
	testing.expect(t, !compare_event({"installed-state-stamp", s.step}, withheld, event, true))

	wire: Record_Bytes
	if !testing.expect(t, read_record(&d.fs, &wire)) do return
	_, valid := committed_record(&d, &wire, live)
	if !testing.expect(t, valid) do return
	// Keep the record payload and all pins intact. Change the final byte
	// of the measured checksum in a detached copy to test the full digest.
	withheld_wire := wire
	withheld_wire.data[wire.length - 1] ~= 1
	d.fs.site.path = "installed-record-checksum"
	_, valid = committed_record(&d, &withheld_wire, live)
	testing.expect(t, !valid)

	// When this host provides provenance, exercise both its symbolic class
	// and full measured digest with tag 2 held fixed.
	pins := [?]Disk_Pin{live.control, live.state, live.root,
		live.members[0], live.members[1], live.members[2], live.members[3],
		live.members[4], live.members[5], live.members[6], live.members[7]}
	for pin, i in pins {
		if pin.stamp.tag != 2 do continue
		mutant := live
		mutant_pins := [?]^Disk_Pin{&mutant.control, &mutant.state, &mutant.root,
			&mutant.members[0], &mutant.members[1], &mutant.members[2], &mutant.members[3],
			&mutant.members[4], &mutant.members[5], &mutant.members[6], &mutant.members[7]}
		last := len(pin.stamp.digest) - 1
		mutant_pins[i].stamp.digest[last] ~= 1
		if mutant_pins[i].stamp.digest == {} do mutant_pins[i].stamp.digest[last] = 2
		testing.expect(t, !compare_live_inventory({"installed-live-digest", s.step}, "live", mutant, reread))

		withheld = want
		inv := &withheld.native.observed
		stamps := [?]^Stamp{&inv.control.stamp, &inv.state.stamp, &inv.root.stamp,
			&inv.members[0].stamp, &inv.members[1].stamp, &inv.members[2].stamp, &inv.members[3].stamp,
			&inv.members[4].stamp, &inv.members[5].stamp, &inv.members[6].stamp, &inv.members[7].stamp}
		if !testing.expect_value(t, stamps[i].tag, 2) do return
		stamps[i].digest = 2 if stamps[i].digest == 1 else 1
		testing.expect(t, !compare_event({"installed-stamp-digest", s.step}, withheld, event, true))
		return
	}
	fmt.eprintf("custody installed provenance digest mutations unavailable: every observed stamp is absent\n")
}

@(private = "file")
custody_frozen_refusal_controls :: proc(t: ^testing.T) {
	cases := [?]struct{asset: string, rows, refusal: int}{
		{"998/case-998-all-5.itf.json.baseline", 5, 1},
		{"998/case-998-min-4.itf.json.baseline", 4, 1},
		{"999/case-999-all-5.itf.json.baseline", 5, 2},
		{"999/case-999-min-4.itf.json.baseline", 4, 1},
	}
	for entry in cases {
		path := fmt.tprintf("%s/../../regressions/custody/%s", filepath.dir(#file), entry.asset)
		custody_frozen_refusal_control(t, path, entry.rows, entry.refusal)
	}
}

// Decode the original operand and its actual predecessors on a fresh driver.
// The coordinator separately owns the full receipt-prefix replay procedure.
@(private = "file")
custody_frozen_refusal_control :: proc(t: ^testing.T, path: string, rows, refusal: int) {
	s := Site{path, 0}
	file, err := os.open(path)
	if !testing.expect(t, err == nil) do return
	data, read := read_trace(s, file, context.allocator)
	closed := os.close(file)
	defer if read {delete(data)}
	if !testing.expect(t, closed == nil) || !testing.expect(t, read) do return
	root, items, current, decoded := decode_root(s, data, context.allocator)
	if !testing.expect(t, decoded) do return
	defer json.destroy_value(root, context.allocator)
	if !testing.expect(t, current) || !testing.expect_value(t, len(items), rows) do return

	buffer: [1024]u8
	dir, ok := scratch_path(s, &buffer)
	if !testing.expect(t, ok) do return
	d := Driver{fs = Fixture{site = s, scratch = -1, workspace_fd = -1,
		store_fd = -1, install_fd = -1, stage_fd = -1}, state = {physical = true}}
	defer testing.expect(t, close_fixture(&d.fs, dir))
	if !testing.expect(t, init_fixture(&d.fs, dir)) do return
	for i in 0..=refusal {
		s.step = i
		d.fs.site = s
		row, valid := decode_state(s, items[i], current)
		if !testing.expect(t, valid && row.dispatched) do return
		input := row.event.input
		d.event = {}
		index, result, dispatched := advance(&d, input)
		if !testing.expect(t, dispatched) do return
		event := Event{input, index, result, d.event}
		if i < refusal {
			if !testing.expect(t, compare_event(s, row.event, event, true)) ||
			   !testing.expect(t, compare_state(s, row.projection, d.state, true)) {return}
			continue
		}
		if !custody_check_refusal(t, s, event, d.state) ||
		   !testing.expect_value(t, row.event.native.observed.state.inode, 21) {return}
		testing.expect(t, !compare_event(s, row.event, event, true))
	}
}
