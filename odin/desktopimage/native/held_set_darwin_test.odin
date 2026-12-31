#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import "core:mem"
import "core:sys/posix"
import "core:testing"

@(private = "file")
held_set_expect_denial :: proc(t: ^testing.T, out: ^Held_Set_Owner, got, want: Held_Set_Failure) {
	testing.expect_value(t, got, want)
	testing.expect(t, out.set == {})
	for slot in ([3]^Held_File_Observation{&out.checksum, &out.manifest, &out.cask}) {
		testing.expect(t, slot.pin == {} && slot.bytes == nil && slot.allocator == {})
	}
	view, err := held_set_records(out)
	testing.expect(t, err != .None && view.set == {} && view.checksum == nil && view.manifest == nil && view.cask == nil)
	testing.expect_value(t, destroy_held_set(out), .None)
}

@(private = "file")
Held_Set_Test_Allocator :: struct {
	backing: mem.Allocator,
	allocations, frees, requested, fail_alloc, fail_free, mutate_on: int,
	material: ^Held_Set_Material,
	evidence: ^Held_Set_Evidence,
	change_fd: posix.FD,
	change_stamp: Held_File_Stamp,
	changed: bool,
}

@(private = "file")
held_set_test_allocator :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr,
	old_size: int, location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	fault := cast(^Held_Set_Test_Allocator)data
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		fault.allocations += 1
		fault.requested += size
		if fault.allocations == fault.mutate_on {
			if fault.material != nil && fault.evidence != nil {
				fault.material.request[1] += 1
				fault.evidence.material = fault.material^
				fault.changed = true
			} else if fault.change_fd >= 0 {
				changed: u8 = 0xfe
				fault.changed = posix.pwrite(fault.change_fd, &changed, 1, posix.off_t(HELD_SET_TEST_IMAGE_SIZE - 1)) == 1 &&
				                held_set_test_advance_mtime(fault.change_fd, fault.change_stamp)
			}
		}
		if fault.allocations == fault.fail_alloc do return nil, .Out_Of_Memory
	}
	if mode == .Free do fault.frees += 1
	bytes, err := fault.backing.procedure(fault.backing.data, mode, size, alignment, old_memory, old_size, location)
	// Report the injected release failure after the backing allocation is freed.
	if mode == .Free && fault.frees == fault.fail_free && err == .None do return nil, .Invalid_Argument
	return bytes, err
}

@(test)
held_set_observes_all_locations_and_owns_sidecars :: proc(t: ^testing.T) {
	for at in ([5]Engine_Files_At{.Candidate, .Copy, .Copy_With_Cask, .Sealed, .Durable}) {
		f: Held_Set_Test_Fixture
		ready := held_set_test_init(t, &f, at)
		defer held_set_test_destroy(t, &f)
		if !ready do return
		with_cask := at >= .Copy_With_Cask
		fds := [2]posix.FD{f.parent, f.root}
		for fd, i in fds do testing.expect_value(t, posix.lseek(fd, posix.off_t(i + 1), .SET), posix.off_t(i + 1))
		offset := posix.lseek(f.image, 0, .CUR)

		fault := Held_Set_Test_Allocator{backing = context.allocator}
		// lifetime: Both owners are destroyed before this allocator state leaves the loop.
		allocator := mem.Allocator{held_set_test_allocator, &fault}
		out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, allocator)
		defer testing.expect_value(t, destroy_held_set(&out), .None)
		for fd, i in fds do testing.expect_value(t, posix.lseek(fd, 0, .CUR), posix.off_t(i + 1))
		testing.expect_value(t, posix.lseek(f.image, 0, .CUR), offset)
		if at == .Candidate && f.candidate_has_provenance {
			held_set_expect_denial(t, &out, err, {primary = .Pin})
			testing.expect_value(t, fault.allocations, 0)
			continue
		}
		if !testing.expect_value(t, err, Held_Set_Failure{}) do continue
		view, status := held_set_records(&out)
		if !testing.expect_value(t, status, .None) do continue
		testing.expect_value(t, view.set, f.material.expected)
		testing.expect_value(t, string(view.checksum), HELD_SET_TEST_SUM)
		testing.expect_value(t, string(view.manifest), HELD_SET_TEST_MANIFEST)
		if with_cask {
			testing.expect_value(t, string(view.cask), HELD_SET_TEST_CASK)
			testing.expect_value(t, fault.allocations, 3)
		} else {
			testing.expect(t, view.cask == nil && out.cask.pin == {} && out.cask.allocator == {})
			testing.expect_value(t, fault.allocations, 2)
		}
		testing.expect_value(t, fault.requested, len(view.checksum) + len(view.manifest) + len(view.cask))
		testing.expect_value(t, held_set_test_stat(t, f.parent), f.evidence.parent_stat)
		testing.expect_value(t, held_set_test_stat(t, f.root), f.evidence.root.stat)
		testing.expect_value(t, held_set_test_stat(t, f.image), f.evidence.image.local_pin.stamp)

		next, read := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
		defer testing.expect_value(t, destroy_held_set(&next), .None)
		testing.expect_value(t, read, Held_Set_Failure{})
		testing.expect(t, next.manifest.bytes != nil && raw_data(next.manifest.bytes) != raw_data(view.manifest))
		testing.expect_value(t, string(view.manifest), HELD_SET_TEST_MANIFEST)
		testing.expect_value(t, destroy_held_set(&out), .None)
		testing.expect_value(t, destroy_held_set(&out), .None)
		testing.expect_value(t, fault.frees, fault.allocations)
	}
}

