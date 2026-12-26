#+test
#+build darwin
package localconfig

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
change :: proc(c: ^Catalog, op: Catalog_Op, revision: i64, expected, name: string, generation: u64 = 1) -> Catalog_Reason {
	next: Catalog
	r := decide_catalog(c, {op = op, expected_revision = revision, expected_profile = expected, name = name}, generation, &next)
	if r == .None {c^ = next}
	return r
}

@(test)
catalog_decisions_hold_both_fences :: proc(t: ^testing.T) {
	c: Catalog
	catalog_initial(&c)
	testing.expect_value(t, change(&c, .Create, 0, "default", "other", 7), Catalog_Reason.None)
	before := c
	// Each fence alone.
	testing.expect_value(t, change(&c, .Switch, 0, "default", "other"), Catalog_Reason.Conflict)
	testing.expect_value(t, change(&c, .Switch, 1, "other", "other"), Catalog_Reason.Conflict)
	testing.expect_value(t, change(&c, .Create, 1, "default", "other"), Catalog_Reason.Invalid_Operation)
	testing.expect_value(t, change(&c, .Switch, 1, "default", "absent"), Catalog_Reason.Invalid_Operation)
	testing.expect_value(t, change(&c, .Remove, 1, "default", "absent"), Catalog_Reason.Invalid_Operation)
	testing.expect_value(t, change(&c, .Remove, 1, "default", "default"), Catalog_Reason.Invalid_Operation)
	testing.expect_value(t, change(&c, .Switch, -1, "default", "other"), Catalog_Reason.Invalid_Operation)
	testing.expect_value(t, change(&c, .Switch, CATALOG_MAX_REVISION + 1, "default", "other"), Catalog_Reason.Invalid_Operation)
	for bad in ([]string{"", "A", "1a", "-a", ".a", "a b", "a/b", "abcdefghijklmnopqrstuvwxyz0123456"}) {
		testing.expectf(t, change(&c, .Create, 1, "default", bad) == .Invalid_Operation, "%q", bad)
		testing.expectf(t, change(&c, .Switch, 1, bad, "other") == .Invalid_Operation, "%q", bad)
	}
	testing.expect(t, c == before)
	// Switching to the active profile advances too.
	testing.expect_value(t, change(&c, .Switch, 1, "default", "default"), Catalog_Reason.None)
	testing.expect_value(t, c.revision, i64(2))
	// A switch away and back does not revive an old fence.
	testing.expect_value(t, change(&c, .Switch, 2, "default", "other"), Catalog_Reason.None)
	testing.expect_value(t, change(&c, .Switch, 3, "other", "default"), Catalog_Reason.None)
	testing.expect_value(t, change(&c, .Switch, 2, "default", "other"), Catalog_Reason.Conflict)

	c.revision = CATALOG_MAX_REVISION - 1
	testing.expect_value(t, change(&c, .Switch, CATALOG_MAX_REVISION - 1, "default", "other"), Catalog_Reason.None)
	testing.expect_value(t, c.revision, CATALOG_MAX_REVISION)
	testing.expect_value(t, change(&c, .Switch, CATALOG_MAX_REVISION, "other", "default"), Catalog_Reason.Exhausted)
	// Exhaustion is decided before the fences.
	testing.expect_value(t, change(&c, .Switch, 0, "default", "default"), Catalog_Reason.Exhausted)
}

@(test)
catalog_decisions_bound_membership :: proc(t: ^testing.T) {
	c: Catalog
	catalog_initial(&c)
	buf: [8]u8
	for i in 2 ..= CATALOG_MAX_PROFILES {
		name := fmt.bprintf(buf[:], "p%03d", i)
		testing.expect_value(t, change(&c, .Create, c.revision, "default", name, u64(i)), Catalog_Reason.None)
		if i == 255 {testing.expect_value(t, c.count, 255)}
	}
	testing.expect_value(t, c.count, CATALOG_MAX_PROFILES)
	testing.expect(t, valid_catalog(&c))
	testing.expect_value(t, change(&c, .Create, c.revision, "default", "zz", 999), Catalog_Reason.Invalid_Operation)
	testing.expect_value(t, c.count, CATALOG_MAX_PROFILES)

	image: [CATALOG_MAX_BYTES]u8
	n := render_catalog(&c, &image)
	again: Catalog
	testing.expect(t, parse_catalog(image[:n], &again))
	testing.expect(t, again == c)
}

