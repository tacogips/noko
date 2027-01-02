#+test
package runhost

// Reservation fences during uncertain recovery, through parse_request and
// execute on a real private store with the lost-effect fixture. The granted
// executable records each entry and exits without an acknowledgement, so the
// launch count shows any second start of the original effect.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import st "../runstore"

RR_RUN :: u64(93)
RR_RUN_TEXT :: "93"
RR_DESCRIPTOR_SCAN :: 256
// Session, both workspaces and the first reopen buffer.
RR_ALLOC_FAULTS :: 3

RR_Fixture :: struct {
	root, bin, exe, count: string,
	paused:                View,
}

// The first clock sample of a reconcile is taken after the host directory is
// opened and before the final binding check, which is where it is replaced.
// `bar` stays first so the shared write and barrier hooks accept this context.
RR_Swap :: struct {
	bar:          Bar_Ctx,
	host, moved:  string,
	swaps:        int,
}

rr_swap_now :: proc(ctx: rawptr) -> (u64, bool) {
	c := (^RR_Swap)(ctx)
	if c.swaps == 0 {
		host := strings.clone_to_cstring(c.host, context.temp_allocator)
		if os.rename(c.host, c.moved) == nil && posix.mkdir(host, {.IRUSR, .IWUSR, .IXUSR}) == .OK {
			c.swaps += 1
		}
	}
	return fake_now(nil)
}

rr_descriptors :: proc() -> (count: int) {
	for fd in 0 ..< RR_DESCRIPTOR_SCAN {
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) == .OK {count += 1}
	}
	return
}

rr_read :: proc(t: ^testing.T, path: string) -> string {
	data, err := os.read_entire_file(path, context.temp_allocator)
	testing.expectf(t, err == nil, "read %s", path)
	return string(data)
}

rr_launches :: proc(t: ^testing.T, f: ^RR_Fixture) -> int {
	return strings.count(rr_read(t, f.count), "\n")
}

rr_path :: proc(f: ^RR_Fixture, host: bool, name: string) -> string {
	hex := id_hex(RR_RUN)
	return strings.concatenate({f.root, "/h-" if host else "/", string(hex[:]), name}, context.temp_allocator)
}

rr_identity :: proc(t: ^testing.T, path: string) -> (inode: u64) {
	s: posix.stat_t
	testing.expect_value(t, posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &s), posix.result.OK)
	return u64(s.st_ino)
}

rr_grant :: proc(exe: string) -> [9]string {
	return {"--authorize-launch", "--claude", exe, "--workdir", "/tmp", "--home", "/tmp", "--model", "m-1"}
}

rr_execute :: proc(t: ^testing.T, verb: string, tail: []string, out: ^Report, a := context.allocator) -> (code: int, ok: bool) {
	req, kind := parse_request(verb, tail)
	if !testing.expectf(t, kind == .Ok, "%s argv %v", verb, kind) {return}
	bp: Bar_Ctx
	out^ = {}
	code = execute(req, rec_platform(&bp), a, out)
	return code, true
}

rr_run_tail :: proc(f: ^RR_Fixture) -> (tail: [15]string) {
	grant := rr_grant(f.exe)
	copy(tail[:5], []string{"--store", f.root, "--run-id", RR_RUN_TEXT, "--pause-uncertain"})
	copy(tail[5:], grant[:])
	tail[14] = "wf.json"
	return
}

rr_resume_tail :: proc(f: ^RR_Fixture) -> (tail: [13]string) {
	grant := rr_grant(f.exe)
	copy(tail[:4], []string{"--store", f.root, "--run-id", RR_RUN_TEXT})
	copy(tail[4:], grant[:])
	return
}

