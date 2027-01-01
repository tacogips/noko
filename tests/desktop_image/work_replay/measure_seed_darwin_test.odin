#+test
#+build darwin
#+vet explicit-allocators

package main

import "core:encoding/hex"
import "core:mem"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"

@(private = "file")
MEASURE_SEED_LEAVES :: [5]cstring{"main.bin", "cli.bin", "storage.bin", "Info.plist", "icon.bin"}

@(private = "file")
MEASURE_SEED_MAX_BYTES :: 131072

@(private = "file")
MEASURE_SEED_ATTEMPTS :: 8

@(private)
Measure_Seed_Slot :: struct {
	fd: posix.FD,
	opened: bool,
	free_error, close_error: dd.Error,
	stamp: Retained_Stamp,
	digest: dd.Digest, // Hash of the bytes read from the held file.
	storage: string, // Original allocation. Borrow it through measure_seed_bytes.
}

// Single owner. Initialize to zero, pass by pointer, and release with the
// original allocator. The caller owns the parent FD throughout.
@(private)
Measure_Seed :: struct {
	slots: [5]Measure_Seed_Slot,
	parent_stamp: Retained_Stamp,
	allocator: mem.Allocator,
	active, ready: bool,
	primary, recheck, cleanup: dd.Error,
}

// The immutable view expires on release. A failed recheck withdraws all views.
@(private)
measure_seed_bytes :: proc(seed: ^Measure_Seed, index: int) -> string {
	if seed == nil || !seed.ready || index < 0 || index >= len(seed.slots) {
		return ""
	}
	return seed.slots[index].storage
}

@(private)
measure_read_seeds :: proc(fd: posix.FD, out: ^Measure_Seed, allocator: mem.Allocator) -> dd.Error {
	return measure_read_seed_pins(fd, out, allocator, MEASURE_SEED.slots)
}

@(private = "file")
measure_read_seed_pins :: proc(fd: posix.FD, out: ^Measure_Seed, allocator: mem.Allocator,
	pins: [5]Measure_File_Pin,
) -> dd.Error {
	if out == nil || out.active || allocator.procedure == nil {
		return .Invalid
	}
	seed := Measure_Seed{active = true, allocator = allocator}
	seed.primary = measure_load_seeds(fd, &seed, pins)
	seed.ready = seed.primary == .None && seed.cleanup == .None
	if !seed.ready {
		measure_release_seeds(&seed, allocator)
	}
	out^ = seed
	seed = {}
	return out.primary if out.primary != .None else out.cleanup
}

@(private = "file")
measure_load_seeds :: proc(fd: posix.FD, seed: ^Measure_Seed, pins: [5]Measure_File_Pin) -> (err: dd.Error) {
	expected: [5]dd.Digest
	leaves := MEASURE_SEED_LEAVES
	for pin, index in pins {
		if pin.name != string(leaves[index]) {
			return .Invalid
		}
		if pin.bytes == 0 || pin.bytes > MEASURE_SEED_MAX_BYTES {
			return .Bounds
		}
		if len(pin.sha256) != 2 * len(expected[index]) {
			return .Pin
		}
		decoded, ok := hex.decode_into_buffer(transmute([]u8)pin.sha256, expected[index][:])
		if !ok || len(decoded) != len(expected[index]) {
			return .Pin
		}
	}

	seed.parent_stamp = inventory_parent(fd) or_return
	measure_seed_scan(fd, seed, capture = true) or_return
	if seed.cleanup != .None {
		return .None
	}

	// Preflight every named identity and length before opening any payload.
	for slot, index in seed.slots {
		stamp := slot.stamp
		if !posix.S_ISREG(stamp.mode) || stamp.dev != seed.parent_stamp.dev || stamp.ino == 0 ||
		   stamp.links != 1 || (stamp.mode - posix.S_IFMT) != {.IRUSR, .IWUSR} || stamp.ino == seed.parent_stamp.ino {
			return .Identity
		}
		if stamp.size <= 0 || stamp.size > MEASURE_SEED_MAX_BYTES {
			return .Bounds
		}
		if u64(stamp.size) != pins[index].bytes {
			return .Membership
		}
		for previous in seed.slots[:index] {
			if previous.stamp.ino == stamp.ino {
				return .Identity
			}
		}
	}
	measure_seed_named(fd, seed) or_return

	for leaf, index in MEASURE_SEED_LEAVES {
		slot := &seed.slots[index]
		slot.fd = measure_seed_open(fd, leaf, {.NOFOLLOW, .NONBLOCK, .NOCTTY, .CLOEXEC}) or_return
		slot.opened = true
		measure_seed_held(slot) or_return
	}
	for &slot, index in seed.slots {
		size := int(pins[index].bytes)
		storage, allocation := mem.alloc_bytes_non_zeroed(size, align_of(u8), seed.allocator)
		slot.storage = transmute(string)storage
		if allocation != nil || raw_data(storage) == nil || len(storage) != size {
			return .Allocation
		}
		measure_seed_read_exact(&slot, storage) or_return
		slot.digest = dd.digest_bytes(storage)
		if slot.digest != expected[index] {
			return .Pin
		}
	}
	return measure_seed_recheck(fd, seed)
}

