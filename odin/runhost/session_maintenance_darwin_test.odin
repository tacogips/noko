#+test
#+build darwin
package runhost

// Maintenance over real private profiles and stores written by the production
// durable dispatch. Clocks, boot ids and faults are injected at private seams.
// Every path is a fresh synthetic directory below .raven.

import "core:fmt"
import "core:os"
import fr "../flowrun"
import rs "../runstate"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import lc "../localconfig"
import st "../runstore"
import sd "../sessiondirectory"

@(private = "file")
START :: u64(500)
@(private = "file")
LATE :: u64(1_000_000_000)

@(private = "file")
Mt_Ctx :: struct {
	using bar: Bar_Ctx, // bar_write reads the context as a Bar_Ctx
	now:       u64,
	boot:      u8,
	lose_lock: string, // store whose lock is replaced right after creation
	root:      string,
	fail_at:   Maybe(Maint_Point),
	steal:     bool, // reconcile from a second caller after discovery
	probe:     string, // store whose owner must be held at each mutation point
	owned:     int,
	unowned:   int,
	// Checked releases; release fail_at (one based) reports failure.
	count:     st.Release_Count,
	maintenance_probe: Maint_Probe,
	refuse_output: bool,
}

@(private = "file")
mt_now :: proc(ctx: rawptr) -> (u64, bool) {return (^Mt_Ctx)(ctx).now, true}
@(private = "file")
mt_boot :: proc(ctx: rawptr) -> ([16]u8, bool) {return arr16((^Mt_Ctx)(ctx).boot), true}

@(private = "file")
mt_path :: proc(format: string, args: ..any) -> cstring {
	return strings.clone_to_cstring(fmt.tprintf(format, ..args), context.temp_allocator)
}

@(private = "file")
mt_mkdir :: proc(t: ^testing.T, path: cstring) {
	testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK)
}

@(private = "file")
mt_put :: proc(t: ^testing.T, path: cstring, data: string) {
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return}
	defer posix.close(fd)
	testing.expect(t, write_all_fd(i32(fd), transmute([]u8)data))
}

@(private = "file")
mt_exists :: proc(path: cstring) -> bool {
	meta: posix.stat_t
	return posix.lstat(path, &meta) == .OK
}

// The producer loses its lock after the initial receipt, so the head stays
// nonterminal before any reservation.
@(private = "file")
mt_barrier :: proc(ctx: rawptr, point: Barrier_Point) {
	c := (^Mt_Ctx)(ctx)
	if point != .After_Create || c.lose_lock == "" {return}
	path := mt_path("%s/owner.lock", c.lose_lock)
	_ = posix.unlink(path)
	fd := posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd >= 0 {posix.close(fd)}
}

@(private = "file")
mt_write :: proc(ctx: rawptr, stream: fr.Stream, data: string) -> bool {
	c := (^Mt_Ctx)(ctx)
	if c.refuse_output && stream == .Out {return false}
	return bar_write(ctx, stream, data)
}

@(private = "file")
mt_platform :: proc(c: ^Mt_Ctx) -> Platform {
	return {
		ctx = c, write = mt_write, snapshot = bar_snapshot, arm = fake_arm, disarm = fake_disarm,
		signalled = fake_signalled, wait_ms = fake_wait, now_ms = mt_now, boot_uuid = mt_boot,
		barrier = mt_barrier, release_probe = {count = &c.count},
	}
}

@(private = "file")
Mt_Profile :: struct {
	root_buf:    [posix.PATH_MAX + 1]u8,
	root:        string,
	store, arts: string,
}

@(private = "file")
mt_profile :: proc(t: ^testing.T, p: ^Mt_Profile, suffix: string) {
	p.root = fixture_store(t, &p.root_buf, suffix)
	loc, lr := lc.resolve(p.root, "main")
	testing.expect_value(t, lr, lc.Reason.None)
	_, ir := lc.init(&loc)
	testing.expect_value(t, ir, lc.Reason.None)
	p.store = fmt.tprintf("%s/main/runs", p.root)
	p.arts = fmt.tprintf("%s/main/artifacts", p.root)
	for path in ([]string{p.store, p.arts}) {
		if !mt_exists(mt_path("%s", path)) {mt_mkdir(t, mt_path("%s", path))}
	}
}

@(private = "file")
mt_create :: proc(t: ^testing.T, p: ^Mt_Profile, id: string, nonterminal := false) {
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = START, 1
	if nonterminal {c.lose_lock = p.store}
	req, kind := parse_request("run", {"--store", p.store, "--run-id", id, "wf.json"})
	testing.expect(t, kind == .Ok)
	out: Report
	_ = execute(req, mt_platform(c), context.allocator, &out)
}

@(private = "file")
mt_hook :: proc(ctx: rawptr, point: Maint_Point, run_id: u64) -> bool {
	c := (^Mt_Ctx)(ctx)
	if c.steal && point == .Before_Owner {
		c.steal = false
		other := new(Mt_Ctx)
		defer free(other)
		other.now, other.boot = c.now, c.boot
		argv := []string{"reconcile", "--profile-dir", c.root, "--profile", "main", "--abandoned-after-hours", "0", "--apply"}
		_ = session_maintenance_run(argv, mt_platform(other), context.allocator)
	}
	if c.probe != "" && (point == .Before_Delete || point == .Before_Record) {
		fd, device, inode, _ := walk_root(c.probe)
		owner: st.Owner
		token, status := st.acquire_existing(&owner, fd, device, inode)
		if status.reason == .Busy {c.owned += 1} else {c.unowned += 1}
		if status.reason == .None {_ = st.close(&owner, token)}
		close_fd(fd)
	}
	want, fails := c.fail_at.?
	return !fails || want != point
}