rr_hex :: proc(digest: [32]u8) -> string {
	d := digest
	buf: [64]u8
	n := hex_lower(buf[:], d[:])
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

// The complete decision for the one pending dispatch of the paused view.
rr_decision :: proc(f: ^RR_Fixture, head_revision: u64) -> (tail: [24]string) {
	first := f.paused.pending[0]
	grant := rr_grant(f.exe)
	copy(tail[:15], []string{
		"--store", f.root, "--run-id", RR_RUN_TEXT,
		"--revision", fmt.tprintf("%d", head_revision), "--digest", rr_hex(f.paused.digest),
		"--operation", rr_hex(first.item.id), "--dispatch-revision", fmt.tprintf("%d", first.item.dispatch_revision),
		"--dispatch-digest", rr_hex(first.digest), "--confirm-failure",
	})
	copy(tail[15:], grant[:])
	return
}

// Reopen by status and require the exact paused head and pending evidence.
rr_expect_paused :: proc(t: ^testing.T, f: ^RR_Fixture) {
	out: Report
	code, ok := rr_execute(t, "status", {"--store", f.root, "--run-id", RR_RUN_TEXT}, &out)
	if !ok || !testing.expectf(t, out.kind == .View_Report, "status %s", report_code(&out)) {return}
	v := out.view
	testing.expect(t, code == 0 && v.paused && !v.has_terminal)
	testing.expect(t, v.revision == f.paused.revision && v.digest == f.paused.digest && v.used == f.paused.used)
	testing.expect(t, v.pending_count == 1 && v.pending[0] == f.paused.pending[0])
}

// Start one version two run whose only child enters and is then lost.
rr_lost_effect :: proc(t: ^testing.T, f: ^RR_Fixture, root_buf, bin_buf: ^[posix.PATH_MAX + 1]u8) -> bool {
	f.root = fixture_store(t, root_buf, "/rh-recover-XXXXXX")
	f.bin = fixture_store(t, bin_buf, "/rh-recover-bin-XXXXXX")
	f.exe = strings.concatenate({f.bin, "/claude"}, context.temp_allocator)
	f.count = strings.concatenate({f.bin, "/launches"}, context.temp_allocator)
	script := strings.concatenate({"#!/bin/sh\necho launched >> '", f.count, "'\nexit 0\n"}, context.temp_allocator)
	if !testing.expect(t, os.write_entire_file(f.exe, transmute([]u8)script) == nil, "fixture executable") {return false}
	exec := strings.clone_to_cstring(f.exe, context.temp_allocator)
	if !testing.expect_value(t, posix.chmod(exec, {.IRUSR, .IWUSR, .IXUSR}), posix.result.OK) {return false}
	tail := rr_run_tail(f)
	out: Report
	_, ok := rr_execute(t, "run", tail[:], &out)
	if !ok || !testing.expectf(t, out.kind == .View_Report, "run %s", report_code(&out)) {return false}
	f.paused = out.view
	return testing.expect(t, out.view.paused && out.view.pending_count == 1) &&
		testing.expect_value(t, rr_launches(t, f), 1)
}

rr_remove_fixture :: proc(f: ^RR_Fixture) {
	for path in ([]string{f.exe, f.count}) {
		if path != "" {posix.unlink(strings.clone_to_cstring(path, context.temp_allocator))}
	}
	if f.bin != "" {posix.rmdir(strings.clone_to_cstring(f.bin, context.temp_allocator))}
}

@(test)
uncertain_recovery_keeps_fences_and_confirms_once :: proc(t: ^testing.T) {
	root_buf, bin_buf: [posix.PATH_MAX + 1]u8
	f: RR_Fixture
	defer rr_remove_fixture(&f)
	if !rr_lost_effect(t, &f, &root_buf, &bin_buf) {return}
	host_id := rr_identity(t, rr_path(&f, true, ""))
	run_id := rr_identity(t, rr_path(&f, false, ""))
	descriptors := rr_descriptors()

	resume := rr_resume_tail(&f)
	out: Report
	for _ in 0 ..< 2 {
		rr_expect_paused(t, &f)
		if _, ok := rr_execute(t, "resume", resume[:], &out); !ok {return}
		testing.expect(t, out.kind == .View_Report && out.view.paused && out.view.revision == f.paused.revision)
		testing.expect(t, out.view.digest == f.paused.digest)
	}

	// The surviving fences refuse creation of the same ID.
	create := rr_run_tail(&f)
	if _, ok := rr_execute(t, "run", create[:], &out); !ok {return}
	testing.expect(t, out.kind == .Error)
	testing.expect_value(t, report_code(&out), "stale_reserve")

	// A stale head appends nothing.
	stale := rr_decision(&f, f.paused.revision - 1)
	if _, ok := rr_execute(t, "reconcile", stale[:], &out); !ok {return}
	testing.expect_value(t, report_code(&out), "stale_validate")
	rr_expect_paused(t, &f)

	// Allocation failure before the decision releases everything.
	decision := rr_decision(&f, f.paused.revision)
	for at in 1 ..= RR_ALLOC_FAULTS {
		fa := Fail_Alloc_RH{fail_at = at}
		a := mem.Allocator{procedure = fail_alloc_rh, data = &fa}
		if _, ok := rr_execute(t, "reconcile", decision[:], &out, a); !ok {return}
		testing.expect(t, out.kind == .Error && fa.live == 0)
	}
	rr_expect_paused(t, &f)

	if _, ok := rr_execute(t, "reconcile", decision[:], &out); !ok {return}
	if !testing.expectf(t, out.kind == .View_Report, "reconcile %s", report_code(&out)) {return}
	failed := out.view
	testing.expect(t, out.reconciled && failed.has_terminal && failed.terminal.cause == .Failed)
	testing.expect(t, failed.terminal.decisive == f.paused.pending[0].item.key)
	testing.expect(t, failed.revision == f.paused.revision + 1 && failed.used == f.paused.used)

	// A repeat on the Failed run is refused and adds no decision.
	if _, ok := rr_execute(t, "reconcile", decision[:], &out); !ok {return}
	testing.expect_value(t, report_code(&out), "frozen_validate")
	if _, ok := rr_execute(t, "status", {"--store", f.root, "--run-id", RR_RUN_TEXT}, &out); !ok {return}
	testing.expect(t, out.kind == .View_Report && out.view.has_terminal)
	testing.expect(t, out.view.revision == failed.revision && out.view.digest == failed.digest && out.view.used == f.paused.used)

	testing.expect_value(t, rr_launches(t, &f), 1)
	testing.expect_value(t, rr_identity(t, rr_path(&f, true, "")), host_id)
	testing.expect_value(t, rr_identity(t, rr_path(&f, false, "")), run_id)
	testing.expect_value(t, rr_descriptors(), descriptors)

	// Damage beyond the first page publishes no row.
	page, reason := session_events(f.root, RR_RUN, 0, 1)
	testing.expect(t, reason == .None && page.count == 1 && page.has_more)
	journal := rr_path(&f, false, "/journal")
	original := rr_read(t, journal)
	damaged := make([]u8, len(original), context.temp_allocator)
	copy(damaged, original)
	damaged[len(damaged) - st.SEAL_BYTES - 1] ~= 1
	testing.expect(t, os.write_entire_file(journal, damaged) == nil)
	page, reason = session_events(f.root, RR_RUN, 0, 1)
	testing.expect(t, reason != .None && page.count == 0 && page.head_revision == 0)
	testing.expect_value(t, rr_read(t, journal), string(damaged))
}

@(test)
replaced_host_directory_refuses_reconcile_without_publication :: proc(t: ^testing.T) {
	root_buf, bin_buf: [posix.PATH_MAX + 1]u8
	f: RR_Fixture
	defer rr_remove_fixture(&f)
	if !rr_lost_effect(t, &f, &root_buf, &bin_buf) {return}
	host := rr_path(&f, true, "")
	receipt := rr_read(t, rr_path(&f, true, "/receipt"))
	journal := rr_read(t, rr_path(&f, false, "/journal"))

	decision := rr_decision(&f, f.paused.revision)
	req, kind := parse_request("reconcile", decision[:])
	if !testing.expect(t, kind == .Ok) {return}
	swap := RR_Swap{host = host, moved = strings.concatenate({host, ".moved"}, context.temp_allocator)}
	platform := rec_platform(&swap.bar)
	platform.ctx = &swap
	platform.now_ms = rr_swap_now
	out: Report
	_ = execute(req, platform, context.allocator, &out)
	if !testing.expect_value(t, swap.swaps, 1) {return}
	testing.expect_value(t, report_code(&out), "ownership_lost_validate")
	testing.expect(t, rec_hits(&swap.bar, .After_Dispatch) == 0 && rec_hits(&swap.bar, .After_Receipt_Commit) == 0)

	// The replacement received nothing. Restore the pinned directory.
	testing.expect_value(t, posix.rmdir(strings.clone_to_cstring(host, context.temp_allocator)), posix.result.OK)
	testing.expect(t, os.rename(swap.moved, host) == nil)
	testing.expect_value(t, rr_read(t, rr_path(&f, true, "/receipt")), receipt)
	testing.expect_value(t, rr_read(t, rr_path(&f, false, "/journal")), journal)
	rr_expect_paused(t, &f)
	testing.expect_value(t, rr_launches(t, &f), 1)
}