@(private)
measure_check_seeds :: proc(fd: posix.FD, seed: ^Measure_Seed) -> dd.Error {
	if seed == nil || !seed.ready {
		return .Invalid
	}
	seed.recheck = measure_seed_recheck(fd, seed)
	if seed.recheck != .None || seed.cleanup != .None {
		seed.ready = false
	}
	return seed.recheck if seed.recheck != .None else seed.cleanup
}

@(private = "file")
measure_seed_recheck :: proc(fd: posix.FD, seed: ^Measure_Seed) -> (err: dd.Error) {
	measure_seed_named(fd, seed) or_return
	for &slot in seed.slots {
		measure_seed_held(&slot) or_return
		// Compare every byte to the frozen buffer, independently of the digest.
		measure_seed_read_exact(&slot, nil) or_return
	}
	measure_seed_scan(fd, seed, capture = false) or_return
	for &slot in seed.slots {
		measure_seed_held(&slot) or_return
	}
	return measure_seed_named(fd, seed)
}

@(private = "file")
measure_seed_parent :: proc(fd: posix.FD, seed: ^Measure_Seed) -> (err: dd.Error) {
	stamp := inventory_parent(fd) or_return
	return .None if stamp == seed.parent_stamp else .Identity
}

@(private = "file")
measure_seed_named :: proc(fd: posix.FD, seed: ^Measure_Seed) -> (err: dd.Error) {
	measure_seed_parent(fd, seed) or_return
	for leaf, index in MEASURE_SEED_LEAVES {
		named := retained_stat(fd, leaf) or_return
		if named != seed.slots[index].stamp {
			return .Identity
		}
	}
	return measure_seed_parent(fd, seed)
}

@(private = "file")
measure_seed_held :: proc(slot: ^Measure_Seed_Slot) -> (err: dd.Error) {
	if !slot.opened {
		return .Invalid
	}
	stamp := retained_stat(slot.fd) or_return
	return .None if stamp == slot.stamp else .Identity
}

@(private = "file")
measure_seed_open :: proc(parent: posix.FD, leaf: cstring, flags: posix.O_Flags) -> (posix.FD, dd.Error) {
	for _ in 0 ..< MEASURE_SEED_ATTEMPTS {
		fd := posix.openat(parent, leaf, flags)
		if fd >= 0 {
			return fd, .None
		}
		#partial switch posix.errno() {
		case .EINTR: continue
		case .ENOENT, .ENOTDIR, .ELOOP: return -1, .Identity
		case: return -1, .IO
		}
	}
	return -1, .IO
}