@(private = "file")
mt_run :: proc(c: ^Mt_Ctx, p: ^Mt_Profile, verb: string, extra: ..string) -> int {
	c.cap = {}
	c.root = p.root
	argv := [24]string{0 = verb, 1 = "--profile-dir", 2 = p.root, 3 = "--profile", 4 = "main"}
	if len(extra) > len(argv)-5 {return -1}
	copy(argv[5:], extra)
	return session_maintenance_run(argv[:5+len(extra)], mt_platform(c), context.allocator, mt_hook, c, c.maintenance_probe)
}

@(private = "file")
mt_out :: proc(c: ^Mt_Ctx) -> string {return string(c.cap.out_buf[:c.cap.out_n])}

@(private = "file")
mt_row :: proc(applied: bool, reason: string) -> string {
	return fmt.tprintf("{{\"sessions\":[{{\"sessionId\":\"7\",\"applied\":%v,\"reason\":\"%s\"}}]}}\n", applied, reason)
}

@(private = "file")
mt_revision :: proc(t: ^testing.T, p: ^Mt_Profile, id: u64, want: u64) {
	receipt, reason := session_read(p.store, id)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect_value(t, receipt.revision, want)
}

// The history of a pruned run still reopens.
@(private = "file")
mt_revision_kept :: proc(t: ^testing.T, p: ^Mt_Profile, id: u64) {
	receipt, reason := session_read(p.store, id)
	testing.expect_value(t, reason, st.Reason.None)
	testing.expect(t, receipt.revision > 1)
}

@(test)
session_maintenance_reconcile_settles_one_expired_run_once ::proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-rec-XXXXXX")
	mt_create(t, p, "7", nonterminal = true)
	mt_revision(t, p, 7, 1)
	c := new(Mt_Ctx)
	defer free(c)
	c.boot = 1

	// Old enough but the deadline has not passed.
	c.now = START + 1
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0", "--apply"), 0)
	testing.expect_value(t, mt_out(c), mt_row(false, "protected"))
	// Expired deadline, but younger than the requested age.
	c.now = LATE
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "1000", "--apply"), 0)
	testing.expect_value(t, mt_out(c), mt_row(false, "protected"))
	// Another boot proves no age.
	c.boot = 2
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0", "--apply"), 0)
	testing.expect_value(t, mt_out(c), mt_row(false, "protected"))
	c.boot = 1
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_row(false, "candidate"))
	mt_revision(t, p, 7, 1)

	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0", "--apply"), 0)
	testing.expect_value(t, mt_out(c), mt_row(true, "reconciled"))
	mt_revision(t, p, 7, 2)
	for _ in 0 ..< 2 {
		testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0", "--apply"), 0)
		testing.expect_value(t, mt_out(c), mt_row(false, "protected"))
		mt_revision(t, p, 7, 2)
	}
	page, reason := session_directory(p.store, {op = .List, limit = 10}, context.allocator)
	testing.expect_value(t, reason, sd.Reason.None)
	testing.expect_value(t, page.items[0].status, sd.Status.Failed)
	mt_uncertain_cleanup(t)
}

@(test)
session_maintenance_reconcile_refuses_contention_and_changed_heads :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-race-XXXXXX")
	mt_create(t, p, "7", nonterminal = true)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1

	fd, device, inode, wr := walk_root(p.store)
	testing.expect_value(t, wr, st.Reason.None)
	owner: st.Owner
	token, status := st.acquire_existing(&owner, fd, device, inode)
	testing.expect_value(t, status.reason, st.Reason.None)
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0", "--apply"), 1)
	testing.expect_value(t, mt_out(c), mt_row(false, "locked"))
	_ = st.close(&owner, token)
	close_fd(fd)
	mt_revision(t, p, 7, 1)

	// A second caller wins between discovery and ownership.
	c.steal = true
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0", "--apply"), 1)
	testing.expect_value(t, mt_out(c), mt_row(false, "changed"))
	mt_revision(t, p, 7, 2)

	// A missing lock is never created.
	lock := mt_path("%s/owner.lock", p.store)
	testing.expect(t, posix.unlink(lock) == .OK)
	testing.expect_value(t, mt_run(c, p, "reconcile", "--apply"), 1)
	testing.expect(t, !mt_exists(lock))
}

@(test)
session_maintenance_refuses_bad_arguments_before_reading :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	p.root = "/nonexistent-noko-maintenance"
	c := new(Mt_Ctx)
	defer free(c)
	for extra in ([][]string{{"--scope", "user"}, {"--scope=project"}}) {
		testing.expect_value(t, mt_run(c, p, "prune", ..extra), 2)
		testing.expect_value(t, mt_out(c), "")
		testing.expect_value(t, string(c.cap.err_buf[:c.cap.err_n]), MAINT_SCOPE_MESSAGE)
	}
	for extra in ([][]string{
		{"--session-store", "x"}, {"--artifact-root", "x"}, {"--max-families", "0"},
		{"--retention-hours", "01"}, {"--retention-hours", "18446744073709551615"},
		{"--dry-run", "--dry-run"}, {"--apply"}, {"--output", "text"}, {"--workflow-id", "a", "--workflow-id", "a"},
	}) {
		testing.expect_value(t, mt_run(c, p, "prune", ..extra), 2)
		testing.expect_value(t, mt_out(c), "")
	}
	testing.expect_value(t, mt_run(c, p, "reconcile", "--session", "1", "--session", "1"), 2)
	testing.expect_value(t, session_maintenance_run({"prune", "--help"}, mt_platform(c), context.allocator), 0)
	testing.expect(t, strings.contains(mt_out(c), "--scope is not accepted"))
	testing.expect(t, strings.contains(mt_out(c), "skippedArtifacts"))
}