@(test)
catalog_index_admission_is_strict :: proc(t: ^testing.T) {
	good := "format=noko-profiles-1\nrevision=3\nactive=default\nprofile=default 0000000000000000\nprofile=work 00000000000000ab\n"
	c: Catalog
	testing.expect(t, parse_catalog(transmute([]u8)good, &c))
	testing.expect_value(t, c.revision, i64(3))
	testing.expect_value(t, c.count, 2)
	head := "format=noko-profiles-1\nrevision=3\nactive=default\n"
	for bad in ([]string{
		"",
		"format=noko-profiles-2\nrevision=3\nactive=default\nprofile=default 0000000000000000\n",
		"format=noko-profiles-1\nrevision=0\nactive=default\nprofile=default 0000000000000000\n",
		"format=noko-profiles-1\nrevision=2147483648\nactive=default\nprofile=default 0000000000000000\n",
		"format=noko-profiles-1\nrevision=03\nactive=default\nprofile=default 0000000000000000\n",
		"format=noko-profiles-1\nrevision=3\nactive=gone\nprofile=default 0000000000000000\n",
	}) {
		testing.expectf(t, !parse_catalog(transmute([]u8)bad, &c), "%q", bad)
	}
	for tail in ([]string{
		"",
		"profile=default 0000000000000000",
		"profile=default 0000000000000000\n\n",
		"profile=default 0000000000000000\nx",
		"profile=default 000000000000000\n",
		"profile=default 000000000000000G\n",
		"profile=default 0000000000000000\nprofile=default 0000000000000001\n",
		"profile=work 0000000000000001\nprofile=default 0000000000000000\n",
		"profile=default 0000000000000000\nprofile=work 0000000000000000\n",
		"profile=default 0000000000000001\nprofile=work 0000000000000001\n",
	}) {
		text := strings.concatenate({head, tail})
		defer delete(text)
		testing.expectf(t, !parse_catalog(transmute([]u8)text, &c), "%q", tail)
	}
}

// A private ROOT with an initialized default profile.
@(private = "file")
catalog_root :: proc(t: ^testing.T, buf: ^[posix.PATH_MAX + 1]u8) -> string {
	root := fixture(t, buf, "/lc catalog-XXXXXX")
	loc := must_loc(t, root, "default")
	_, r := init(&loc)
	testing.expect_value(t, r, Reason.None)
	return root
}

@(private = "file")
file_bytes :: proc(path: cstring, dst: []u8) -> string {
	fd := posix.open(path, {})
	if fd < 0 {return ""}
	defer posix.close(fd)
	n := posix.read(fd, raw_data(dst), uint(len(dst)))
	return string(dst[:max(n, 0)])
}

@(private = "file")
index_bytes :: proc(root: string, dst: []u8) -> string {
	path: [posix.PATH_MAX + 1]u8
	return file_bytes(path_in(&path, root, "/.profiles"), dst)
}

// The settings bytes of one member store.
@(private = "file")
settings_bytes :: proc(loc: ^Locator, rest: string, dst: []u8) -> string {
	path: [posix.PATH_MAX + 1]u8
	return file_bytes(path_in(&path, locator_root(loc), rest), dst)
}