@(test)
held_set_requires_current_image_stat_with_original_creation_pin :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	baseline, status := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	defer testing.expect_value(t, destroy_held_set(&baseline), .None)
	if !testing.expect_value(t, status, Held_Set_Failure{}) do return

	creation := f.evidence.image.creation
	previous := f.evidence.image.local_pin.stamp
	if !testing.expect(t, held_set_test_advance_mtime(f.image, previous)) do return
	current := held_set_test_stat(t, f.image)
	if !testing.expect(t, current.modified.tv_sec > previous.modified.tv_sec) ||
	   !testing.expect_value(t, Held_Metadata_Identity{current.id, current.generation, current.created}, creation.identity) ||
	   !testing.expect_value(t, held_meta_test_raw_stamp(t, f.image), creation.stamp) {
		return
	}
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .Identity})

	// The fixture owner explicitly authorizes only the new stat. The original
	// creation witness, content, names and operation material stay pinned.
	f.evidence.image.local_pin.stamp = current
	out, err = observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	defer testing.expect_value(t, destroy_held_set(&out), .None)
	if !testing.expect_value(t, err, Held_Set_Failure{}) do return
	view, read := held_set_records(&out)
	testing.expect_value(t, read, .None)
	testing.expect_value(t, view.set, f.material.expected)
	testing.expect_value(t, string(view.checksum), HELD_SET_TEST_SUM)
}

@(test)
held_set_denies_noncanonical_checksum_even_when_pinned :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy, bad_sum = true)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .Record})
}

@(test)
held_set_denies_forged_pins_and_material :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Durable)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	for i in 0 ..< 17 {
		m, e := f.material, f.evidence
		want := dd.Error.Pin
		switch i {
		case 0: m.expected.root = {}
		case 1: e.root.creation.binding.run[1] = 7
		case 2: e.root.creation.binding.attempt[1] = 7
		case 3: e.root.creation.binding.request[1] = 7
		case 4: e.root.creation.binding.slot[0] = 'd'
		case 5: e.cask.local_pin.binding.parent = m.expected.root
		case 6: e.image.creation.identity.generation += 1
		case 7: e.image.creation.identity.birth.tv_nsec += 1
		case 8: e.checksum.creation = {}
		case 9: e.manifest.creation.stamp = {}
		case 10: e.manifest.local_pin.leaf[254] = 'z'
		case 11: e.cask.local_pin.ticket_mode = .Required
		case 12: e.cask.local_pin.ticket.length = 1
		case 13: e.cask.local_pin.ticket_name[0] = 'z'
		case 14: e.image.local_pin.content.digest[0] += 1
		case 15:
			m.destination = {}
			m.destination_len = copy(m.destination[:], "COPY-another")
			e.material = m
			want = .Invalid
		case 16:
			m.version[dd.MAX_VERSION_BYTES - 1] = 'z'
			e.material = m
			want = .Invalid
		}
		out, err := observe_held_set(f.parent, f.root, &m, &e, context.allocator)
		held_set_expect_denial(t, &out, err, {primary = want})
	}
}

@(test)
held_set_denies_length_bounds_before_io :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Sealed)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	caps := [4]u64{(u64(1) << 61) - 1, size_of(di.Image_Checksum), di.IMAGE_MANIFEST_MAX_BYTES, dd.MAX_RECORD_BYTES}
	for cap, i in caps {
		for length in ([4]u64{0, cap, cap + 1, max(u64)}) {
			m, e := f.material, f.evidence
			files := [4]^Engine_File{&m.expected.image, &m.expected.checksum, &m.expected.manifest, &m.expected.cask}
			files[i].size = length
			e.material = m
			out, err := observe_held_set(f.parent, f.root, &m, &e, context.allocator)
			// At cap the incoherent local pin is reached. The other sizes fail earlier.
			held_set_expect_denial(t, &out, err, {primary = .Pin if length == cap else .Bounds})
		}
	}
	out, err := observe_held_set(f.parent, f.parent, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .Invalid})
	out, err = observe_held_set(f.parent, f.root, &f.material, &f.evidence, {})
	held_set_expect_denial(t, &out, err, {primary = .Invalid})
}

