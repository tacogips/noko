#+test
#+build darwin
package localconfig

// Shared owner regressions over real private stores under .raven.

import "base:intrinsics"
import "core:fmt"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import ca "../configadmin"

@(private = "file")
owner_root :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	root := fixture(t, buf, "/lc owner-XXXXXX")
	loc := must_loc(t, root, "default")
	_, r := init(&loc)
	testing.expect_value(t, r, Reason.None)
	return root
}

@(private = "file")
owner_bytes :: proc(root, rest: string, dst: []u8) -> string {
	path: [posix.PATH_MAX + 1]u8
	fd := posix.open(path_in(&path, root, rest), {})
	if fd < 0 {return ""}
	defer posix.close(fd)
	n := posix.read(fd, raw_data(dst), uint(len(dst)))
	return string(dst[:max(n, 0)])
}

@(private = "file")
owner_add :: proc(t: ^testing.T, root, name: string) -> Owner_Outcome {
	txn: Owner_Txn
	testing.expect_value(t, owner_begin(root, &txn), Owner_Outcome.Admit)
	defer owner_end(&txn)
	testing.expect_value(t, owner_create(&txn, name), Owner_Outcome.Admit)
	return owner_commit(&txn)
}

@(test)
owner_fence_puts_exhaustion_before_identity_and_revision :: proc(t: ^testing.T) {
	testing.expect_value(t, owner_fence(SHARED_MAX_REVISION, "default", 1, "wrong", true), Owner_Outcome.Exhausted)
	testing.expect_value(t, owner_fence(7, "default", 7, "default", true), Owner_Outcome.Admit)
	testing.expect_value(t, owner_fence(7, "default", 6, "default", true), Owner_Outcome.Conflict)
	testing.expect_value(t, owner_fence(7, "default", -7, "default", true), Owner_Outcome.Conflict)
	testing.expect_value(t, owner_fence(7, "default", 7, "default ", true), Owner_Outcome.Conflict)
	testing.expect_value(t, owner_fence(7, "default", 7, "", false), Owner_Outcome.Admit)
}

@(test)
owner_first_write_adopts_once_and_every_writer_shares_it :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := owner_root(t, &buf)
	loc := must_loc(t, root, "default")
	_, r := set(&loc, .Run_Store, "kept runs", 1)
	testing.expect_value(t, r, Reason.None)
	_, r = set_appearance(&loc, "default", {color = .Dark, expected = 2})
	testing.expect_value(t, r, Reason.None)

	// A read reports the baseline and writes nothing.
	txn: Owner_Txn
	testing.expect_value(t, owner_begin(root, &txn), Owner_Outcome.Admit)
	testing.expect_value(t, txn.state.revision, i64(3))
	owner_end(&txn)
	scratch: [1024]u8
	testing.expect_value(t, owner_bytes(root, "/.adopted", scratch[:]), "")

	testing.expect_value(t, owner_add(t, root, "other"), Owner_Outcome.Admit)
	testing.expect_value(t, owner_bytes(root, "/.adopted", scratch[:]), "sealed\n")
	testing.expect_value(t, owner_bytes(root, "/default/settings", scratch[:]), "format=1\nrevision=3\nrun_store=kept runs\ncolor_scheme=dark\n")

	s, ir := inspect(&loc)
	testing.expect_value(t, ir, Reason.None)
	testing.expect_value(t, s.revision, u64(4))
	testing.expect_value(t, s.color, Color.Dark)
	testing.expect_value(t, leaf_string(&s.run_store), "kept runs")

	other := must_loc(t, root, "other")
	fresh, or_ := inspect(&other)
	testing.expect_value(t, or_, Reason.None)
	testing.expect_value(t, fresh.color, Color.Dark)
	testing.expect_value(t, fresh.run_store.n, u8(0))

	// The older writers use the same counter.
	_, r = set(&loc, .Artifact_Root, "out", 3)
	testing.expect_value(t, r, Reason.Stale)
	_, r = set(&loc, .Artifact_Root, "out", 4)
	testing.expect_value(t, r, Reason.None)
	out: Catalog
	stale := Catalog_Input{op = .Switch, expected_revision = 4, expected_profile = "default", name = "other"}
	testing.expect_value(t, catalog_change(root, stale, &out), Catalog_Reason.Conflict)
	stale.expected_revision = 5
	testing.expect_value(t, catalog_change(root, stale, &out), Catalog_Reason.None)
	testing.expect_value(t, out.revision, i64(6))
	testing.expect_value(t, name_string(&out.active), "other")
}