@(private = "file")
measure_seed_scan :: proc(fd: posix.FD, seed: ^Measure_Seed, capture: bool) -> (err: dd.Error) {
	// A fresh description leaves the caller's directory offset untouched.
	scan := measure_seed_open(fd, ".", {.DIRECTORY, .NOFOLLOW, .NONBLOCK, .CLOEXEC}) or_return
	err = measure_seed_parent(scan, seed)
	stream: posix.DIR
	if err == .None {
		for _ in 0 ..< MEASURE_SEED_ATTEMPTS {
			stream = posix.fdopendir(scan)
			if stream != nil || posix.errno() != .EINTR {
				break
			}
		}
		if stream == nil {
			err = .Allocation if posix.errno() == .ENOMEM else .IO
		}
	}
	status: posix.result
	if stream != nil {
		err = measure_seed_listing(scan, stream, seed, capture)
		status = posix.closedir(stream)
	} else {
		status = posix.close(scan)
	}
	if status != .OK && seed.cleanup == .None {
		seed.cleanup = .IO
	}
	if err != .None {
		return err
	}
	return measure_seed_parent(fd, seed)
}

@(private = "file")
measure_seed_listing :: proc(fd: posix.FD, stream: posix.DIR, seed: ^Measure_Seed, capture: bool) -> (err: dd.Error) {
	seen: bit_set[0..=4]
	dot, dot_dot: bool
	for _ in 0 ..< len(MEASURE_SEED_LEAVES) + 3 { // Two dot entries, five leaves and EOF.
		item := measure_seed_readdir(stream) or_return
		if item == nil {
			return .None if seen == {0, 1, 2, 3, 4} else .Membership
		}
		length := int(item.d_namelen)
		if length <= 0 || length >= len(item.d_name) ||
		   int(item.d_reclen) <= int(offset_of(posix.dirent, d_name)) + length ||
		   item.d_name[length] != 0 {
			return .Membership
		}
		name := string(item.d_name[:length])
		switch name {
		case ".":
			if dot {
				return .Membership
			}
			dot = true
		case "..":
			if dot_dot {
				return .Membership
			}
			dot_dot = true
		case:
			index := -1
			for leaf, candidate in MEASURE_SEED_LEAVES {
				if name == string(leaf) {
					index = candidate
					break
				}
			}
			if index < 0 || index in seen {
				return .Membership
			}
			named := retained_stat(fd, cstring(raw_data(item.d_name[:]))) or_return
			if named.ino != item.d_ino {
				return .Identity
			}
			if capture {
				seed.slots[index].stamp = named
			} else if named != seed.slots[index].stamp {
				return .Identity
			}
			seen += {index}
		}
	}
	return .Membership
}

@(private = "file")
measure_seed_readdir :: proc(stream: posix.DIR) -> (^posix.dirent, dd.Error) {
	for _ in 0 ..< MEASURE_SEED_ATTEMPTS {
		posix.set_errno(.NONE)
		item := posix.readdir(stream)
		if item != nil || posix.errno() == .NONE {
			return item, .None
		}
		if posix.errno() != .EINTR {
			break
		}
	}
	return nil, .IO
}

@(private = "file")
measure_seed_read_exact :: proc(slot: ^Measure_Seed_Slot, destination: []u8) -> (err: dd.Error) {
	scratch: [4096]u8
	for offset := 0; offset < len(slot.storage); {
		chunk := scratch[:min(len(scratch), len(slot.storage) - offset)]
		if destination != nil {
			chunk = destination[offset:offset + len(chunk)]
		}
		count := measure_seed_pread(slot.fd, chunk, offset) or_return
		if count == 0 {
			return .Membership
		}
		if destination == nil && string(chunk[:count]) != slot.storage[offset:offset + count] {
			return .Pin
		}
		offset += count
	}
	count := measure_seed_pread(slot.fd, scratch[:1], len(slot.storage)) or_return
	return .None if count == 0 else .Membership
}

@(private = "file")
measure_seed_pread :: proc(fd: posix.FD, bytes: []u8, offset: int) -> (int, dd.Error) {
	for _ in 0 ..< MEASURE_SEED_ATTEMPTS {
		count := posix.pread(fd, raw_data(bytes), uint(len(bytes)), posix.off_t(offset))
		if count >= 0 && count <= len(bytes) {
			return int(count), .None
		}
		if count >= 0 || posix.errno() != .EINTR {
			break
		}
	}
	return 0, .IO
}