// A color offered for what a client saw lands only while that is still selected.
@(private = "file")
observed_writes_refuse_a_moved_selection :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := catalog_root(t, &buf)
	first := must_loc(t, root, "default")

	// Revision zero: no index yet, the single default member is selected.
	seen := Observed_Selection{catalog_revision = 0, active = "default", settings_revision = 1}
	ahead := seen
	ahead.catalog_revision = 1
	_, r := set_observed_appearance(root, ahead, .Light)
	testing.expect_value(t, r, Reason.Stale)
	written: Settings
	written, r = set_observed_appearance(root, seen, .Light)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, written.revision, u64(2))
	testing.expect_value(t, written.color, Color.Light)

	// The client sees default at catalog revision 1, then the selection moves to work,
	// whose settings revision is brought to the same number.
	testing.expect_value(t, apply(root, .Create, 0, "default", "work"), Catalog_Reason.None)
	seen = {catalog_revision = 1, active = "default", settings_revision = 2}
	testing.expect_value(t, apply(root, .Switch, 1, "default", "work"), Catalog_Reason.None)
	work, lr := catalog_locator(root, "work")
	testing.expect_value(t, lr, Catalog_Reason.None)
	_, r = set(&work, .Run_Store, "work runs", 1)
	testing.expect_value(t, r, Reason.None)
	before_first, before_work, after_first, after_work: [1024]u8
	default_bytes := settings_bytes(&first, "/default/settings", before_first[:])
	work_bytes := settings_bytes(&work, "/work/settings", before_work[:])
	testing.expect(t, len(default_bytes) > 0 && len(work_bytes) > 0)
	_, r = set_observed_appearance(root, seen, .Dark)
	testing.expect_value(t, r, Reason.Stale)
	testing.expect_value(t, settings_bytes(&first, "/default/settings", after_first[:]), default_bytes)
	testing.expect_value(t, settings_bytes(&work, "/work/settings", after_work[:]), work_bytes)

	// Remove and recreate work between the view and the write, at equal settings revision.
	members: Catalog
	testing.expect_value(t, catalog_observe(root, &members), Catalog_Reason.None)
	index, found := catalog_find(&members, "work")
	testing.expect(t, found)
	old := Observed_Selection {
		catalog_revision  = 2,
		active            = "work",
		generation        = members.members[index].generation,
		settings_revision = 2,
	}
	testing.expect_value(t, apply(root, .Switch, 2, "work", "default"), Catalog_Reason.None)
	testing.expect_value(t, apply(root, .Remove, 3, "default", "work"), Catalog_Reason.None)
	testing.expect_value(t, apply(root, .Create, 4, "default", "work"), Catalog_Reason.None)
	testing.expect_value(t, apply(root, .Switch, 5, "default", "work"), Catalog_Reason.None)
	recreated, lr2 := catalog_locator(root, "work")
	testing.expect_value(t, lr2, Catalog_Reason.None)
	_, r = set(&recreated, .Run_Store, "new runs", 1)
	testing.expect_value(t, r, Reason.None)
	before_new: [1024]u8
	new_bytes := settings_bytes(&recreated, "/work/settings", before_new[:])
	testing.expect(t, len(new_bytes) > 0)
	_, r = set_observed_appearance(root, old, .Dark)
	testing.expect_value(t, r, Reason.Stale)
	// The current catalog revision with the removed store's generation is stale too.
	old.catalog_revision = 6
	_, r = set_observed_appearance(root, old, .Dark)
	testing.expect_value(t, r, Reason.Stale)
	testing.expect_value(t, settings_bytes(&recreated, "/work/settings", after_work[:]), new_bytes)
	testing.expect_value(t, settings_bytes(&first, "/default/settings", after_first[:]), default_bytes)

	testing.expect_value(t, catalog_observe(root, &members), Catalog_Reason.None)
	index, found = catalog_find(&members, "work")
	testing.expect(t, found)
	fresh := Observed_Selection {
		catalog_revision  = 6,
		active            = "work",
		generation        = members.members[index].generation,
		settings_revision = 2,
	}
	written, r = set_observed_appearance(root, fresh, .Dark)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, written.revision, u64(3))

	// Adopted ROOT: the shared revision fences the catalog and the settings alike.
	txn: Owner_Txn
	testing.expect_value(t, owner_begin(root, &txn), Owner_Outcome.Admit)
	testing.expect_value(t, owner_create(&txn, "other"), Owner_Outcome.Admit)
	testing.expect_value(t, owner_commit(&txn), Owner_Outcome.Admit)
	owner_end(&txn)
	testing.expect_value(t, catalog_observe(root, &members), Catalog_Reason.None)
	index, found = catalog_find(&members, "work")
	testing.expect(t, found)
	adopted := Observed_Selection {
		catalog_revision  = members.revision,
		active            = "work",
		generation        = members.members[index].generation,
		settings_revision = u64(members.revision),
	}
	moved := adopted
	moved.active = "default"
	moved.generation = 0
	stored_before := make([]u8, SHARED_MAX_BYTES)
	defer delete(stored_before)
	stored_after := make([]u8, SHARED_MAX_BYTES)
	defer delete(stored_after)
	stored := index_bytes(root, stored_before)
	testing.expect(t, len(stored) > 0)
	_, r = set_observed_appearance(root, moved, .Light)
	testing.expect_value(t, r, Reason.Stale)
	old_shared := adopted
	old_shared.settings_revision -= 1
	_, r = set_observed_appearance(root, old_shared, .Light)
	testing.expect_value(t, r, Reason.Stale)
	testing.expect_value(t, index_bytes(root, stored_after), stored)
	written, r = set_observed_appearance(root, adopted, .Light)
	testing.expect_value(t, r, Reason.None)
	testing.expect_value(t, written.revision, u64(members.revision) + 1)
	testing.expect_value(t, written.color, Color.Light)
}