@(test)
owner_global_http_is_shared_by_every_member :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := owner_root(t, &buf)
	loc := must_loc(t, root, "default")
	record := ca.Record{port = 9000, enabled = .True}
	image: [ca.MAX_RECORD_BYTES]u8
	n, fits := ca.encode(&record, image[:])
	testing.expect(t, fits)
	base, r := admin_snapshot(&loc)
	testing.expect_value(t, r, Reason.None)
	_, r = admin_publish(&loc, &base, string(image[:n]), nil)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, owner_add(t, root, "other"), Owner_Outcome.Admit)

	other := must_loc(t, root, "other")
	s, ir := inspect(&other)
	testing.expect_value(t, ir, Reason.None)
	got: ca.Record
	testing.expect(t, ca.decode(admin_string(&s.admin), &got))
	testing.expect_value(t, got.port, u16(9000))
	testing.expect_value(t, got.enabled, ca.Tri.True)
}

@(test)
owner_interrupted_adoption_keeps_one_authority :: proc(t: ^testing.T) {
	when FAULTS {
		for fault in ([]Owner_Fault{.Before_Marker, .Before_Rename, .After_Rename}) {
			buf: [posix.PATH_MAX + 1]u8
			root := owner_root(t, &buf)
			loc := must_loc(t, root, "default")
			inject_owner_fault(fault)
			outcome := owner_add(t, root, "other")
			visible := fault == .After_Rename
			expected := Owner_Outcome.Uncertain if visible else Owner_Outcome.Io
			testing.expectf(t, outcome == expected, "%v", fault)
			testing.expectf(t, root_adopted(root) == visible, "%v", fault)
			s, r := inspect(&loc)
			testing.expectf(t, r == .None && s.revision == (2 if visible else 1), "%v", fault)
			// Exactly one later write succeeds from the reread revision.
			_, r = set(&loc, .Run_Store, "after", s.revision)
			testing.expectf(t, r == .None, "%v", fault)
			_, r = set(&loc, .Run_Store, "again", s.revision)
			testing.expectf(t, r == .Stale, "%v", fault)
		}
	}
}

@(test)
owner_damaged_image_never_falls_back :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := owner_root(t, &buf)
	testing.expect_value(t, owner_add(t, root, "other"), Owner_Outcome.Admit)
	path: [posix.PATH_MAX + 1]u8
	index := path_in(&path, root, "/.profiles")
	testing.expect(t, posix.unlink(index) == .OK)
	testing.expect(t, write_raw(index, "garbage\n", 0o600))
	loc := must_loc(t, root, "default")
	_, r := inspect(&loc)
	testing.expect_value(t, r, Reason.IO)
	_, r = set(&loc, .Run_Store, "no", 1)
	testing.expect_value(t, r, Reason.IO)
	scratch: [256]u8
	testing.expect_value(t, owner_bytes(root, "/default/settings", scratch[:]), "format=1\nrevision=1\n")
}

@(test)
owner_lock_excludes_a_competing_transaction :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := owner_root(t, &buf)
	first, second: Owner_Txn
	testing.expect_value(t, owner_begin(root, &first), Owner_Outcome.Admit)
	testing.expect_value(t, owner_begin(root, &second), Owner_Outcome.Unavailable)
	owner_end(&first)
	testing.expect_value(t, owner_begin(root, &second), Owner_Outcome.Admit)
	owner_end(&second)

	staging_name_collisions_are_kept(t)
	concurrent_publishers_stay_intact(t)
}