@(private = "file")
mt_artifact :: proc(t: ^testing.T, p: ^Mt_Profile, id: string, owner: string) {
	mt_mkdir(t, mt_path("%s/%s", p.arts, id))
	mt_mkdir(t, mt_path("%s/%s/nested", p.arts, id))
	mt_put(t, mt_path("%s/%s/nested/payload", p.arts, id), "keep\x00bytes")
	if owner == "" {return}
	mt_put(t, mt_path("%s/%s/.noko-artifact-owner.json", p.arts, id),
		fmt.tprintf("{{\"version\":1,\"sessionId\":\"%s\",\"sessionStore\":\"%s\"}}", id, owner))
}

@(private = "file")
mt_report :: proc(p: ^Mt_Profile, dry: bool, selected, removed, pending: int, kept := "") -> string {
	skips := ""
	if kept != "" {
		skips = fmt.tprintf(",\"skippedArtifacts\":[{{\"sessionId\":\"1\",\"path\":\"%s/1\",\"reason\":\"%s\"}}]", p.arts, kept)
	}
	return fmt.tprintf("{{\"dryRun\":%v,\"deletedFamilies\":0,\"selectedArtifacts\":%d,\"removedArtifacts\":%d,\"pendingCleanup\":%d%s}}\n",
		dry, selected, removed, pending, skips)
}

@(test)
session_maintenance_prune_removes_only_owned_artifacts_and_keeps_history :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-prune-XXXXXX")
	for id in ([]string{"1", "2", "3"}) {mt_create(t, p, id)}
	mt_create(t, p, "4", nonterminal = true)
	mt_artifact(t, p, "1", "/another/store")
	mt_artifact(t, p, "2", p.store)
	mt_artifact(t, p, "3", "")
	mt_artifact(t, p, "4", p.store)
	sentinel := mt_path("%s/unrelated", p.arts)
	mt_put(t, sentinel, "sentinel")
	before, br := session_read(p.store, 2)
	testing.expect_value(t, br, st.Reason.None)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	flags := []string{"--retention-hours", "0", "--max-families", "1"}
	other_store := "artifactOwnedByAnotherStore"

	testing.expect_value(t, mt_run(c, p, "prune", "--dry-run", "--retention-hours", "0", "--max-families", "1"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, true, 1, 0, 1, other_store))
	testing.expect(t, mt_exists(mt_path("%s/2/nested/payload", p.arts)))
	testing.expect(t, !mt_exists(mt_path("%s/.noko-kept-0000000000000001", p.store)))

	// The kept entry does not spend the limit of one.
	testing.expect_value(t, mt_run(c, p, "prune", ..flags), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 1, 1, other_store))
	testing.expect(t, !mt_exists(mt_path("%s/2", p.arts)))
	for path in ([]cstring{
		mt_path("%s/1/nested/payload", p.arts), mt_path("%s/3/nested/payload", p.arts),
		mt_path("%s/4/nested/payload", p.arts), sentinel,
	}) {
		testing.expect(t, mt_exists(path))
	}
	after, ar := session_read(p.store, 2)
	testing.expect_value(t, ar, st.Reason.None)
	testing.expect(t, after == before)

	// The next eligible family follows, and reopen still lists the kept one.
	testing.expect_value(t, mt_run(c, p, "prune", ..flags), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 1, 1, other_store))
	testing.expect(t, !mt_exists(mt_path("%s/3", p.arts)))

	// A changed artifact root keeps the old location listed and untouched.
	loc, _ := lc.resolve(p.root, "main")
	_, sr := lc.set(&loc, .Artifact_Root, "other", 1)
	testing.expect_value(t, sr, lc.Reason.None)
	testing.expect_value(t, mt_run(c, p, "prune", ..flags), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 1, other_store))
	testing.expect(t, mt_exists(mt_path("%s/1/nested/payload", p.arts)))

	// Only confirmed absence clears it.
	testing.expect(t, posix.unlink(mt_path("%s/1/nested/payload", p.arts)) == .OK)
	testing.expect(t, posix.unlink(mt_path("%s/1/.noko-artifact-owner.json", p.arts)) == .OK)
	testing.expect(t, posix.rmdir(mt_path("%s/1/nested", p.arts)) == .OK)
	testing.expect(t, posix.rmdir(mt_path("%s/1", p.arts)) == .OK)
	testing.expect_value(t, mt_run(c, p, "prune", ..flags), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))
	testing.expect(t, !mt_exists(mt_path("%s/.noko-kept-0000000000000001", p.store)))
}

@(test)
session_maintenance_prune_honors_workflow_selectors_age_and_boot :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-select-XXXXXX")
	mt_create(t, p, "1")
	mt_artifact(t, p, "1", p.store)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	payload := mt_path("%s/1/nested/payload", p.arts)

	// "test" is the id of the workflow that bar_snapshot serves.
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0", "--workflow-id", "absent"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "1000"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))
	c.boot = 2
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))
	testing.expect(t, mt_exists(payload))

	c.boot = 1
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0", "--workflow-id", "test"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 1, 0))
	testing.expect(t, !mt_exists(mt_path("%s/1", p.arts)))
	mt_revision_kept(t, p, 1)
}

