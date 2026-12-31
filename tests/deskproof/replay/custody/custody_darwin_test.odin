#+build darwin
package custody

import "core:fmt"
import "core:os"
import "core:testing"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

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
}