@(private)
measure_release_seeds :: proc(seed: ^Measure_Seed, allocator: mem.Allocator) -> dd.Error {
	if seed == nil {
		return .Invalid
	}
	if !seed.active {
		return .None
	}
	if seed.allocator != allocator {
		return .Invalid
	}
	seed.ready = false
	err: dd.Error
	// All file descriptors were acquired before any payload allocation.
	for index := len(seed.slots) - 1; index >= 0; index -= 1 {
		slot := &seed.slots[index]
		if raw_data(slot.storage) != nil {
			storage := slot.storage
			slot.storage = ""
			// The allocator may report an error after consuming the allocation.
			// Record the uncertain release without retrying the address.
			if delete(storage, allocator) != nil {
				slot.free_error = .Allocation
				err = .Allocation
			}
		}
	}
	for index := len(seed.slots) - 1; index >= 0; index -= 1 {
		slot := &seed.slots[index]
		if slot.opened {
			fd := slot.fd
			slot.opened, slot.fd = false, -1
			// A close error cannot establish that the FD number is ours to retry.
			if posix.close(fd) != .OK {
				slot.close_error = .IO
				if err == .None {
					err = .IO
				}
			}
		}
	}
	seed.active = false
	seed.allocator = {}
	if seed.cleanup == .None {
		seed.cleanup = err
	}
	return err
}

@(private = "file")
MEASURE_SEED_TEST_PINS :: [5]Measure_File_Pin{
	{"main.bin", 1, "ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb"},
	{"cli.bin", 2, "3b64db95cb55c763391c707108489ae18b4112d783300de38e033b4c98c3deaf"},
	{"storage.bin", 3, "64daa44ad493ff28a96effab6e77f1732a3d97d83241581b37dbd70a7a4900fe"},
	{"Info.plist", 4, "5bf8aa57fc5a6bc547decf1cc6db63f10deb55a3c6c5df497d631fb3d95e1abf"},
	{"icon.bin", 5, "0766fa0a0cd628539962c6464ec047994482dc5dee9a1cb77847abefc3e88a1c"},
}

@(private = "file")
MEASURE_SEED_TEST_BYTES :: [5]string{"a", "bb", "ccc", "dddd", "eeeee"}

@(private = "file")
Measure_Seed_Test_Dir :: struct {
	path: [1024]u8,
	fd: posix.FD,
	created: bool,
}

@(private = "file")
measure_seed_test_open :: proc(t: ^testing.T, fixture: ^Measure_Seed_Test_Dir, real_sizes := false) -> bool {
	fixture.fd = -1
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "Use the coordinator's private TMPDIR") {
		return false
	}
	base := string(tmp)
	suffix :: "/noko seed read.XXXXXXXX"
	if !testing.expect(t, len(base) > 0 && len(base) < len(fixture.path) - len(suffix)) {
		return false
	}
	copy(fixture.path[:], base)
	copy(fixture.path[len(base):], suffix)
	path := posix.mkdtemp(raw_data(fixture.path[:]))
	if !testing.expect(t, path != nil) {
		return false
	}
	fixture.created = true
	fixture.fd = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fixture.fd >= 0) {
		return false
	}
	pins := MEASURE_SEED.slots
	leaves := MEASURE_SEED_LEAVES
	for bytes, index in MEASURE_SEED_TEST_BYTES {
		size := int(pins[index].bytes) if real_sizes else len(bytes)
		if !measure_seed_test_put(t, fixture.fd, leaves[index], bytes, size) {
			return false
		}
	}
	return true
}

@(private = "file")
measure_seed_test_put :: proc(t: ^testing.T, dir: posix.FD, leaf: cstring, bytes: string, size: int) -> bool {
	fd := posix.openat(dir, leaf, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0) {
		return false
	}
	defer { testing.expect_value(t, posix.close(fd), posix.result.OK) }
	if !testing.expect_value(t, posix.fchmod(fd, {.IRUSR, .IWUSR}), posix.result.OK) {
		return false
	}
	for offset := 0; offset < len(bytes); {
		remaining := len(bytes) - offset
		count := posix.pwrite(fd, raw_data(bytes[offset:]), uint(remaining), posix.off_t(offset))
		if count < 0 && posix.errno() == .EINTR {
			continue
		}
		if !testing.expect(t, count > 0 && count <= len(bytes) - offset) {
			return false
		}
		offset += int(count)
	}
	return testing.expect_value(t, posix.ftruncate(fd, posix.off_t(size)), posix.result.OK)
}