// Creates a file where the next staging sibling of one publisher would go.
@(private = "file")
next_stage_sentinel :: proc(t: ^testing.T, root, folder, name, infix: string, buf: ^[posix.PATH_MAX + 1]u8) -> (path: cstring) {
	stage := stage_name(name, infix, intrinsics.atomic_load(&staging_seq) + 1)
	rest := fmt.tprintf("%s/%s", folder, cptr(&stage))
	path = path_in(buf, root, rest)
	testing.expect(t, stage.ok && write_raw(path, "sentinel", 0o600))
	return
}

@(private = "file")
file_text :: proc(path: cstring, dst: []u8) -> string {
	fd := posix.open(path, {})
	if fd < 0 {return ""}
	defer posix.close(fd)
	n := posix.read(fd, raw_data(dst), uint(len(dst)))
	return string(dst[:max(n, 0)])
}

// A second reservation before the first is formatted leaves both names their
// own, and no publisher replaces a file that already has its staging name.
// The tests run on one thread, so the next ticket is predictable here.
@(private = "file")
staging_name_collisions_are_kept :: proc(t: ^testing.T) {
	first := staging_ticket()
	second := staging_ticket()
	a := stage_name(".settings.", "", first)
	b := stage_name(".settings.", "", second)
	testing.expect_value(t, second, first + 1)
	testing.expect_value(t, string(cptr(&a)), fmt.tprintf(".settings.%d.%d", posix.getpid(), first))
	testing.expect_value(t, string(cptr(&b)), fmt.tprintf(".settings.%d.%d", posix.getpid(), second))

	buf, path: [posix.PATH_MAX + 1]u8
	root := owner_root(t, &buf)
	loc := must_loc(t, root, "default")
	scratch: [64]u8

	// The settings writer retries past the taken name.
	taken := next_stage_sentinel(t, root, "/default", ".settings.", "", &path)
	_, r := set(&loc, .Run_Store, "one", 1)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, file_text(taken, scratch[:]), "sentinel")

	// So does the unadopted index writer. A switch publishes the index alone, so
	// two tickets mean the first one met the file.
	out: Catalog
	testing.expect_value(t, catalog_change(root, {op = .Create, expected_revision = 0, expected_profile = "default", name = "plain"}, &out), Catalog_Reason.None)
	taken = next_stage_sentinel(t, root, "", CATALOG_NAME, ".", &path)
	held := intrinsics.atomic_load(&staging_seq)
	testing.expect_value(t, catalog_change(root, {op = .Switch, expected_revision = 1, expected_profile = "default", name = "plain"}, &out), Catalog_Reason.None)
	testing.expect_value(t, intrinsics.atomic_load(&staging_seq), held + 2)
	testing.expect_value(t, file_text(taken, scratch[:]), "sentinel")

	// The owner publishes once: it refuses and the next attempt succeeds.
	testing.expect_value(t, owner_add(t, root, "adopting"), Owner_Outcome.Admit)
	image, again: [4096]u8
	before := owner_bytes(root, "/" + CATALOG_NAME, image[:])
	txn: Owner_Txn
	testing.expect_value(t, owner_begin(root, &txn), Owner_Outcome.Admit)
	taken = next_stage_sentinel(t, root, "", CATALOG_NAME, ".stage.", &path)
	testing.expect_value(t, owner_commit(&txn), Owner_Outcome.Io)
	owner_end(&txn)
	testing.expect_value(t, file_text(taken, scratch[:]), "sentinel")
	testing.expect_value(t, owner_bytes(root, "/" + CATALOG_NAME, again[:]), before)
	testing.expect_value(t, owner_begin(root, &txn), Owner_Outcome.Admit)
	testing.expect_value(t, owner_commit(&txn), Owner_Outcome.Admit)
	owner_end(&txn)
}