@(private = "file")
apply :: proc(root: string, op: Catalog_Op, revision: i64, expected, name: string) -> Catalog_Reason {
	out: Catalog
	return catalog_change(root, {op = op, expected_revision = revision, expected_profile = expected, name = name}, &out)
}

@(test)
catalog_persists_and_new_stores_start_from_defaults :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := catalog_root(t, &buf)
	c: Catalog
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.None)
	testing.expect_value(t, c.revision, i64(0))
	testing.expect_value(t, c.count, 1)
	index: [1024]u8
	testing.expect_value(t, index_bytes(root, index[:]), "")

	original := must_loc(t, root, "default")
	_, sr := set(&original, .Run_Store, "kept runs", 1)
	testing.expect_value(t, sr, Reason.None)

	testing.expect_value(t, apply(root, .Create, 0, "default", "other"), Catalog_Reason.None)
	testing.expect_value(t, apply(root, .Switch, 1, "default", "other"), Catalog_Reason.None)
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.None)
	testing.expect_value(t, c.revision, i64(2))
	testing.expect_value(t, name_string(&c.active), "other")

	other, lr := catalog_locator(root, "other")
	testing.expect_value(t, lr, Catalog_Reason.None)
	testing.expect(t, strings.contains(locator_root(&other), "/.g-"))
	fresh, ir := inspect(&other)
	testing.expect_value(t, ir, Reason.None)
	testing.expect(t, fresh == initial_settings())
	_, sr = set(&other, .Artifact_Root, "other out", 1)
	testing.expect_value(t, sr, Reason.None)

	testing.expect_value(t, apply(root, .Switch, 2, "other", "default"), Catalog_Reason.None)
	kept, kr := inspect(&original)
	testing.expect_value(t, kr, Reason.None)
	testing.expect_value(t, kept.revision, u64(2))
	testing.expect_value(t, leaf_string(&kept.run_store), "kept runs")
	testing.expect_value(t, kept.artifact_root.n, u8(0))
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.None)
	testing.expect_value(t, c.revision, i64(3))
}