@(test)
session_maintenance_prune_marker_and_layout_refusals :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-mark-XXXXXX")
	mt_create(t, p, "1")
	mt_artifact(t, p, "1", "")
	mt_put(t, mt_path("%s/1/.noko-artifact-owner.json", p.arts), "{")
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 1, "artifactOwnerUnreadable"))
	testing.expect(t, mt_exists(mt_path("%s/1/nested/payload", p.arts)))
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0", "--workflow-id", "absent"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 1, "artifactOwnerUnreadable"))

	// An unmarked directory outside the default layout is not owned.
	loc, _ := lc.resolve(p.root, "main")
	_, sr := lc.set(&loc, .Artifact_Root, "custom", 1)
	testing.expect_value(t, sr, lc.Reason.None)
	custom := new(Mt_Profile)
	defer free(custom)
	custom.root, custom.store = p.root, p.store
	custom.arts = fmt.tprintf("%s/main/custom", p.root)
	mt_mkdir(t, mt_path("%s", custom.arts))
	mt_artifact(t, custom, "1", "")
	testing.expect_value(t, mt_run(c, custom, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(custom, false, 0, 0, 1, "artifactRootNotBoundToStore"))
	testing.expect(t, mt_exists(mt_path("%s/1/nested/payload", custom.arts)))
}

@(test)
session_maintenance_prune_keeps_pending_cleanup_across_a_root_change :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-move-XXXXXX")
	mt_create(t, p, "1")
	mt_artifact(t, p, "1", p.store)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	c.fail_at = .Before_Delete
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	c.fail_at = nil
	record := mt_path("%s/.noko-cleanup-0000000000000001", p.store)
	staged := mt_path("%s/.noko-quarantine-0000000000000001/nested/payload", p.arts)

	// The staged files are outside the new root, so their absence is unproven.
	loc, _ := lc.resolve(p.root, "main")
	_, sr := lc.set(&loc, .Artifact_Root, "other", 1)
	testing.expect_value(t, sr, lc.Reason.None)
	mt_mkdir(t, mt_path("%s/main/other", p.root))
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 1))
	testing.expect(t, mt_exists(record))
	testing.expect(t, mt_exists(staged))

	// A malformed intent is kept too, even when this root holds nothing for it.
	testing.expect(t, posix.unlink(record) == .OK)
	mt_put(t, record, "x")
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 1))
	testing.expect(t, mt_exists(record))
	testing.expect(t, mt_exists(staged))
}

@(test)
session_maintenance_prune_mutates_only_under_the_store_owner :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-owner-XXXXXX")
	for id in ([]string{"1", "2"}) {mt_create(t, p, id)}
	mt_artifact(t, p, "1", "/another/store")
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	c.probe = p.store

	// Writing a kept location.
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 1, "artifactOwnedByAnotherStore"))
	testing.expect_value(t, c.owned, 1)

	// Removing the directory and then clearing its kept location.
	marker := mt_path("%s/1/.noko-artifact-owner.json", p.arts)
	testing.expect(t, posix.unlink(marker) == .OK)
	mt_put(t, marker, fmt.tprintf("{{\"version\":1,\"sessionId\":\"1\",\"sessionStore\":\"%s\"}}", p.store))
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 1, 0))
	testing.expect_value(t, c.owned, 3)

	// Resuming an interrupted cleanup.
	mt_artifact(t, p, "2", p.store)
	c.fail_at = .Before_Delete
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	testing.expect_value(t, c.owned, 4)
	c.fail_at = nil
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 1, 0))
	testing.expect_value(t, c.owned, 5)
	testing.expect_value(t, c.unowned, 0)
}

@(test)
session_maintenance_prune_rolls_back_and_resumes_without_following_links ::proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-fault-XXXXXX")
	mt_create(t, p, "1")
	mt_artifact(t, p, "1", p.store)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	payload := mt_path("%s/1/nested/payload", p.arts)

	// A link anywhere in the tree refuses before anything moves.
	link := mt_path("%s/1/nested/link", p.arts)
	testing.expect(t, posix.symlink(mt_path("%s", p.store), link) == .OK)
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 0, 1))
	testing.expect(t, mt_exists(payload))
	testing.expect(t, posix.unlink(link) == .OK)

	for point in ([]Maint_Point{.After_Intent, .After_Stage}) {
		c.fail_at = point
		testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
		testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 0, 1))
		testing.expect(t, mt_exists(payload))
		testing.expect(t, !mt_exists(mt_path("%s/.noko-cleanup-0000000000000001", p.store)))
	}

	c.fail_at = .Before_Delete
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 0, 1))
	staged := mt_path("%s/.noko-quarantine-0000000000000001/nested/payload", p.arts)
	testing.expect(t, mt_exists(staged))
	c.fail_at = nil
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 1, 0))
	testing.expect(t, !mt_exists(staged))
	testing.expect(t, !mt_exists(mt_path("%s/.noko-cleanup-0000000000000001", p.store)))
	_, reason := session_read(p.store, 1)
	testing.expect_value(t, reason, st.Reason.None)
}

@(private = "file")
MT_RELEASE_ERROR :: "noko session: error: release failed\n"

// One maintenance call whose release fail_at reports failure; zero fails none.
// Returns the exit and the releases it made.
@(private = "file")
mt_faulted :: proc(c: ^Mt_Ctx, p: ^Mt_Profile, fail_at: int, verb: string, extra: ..string) -> (code, releases: int) {
	c.count = {fail_at = fail_at}
	code = mt_run(c, p, verb, ..extra)
	return code, c.count.calls
}

@(private = "file")
mt_err :: proc(c: ^Mt_Ctx) -> string {return string(c.cap.err_buf[:c.cap.err_n])}