@(test)
held_set_denies_namespace_and_node_substitutions :: proc(t: ^testing.T) {
	for i in 0 ..< 13 {
		f: Held_Set_Test_Fixture
		ready := held_set_test_init(t, &f, .Copy_With_Cask if i == 1 || i == 2 else .Copy)
		defer held_set_test_destroy(t, &f)
		if !ready do return
		want := dd.Error.Identity
		changed: posix.result
		switch i {
		case 0: changed = posix.mkfifoat(f.root, ".hidden", transmute(posix.mode_t)u16(0o600))
		case 1: changed = posix.mkfifoat(f.casks, ".extra", transmute(posix.mode_t)u16(0o600))
		case 2: changed = posix.unlinkat(f.casks, "noko-app.rb", {})
		case 3:
			changed = posix.mkdirat(f.root, "Casks", transmute(posix.mode_t)u16(0o700))
		case 4:
			if !testing.expect_value(t, posix.renameat(f.root, "image.record", f.root, "saved.record"), .OK) do return
			changed = posix.renameat(f.root, "saved.record", f.root, "Image.record")
		case 5:
			if !testing.expect_value(t, posix.unlinkat(f.root, "image.record", {}), .OK) do return
			changed = posix.symlinkat(HELD_SET_TEST_ASSET, f.root, "image.record")
		case 6:
			if !testing.expect_value(t, posix.unlinkat(f.root, "image.record", {}), .OK) do return
			changed = posix.mkfifoat(f.root, "image.record", transmute(posix.mode_t)u16(0o600))
		case 7: changed = posix.linkat(f.root, "image.record", f.root, "alias", {})
		case 8:
			changed = posix.fchmod(f.manifest, transmute(posix.mode_t)u16(0o644))
			want = .Metadata
		case 9:
			changed = posix.renameat(f.parent, f.root_name, f.parent, "alternate root")
		case 10:
			changed = posix.ftruncate(f.image, 0)
			want = .Bounds
		case 11:
			changed = posix.ftruncate(f.image, 131083)
		case 12:
			if !testing.expect_value(t, posix.unlinkat(f.root, "image.record", {}), .OK) do return
			replacement := posix.openat(f.root, "image.record", {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC},
			                            transmute(posix.mode_t)u16(0o600))
			if !testing.expect(t, replacement >= 0) do return
			written := posix.write(replacement, raw_data(string(HELD_SET_TEST_MANIFEST)), len(HELD_SET_TEST_MANIFEST))
			changed = posix.close(replacement)
			if !testing.expect_value(t, written, len(HELD_SET_TEST_MANIFEST)) do return
		}
		if !testing.expect_value(t, changed, .OK) do return
		if i == 9 {
			f.root_name = "alternate root"
			f.evidence.parent_stat = held_set_test_stat(t, f.parent)
			f.evidence.root.stat = held_set_test_stat(t, f.root)
		} else {
			// Keep the file pins fixed while independently approving the fixture's
			// directory stat delta so each test reaches its own layout guard.
			f.evidence.root.stat = held_set_test_stat(t, f.root)
			if f.casks >= 0 do f.evidence.casks.stat = held_set_test_stat(t, f.casks)
		}
		out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
		held_set_expect_denial(t, &out, err, {primary = want})
	}
}

@(test)
held_set_preserves_primary_and_cleanup_across_allocation_failures :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy_With_Cask)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	for n in 1 ..= 3 {
		fault := Held_Set_Test_Allocator{backing = context.allocator, fail_alloc = n, fail_free = 1}
		// lifetime: The observer and its cleanup synchronously borrow this state.
		out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, {held_set_test_allocator, &fault})
		held_set_expect_denial(t, &out, err, {.Allocation, .None if n == 1 else .IO})
		testing.expect_value(t, fault.allocations, n)
		testing.expect_value(t, fault.frees, n - 1)
	}
	fault := Held_Set_Test_Allocator{backing = context.allocator, fail_free = 1}
	// lifetime: Destroy the result before the allocator state is released.
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, {held_set_test_allocator, &fault})
	testing.expect_value(t, err, Held_Set_Failure{})
	testing.expect_value(t, destroy_held_set(&out), .IO)
	testing.expect_value(t, fault.frees, 3)
	testing.expect_value(t, destroy_held_set(&out), .None)
}