@(test)
catalog_removal_keeps_files_and_recreation_is_fresh :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := catalog_root(t, &buf)
	original := must_loc(t, root, "default")
	_, sr := set(&original, .Run_Store, "kept runs", 1)
	testing.expect_value(t, sr, Reason.None)

	// A store that was never indexed is neither adopted nor replaced.
	stray := must_loc(t, root, "work")
	_, ir := init(&stray)
	testing.expect_value(t, ir, Reason.None)
	_, sr = set(&stray, .Run_Store, "stray", 1)
	testing.expect_value(t, sr, Reason.None)

	testing.expect_value(t, apply(root, .Create, 0, "default", "work"), Catalog_Reason.None)
	first, lr := catalog_locator(root, "work")
	testing.expect_value(t, lr, Catalog_Reason.None)
	_, sr = set(&first, .Run_Store, "first", 1)
	testing.expect_value(t, sr, Reason.None)
	testing.expect_value(t, apply(root, .Remove, 1, "default", "work"), Catalog_Reason.None)
	_, lr = catalog_locator(root, "work")
	testing.expect_value(t, lr, Catalog_Reason.Invalid_Operation)
	old, or_ := inspect(&first)
	testing.expect_value(t, or_, Reason.None)
	testing.expect_value(t, leaf_string(&old.run_store), "first")

	testing.expect_value(t, apply(root, .Create, 2, "default", "work"), Catalog_Reason.None)
	second, lr2 := catalog_locator(root, "work")
	testing.expect_value(t, lr2, Catalog_Reason.None)
	testing.expect(t, locator_root(&first) != locator_root(&second))
	fresh, _ := inspect(&second)
	testing.expect(t, fresh == initial_settings())

	// Removing default and recreating it never reuses ROOT/default.
	testing.expect_value(t, apply(root, .Switch, 3, "default", "work"), Catalog_Reason.None)
	testing.expect_value(t, apply(root, .Remove, 4, "work", "default"), Catalog_Reason.None)
	testing.expect_value(t, apply(root, .Create, 5, "work", "default"), Catalog_Reason.None)
	recreated, lr3 := catalog_locator(root, "default")
	testing.expect_value(t, lr3, Catalog_Reason.None)
	testing.expect(t, locator_root(&recreated) != root)
	again, _ := inspect(&recreated)
	testing.expect(t, again == initial_settings())
	kept, _ := inspect(&original)
	testing.expect_value(t, leaf_string(&kept.run_store), "kept runs")
	untouched, _ := inspect(&stray)
	testing.expect_value(t, leaf_string(&untouched.run_store), "stray")
	observed_writes_refuse_a_moved_selection(t)
}

@(test)
catalog_failed_publication_keeps_the_index :: proc(t: ^testing.T) {
	when FAULTS {
		buf: [posix.PATH_MAX + 1]u8
		root := catalog_root(t, &buf)
		testing.expect_value(t, apply(root, .Create, 0, "default", "other"), Catalog_Reason.None)
		before_buf, after_buf: [1024]u8
		before := index_bytes(root, before_buf[:])
		testing.expect(t, len(before) > 0)
		for f in ([]Catalog_Fault{.Mkdir, .Store_Sync, .Stage, .Short_Write, .File_Sync, .Rename}) {
			inject_catalog_fault(f)
			testing.expectf(t, apply(root, .Create, 1, "default", "next") == .IO, "%v", f)
			testing.expectf(t, index_bytes(root, after_buf[:]) == before, "%v", f)
		}
		for f in ([]Fault{.Create, .Write, .File_Sync, .Rename, .Dir_Sync}) {
			inject_fault(f)
			testing.expectf(t, apply(root, .Create, 1, "default", "next") == .IO, "settings %v", f)
			testing.expectf(t, index_bytes(root, after_buf[:]) == before, "settings %v", f)
		}
		// After the rename the change is visible and reported as uncertain.
		inject_catalog_fault(.Dir_Sync)
		testing.expect_value(t, apply(root, .Switch, 1, "default", "other"), Catalog_Reason.Uncertain)
		c: Catalog
		testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.None)
		testing.expect_value(t, c.revision, i64(2))
		testing.expect_value(t, name_string(&c.active), "other")
		testing.expect_value(t, apply(root, .Switch, 1, "default", "other"), Catalog_Reason.Conflict)

		// A colliding generation is never adopted.
		planted: [posix.PATH_MAX + 1]u8
		path := path_in(&planted, root, "/.g-00000000000000aa")
		testing.expect(t, posix.mkdir(path, transmute(posix.mode_t)u16(0o700)) == .OK)
		inject_generation(0xaa)
		testing.expect_value(t, apply(root, .Create, 2, "other", "next"), Catalog_Reason.None)
		next, lr := catalog_locator(root, "next")
		testing.expect_value(t, lr, Catalog_Reason.None)
		testing.expect(t, !strings.has_suffix(locator_root(&next), "/.g-00000000000000aa"))
		testing.expect(t, posix.rmdir(path) == .OK) // still empty
	} else {
		testing.fail_now(t, "build with -define:LOCALCONFIG_FAULTS=true")
	}
}