@(private = "file")
measure_seed_test_close :: proc(t: ^testing.T, fixture: ^Measure_Seed_Test_Dir) {
	if fixture.fd >= 0 {
		for leaf in ([?]cstring{"main.bin", "Icon.bin", "cli.bin", "storage.bin", "Info.plist", "icon.bin", "extra", "old"}) {
			status := posix.unlinkat(fixture.fd, leaf, {})
			if status != .OK && (posix.errno() == .EPERM || posix.errno() == .EISDIR) {
				status = posix.unlinkat(fixture.fd, leaf, {.REMOVEDIR})
			}
			testing.expect(t, status == .OK || posix.errno() == .ENOENT)
		}
		testing.expect_value(t, posix.close(fixture.fd), posix.result.OK)
	}
	if fixture.created {
		testing.expect_value(t, posix.rmdir(cstring(raw_data(fixture.path[:]))), posix.result.OK)
	}
}

@(test)
work_measure_seed_retains_and_rechecks :: proc(t: ^testing.T) {
	fixture: Measure_Seed_Test_Dir
	opened := measure_seed_test_open(t, &fixture)
	defer { measure_seed_test_close(t, &fixture) }
	if !opened {
		return
	}
	allocator := context.allocator
	seed: Measure_Seed
	err := measure_read_seed_pins(fixture.fd, &seed, allocator, MEASURE_SEED_TEST_PINS)
	defer { testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None) }
	if !testing.expect_value(t, err, dd.Error.None) {
		return
	}
	for bytes, index in MEASURE_SEED_TEST_BYTES {
		testing.expect_value(t, measure_seed_bytes(&seed, index), bytes)
		testing.expect_value(t, seed.slots[index].digest, dd.digest_bytes(transmute([]u8)bytes))
		testing.expect(t, seed.slots[index].opened)
		testing.expect(t, seed.slots[index].stamp.ino != seed.parent_stamp.ino)
		testing.expect_value(t, posix.lseek(seed.slots[index].fd, 1, .SET), posix.off_t(1))
	}
	testing.expect_value(t, measure_read_seeds(fixture.fd, &seed, allocator), dd.Error.Invalid)
	testing.expect_value(t, measure_release_seeds(&seed, mem.nil_allocator()), dd.Error.Invalid)
	testing.expect_value(t, measure_check_seeds(fixture.fd, &seed), dd.Error.None)
	for slot in seed.slots {
		testing.expect_value(t, posix.lseek(slot.fd, 0, .CUR), posix.off_t(1))
	}

	// Replace a leaf with the same bytes. The original descriptor still reads
	// its original bytes, while the recheck must refuse the namespace change.
	if !testing.expect_value(t, posix.renameat(fixture.fd, "icon.bin", fixture.fd, "old"), posix.result.OK) ||
	   !measure_seed_test_put(t, fixture.fd, "icon.bin", "eeeee", 5) {
		return
	}
	testing.expect_value(t, measure_seed_read_exact(&seed.slots[4], nil), dd.Error.None)
	testing.expect_value(t, measure_check_seeds(fixture.fd, &seed), dd.Error.Identity)
	testing.expect_value(t, seed.recheck, dd.Error.Identity)
	testing.expect_value(t, measure_seed_bytes(&seed, 4), "")
	testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None)
	testing.expect(t, !seed.active)
	testing.expect_value(t, measure_check_seeds(fixture.fd, &seed), dd.Error.Invalid)
	_, parent_error := inventory_parent(fixture.fd)
	testing.expect_value(t, parent_error, dd.Error.None)
}

