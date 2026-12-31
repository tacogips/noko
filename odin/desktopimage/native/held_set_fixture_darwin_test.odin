#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:crypto/sha2"
import "core:os"
import "core:sys/posix"
import "core:testing"

HELD_SET_TEST_VERSION :: "1.2.3-rc.1+offline"
HELD_SET_TEST_ASSET :: "noko-app-1.2.3-rc.1+offline-darwin-arm64.dmg"
HELD_SET_TEST_SUM_NAME :: "noko-app-1.2.3-rc.1+offline-darwin-arm64.dmg.sha256"
HELD_SET_TEST_SUM :: "b0f252370acf0fed2bc1692d5a6834c2ef7c306859a62db38ab608dc229a7cb5  " + HELD_SET_TEST_ASSET + "\n"
HELD_SET_TEST_MANIFEST :: "opaque manifest\n"
HELD_SET_TEST_CASK :: "opaque cask\n"
HELD_SET_TEST_CANDIDATE :: "candidate-0200000000000000000000000000000a"
HELD_SET_TEST_COPY :: "copy-0200000000000000000000000000000a"
HELD_SET_TEST_DEST :: "Offline destination"
HELD_SET_TEST_IMAGE_SIZE :: 131082

Held_Set_Test_Fixture :: struct {
	path: [1024]u8,
	created: bool,
	parent, root, casks, image, checksum, manifest, cask: posix.FD,
	root_name: cstring,
	material: Held_Set_Material,
	evidence: Held_Set_Evidence,
	candidate_has_provenance: bool,
}

@(private = "file")
held_set_test_write :: proc(fd: posix.FD, payload: string) -> bool {
	for offset := 0; offset < len(payload); {
		remaining := len(payload) - offset
		n := posix.write(fd, raw_data(payload[offset:]), uint(remaining))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 || n > remaining do return false
		offset += n
	}
	return true
}

@(private = "file")
held_set_test_open :: proc(parent: posix.FD, name: cstring, directory: bool) -> posix.FD {
	if directory {
		if posix.mkdirat(parent, name, transmute(posix.mode_t)u16(0o700)) != .OK do return -1
		return posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	}
	return posix.openat(parent, name, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK},
	                    transmute(posix.mode_t)u16(0o600))
}

held_set_test_stat :: proc(t: ^testing.T, fd: posix.FD) -> Held_File_Stamp {
	st: posix.stat_t
	testing.expect_value(t, posix.fstat(fd, &st), .OK)
	return {
		id = {u64(u32(st.st_dev)), u64(st.st_ino)}, mode = st.st_mode, uid = st.st_uid,
		gid = st.st_gid, length = st.st_size, links = st.st_nlink, modified = st.st_mtim,
		changed = st.st_ctim, created = st.st_birthtimespec, flags = st.st_flags, generation = st.st_gen,
	}
}

held_set_test_advance_mtime :: proc(fd: posix.FD, previous: Held_File_Stamp) -> bool {
	// Keep mtime after birth so Darwin cannot backdate the creation time.
	// Advance by whole seconds so the change survives coarse timestamp resolution.
	latest := max(previous.created.tv_sec, previous.modified.tv_sec)
	if latest > max(type_of(latest)) - 2 do return false
	times := [2]posix.timespec{{0, posix.UTIME_OMIT}, {latest + 2, 0}}
	return posix.futimens(fd, &times) == .OK
}

@(private = "file")
held_set_test_creation :: proc(
	t: ^testing.T, f: ^Held_Set_Test_Fixture, fd: posix.FD,
	root, parent: dd.Root_ID, slot: string, kind: Held_Metadata_Kind,
) -> Held_Metadata_Pin {
	stat := held_set_test_stat(t, fd)
	m := &f.material
	binding := Held_Metadata_Binding{m.run, m.attempt, m.request, root, parent, {}, kind}
	copy(binding.slot[:], slot)
	// Existing independent raw ACL and dual-xattr oracle.
	stamp := held_meta_test_raw_stamp(t, fd)
	return {binding, {stat.id, stat.generation, stat.created}, stamp}
}

@(private)
held_set_test_measure :: proc(payload: string) -> dd.Digest {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)payload)
	digest: dd.Digest
	sha2.final(&hash, digest[:])
	return digest
}