@(test)
catalog_refuses_unsafe_and_corrupt_storage :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := fixture(t, &buf, "/lc catalog-XXXXXX")
	c: Catalog
	// Bootstrap needs an initialized default profile.
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.IO)
	testing.expect_value(t, apply(root, .Create, 0, "default", "other"), Catalog_Reason.IO)
	loc := must_loc(t, root, "default")
	_, ir := init(&loc)
	testing.expect_value(t, ir, Reason.None)
	testing.expect_value(t, apply(root, .Create, 0, "default", "other"), Catalog_Reason.None)

	path, aside: [posix.PATH_MAX + 1]u8
	index := path_in(&path, root, "/.profiles")
	moved := path_in(&aside, root, "/.aside")
	testing.expect(t, posix.chmod(index, transmute(posix.mode_t)u16(0o644)) == .OK)
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.IO)
	testing.expect(t, posix.chmod(index, transmute(posix.mode_t)u16(0o600)) == .OK)
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.None)

	testing.expect(t, posix.rename(index, moved) == 0)
	testing.expect(t, posix.symlink(moved, index) == .OK)
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.IO)
	testing.expect_value(t, apply(root, .Switch, 1, "default", "other"), Catalog_Reason.IO)
	testing.expect(t, posix.unlink(index) == .OK)
	testing.expect(t, write_raw(index, "garbage\n", 0o600))
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.IO)
	testing.expect_value(t, apply(root, .Create, 1, "default", "more"), Catalog_Reason.IO)
	bytes: [64]u8
	testing.expect_value(t, file_bytes(index, bytes[:]), "garbage\n")
	testing.expect(t, posix.unlink(index) == .OK)
	testing.expect(t, posix.rename(moved, index) == 0)

	// An invalid referenced store poisons the whole catalog.
	other, lr := catalog_locator(root, "other")
	testing.expect_value(t, lr, Catalog_Reason.None)
	settings_path: [posix.PATH_MAX + 1]u8
	settings := path_in(&settings_path, locator_root(&other), "/other/settings")
	testing.expect(t, posix.unlink(settings) == .OK)
	testing.expect(t, write_raw(settings, "garbage\n", 0o600))
	testing.expect_value(t, catalog_observe(root, &c), Catalog_Reason.IO)
	testing.expect_value(t, apply(root, .Remove, 1, "default", "other"), Catalog_Reason.IO)
}

@(test)
catalog_locks_are_bounded :: proc(t: ^testing.T) {
	buf: [posix.PATH_MAX + 1]u8
	root := catalog_root(t, &buf)
	path: [posix.PATH_MAX + 1]u8
	for held in ([]string{"", "/default"}) {
		fd := posix.open(path_in(&path, root, held), {})
		testing.expect(t, fd >= 0)
		testing.expect(t, lc_flock(i32(fd), 2 | 4) == 0)
		testing.expect_value(t, apply(root, .Create, 0, "default", "other"), Catalog_Reason.Busy)
		posix.close(fd)
	}
	testing.expect_value(t, apply(root, .Create, 0, "default", "other"), Catalog_Reason.None)
}