// The last release of a session is its store root, so the count of a clean
// call names it in an equal call.
@(test)
maintenance_release_failure_stops_reconcile_and_keeps_a_confirmed_row :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-relrec-XXXXXX")
	mt_create(t, p, "7", nonterminal = true)
	q := new(Mt_Profile)
	defer free(q)
	mt_profile(t, q, "/rh-mt-relapp-XXXXXX")
	mt_create(t, q, "7", nonterminal = true)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	preview := []string{"--abandoned-after-hours", "0"}
	apply := []string{"--abandoned-after-hours", "0", "--apply"}

	code, releases := mt_faulted(c, p, 0, "reconcile", ..preview)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, mt_out(c), mt_row(false, "candidate"))
	code, _ = mt_faulted(c, p, releases, "reconcile", ..preview)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, mt_out(c), "{\"sessions\":[]}\n")
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	mt_revision(t, p, 7, 1)

	// A locked run that does not release is a failure, not a locked row.
	fd, device, inode, _ := walk_root(p.store)
	owner: st.Owner
	token, status := st.acquire_existing(&owner, fd, device, inode)
	testing.expect_value(t, status.reason, st.Reason.None)
	code, releases = mt_faulted(c, p, 1, "reconcile", ..apply)
	testing.expect(t, code == 1 && releases == 1)
	testing.expect_value(t, mt_out(c), "{\"sessions\":[]}\n")
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	_ = st.close(&owner, token)
	close_fd(fd)
	mt_revision(t, p, 7, 1)

	// The clean apply on one store counts the releases for the other.
	code, releases = mt_faulted(c, p, 0, "reconcile", ..apply)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, mt_out(c), mt_row(true, "reconciled"))
	code, _ = mt_faulted(c, q, releases, "reconcile", ..apply)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, mt_out(c), mt_row(true, "reconciled"))
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	mt_revision(t, q, 7, 2)
	code, _ = mt_faulted(c, q, 0, "reconcile", ..apply)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, mt_out(c), mt_row(false, "protected"))
	mt_revision(t, q, 7, 2)
	mt_raw_reconcile(t, p, c)
}

// A preview loads the run twice around the sweep, whose owner close releases
// two descriptors. An apply that removes loads it once more.
@(test)
maintenance_release_failure_stops_prune_before_the_next_action :: proc(t: ^testing.T) {
	p := new(Mt_Profile)
	defer free(p)
	mt_profile(t, p, "/rh-mt-relprune-XXXXXX")
	mt_create(t, p, "1")
	mt_artifact(t, p, "1", p.store)
	c := new(Mt_Ctx)
	defer free(c)
	c.now, c.boot = LATE, 1
	payload := mt_path("%s/1/nested/payload", p.arts)
	preview := []string{"--dry-run", "--retention-hours", "0"}
	apply := []string{"--retention-hours", "0"}

	code, both := mt_faulted(c, p, 0, "prune", ..preview)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, mt_out(c), mt_report(p, true, 1, 0, 0))
	if !testing.expect(t, both > 2 && both % 2 == 0) {return}
	load := (both - 2) / 2
	// The first eligibility read, the sweep and the second read.
	for k in ([3]int{load, load + 2, both}) {
		code, _ = mt_faulted(c, p, k, "prune", ..apply)
		testing.expectf(t, code == 1, "release %d exits zero", k)
		testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))
		testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
		testing.expect(t, mt_exists(payload))
	}

	// The removal session: the artifact is gone once and stays reported.
	code, _ = mt_faulted(c, p, both + load, "prune", ..apply)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 1, 0))
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	testing.expect(t, !mt_exists(payload))
	code, _ = mt_faulted(c, p, 0, "prune", ..apply)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))

	// A kept location: the record and its row survive the failed owner close.
	q := new(Mt_Profile)
	defer free(q)
	mt_profile(t, q, "/rh-mt-relkeep-XXXXXX")
	mt_create(t, q, "1")
	mt_artifact(t, q, "1", "/another/store")
	kept := "artifactOwnedByAnotherStore"
	code, both = mt_faulted(c, q, 0, "prune", ..preview)
	testing.expect_value(t, code, 0)
	code, _ = mt_faulted(c, q, both + 2, "prune", ..apply)
	testing.expect_value(t, code, 1)
	testing.expect_value(t, mt_out(c), mt_report(q, false, 0, 0, 1, kept))
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	testing.expect(t, mt_exists(mt_path("%s/.noko-kept-0000000000000001", q.store)))
	code, _ = mt_faulted(c, q, 0, "prune", ..apply)
	testing.expect_value(t, code, 0)
	testing.expect_value(t, mt_out(c), mt_report(q, false, 0, 0, 1, kept))
	mt_raw_prune(t)
	mt_raw_early(t)
}

@(private = "file")
Mt_Journal :: struct {
	last: u64,
	digest: st.Digest,
	events, timeouts: int,
	bad: bool,
}

@(private = "file")
mt_record :: proc(ctx: rawptr, revision: u64, digest: st.Digest, record: ^rs.Record) {
	j := (^Mt_Journal)(ctx)
	if revision != j.last+1 || (record == nil) != (revision == 1) {j.bad = true}
	j.last, j.digest = revision, digest
	if record != nil {
		j.events += 1
		if record.terminal.cause == .Timeout {j.timeouts += 1}
	}
}

@(private = "file")
mt_selected_head :: proc(t: ^testing.T, p: ^Mt_Profile, identity: rs.Identity) -> st.Summary {
	fd, device, inode, walk := walk_root(p.store)
	if !testing.expect_value(t, walk, st.Reason.None) {return {}}
	defer testing.expect_value(t, posix.close(posix.FD(fd)), posix.result.OK)
	owner: st.Owner
	token, acquired := st.acquire_existing(&owner, fd, device, inode)
	if !testing.expect_value(t, acquired.reason, st.Reason.None) {return {}}
	defer testing.expect_value(t, st.close(&owner, token).reason, st.Reason.None)
	head, inspected := st.inspect(&owner, token, identity, 0, {})
	testing.expect_value(t, inspected.reason, st.Reason.None)
	journal: Mt_Journal
	_, replay, read := st.committed(fd, identity.run_id, observe = mt_record, observe_ctx = &journal)
	testing.expect_value(t, read.reason, st.Reason.None)
	testing.expect_value(t, head, replay)
	timed_out := head.terminal.cause == .Timeout
	testing.expect(t, !journal.bad && journal.last == head.revision && journal.digest == head.digest)
	testing.expect(t, journal.events == (1 if timed_out else 0) && journal.timeouts == journal.events)
	return head
}