held_set_test_pin_file :: proc(
	t: ^testing.T, fd: posix.FD, leaf: string, pin: ^Held_Set_File, digest: dd.Digest,
) -> Engine_File {
	st := held_set_test_stat(t, fd)
	testing.expect(t, pin.creation.identity == (Held_Metadata_Identity{st.id, st.generation, st.created}), leaf)
	pin.local_pin = Held_File_Pin{
		parent = pin.creation.binding.parent, id = st.id, content = {u64(st.length), digest},
		stamp = st, provenance = pin.creation.stamp, binding = pin.creation.binding, ticket_mode = .No_Ticket,
	}
	copy(pin.local_pin.leaf[:], leaf)
	return {st.id, u64(st.length), digest}
}

held_set_test_init :: proc(t: ^testing.T, f: ^Held_Set_Test_Fixture, at: Engine_Files_At, bad_sum := false) -> bool {
	f.parent, f.root, f.casks = -1, -1, -1
	f.image, f.checksum, f.manifest, f.cask = -1, -1, -1, -1
	f.root_name = HELD_SET_TEST_CANDIDATE if at == .Candidate else HELD_SET_TEST_COPY
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return false
	prefix := string(base)
	suffix :: "/noko held set.XXXXXXXX"
	if !testing.expect(t, len(prefix) + len(suffix) < len(f.path)) do return false
	copy(f.path[:], prefix)
	copy(f.path[len(prefix):], suffix)
	path := posix.mkdtemp(raw_data(f.path[:]))
	if !testing.expect(t, path != nil) do return false
	f.created = true
	f.parent = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if !testing.expect(t, f.parent >= 0) do return false
	parent := held_set_test_stat(t, f.parent).id

	f.root = held_set_test_open(f.parent, f.root_name, true)
	if !testing.expect(t, f.root >= 0) do return false
	root := held_set_test_stat(t, f.root).id
	m, e := &f.material, &f.evidence
	m.at, m.uid, m.parent = at, posix.geteuid(), parent
	m.run[0], m.attempt[0], m.attempt[15], m.request[0] = 1, 2, 10, 3
	m.version_len = copy(m.version[:], HELD_SET_TEST_VERSION)
	e.root.creation = held_set_test_creation(t, f, f.root, parent, parent, string(f.root_name), .Directory)
	m.expected.parent, m.expected.root = parent, root
	if at >= .Copy_With_Cask {
		f.casks = held_set_test_open(f.root, "Casks", true)
		if !testing.expect(t, f.casks >= 0) do return false
		casks := held_set_test_stat(t, f.casks).id
		m.expected.casks_dir = casks
		e.casks.creation = held_set_test_creation(t, f, f.casks, root, root, "Casks", .Directory)
		f.cask = held_set_test_open(f.casks, "noko-app.rb", false)
		if !testing.expect(t, f.cask >= 0) do return false
		e.cask.creation = held_set_test_creation(t, f, f.cask, root, casks, "Casks/noko-app.rb", .File)
		if !testing.expect(t, held_set_test_write(f.cask, HELD_SET_TEST_CASK)) do return false
		m.expected.cask = held_set_test_pin_file(t, f.cask, "noko-app.rb", &e.cask, held_set_test_measure(HELD_SET_TEST_CASK))
		e.casks.stat = held_set_test_stat(t, f.casks)
	}

	f.manifest = held_set_test_open(f.root, "image.record", false)
	if !testing.expect(t, f.manifest >= 0) do return false
	e.manifest.creation = held_set_test_creation(t, f, f.manifest, root, root, "image.record", .File)
	if !testing.expect(t, held_set_test_write(f.manifest, HELD_SET_TEST_MANIFEST)) do return false
	m.expected.manifest = held_set_test_pin_file(t, f.manifest, "image.record", &e.manifest, held_set_test_measure(HELD_SET_TEST_MANIFEST))

	f.image = held_set_test_open(f.root, HELD_SET_TEST_ASSET, false)
	if !testing.expect(t, f.image >= 0) do return false
	e.image.creation = held_set_test_creation(t, f, f.image, root, root, HELD_SET_TEST_ASSET, .File)
	image: [HELD_SET_TEST_IMAGE_SIZE]u8
	for i in 0 ..< len(image) - len("last block") do image[i] = u8(i % 256)
	copy(image[len(image) - len("last block"):], "last block")
	if !testing.expect(t, held_set_test_write(f.image, string(image[:]))) do return false
	image_digest := dd.Digest{
		0xb0, 0xf2, 0x52, 0x37, 0x0a, 0xcf, 0x0f, 0xed, 0x2b, 0xc1, 0x69, 0x2d, 0x5a, 0x68, 0x34, 0xc2,
		0xef, 0x7c, 0x30, 0x68, 0x59, 0xa6, 0x2d, 0xb3, 0x8a, 0xb6, 0x08, 0xdc, 0x22, 0x9a, 0x7c, 0xb5,
	}
	m.expected.image = held_set_test_pin_file(t, f.image, HELD_SET_TEST_ASSET, &e.image, image_digest)
	if at == .Candidate {
		f.candidate_has_provenance = e.image.creation.stamp.tag == 2
		e.image.creation = {}
		e.image.local_pin.provenance = {tag = 1}
	}

	f.checksum = held_set_test_open(f.root, HELD_SET_TEST_SUM_NAME, false)
	if !testing.expect(t, f.checksum >= 0) do return false
	e.checksum.creation = held_set_test_creation(t, f, f.checksum, root, root, HELD_SET_TEST_SUM_NAME, .File)
	sum := HELD_SET_TEST_SUM[:len(HELD_SET_TEST_SUM) - 1] if bad_sum else HELD_SET_TEST_SUM
	if !testing.expect(t, held_set_test_write(f.checksum, sum)) do return false
	m.expected.checksum = held_set_test_pin_file(t, f.checksum, HELD_SET_TEST_SUM_NAME, &e.checksum, held_set_test_measure(sum))

	sibling := held_set_test_open(f.parent, "unrelated sibling", false)
	if !testing.expect(t, sibling >= 0) do return false
	if !testing.expect_value(t, posix.close(sibling), .OK) do return false
	if at == .Durable {
		if !testing.expect_value(t, posix.renameat(f.parent, f.root_name, f.parent, HELD_SET_TEST_DEST), .OK) do return false
		f.root_name = HELD_SET_TEST_DEST
		m.destination_len = copy(m.destination[:], HELD_SET_TEST_DEST)
		// Keep the original creation slot and use separately reopened custody.
		if !testing.expect_value(t, posix.close(f.root), .OK) {
			f.root = -1
			return false
		}
		f.root = posix.openat(f.parent, f.root_name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if !testing.expect(t, f.root >= 0) do return false
	}
	e.root.stat, e.parent_stat = held_set_test_stat(t, f.root), held_set_test_stat(t, f.parent)
	e.material = m^
	// Prove the unmutated inputs reach descriptor observation before any
	// negative test can treat a preparation failure as its expected refusal.
	plan: Held_Set_Plan
	prepared := held_set_prepare(m, e, &plan)
	return testing.expect_value(t, prepared, .None)
}

held_set_test_destroy :: proc(t: ^testing.T, f: ^Held_Set_Test_Fixture) {
	for fd in ([4]posix.FD{f.cask, f.manifest, f.checksum, f.image}) {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	if f.casks >= 0 {
		for name in ([2]cstring{"noko-app.rb", ".extra"}) {
			rc := posix.unlinkat(f.casks, name, {})
			testing.expect(t, rc == .OK || posix.errno() == .ENOENT)
		}
		testing.expect_value(t, posix.close(f.casks), .OK)
	}
	if f.root >= 0 {
		rc := posix.unlinkat(f.root, "Casks", {.REMOVEDIR})
		testing.expect(t, rc == .OK || posix.errno() == .ENOENT)
		for name in ([8]cstring{
			HELD_SET_TEST_ASSET, HELD_SET_TEST_SUM_NAME, "image.record", ".hidden", "Image.record",
			"saved.record", "alias", "noko-app.rb",
		}) {
			rc = posix.unlinkat(f.root, name, {})
			testing.expect(t, rc == .OK || posix.errno() == .ENOENT)
		}
		testing.expect_value(t, posix.close(f.root), .OK)
	}
	if f.parent >= 0 {
		for name in ([4]cstring{f.root_name, "alternate root", "unrelated sibling", "old root"}) {
			flags: posix.AT_Flags = {.REMOVEDIR}
			if name == "unrelated sibling" do flags = {}
			rc := posix.unlinkat(f.parent, name, flags)
			testing.expect(t, rc == .OK || posix.errno() == .ENOENT)
		}
		testing.expect_value(t, posix.close(f.parent), .OK)
	}
	if f.created do testing.expect_value(t, os.remove(string(cstring(raw_data(f.path[:])))), nil)
}
