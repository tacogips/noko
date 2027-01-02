#+test

#+build darwin
package imagenative

import "core:sys/posix"
import "core:testing"
import dd "../../desktopdelivery"

@(test)
source_copy_contains_only_the_captured_partial_write :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ok := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ok do return
	f.stop = .Partial_Write
	testing.expect_value(t, source_copy_test_create(&f), engine_refuse(.Cancelled))
	testing.expect_value(t, f.seen_stop, 1)
	testing.expect(t, !f.owner._ready)
	testing.expect(t, f.owner._nodes[.Plist].owned)
	written := f.owner._nodes[.Plist].stat.st_size
	testing.expect(t, written > 0 && written <= SOURCE_COPY_WRITE_CHUNK)
	testing.expect(t, !f.owner._nodes[.MacOS].owned)
	testing.expect_value(t, source_copy_test_create(&f), engine_refuse(.Invalid))
	testing.expect_value(t, source_copy_contain(&f.owner), engine_ok())
	testing.expect(t, f.containment_calls > 0)
	for node in f.owner._nodes do testing.expect(t, !node.open && !node.owned)
	source_copy_test_missing(t, f.root, SOURCE_COPY_TEST_LEAF)
	source_copy_test_sentinel(t, &f)
}

@(test)
source_copy_fences_entry_without_a_creation_pin :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ok := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ok do return
	f.stop = .After_Unpinned_Create
	testing.expect_value(t, source_copy_test_create(&f), Engine_Outcome{.Unknown, .Cancelled, .None})
	testing.expect_value(t, f.seen_stop, 1)
	testing.expect(t, f.owner._unpinned)
	testing.expect_value(t, f.owner._uncertain_slot, Source_Copy_Slot.Candidate)
	testing.expect_value(t, f.owner._nodes[.Candidate].creation, Held_Metadata_Pin{})
	st: posix.stat_t
	testing.expect_value(t, posix.fstatat(f.root, SOURCE_COPY_TEST_LEAF, &st, {.SYMLINK_NOFOLLOW}), posix.result.OK)
	testing.expect_value(t, source_copy_contain(&f.owner), Engine_Outcome{.Unknown, .Recovery_Required, .None})
	after: posix.stat_t
	testing.expect_value(t, posix.fstatat(f.root, SOURCE_COPY_TEST_LEAF, &after, {.SYMLINK_NOFOLLOW}), posix.result.OK)
	testing.expect(t, held_tree_stable(st, after))
	testing.expect_value(t, f.containment_calls, 0)
	source_copy_test_sentinel(t, &f)
}

@(test)
source_copy_containment_refuses_drift_and_lost_custody :: proc(t: ^testing.T) {
	for variant in 0 ..< 3 {
		f: Source_Copy_Test
		ok := source_copy_test_init(t, &f)
		defer source_copy_test_end(t, &f)
		if !ok || !testing.expect_value(t, source_copy_test_create(&f), engine_ok()) do return
		o := &f.owner
		err := dd.Error.Identity
		switch variant {
		case 0: // A foreign link alters the captured regular inode's link count.
			if !testing.expect_value(t, posix.linkat(o._nodes[.Contents].fd, "Info.plist", f.root, "foreign-link", {}),
				posix.result.OK) {
				return
			}
		case 1: // An unexpected child must survive containment.
			if !testing.expect_value(t, posix.mkdirat(o._nodes[.Source].fd, "foreign", posix.S_IRWXU),
				posix.result.OK) {
				return
			}
		case 2:
			f.deny_containment, err = true, .Authority
		}
		testing.expect_value(t, source_copy_contain(o), Engine_Outcome{.Unknown, err, .None})
		for node in o._nodes do testing.expect(t, !node.open && node.owned)
		for read in o._files do testing.expect(t, read.bytes == nil)
		st: posix.stat_t
		testing.expect_value(t, posix.fstatat(f.root, SOURCE_COPY_TEST_LEAF, &st, {.SYMLINK_NOFOLLOW}), posix.result.OK)
		testing.expect_value(t, held_tree_identity(st), o._nodes[.Candidate].creation.identity)
		// Icon would be the first unlink if containment missed the refusal.
		icon_path :: SOURCE_COPY_TEST_LEAF + "/SOURCE/Noko.app/Contents/Resources/NokoAppIcon.icns"
		testing.expect_value(t, posix.fstatat(f.root, icon_path, &st, {.SYMLINK_NOFOLLOW}), posix.result.OK)
		testing.expect(t, held_tree_stable(st, o._nodes[.Icon].stat))
		if variant == 0 {
			testing.expect_value(t, posix.fstatat(f.root, "foreign-link", &st, {.SYMLINK_NOFOLLOW}), posix.result.OK)
			testing.expect_value(t, held_tree_identity(st), o._nodes[.Plist].creation.identity)
		}
		if variant == 1 {
			testing.expect_value(t, posix.fstatat(f.root, SOURCE_COPY_TEST_LEAF + "/SOURCE/foreign",
				&st, {.SYMLINK_NOFOLLOW}), posix.result.OK)
		}
		source_copy_test_sentinel(t, &f)
	}
}

@(test)
source_copy_fences_unpinned_source_beneath_owned_candidate :: proc(t: ^testing.T) {
	f: Source_Copy_Test
	ok := source_copy_test_init(t, &f)
	defer source_copy_test_end(t, &f)
	if !ok do return
	f.stop = .After_Unpinned_Source
	o := &f.owner
	testing.expect_value(t, source_copy_test_create(&f), Engine_Outcome{.Unknown, .Cancelled, .None})
	testing.expect_value(t, f.seen_stop, 1)
	testing.expect(t, o._nodes[.Candidate].owned && o._nodes[.Candidate].open)
	testing.expect(t, !o._nodes[.Source].owned && o._unpinned)
	testing.expect_value(t, o._uncertain_slot, Source_Copy_Slot.Source)
	st: posix.stat_t
	source_path :: SOURCE_COPY_TEST_LEAF + "/SOURCE"
	testing.expect_value(t, posix.fstatat(f.root, source_path, &st, {.SYMLINK_NOFOLLOW}), posix.result.OK)
	want := Engine_Outcome{.Unknown, .Recovery_Required, .None}
	testing.expect_value(t, source_copy_contain(o), want)
	testing.expect_value(t, source_copy_contain(o), want)
	after: posix.stat_t
	testing.expect_value(t, posix.fstatat(f.root, source_path, &after, {.SYMLINK_NOFOLLOW}), posix.result.OK)
	testing.expect(t, held_tree_stable(st, after))
	testing.expect(t, !o._nodes[.Candidate].open && o._nodes[.Candidate].owned)
	source_copy_test_missing(t, f.root, source_path + "/Noko.app")
	source_copy_test_sentinel(t, &f)
}