@(private = "file")
PUBLISHERS :: 4
@(private = "file")
ROUNDS :: 16

// The parent's one decision for all publishers: publish together, or leave.
@(private = "file")
Start_Gate :: struct {
	ready, release: sync.Sema,
	cancelled:      bool, // atomic; set before release is posted
}

@(private = "file")
Publisher :: struct {
	// lifetime: root, gate and failed belong to publish_together and its caller,
	// which join this worker before any of them ends.
	root:   string,
	gate:   ^Start_Gate,
	failed: ^int, // atomic
}

@(private = "file")
publish_rounds :: proc(job: Publisher) {
	loc, r := resolve(job.root, "default")
	sync.sema_post(&job.gate.ready)
	sync.sema_wait(&job.gate.release)
	if intrinsics.atomic_load(&job.gate.cancelled) {return}
	if r != .None {
		intrinsics.atomic_add(job.failed, 1)
		return
	}
	for round in 0 ..< ROUNDS {
		value := "odd" if round % 2 == 1 else "even"
		if _, reason := set(&loc, .Run_Store, value, u64(round + 1)); reason != .None {
			intrinsics.atomic_add(job.failed, 1)
		}
	}
}

// Starts one publisher per root and releases them together once all are ready.
// The start of publisher fail_at is refused, as if no thread could be made; no
// later one is tried and the started ones leave without publishing. No worker
// waits for another, so every started one can always be joined.
@(private = "file")
publish_together :: proc(roots: ^[PUBLISHERS]string, fail_at: int, failed: ^int) -> (started, joined: int) {
	// lifetime: gate is this frame's and every worker is joined below.
	gate: Start_Gate
	workers: [PUBLISHERS]^thread.Thread
	for i in 0 ..< PUBLISHERS {
		worker: ^thread.Thread
		if i != fail_at {
			// lifetime: destroyed, which joins, before this returns.
			worker = thread.create_and_start_with_poly_data(Publisher{roots[i], &gate, failed}, publish_rounds)
		}
		if worker == nil {break}
		workers[i] = worker
		started += 1
	}
	if started == PUBLISHERS {
		for _ in 0 ..< PUBLISHERS {sync.sema_wait(&gate.ready)}
	} else {
		intrinsics.atomic_store(&gate.cancelled, true)
	}
	sync.sema_post(&gate.release, started)
	for i in 0 ..< started {
		thread.destroy(workers[i])
		joined += 1
	}
	return
}

// Publishers under different root locks share only the ticket. Each root ends
// with its own complete image and no staging file of another. A partly started
// group writes nothing and is joined whole.
@(private = "file")
concurrent_publishers_stay_intact :: proc(t: ^testing.T) {
	buffers: [PUBLISHERS][posix.PATH_MAX + 1]u8
	roots: [PUBLISHERS]string
	for i in 0 ..< PUBLISHERS {
		roots[i] = owner_root(t, &buffers[i])
	}
	failed := 0
	for fail_at in ([]int{2, 3}) {
		started, joined := publish_together(&roots, fail_at, &failed)
		testing.expect_value(t, started, fail_at)
		testing.expect_value(t, joined, fail_at)
		testing.expect_value(t, failed, 0)
		for root in roots {
			scratch: [1024]u8
			testing.expect_value(t, owner_bytes(root, "/default/settings", scratch[:]), "format=1\nrevision=1\n")
		}
	}
	started, joined := publish_together(&roots, PUBLISHERS, &failed)
	testing.expect_value(t, started, PUBLISHERS)
	testing.expect_value(t, joined, PUBLISHERS)
	testing.expect_value(t, failed, 0)
	for root in roots {
		scratch: [1024]u8
		testing.expect_value(t, owner_bytes(root, "/default/settings", scratch[:]), "format=1\nrevision=17\nrun_store=odd\n")
	}
}
