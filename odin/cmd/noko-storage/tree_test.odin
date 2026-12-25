#+test
#+build darwin
package main

import "core:sync"
import "core:testing"
import storage "../../storage"

@(test)
worker_tree_limits_match_the_reviewed_design :: proc(t: ^testing.T) {
	testing.expect_value(t, TREE_MAX_ENTRIES, 4096)
	testing.expect_value(t, TREE_MAX_BYTES, u64(64 << 20))
	// Deepest managed path is the store root, the bucket and every key component.
	testing.expect_value(t, TREE_MAX_DEPTH, storage.MAX_COMPONENTS + 2)
	// One put never exceeds what a single tree may hold.
	testing.expect(t, u64(storage.MAX_CONTENT) * 2 <= TREE_MAX_BYTES)
	// Group and other write, and every group and other bit, are distinct masks.
	testing.expect_value(t, LOOSE_MODE, u16(0o022))
	testing.expect_value(t, PRIVATE_MODE, u16(0o077))
}

@(test)
worker_put_projection_counts_entries_by_key_depth :: proc(t: ^testing.T) {
	// A key with n slashes adds n parents, the leaf, its stage and the bucket (n + 4).
	cases := [?]struct {
		name:  string,
		extra: int,
	}{{"k", 4}, {"a/b", 5}, {"a/b/c", 6}, {"a/b/c/d/e", 8}}
	for tc in cases {
		fits := Tree {
			entries = TREE_MAX_ENTRIES - tc.extra,
		}
		over := Tree {
			entries = TREE_MAX_ENTRIES - tc.extra + 1,
		}
		testing.expect(t, tree_allows_put(fits, 0, tc.name), tc.name)
		testing.expect(t, !tree_allows_put(over, 0, tc.name), tc.name)
	}
	// An already overfull tree never admits a put and the subtraction cannot wrap.
	testing.expect(t, !tree_allows_put(Tree{entries = max(int)}, 0, "k"))
	testing.expect(t, !tree_allows_put(Tree{entries = TREE_MAX_ENTRIES + 10}, 0, "k"))
}

@(test)
worker_put_projection_reserves_double_the_content :: proc(t: ^testing.T) {
	// The stage and the old bytes coexist, so the content counts twice.
	room := TREE_MAX_BYTES
	len_ok := int(room / 2)
	testing.expect(t, tree_allows_put(Tree{}, len_ok, "k"))
	testing.expect(t, !tree_allows_put(Tree{}, len_ok + 1, "k"))
	// With existing data the free space shrinks one for one.
	used := u64(10)
	testing.expect(t, tree_allows_put(Tree{bytes = used}, int((room - used) / 2), "k"))
	testing.expect(t, !tree_allows_put(Tree{bytes = used}, int((room - used) / 2) + 1, "k"))
	// A full tree admits only an empty body.
	full := Tree {
		bytes = TREE_MAX_BYTES,
	}
	testing.expect(t, tree_allows_put(full, 0, "k"))
	testing.expect(t, !tree_allows_put(full, 1, "k"))
	// Content at the global ceiling is fine in an empty tree.
	testing.expect(t, tree_allows_put(Tree{}, storage.MAX_CONTENT, "k"))
}

@(test)
worker_put_projection_rejects_hostile_lengths :: proc(t: ^testing.T) {
	testing.expect(t, !tree_allows_put(Tree{}, -1, "k"))
	testing.expect(t, !tree_allows_put(Tree{}, min(int), "k"))
	// Doubling the largest length cannot wrap around into an allowed value.
	testing.expect(t, !tree_allows_put(Tree{}, max(int), "k"))
	testing.expect(t, !tree_allows_put(Tree{}, max(int) / 2 + 1, "k"))
	// A tree whose byte count is beyond the cap admits nothing but cannot underflow.
	testing.expect(t, !tree_allows_put(Tree{bytes = max(u64)}, 1, "k"))
}

@(test)
worker_put_projection_ignores_staging_counts :: proc(t: ^testing.T) {
	// Staging files are already part of the entry and byte totals. The stage counter
	// is informational and must not change the decision.
	a := Tree {
		entries = 10,
		bytes   = 100,
	}
	b := a
	b.stages = 3
	testing.expect_value(t, tree_allows_put(a, 1000, "a/b"), tree_allows_put(b, 1000, "a/b"))
}

@(test)
worker_tree_scan_never_follows_a_non_directory_base :: proc(t: ^testing.T) {
	sync.mutex_lock(&test_fd_lock)
	defer sync.mutex_unlock(&test_fd_lock)
	rd, wr, ok := test_pipe()
	if !testing.expect(t, ok) {
		return
	}
	defer shut(&rd)
	defer shut(&wr)

	// A pipe is not a directory. The scan fails closed and does not pretend the store is absent.
	for fd in ([2]i32{i32(rd), i32(wr)}) {
		tr, absent, err := tree_scan(fd, 0)
		testing.expect_value(t, err, Tree_Error.Io)
		testing.expect(t, !absent)
		testing.expect_value(t, tr, Tree{})
		testing.expect_value(t, tree_status(err), storage.Status.Storage)
	}
	// So is a descriptor that does not exist.
	tr, absent, err := tree_scan(-1, 0)
	testing.expect_value(t, err, Tree_Error.Io)
	testing.expect(t, !absent)
	testing.expect_value(t, tr, Tree{})
}