@(private = "file")
mt_receipt_bytes :: proc(t: ^testing.T, p: ^Mt_Profile) -> [RECEIPT_BYTES]u8 {
	bytes: [RECEIPT_BYTES]u8
	fd := posix.open(mt_path("%s/h-0000000000000007/receipt", p.store), {.NOFOLLOW})
	if !testing.expect(t, fd >= 0) {return bytes}
	defer testing.expect_value(t, posix.close(fd), posix.result.OK)
	n, read := read_exact_fd(i32(fd), bytes[:])
	end: [1]u8
	more, eof := read_exact_fd(i32(fd), end[:])
	testing.expect(t, read && eof && n == len(bytes) && more == 0)
	return bytes
}

@(private = "file")
mt_uncertain_cleanup :: proc(t: ^testing.T) {
	p, perr := new(Mt_Profile)
	if !testing.expect(t, perr == nil && p != nil) {return}
	defer free(p)
	c, cerr := new(Mt_Ctx)
	if !testing.expect(t, cerr == nil && c != nil) {return}
	defer free(c)
	c.now, c.boot = LATE, 1
	apply := []string{"--abandoned-after-hours", "0", "--apply"}
	primary :: "noko session: error: uncertain or failed commit\n"
	original, timeout: st.Summary
	for cut in Maint_Recovery_Cut {
		for fail_release in ([2]bool{false, true}) {
			if cut == .None && fail_release {continue} // confirmed late failure has its own test
			p^ = {}
			mt_profile(t, p, "/rh-mt-uncertain-XXXXXX")
			defer testing.expect(t, os.remove_all(p.root) == nil)
			mt_create(t, p, "7", nonterminal = true)
			mt_create(t, p, "8", nonterminal = true)
			receipt := mt_receipt_bytes(t, p)
			decoded, valid := decode_receipt(receipt[:])
			if !testing.expect(t, valid && decoded.revision == 1) {return}
			header, _, _, _, bound := decode_binding_any(decoded.binding[:])
			if !testing.expect(t, bound && header.identity.run_id == 7) {return}
			before := mt_selected_head(t, p, header.identity)
			probe := Maint_Recovery_Probe{id = 7, cut = cut}
			c.maintenance_probe = {recovery = &probe}
			if cut == .None {
				original = before
				code, _ := mt_faulted(c, p, 0, "reconcile", "--session", "7", "--abandoned-after-hours", "0", "--apply")
				testing.expect_value(t, code, 0)
				testing.expect_value(t, mt_out(c), mt_row(true, "reconciled"))
				timeout = mt_selected_head(t, p, header.identity)
				testing.expect(t, timeout.revision == 2 && timeout.terminal.cause == .Timeout)
			} else {
				testing.expect_value(t, before, original)
				ordinal := 0
				if fail_release {ordinal = 4 if cut == .Before_Selection else 8}
				code, releases := mt_faulted(c, p, ordinal, "reconcile", ..apply)
				testing.expect_value(t, code, 1)
				testing.expect_value(t, releases, 4 if cut == .Before_Selection else 8)
				testing.expect_value(t, mt_out(c), "{\"sessions\":[]}\n")
				testing.expect_value(t, mt_err(c), primary + MT_RELEASE_ERROR if fail_release else primary)
				testing.expect_value(t, mt_receipt_bytes(t, p), receipt)
				want := original if cut == .Before_Selection else timeout
				for _ in 0 ..< 2 {
					testing.expect_value(t, mt_selected_head(t, p, header.identity), want)
					selected_receipt, reason := session_read(p.store, 7)
					if cut == .Before_Selection {
						testing.expect(t, reason == .None && selected_receipt == decoded)
					} else {
						testing.expect_value(t, reason, st.Reason.Bad_Result)
					}
				}
			}
			testing.expect_value(t, probe.calls, 1)
			c.maintenance_probe = {}
			mt_revision(t, p, 8, 1)
			testing.expect_value(t, cr_open_under(p.root), 0)
		}
	}
}

@(private = "file")
mt_raw_reconcile :: proc(t: ^testing.T, p: ^Mt_Profile, c: ^Mt_Ctx) {
	flags := []string{"--abandoned-after-hours", "0", "--apply"}
	// The expired run takes three root walks: outer, session, and precommit.
	fresh, err := new(Mt_Profile)
	if !testing.expect(t, err == nil && fresh != nil) {return}
	defer free(fresh)
	mt_profile(t, fresh, "/rh-mt-raw-recheck-XXXXXX")
	defer testing.expect(t, os.remove_all(fresh.root) == nil)
	mt_create(t, fresh, "7", nonterminal = true)
	raw := Maint_Raw_Release{site = .Recheck, at = 1}
	c.maintenance_probe = {raw = &raw}
	testing.expect_value(t, mt_run(c, fresh, "reconcile", ..flags), 1)
	testing.expect_value(t, raw.calls[.Walk_Parent], 3*strings.count(fresh.store, "/"))
	testing.expect(t, raw.hits == 1 && raw.native_failures == 0 && raw.calls[.Recheck] == 1)
	testing.expect_value(t, mt_out(c), "{\"sessions\":[]}\n")
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	mt_revision(t, fresh, 7, 1)
	testing.expect_value(t, cr_open_under(fresh.root), 0)

	for site in ([4]Maint_Release_Site{.Discovery, .Scan, .Store_Root, .Walk_Parent}) {
		raw = {site = site, at = 1}
		c.refuse_output = site == .Store_Root
		testing.expect_value(t, mt_run(c, p, "reconcile", ..flags), 1)
		testing.expect(t, raw.hits == 1 && raw.native_failures == 0)
		testing.expect_value(t, raw.calls[site], 1 if site != .Walk_Parent else raw.at)
		if site == .Store_Root {
			testing.expect_value(t, mt_err(c), "noko session: error: write failed\n" + MT_RELEASE_ERROR)
		} else {
			testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
		}
		testing.expect_value(t, mt_out(c), "{\"sessions\":[]}\n" if site == .Discovery else "")
		testing.expect_value(t, cr_open_under(p.root), 0)
		mt_revision(t, p, 7, 2)
	}
	c.maintenance_probe, c.refuse_output = {}, false
}

