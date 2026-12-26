#+test
#+build darwin
package runhost

// The typed usage read with a session that does not release. The monitored run
// is made by a local shell script that answers one turn with a price. No
// provider and no network is involved.

import st "../runstore"
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
MR_AGENT :: `#!/bin/sh
/bin/cat >/dev/null
mode=
previous=
for argument in "$@"; do
  if [ "$previous" = --permission-mode ]; then mode=$argument; fi
  previous=$argument
done
if [ -n "$mode" ]; then
  printf '{"type":"system","subtype":"init","session_id":"s","model":"m","permissionMode":"%s"}\n' "$mode"
else
  printf '%s\n' '{"type":"system","subtype":"init","session_id":"s","model":"m"}'
fi
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"s","result":"done","total_cost_usd":0.5,"usage":{"input_tokens":1,"output_tokens":1},"stop_reason":"end_turn"}'
`

// A store holding one verified monitored run, id 92, priced at one half.
@(private = "file")
mr_monitored :: proc(t: ^testing.T) -> (root: string, ok: bool) {
	buf: [posix.PATH_MAX + 1]u8
	base := fixture_store(t, &buf, "/rh-mr-run-XXXXXX")
	store := fmt.aprintf("%s/store", base, allocator = context.temp_allocator)
	work := fmt.aprintf("%s/work", base, allocator = context.temp_allocator)
	home := fmt.aprintf("%s/home", base, allocator = context.temp_allocator)
	agent := fmt.aprintf("%s/agent", base, allocator = context.temp_allocator)
	for dir in ([3]string{store, work, home}) {
		path := strings.clone_to_cstring(dir, context.temp_allocator)
		testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK) or_return
	}
	fd := posix.open(strings.clone_to_cstring(agent, context.temp_allocator), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o700))
	testing.expect(t, fd >= 0) or_return
	script := string(MR_AGENT)
	wrote := write_all_fd(i32(fd), transmute([]u8)script)
	closed := posix.close(fd) == .OK
	testing.expect(t, wrote && closed) or_return
	req, kind := parse_request("run", {
		"--store", store, "--run-id", "92", "--max-steps", "4", "--deadline-ms", "60000",
		"--authorize-launch", "--claude", agent, "--workdir", work, "--home", home, "--model", "m-1",
		"--stall-seconds", "5", "--max-replacements", "1", "wf.json",
	})
	testing.expect(t, kind == .Ok && req.progress.enabled) or_return
	cap := new(Cap2, context.temp_allocator)
	out := new(Report, context.temp_allocator)
	// Start is committed only at a millisecond after Dispatch, so the clock must move.
	platform := pd_platform(cap, pd_agent_snapshot)
	platform.now_ms, platform.wait_ms = native_now, native_wait
	testing.expect_value(t, execute(req, platform, context.allocator, out), 0) or_return
	return store, true
}

@(private = "file")
mr_read :: proc(root: string, id: u64, count: ^st.Release_Count, fail_at: int) -> (Monitor_Usage, Monitor_Usage_Status) {
	count^ = {fail_at = fail_at}
	return monitor_usage_released(root, id, context.allocator, {count = count})
}

@(test)
monitor_usage_reports_no_total_from_a_session_that_did_not_release :: proc(t: ^testing.T) {
	root, ok := mr_monitored(t)
	if !ok {return}
	count := new(st.Release_Count)
	defer free(count)
	want := Monitor_Usage{launched = 1, reported = 1, units_nano = 500_000_000, complete = true}
	totals, status := mr_read(root, 92, count, 0)
	testing.expect(t, status == .Ok && totals == want)
	releases := count.calls
	public_totals, public_status := monitor_usage(root, 92, context.allocator)
	testing.expect(t, public_status == .Ok && public_totals == want)
	// The owner lock, the owner root, the host and the root of the session.
	if !testing.expect(t, releases >= 4) {return}
	for k in releases - 3 ..= releases {
		totals, status = mr_read(root, 92, count, k)
		testing.expectf(t, status == .Unavailable && totals == Monitor_Usage{}, "release %d: %v %v", k, status, totals)
		testing.expect_value(t, count.calls, releases)
	}
	totals, status = mr_read(root, 92, count, 0)
	testing.expect(t, status == .Ok && totals == want)
}

// A failed release does not rename a read that had no totals to report.
@(test)
monitor_usage_keeps_its_refusal_beside_a_failed_release :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-mr-old-XXXXXX")
	req, kind := parse_request("run", {"--store", root, "--run-id", "5", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	cap := new(Cap2, context.temp_allocator)
	out := new(Report, context.temp_allocator)
	if !testing.expect_value(t, execute(req, pd_platform(cap, bar_snapshot), context.allocator, out), 0) {return}
	count := new(st.Release_Count)
	defer free(count)

	refused :: proc(t: ^testing.T, root: string, count: ^st.Release_Count, want: Monitor_Usage_Status) {
		totals, status := mr_read(root, 5, count, 0)
		testing.expect(t, status == want && totals == Monitor_Usage{})
		releases := count.calls
		if !testing.expect(t, releases > 0) {return}
		totals, status = mr_read(root, 5, count, releases)
		testing.expect(t, status == want && totals == Monitor_Usage{})
		testing.expect_value(t, count.calls, releases)
	}
	// An unmonitored run, then the same run with a damaged binding.
	refused(t, root, count, .Unsupported)
	path := strings.clone_to_cstring(fmt.tprintf("%s/h-0000000000000005/binding", root), context.temp_allocator)
	_ = posix.chmod(path, transmute(posix.mode_t)u16(0o600))
	fd := posix.open(path, {.WRONLY})
	if !testing.expect(t, fd >= 0) {return}
	wrong := [1]u8{'X'}
	wrote := posix.write(fd, &wrong[0], 1) == 1
	posix.close(fd)
	if !testing.expect(t, wrote) {return}
	refused(t, root, count, .Corrupt)
}