@(test)
held_set_rejects_both_inputs_changed_during_allocation :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy_With_Cask)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	original := f.material
	fault := Held_Set_Test_Allocator{
		backing = context.allocator, mutate_on = 1, material = &f.material, evidence = &f.evidence,
	}
	// lifetime: The allocator borrows both fixture inputs during the call.
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, {held_set_test_allocator, &fault})
	held_set_expect_denial(t, &out, err, {primary = .Pin})
	testing.expect(t, fault.changed && f.material == f.evidence.material && f.material != original)
	testing.expect_value(t, fault.allocations, 1)
	testing.expect_value(t, fault.frees, 1)
}

@(test)
held_set_rejects_rewrite_of_first_member_during_last_allocation :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Sealed)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	fault := Held_Set_Test_Allocator{
		backing = context.allocator, mutate_on = 3, change_fd = f.image,
		change_stamp = f.evidence.image.local_pin.stamp, fail_free = 1,
	}
	// lifetime: The allocator borrows the image descriptor and fault state until return.
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, {held_set_test_allocator, &fault})
	held_set_expect_denial(t, &out, err, {.Identity, .IO})
	testing.expect(t, fault.changed)
	testing.expect_value(t, fault.allocations, 3)
	testing.expect_value(t, fault.frees, 3)
}

@(test)
held_set_reads_sidecars_at_their_full_storage_limits :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy_With_Cask)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	// Real file sizes reach both retain caps. The original prefix is followed
	// by zeroes supplied by the filesystem. Creation evidence stays fixed.
	manifest: [di.IMAGE_MANIFEST_MAX_BYTES]u8
	cask: [dd.MAX_RECORD_BYTES]u8
	copy(manifest[:], HELD_SET_TEST_MANIFEST)
	copy(cask[:], HELD_SET_TEST_CASK)
	if !testing.expect_value(t, posix.ftruncate(f.manifest, len(manifest)), .OK) ||
	   !testing.expect_value(t, posix.ftruncate(f.cask, len(cask)), .OK) {
		return
	}
	f.material.expected.manifest = held_set_test_pin_file(
		t, f.manifest, "image.record", &f.evidence.manifest, held_set_test_measure(string(manifest[:])),
	)
	f.material.expected.cask = held_set_test_pin_file(
		t, f.cask, "noko-app.rb", &f.evidence.cask, held_set_test_measure(string(cask[:])),
	)
	f.evidence.material = f.material
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	defer testing.expect_value(t, destroy_held_set(&out), .None)
	if !testing.expect_value(t, err, Held_Set_Failure{}) do return
	view, status := held_set_records(&out)
	testing.expect_value(t, status, .None)
	testing.expect(t, string(view.manifest) == string(manifest[:]))
	testing.expect(t, string(view.cask) == string(cask[:]))
	if len(out.manifest.bytes) > 0 {
		out.manifest.bytes[0] += 1
		refused, bad := held_set_records(&out)
		testing.expect_value(t, bad, .Pin)
		testing.expect(t, refused.set == {} && refused.manifest == nil)
	}
}

@(test)
held_set_denies_content_drift_for_a_matching_stat_and_forbidden_metadata :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	replacement: u8 = 'X'
	if !testing.expect_value(t, posix.pwrite(f.manifest, &replacement, 1, 0), 1) do return
	f.evidence.manifest.local_pin.stamp = held_set_test_stat(t, f.manifest)
	out, err := observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .Pin})

	// Provide a coherent current stat without permitting the added attribute.
	if !testing.expect_value(t, held_meta_test_set(i32(f.manifest), "com.tacogips.noko.test-ticket", &replacement, 1, 0, 0), 0) do return
	f.evidence.manifest.local_pin.stamp = held_set_test_stat(t, f.manifest)
	out, err = observe_held_set(f.parent, f.root, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .Metadata})
}

@(test)
held_set_denies_closed_or_wrong_root_descriptor :: proc(t: ^testing.T) {
	f: Held_Set_Test_Fixture
	ready := held_set_test_init(t, &f, .Copy)
	defer held_set_test_destroy(t, &f)
	if !ready do return
	out, err := observe_held_set(f.parent, f.image, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .Identity})
	closed := posix.openat(f.parent, f.root_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, closed >= 0) || !testing.expect_value(t, posix.close(closed), .OK) do return
	out, err = observe_held_set(f.parent, closed, &f.material, &f.evidence, context.allocator)
	held_set_expect_denial(t, &out, err, {primary = .IO})
}