@(private = "file")
mt_raw_prune :: proc(t: ^testing.T) {
	c, cerr := new(Mt_Ctx)
	if !testing.expect(t, cerr == nil && c != nil) {return}
	defer free(c)
	p, perr := new(Mt_Profile)
	if !testing.expect(t, perr == nil && p != nil) {return}
	defer free(p)
	c.now, c.boot = LATE, 1
	// The fixture has one nested artifact directory and exactly one selected run.
	attempts := #partial [Maint_Release_Site]int{
		.Prune_Binding = 1, .Artifact_Root = 1, .Store_Root = 1, .Scan = 1,
		.Discovery = 3, .Recheck = 1, .Marker = 2, .Tree_Child = 2,
		.Tree_Scan = 4, .Preflight = 1, .Staged = 1,
	}
	for site in Maint_Release_Site {
		if site != .Walk_Parent && attempts[site] == 0 {continue}
		limit := attempts[site]
		for at := 0; at <= limit; at += 1 {
			p^ = {}
			mt_profile(t, p, "/rh-mt-raw-prune-XXXXXX")
			defer testing.expect(t, os.remove_all(p.root) == nil)
			mt_create(t, p, "1")
			mt_artifact(t, p, "1", p.store)
			store_walk, art_walk := strings.count(p.store, "/"), strings.count(p.arts, "/")
			root_walks := 5*store_walk + art_walk
			if site == .Walk_Parent {limit = root_walks}
			history, read := session_read(p.store, 1)
			testing.expect_value(t, read, st.Reason.None)
			raw := Maint_Raw_Release{site = site, at = at}
			c.maintenance_probe = {raw = &raw}
			code := mt_run(c, p, "prune", "--retention-hours", "0")
			c.maintenance_probe = {}
			testing.expect_value(t, raw.native_failures, 0)
			if at == 0 {
				testing.expect_value(t, code, 0)
				testing.expect_value(t, mt_err(c), "")
				testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 1, 0))
				want := attempts
				want[.Walk_Parent] = root_walks
				testing.expect_value(t, raw.calls, want)
			} else {
				testing.expectf(t, code == 1 && raw.hits == 1 && raw.calls[site] >= at,
					"%v occurrence %d: %v, %q", site, at, raw, mt_err(c))
				testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
				row := mt_report(p, false, 0, 0, 0)
				switch site {
				case .Prune_Binding, .Scan: row = ""
				case .Store_Root, .Artifact_Root: row = mt_report(p, false, 1, 1, 0)
				case .Discovery:
					if at == 3 {row = mt_report(p, false, 1, 0, 0)}
				case .Marker:
					if at == 2 {row = mt_report(p, false, 1, 0, 1)}
				case .Walk_Parent:
					if at <= store_walk+art_walk {row = ""}
					if at > 3*store_walk+art_walk {row = mt_report(p, false, 1, 0, 0)}
					if at > 4*store_walk+art_walk {row = mt_report(p, false, 1, 0, 1)}
				case .Recheck, .Tree_Child, .Tree_Scan, .Staged, .Preflight:
					row = mt_report(p, false, 1, 0, 1)
				case .Walk_Rejected_Child, .Walk_Unwind, .Rejected_Root, .Named_Refused, .Tree_Refused, .Scan_Refused:
				}
				testing.expectf(t, mt_out(c) == row, "%v occurrence %d: got %q, want %q", site, at, mt_out(c), row)
			}
			after, reason := session_read(p.store, 1)
			testing.expect(t, reason == .None && after == history)
			testing.expect_value(t, cr_open_under(p.root), 0)
			// A late close can leave staged work resumable. History never changes.
			if at > 0 {
				testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
				testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 0)
				testing.expect_value(t, mt_out(c), mt_report(p, false, 0, 0, 0))
			}
		}
	}
}