@(test)
work_measure_seed_rejects_shape_and_aliases :: proc(t: ^testing.T) {
	Change :: enum { Missing, Extra, Case_Alias, Symlink, Hardlink, Directory, FIFO, Mode }
	for change in Change {
		fixture: Measure_Seed_Test_Dir
		opened := measure_seed_test_open(t, &fixture)
		defer { measure_seed_test_close(t, &fixture) }
		if !opened {
			continue
		}
		fd := fixture.fd
		if change != .Extra && change != .Case_Alias && change != .Mode {
			if !testing.expect_value(t, posix.unlinkat(fd, "icon.bin", {}), posix.result.OK) {
				continue
			}
		}

		status := posix.result.OK
		switch change {
		case .Missing:
		case .Extra:
			if !measure_seed_test_put(t, fd, "extra", "x", 1) {
				continue
			}
		case .Case_Alias:
			status = posix.renameat(fd, "icon.bin", fd, "extra")
			if status == .OK {
				status = posix.renameat(fd, "extra", fd, "Icon.bin")
			}
		case .Symlink: status = posix.symlinkat("main.bin", fd, "icon.bin")
		case .Hardlink: status = posix.linkat(fd, "main.bin", fd, "icon.bin", {})
		case .Directory: status = posix.mkdirat(fd, "icon.bin", posix.S_IRWXU)
		case .FIFO: status = posix.mkfifoat(fd, "icon.bin", {.IRUSR, .IWUSR})
		case .Mode: status = posix.fchmodat(fd, "icon.bin", {.IRUSR, .IWUSR, .IRGRP}, {})
		}
		if !testing.expect_value(t, status, posix.result.OK) {
			continue
		}
		want := dd.Error.Membership if change <= .Case_Alias else dd.Error.Identity
		seed: Measure_Seed
		testing.expect_value(t, measure_read_seed_pins(fd, &seed, mem.nil_allocator(), MEASURE_SEED_TEST_PINS), want)
		testing.expect(t, !seed.ready && !seed.active)
		testing.expect_value(t, seed.cleanup, dd.Error.None)
	}
}

@(test)
work_measure_seed_rejects_sizes_and_hashes :: proc(t: ^testing.T) {
	fixture: Measure_Seed_Test_Dir
	opened := measure_seed_test_open(t, &fixture, real_sizes = true)
	defer { measure_seed_test_close(t, &fixture) }
	if !opened {
		return
	}
	allocator := context.allocator
	seed: Measure_Seed
	defer { testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None) }
	// Exact real lengths with unrelated bytes exercise the public literal gate.
	testing.expect_value(t, measure_read_seeds(fixture.fd, &seed, allocator), dd.Error.Pin)
	testing.expect_value(t, seed.primary, dd.Error.Pin)
	fd := posix.openat(fixture.fd, "main.bin", {.WRONLY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) {
		return
	}
	defer { testing.expect_value(t, posix.close(fd), posix.result.OK) }
	for size in ([?]int{0, int(MEASURE_SEED.slots[0].bytes) - 1, MEASURE_SEED_MAX_BYTES + 1}) {
		if !testing.expect_value(t, posix.ftruncate(fd, posix.off_t(size)), posix.result.OK) {
			return
		}
		want := dd.Error.Bounds if size == 0 || size > MEASURE_SEED_MAX_BYTES else dd.Error.Membership
		testing.expect_value(t, measure_read_seeds(fixture.fd, &seed, allocator), want)
		testing.expect(t, !seed.ready && !seed.active)
	}

	for index in 0 ..< 4 {
		pins := MEASURE_SEED_TEST_PINS
		switch index {
		case 0: pins[4].name = "../icon.bin"
		case 1: pins[4].bytes = 0
		case 2: pins[4].bytes = MEASURE_SEED_MAX_BYTES + 1
		case 3: pins[4].sha256 = "zz"
		}
		want := [4]dd.Error{.Invalid, .Bounds, .Bounds, .Pin}
		testing.expect_value(t, measure_read_seed_pins(-1, &seed, allocator, pins), want[index])
	}
}

