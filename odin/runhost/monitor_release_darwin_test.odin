#+test
#+build darwin
package runhost

// The typed usage read with a session that does not release. The monitored run
// is made by a local shell script that answers one turn with a price. No
// provider and no network is involved.

import st "../runstore"
import "core:strings"
import "core:os"
import "core:sys/posix"
import "core:testing"

@(private = "file")
MR_AGENT :: `
/bin/cat >/dev/null
mode=
previous=
for argument in "$@"; do
  if [ "$previous" = --permission-mode ]; then mode=$argument; fi
  previous=$argument
done
if [ -n "$mode" ]; then
  printf '{"type":"system","subtype":"init","session_id":"s","model":"%s","permissionMode":"%s"}\n' "$model" "$mode"
else
  printf '{"type":"system","subtype":"init","session_id":"s","model":"%s"}\n' "$model"
fi
printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"session_id":"s","result":"done","total_cost_usd":0.5,"usage":{"input_tokens":1,"output_tokens":1},"stop_reason":"end_turn"}'
`

// A store holding one verified monitored run, id 92, priced at one half.
@(private = "file")
mr_monitored :: proc(t: ^testing.T, audit: ^Fixture_Write_Audit = nil) -> (root: string, ok: bool) {
	buf, store_buf, work_buf, home_buf, agent_buf: [posix.PATH_MAX+1]u8
	base := fixture_store(t, &buf, "/rh-mr-run-XXXXXX")
	published := false
	defer if !published {testing.expect(t, os.remove_all(base) == nil)}
	store_path, store_c, store_ok := fixture_path(store_buf[:], base, "/store")
	work, work_c, work_ok := fixture_path(work_buf[:], base, "/work")
	home, home_c, home_ok := fixture_path(home_buf[:], base, "/home")
	agent, agent_c, agent_ok := fixture_path(agent_buf[:], base, "/agent")
	testing.expect(t, store_ok && work_ok && home_ok && agent_ok) or_return
	store, clone_err := strings.clone(store_path, context.temp_allocator)
	testing.expect(t, clone_err == nil && len(store) == len(store_path)) or_return
	for dir in ([3]cstring{store_c, work_c, home_c}) {
		testing.expect(t, posix.mkdir(dir, transmute(posix.mode_t)u16(0o700)) == .OK) or_return
	}
	model := fixture_model(t, base) or_return
	prefix :: "#!/bin/sh\nmodel="
	script, err := strings.concatenate({prefix, model, MR_AGENT})
	testing.expect(t, err == nil && len(script) == len(prefix)+len(model)+len(MR_AGENT)) or_return
	defer delete(script)
	fd := posix.open(agent_c, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o700))
	testing.expect(t, fd >= 0) or_return
	written := fixture_write_and_close(fd, transmute([]u8)script, audit)
	if !written {
		if audit == nil {testing.expect(t, false, "monitor script setup")}
		return "", false
	}
	testing.expect(t, posix.chmod(agent_c, transmute(posix.mode_t)u16(0o700)) == .OK) or_return
	if audit != nil {audit.parses += 1}
	req, kind := parse_request("run", {
		"--store", store, "--run-id", "92", "--max-steps", "4", "--deadline-ms", "60000",
			"--authorize-launch", "--claude", agent, "--workdir", work, "--home", home, "--model", model,
		"--stall-seconds", "5", "--max-replacements", "1", "wf.json",
	})
	testing.expect(t, kind == .Ok && req.progress.enabled) or_return
	cap, out, ready := fixture_context_report(Cap2)
	testing.expect(t, ready) or_return
	defer free(cap)
	defer free(out)
	// Start is committed only at a millisecond after Dispatch, so the clock must move.
	platform := pd_platform(cap, pd_agent_snapshot)
	platform.now_ms, platform.wait_ms = native_now, native_wait
	if audit != nil {audit.executes += 1}
	testing.expect_value(t, execute(req, platform, context.allocator, out), 0) or_return
	published = true
	return store, true
}

@(private = "file")
mr_read :: proc(root: string, id: u64, count: ^st.Release_Count, fail_at: int) -> (Monitor_Usage, Monitor_Usage_Status) {
	count^ = {fail_at = fail_at}
	return monitor_usage_released(root, id, context.allocator, {count = count})
}

@(test)
monitor_usage_reports_no_total_from_a_session_that_did_not_release :: proc(t: ^testing.T) {
	fixture_context_refusals(t, Cap2)
	for fault in ([3]Fixture_Write_Fault{.Write, .Partial, .Close}) {
		audit := Fixture_Write_Audit{fault = fault}
		store, made := mr_monitored(t, &audit)
		testing.expect(t, !made && store == "" && audit.writes == 1 && audit.closes == 1)
		testing.expect(t, audit.parses == 0 && audit.executes == 0)
		testing.expect_value(t, audit.written, fixture_written(fault, len("#!/bin/sh\nmodel=") + 6 + len(MR_AGENT)))
		testing.expect(t, posix.fcntl(audit.fd, .GETFL) < 0 && posix.errno() == .EBADF)
	}

	root, ok := mr_monitored(t)
	if !ok {return}
	count: st.Release_Count
	want := Monitor_Usage{launched = 1, reported = 1, units_nano = 500_000_000, complete = true}
	totals, status := mr_read(root, 92, &count, 0)
	testing.expect(t, status == .Ok && totals == want)
	releases := count.calls
	public_totals, public_status := monitor_usage(root, 92, context.allocator)
	testing.expect(t, public_status == .Ok && public_totals == want)
	// The owner lock, the owner root, the host and the root of the session.
	if !testing.expect(t, releases >= 4) {return}
	for k in releases - 3 ..= releases {
		totals, status = mr_read(root, 92, &count, k)
		testing.expectf(t, status == .Unavailable && totals == Monitor_Usage{}, "release %d: %v %v", k, status, totals)
		testing.expect_value(t, count.calls, releases)
	}
	totals, status = mr_read(root, 92, &count, 0)
	testing.expect(t, status == .Ok && totals == want)
}

// A failed release does not rename a read that had no totals to report.
@(test)
monitor_usage_keeps_its_refusal_beside_a_failed_release :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture_store(t, &buf, "/rh-mr-old-XXXXXX")
	req, kind := parse_request("run", {"--store", root, "--run-id", "5", "wf.json"})
	if !testing.expect_value(t, kind, Parse_Kind.Ok) {return}
	cap, out, ready := fixture_context_report(Cap2)
	if !testing.expect(t, ready) {return}
	defer free(cap)
	defer free(out)
	if !testing.expect_value(t, execute(req, pd_platform(cap, bar_snapshot), context.allocator, out), 0) {return}
	count: st.Release_Count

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
	refused(t, root, &count, .Unsupported)
	fixture_write_refusals(t, root, "/corruption-refusal", "XY")
	path_buf: [posix.PATH_MAX+1]u8
	_, path, valid := fixture_path(path_buf[:], root, "/h-0000000000000005/binding")
	if !testing.expect(t, valid && posix.chmod(path, transmute(posix.mode_t)u16(0o600)) == .OK) {return}
	fd := posix.open(path, {.WRONLY})
	if !testing.expect(t, fd >= 0) {return}
	wrong := [1]u8{'X'}
	if !testing.expect(t, fixture_write_and_close(fd, wrong[:])) {return}
	refused(t, root, &count, .Corrupt)
}