@(private = "file")
mt_raw_early :: proc(t: ^testing.T) {
	p, err := new(Mt_Profile)
	if !testing.expect(t, err == nil && p != nil) {return}
	defer free(p)
	c, cerr := new(Mt_Ctx)
	if !testing.expect(t, cerr == nil && c != nil) {return}
	defer free(c)
	c.now, c.boot = LATE, 1
	mt_profile(t, p, "/rh-mt-raw-early-XXXXXX")
	defer testing.expect(t, os.remove_all(p.root) == nil)
	mt_create(t, p, "1")
	mt_create(t, p, "2")
	mt_artifact(t, p, "1", p.store)
	mt_artifact(t, p, "2", p.store)
	root, device, inode, opened := walk_root(p.store)
	if !testing.expect_value(t, opened, st.Reason.None) {return}
	defer testing.expect_value(t, posix.close(posix.FD(root)), posix.result.OK)

	m, merr := new(Maint)
	if !testing.expect(t, merr == nil && m != nil) {return}
	defer free(m)
	raw := Maint_Raw_Release{}
	m.store, m.device, m.inode, m.probe = p.store, device, inode, {raw = &raw}
	actual, shared: Directory_Set
	testing.expect_value(t, maint_scan(m, root, &actual), sd.Reason.None)
	testing.expect_value(t, directory_scan(root, &shared), sd.Reason.None)
	testing.expect_value(t, actual, shared)

	// An input whose run directory and host directory no longer pair.
	testing.expect_value(t, posix.renameat(posix.FD(root), "h-0000000000000002", posix.FD(root), "aside"), posix.result.OK)
	testing.expect_value(t, maint_scan(m, root, &actual), sd.Reason.Unavailable)
	testing.expect_value(t, directory_scan(root, &shared), sd.Reason.Unavailable)
	testing.expect_value(t, actual, shared)
	testing.expect_value(t, posix.renameat(posix.FD(root), "aside", posix.FD(root), "h-0000000000000002"), posix.result.OK)

	// A refused binding owns a directory only until the check returns.
	testing.expect_value(t, posix.mkdirat(posix.FD(root), "refused", {.IRUSR, .IXUSR}), posix.result.OK)
	raw = {site = .Named_Refused, at = 1}
	fd, reason := maint_open_dir(m, root, "refused")
	testing.expect(t, reason == .Policy && fd < 0 && m.release_failed && raw.hits == 1)
	testing.expect_value(t, posix.unlinkat(posix.FD(root), "refused", {.REMOVEDIR}), posix.result.OK)

	// A different root inode must close before any session can take ownership.
	m.release_failed = false
	m.inode = 0
	raw = {site = .Rejected_Root, at = 1}
	s: Session
	testing.expect_value(t, maint_open(m, &s, "h-0000000000000001", 1), Maint_Load.Failed)
	testing.expect(t, m.release_failed && raw.hits == 1)
	testing.expect_value(t, cr_open_under(p.root), 1)

	for site in ([2]Maint_Release_Site{.Scan_Refused, .Tree_Refused}) {
		raw = {site = site, at = 1}
		c.maintenance_probe = {raw = &raw, refuse_stream = site}
		testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
		testing.expect(t, raw.hits == 1 && raw.calls[site] == 1 && raw.native_failures == 0)
		want := MT_RELEASE_ERROR
		if site == .Scan_Refused {want = "noko session: error: incomplete or oversized run store\n" + MT_RELEASE_ERROR}
		testing.expect_value(t, mt_err(c), want)
		testing.expect(t, mt_exists(mt_path("%s/1/nested/payload", p.arts)))
		testing.expect(t, mt_exists(mt_path("%s/2/nested/payload", p.arts)))
		testing.expect_value(t, cr_open_under(p.root), 1)
	}

	// A discovery read error remains primary even though its host close fails.
	host_binding :: "h-0000000000000001/binding"
	held_binding :: "h-0000000000000001/binding.aside"
	if !testing.expect_value(t, posix.renameat(posix.FD(root), host_binding, posix.FD(root), held_binding), posix.result.OK) {return}
	raw = {site = .Discovery, at = 1}
	c.maintenance_probe = {raw = &raw}
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0"), 1)
	testing.expect_value(t, mt_err(c), "noko session: error: confirmed run unavailable\n" + MT_RELEASE_ERROR)
	testing.expect(t, raw.hits == 1 && raw.calls[.Discovery] == 1 && raw.native_failures == 0)
	if !testing.expect_value(t, posix.renameat(posix.FD(root), held_binding, posix.FD(root), host_binding), posix.result.OK) {return}

	raw = {site = .Preflight, at = 1}
	testing.expect_value(t, mt_run(c, p, "prune", "--retention-hours", "0"), 1)
	testing.expect_value(t, mt_out(c), mt_report(p, false, 1, 0, 1))
	testing.expect_value(t, mt_err(c), MT_RELEASE_ERROR)
	testing.expect(t, raw.hits == 1 && raw.calls[.Preflight] == 1)
	testing.expect(t, mt_exists(mt_path("%s/1/nested/payload", p.arts)))
	testing.expect(t, mt_exists(mt_path("%s/2/nested/payload", p.arts)), "next artifact was untouched")

	// Unrecognized names count toward the entry ceiling without changing classification.
	for i in 0 ..= SESSION_DIRECTORY_MAX_ENTRIES {
		name := mt_path("ignore-%d", i)
		if !testing.expectf(t, posix.mkdirat(posix.FD(root), name, {.IRUSR, .IWUSR, .IXUSR}) == .OK,
			"oversize fixture entry %d", i) {return}
	}
	testing.expect_value(t, maint_scan(m, root, &actual), sd.Reason.Capacity)
	testing.expect_value(t, directory_scan(root, &shared), sd.Reason.Capacity)

	// A refused profile walk must keep its reason when unwind also fails.
	testing.expect_value(t, posix.rename(mt_path("%s", p.store), mt_path("%s/main/aside", p.root)), i32(0))
	raw = {site = .Walk_Unwind, at = 1}
	c.maintenance_probe = {raw = &raw}
	testing.expect_value(t, mt_run(c, p, "reconcile", "--abandoned-after-hours", "0"), 1)
	testing.expect(t, raw.hits == 1 && raw.calls[.Walk_Unwind] == 1 && raw.native_failures == 0)
	testing.expect_value(t, mt_err(c), "noko session: error: run store unavailable\n" + MT_RELEASE_ERROR)
	testing.expect_value(t, cr_open_under(p.root), 1)
}