@(test)
work_measure_seed_rejects_byte_and_metadata_drift :: proc(t: ^testing.T) {
	allocator := context.allocator
	for mode_only in ([?]bool{false, true}) {
		fixture: Measure_Seed_Test_Dir
		opened := measure_seed_test_open(t, &fixture)
		defer { measure_seed_test_close(t, &fixture) }
		if !opened {
			continue
		}
		seed: Measure_Seed
		err := measure_read_seed_pins(fixture.fd, &seed, allocator, MEASURE_SEED_TEST_PINS)
		defer { testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None) }
		if !testing.expect_value(t, err, dd.Error.None) {
			continue
		}
		if mode_only {
			testing.expect_value(t, posix.fchmod(fixture.fd, {.IRUSR, .IXUSR}), posix.result.OK)
			defer { testing.expect_value(t, posix.fchmod(fixture.fd, posix.S_IRWXU), posix.result.OK) }
		} else {
			writer := posix.openat(fixture.fd, "cli.bin", {.WRONLY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, writer >= 0) {
				continue
			}
			defer { testing.expect_value(t, posix.close(writer), posix.result.OK) }
			changed := "XX"
			testing.expect(t, posix.pwrite(writer, raw_data(changed), uint(len(changed)), 0) == len(changed))
			testing.expect_value(t, measure_seed_bytes(&seed, 1), "bb")
			testing.expect_value(t, measure_seed_read_exact(&seed.slots[1], nil), dd.Error.Pin)
			// Prove the independent EOF check after an unchanged prefix.
			original := "bb+"
			testing.expect(t, posix.pwrite(writer, raw_data(original), uint(len(original)), 0) == len(original))
			testing.expect_value(t, measure_seed_read_exact(&seed.slots[1], nil), dd.Error.Membership)
			testing.expect_value(t, posix.ftruncate(writer, 1), posix.result.OK)
			testing.expect_value(t, measure_seed_read_exact(&seed.slots[1], nil), dd.Error.Membership)
		}
		testing.expect_value(t, measure_check_seeds(fixture.fd, &seed), dd.Error.Identity)
		testing.expect(t, !seed.ready && seed.active)
	}
}

@(private = "file")
Measure_Seed_Test_Allocator :: struct {
	backing: mem.Allocator,
	at, calls, free_count: int,
	fault: enum { Error, Empty, Short, Owned_Error },
	bad_free_size: int,
	owned: []u8,
	free_sizes: [5]int,
}

@(private = "file")
measure_seed_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old: rawptr, old_size: int, loc := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	state := (^Measure_Seed_Test_Allocator)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		state.calls += 1
		if state.calls == state.at {
			switch state.fault {
			case .Error: return nil, .Out_Of_Memory
			case .Empty: return nil, nil
			case .Short, .Owned_Error:
				block, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
				if err != nil {
					return block, err
				}
				state.owned = block
				if state.fault == .Short {
					return block[:size - 1], nil
				}
				return block, .Out_Of_Memory
			}
		}
	}
	if mode == .Free {
		if state.free_count < len(state.free_sizes) {
			state.free_sizes[state.free_count] = old_size
		}
		state.free_count += 1
		backing_size := old_size
		if old == raw_data(state.owned) {
			backing_size = len(state.owned)
			state.owned = nil
		}
		_, err := state.backing.procedure(state.backing.data, mode, size, alignment, old, backing_size, loc)
		if err == nil && old_size == state.bad_free_size {
			return nil, .Invalid_Pointer
		}
		return nil, err
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
work_measure_seed_releases_failed_allocations_in_reverse :: proc(t: ^testing.T) {
	fixture: Measure_Seed_Test_Dir
	opened := measure_seed_test_open(t, &fixture)
	defer { measure_seed_test_close(t, &fixture) }
	if !opened {
		return
	}
	for at in 1 ..= 5 {
		state := Measure_Seed_Test_Allocator{backing = context.allocator, at = at}
		allocator := mem.Allocator{measure_seed_test_allocate, &state}
		seed: Measure_Seed
		testing.expect_value(t, measure_read_seed_pins(fixture.fd, &seed, allocator, MEASURE_SEED_TEST_PINS),
			dd.Error.Allocation)
		testing.expect_value(t, state.calls, at)
		testing.expect_value(t, state.free_count, at - 1)
		for index in 0 ..< at - 1 {
			testing.expect_value(t, state.free_sizes[index], at - 1 - index)
		}
		for slot in seed.slots {
			testing.expect(t, !slot.opened && raw_data(slot.storage) == nil)
		}
		testing.expect(t, !seed.active && !seed.ready)
		testing.expect_value(t, seed.cleanup, dd.Error.None)
	}
	for probe in ([?]Measure_Seed_Test_Allocator{
		{at = 3, fault = .Empty},
		{at = 3, fault = .Short},
		{at = 3, fault = .Owned_Error, bad_free_size = 3},
	}) {
		state := probe
		state.backing = context.allocator
		allocator := mem.Allocator{measure_seed_test_allocate, &state}
		seed: Measure_Seed
		testing.expect_value(t, measure_read_seed_pins(fixture.fd, &seed, allocator, MEASURE_SEED_TEST_PINS),
			dd.Error.Allocation)
		testing.expect_value(t, seed.primary, dd.Error.Allocation)
		testing.expect(t, !seed.ready && !seed.active && state.owned == nil)
		switch state.fault {
		case .Error:
		case .Empty: testing.expect_value(t, state.free_sizes, [5]int{2, 1, 0, 0, 0})
		case .Short: testing.expect_value(t, state.free_sizes, [5]int{2, 2, 1, 0, 0})
		case .Owned_Error:
			testing.expect_value(t, state.free_sizes, [5]int{3, 2, 1, 0, 0})
			testing.expect_value(t, seed.slots[2].free_error, dd.Error.Allocation)
			testing.expect_value(t, seed.cleanup, dd.Error.Allocation)
		}
	}
}

@(test)
work_measure_seed_preserves_primary_and_cleanup_errors :: proc(t: ^testing.T) {
	fixture: Measure_Seed_Test_Dir
	opened := measure_seed_test_open(t, &fixture)
	defer { measure_seed_test_close(t, &fixture) }
	if !opened {
		return
	}
	state := Measure_Seed_Test_Allocator{backing = context.allocator, bad_free_size = 4}
	allocator := mem.Allocator{measure_seed_test_allocate, &state}
	seed: Measure_Seed
	defer { testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None) }
	pins := MEASURE_SEED_TEST_PINS
	pins[4].sha256 = MEASURE_SEED_TEST_PINS[0].sha256
	testing.expect_value(t, measure_read_seed_pins(fixture.fd, &seed, allocator, pins), dd.Error.Pin)
	testing.expect_value(t, seed.primary, dd.Error.Pin)
	testing.expect_value(t, seed.cleanup, dd.Error.Allocation)
	testing.expect_value(t, seed.slots[3].free_error, dd.Error.Allocation)
	testing.expect_value(t, state.free_sizes, [5]int{5, 4, 3, 2, 1})
	testing.expect(t, !seed.active)
	testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None)
	testing.expect_value(t, state.free_count, 5)
}

@(test)
work_measure_seed_reports_close_failure_without_retry :: proc(t: ^testing.T) {
	fixture: Measure_Seed_Test_Dir
	opened := measure_seed_test_open(t, &fixture)
	defer { measure_seed_test_close(t, &fixture) }
	if !opened {
		return
	}
	allocator := context.allocator
	seed: Measure_Seed
	err := measure_read_seed_pins(fixture.fd, &seed, allocator, MEASURE_SEED_TEST_PINS)
	defer { testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None) }
	if !testing.expect_value(t, err, dd.Error.None) {
		return
	}
	if !testing.expect_value(t, posix.close(seed.slots[2].fd), posix.result.OK) {
		return
	}
	testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.IO)
	testing.expect_value(t, seed.cleanup, dd.Error.IO)
	testing.expect_value(t, seed.slots[2].close_error, dd.Error.IO)
	for slot in seed.slots {
		testing.expect(t, !slot.opened && raw_data(slot.storage) == nil)
	}
	testing.expect_value(t, measure_release_seeds(&seed, allocator), dd.Error.None)
}
