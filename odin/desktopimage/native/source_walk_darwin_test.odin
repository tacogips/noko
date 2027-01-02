#+test

#+build darwin
package imagenative

import di ".."
import dd "../../desktopdelivery"
import local "../../desktopdelivery/local"
import "core:compress/deflate"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/posix"
import "core:testing"

foreign import walk_fixture_libc "system:c"
foreign walk_fixture_libc {
	@(private = "file", link_name = "flock")
	walk_fixture_flock :: proc "c"(fd, operation: i32) -> i32 ---
}

@(private = "file")
WALK_BUILD_LEAF :: "build-2f000000000000000000000000000000"
@(private = "file")
WALK_STAGE_LEAF :: "stage-00000000000000000000000000000053"
@(private = "file")
WALK_EVIDENCE_LEAF :: "stage-metadata-00000000000000000000000000000053"
@(private = "file")
WALK_FIXTURE_PLIST :: #load("../../../packaging/desktop/stage-info.plist.in", string)

@(private = "file")
Walk_Fixture_Wire :: struct {
	bytes: [8192]u8,
	at: int,
}

@(private = "file")
walk_fixture_raw :: proc(w: ^Walk_Fixture_Wire, bytes: []u8) {
	copy(w.bytes[w.at:w.at+len(bytes)], bytes)
	w.at += len(bytes)
}

@(private = "file")
walk_fixture_u32 :: proc(w: ^Walk_Fixture_Wire, n: u32) {
	v := [1]u32be{u32be(n)}
	walk_fixture_raw(w, mem.slice_to_bytes(v[:]))
}

@(private = "file")
walk_fixture_u64 :: proc(w: ^Walk_Fixture_Wire, n: u64) {
	v := [1]u64be{u64be(n)}
	walk_fixture_raw(w, mem.slice_to_bytes(v[:]))
}

@(private = "file")
walk_fixture_text :: proc(w: ^Walk_Fixture_Wire, s: string) {
	walk_fixture_u32(w, u32(len(s)))
	walk_fixture_raw(w, transmute([]u8)s)
}

@(private = "file")
walk_fixture_member :: proc(w: ^Walk_Fixture_Wire, m: dd.Member) {
	d := m.digest
	walk_fixture_text(w, m.name)
	walk_fixture_u32(w, u32(m.kind))
	walk_fixture_u32(w, u32(m.role))
	walk_fixture_u32(w, u32(m.mode))
	walk_fixture_u64(w, m.length)
	walk_fixture_raw(w, d[:])
}

@(private = "file")
walk_fixture_be32 :: proc(out: []u8, n: u32) {
	v := [1]u32be{u32be(n)}
	copy(out, mem.slice_to_bytes(v[:]))
}

@(private = "file")
walk_fixture_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	end := 8 + len(payload)
	walk_fixture_be32(out[0:4], u32(len(payload)))
	copy(out[4:], name)
	copy(out[8:], payload)
	walk_fixture_be32(out[end:end+4], hash.crc32(out[4:end]))
	return end+4
}

@(private = "file")
walk_fixture_icon :: proc(out: []u8) -> (int, bool) {
	tags := [?]string{"icp4", "icp5", "ic07", "ic08", "ic09", "ic10", "ic11", "ic12", "ic13", "ic14"}
	sizes := [?]int{16, 32, 128, 256, 512, 1024, 32, 64, 256, 512}
	at := 8
	for tag, i in tags {
		start := at
		side := sizes[i]
		rows, allocated := make([]u8, side*(side+1))
		if allocated != nil do return 0, false
		defer delete(rows)
		compressed: [dynamic]u8
		defer delete(compressed)
		if deflate.compress_zlib(&compressed, rows) != nil || len(out)-at < 65+len(compressed) do return 0, false
		copy(out[at:], tag)
		copy(out[at+8:], "\x89PNG\r\n\x1a\n")
		at += 16
		header: [13]u8
		walk_fixture_be32(header[0:4], u32(side))
		walk_fixture_be32(header[4:8], u32(side))
		header[8] = 8
		at += walk_fixture_png_chunk(out[at:], "IHDR", header[:])
		at += walk_fixture_png_chunk(out[at:], "IDAT", compressed[:])
		at += walk_fixture_png_chunk(out[at:], "IEND", nil)
		walk_fixture_be32(out[start+4:start+8], u32(at-start))
	}
	copy(out, "icns")
	walk_fixture_be32(out[4:8], u32(at))
	return at, true
}

@(private = "file")
Walk_Fixture_Root :: enum { Workspace, Run, Export, Toolchain, Parent }

@(private = "file")
Walk_Fixture :: struct {
	tmp: string,
	roots: [Walk_Fixture_Root]^os.File,
	canonical: [Walk_Fixture_Root][1024]u8,
	build, stage, app: posix.FD,
	images: [dd.Role][27]u32le,
	icon: [64*1024]u8,
	evidence: Walk_Fixture_Wire,
	projection: Approval_Projection,
	expected: local.Release_Source_Expected,
	baseline: local.Release_Baseline,
	input: Engine_Input,
	request_wire: [8192]u8,
	clock: u64,
	allocator: mem.Allocator,
	owner: Source_Walk_Owner,
	consumes, preflights, executions, cleanups, keychains: int,
	steps: [9]di.Effect,
	step_count: int,
	stop: di.Effect,
	deny_containment: bool,
	override_grant: bool,
}

@(private = "file")
walk_fixture_id :: proc(s: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

@(private = "file")
walk_fixture_dir :: proc(parent: posix.FD, leaf: cstring, mode: u16) -> posix.FD {
	if posix.mkdirat(parent, leaf, transmute(posix.mode_t)mode) != .OK do return -1
	return posix.openat(parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

@(private = "file")
walk_fixture_write :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring, mode: u16, bytes: []u8) -> bool {
	permissions := transmute(posix.mode_t)mode
	fd := posix.openat(parent, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, permissions)
	if !testing.expect(t, fd >= 0) do return false
	ok := posix.fchmod(fd, permissions) == .OK
	remaining := bytes
	for ok && len(remaining) > 0 {
		n := posix.write(fd, raw_data(remaining), uint(len(remaining)))
		if n < 0 && posix.errno() == .EINTR do continue
		ok = n > 0 && n <= len(remaining)
		if ok do remaining = remaining[n:]
	}
	closed := posix.close(fd)
	return testing.expect(t, ok && closed == .OK)
}

@(private = "file")
walk_fixture_close :: proc(t: ^testing.T, f: ^Walk_Fixture) {
	for fd in ([?]posix.FD{f.app, f.stage, f.build}) {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	for file in f.roots {
		if file != nil do testing.expect_value(t, os.close(file), nil)
	}
	if f.tmp != "" {
		testing.expect_value(t, os.remove_all(f.tmp), nil)
		delete(f.tmp)
	}
}

@(private = "file")
walk_fixture_roots :: proc(t: ^testing.T, f: ^Walk_Fixture, r: ^Approval_Request) -> bool {
	tmp, made := os.make_directory_temp("", "noko source composition-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.tmp = tmp
	dirs := [Walk_Fixture_Root]string{
		.Workspace = "run owner/workspace",
		.Run = "run owner",
		.Export = "reviewed export",
		.Toolchain = "reviewed tools",
		.Parent = "release parent",
	}
	if !testing.expect_value(t, os.make_directory(fmt.tprintf("%s/run owner", tmp), os.perm(0o700)), nil) do return false
	roots: [Walk_Fixture_Root]local.Release_Source_Root
	for dir, i in dirs {
		name := fmt.tprintf("%s/%s", tmp, dir)
		if i != .Run && !testing.expect_value(t, os.make_directory(name, os.perm(0o700)), nil) do return false
		file, opened := os.open(name)
		if !testing.expect_value(t, opened, nil) do return false
		f.roots[i] = file
		fd := posix.FD(os.fd(file))
		st: posix.stat_t
		path := &f.canonical[i]
		if !testing.expect(t, posix.fstat(fd, &st) == .OK &&
		                      posix.fcntl(fd, posix.FCNTL_Cmd(50), raw_data(path[:])) >= 0) {
			return false
		}
		n := strings.index_byte(string(path[:]), 0)
		if !testing.expect(t, n > 0) do return false
		roots[i] = {walk_fixture_id(st), string(path[:n])}
	}
	r.workspace, r.metadata_owner = roots[.Workspace], roots[.Run]
	r.source, r.toolchain, r.parent = roots[.Export], roots[.Toolchain], roots[.Parent]
	return testing.expect(t, walk_fixture_flock(i32(os.fd(f.roots[.Run])), 2 | 4) == 0)
}

@(private = "file")
walk_fixture_build :: proc(t: ^testing.T, f: ^Walk_Fixture, r: ^Approval_Request) -> bool {
	r.build.generation = {0 = 0x2f}
	r.bundle.generation = {15 = 0x53}
	ws := posix.FD(os.fd(f.roots[.Workspace]))
	f.build = walk_fixture_dir(ws, WALK_BUILD_LEAF, 0o700)
	if !testing.expect(t, f.build >= 0) do return false
	leaves := [dd.Role]cstring{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}
	entries := [dd.Role]string{.App = "odin/cmd/noko-app", .CLI = "odin/cmd/noko", .Storage = "odin/cmd/noko-storage"}
	vets := [dd.Role]string{
		.App = "-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
		.CLI = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
		.Storage = "-vet-packages:main,storage",
	}
	w: Walk_Fixture_Wire
	walk_fixture_text(&w, "noko-desktop-build/v1")
	walk_fixture_raw(&w, r.build.generation[:])
	walk_fixture_text(&w, r.stage.version)
	walk_fixture_u64(&w, r.stage.build_number)
	walk_fixture_text(&w, r.revision)
	walk_fixture_raw(&w, r.source_snapshot[:])
	walk_fixture_raw(&w, r.toolchain_snapshot[:])
	walk_fixture_u32(&w, u32(dd.Build_Mode.Release))
	walk_fixture_text(&w, "darwin_arm64")
	walk_fixture_u32(&w, u32(len(r.dependencies)))
	for dependency in r.dependencies {
		digest := dependency.identity
		walk_fixture_text(&w, dependency.name)
		walk_fixture_raw(&w, digest[:])
	}
	for role in dd.Role {
		leaf := string(leaves[role])
		output := fmt.tprintf("-out:%s/.build-2f000000000000000000000000000000/%s", r.workspace.path, leaf)
		words := [?]string{
			fmt.tprintf("%s/odin", r.toolchain.path), "build", entries[role], "-target:darwin_arm64",
			"-minimum-os-version:14.0", "-thread-count:1", "-no-rpath", "-extra-linker-flags:-Wl,-no_source_version",
			"-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", vets[role], "-o:speed", output,
			fmt.tprintf("-define:NOKO_VERSION=%s", r.stage.version),
		}
		count := len(words) if role == .CLI else len(words)-1
		r.arguments[role].count = u32(count)
		copy(r.arguments[role].words[:], words[:count])
		walk_fixture_u32(&w, u32(count))
		for word in words[:count] do walk_fixture_text(&w, word)

		f.images[role] = ENGINE_TEST_MACH
		f.images[role][26] = u32le(1+u32(role))
		bytes := mem.slice_to_bytes(f.images[role][:])
		if !walk_fixture_write(t, f.build, leaves[role], 0o755, bytes) do return false
		walk_fixture_member(&w, {leaf, .Executable, role, 0o755, u64(len(bytes)), dd.digest_bytes(bytes)})
	}
	bytes := w.bytes[:w.at]
	r.build.digest = dd.digest_bytes(bytes)
	r.stage.build_digest = r.build.digest
	return walk_fixture_write(t, f.build, "build.record", 0o600, bytes)
}

@(private = "file")
WALK_FIXTURE_LEAVES :: [?]cstring{"Contents", "Info.plist", "MacOS", "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns"}
@(private = "file")
WALK_FIXTURE_PARENTS :: [?]int{0, 1, 1, 3, 3, 3, 1, 7}

@(private = "file")
walk_fixture_app_pin :: proc(t: ^testing.T, fd: posix.FD, r: ^Approval_Request, w: ^Walk_Fixture_Wire,
                              slot: string, kind: Held_Metadata_Kind) -> bool {
	scope := Held_Metadata_Scope{r.run, r.attempt, {0 = 1}, r.workspace.id, r.workspace.id, slot, kind}
	pin, seen := held_metadata_reobserve(fd, scope, {mode = .No_Ticket}, nil)
	if !testing.expect_value(t, seen, Held_Metadata_Failure{}) do return false
	walk_fixture_u64(w, pin.identity.id.device)
	walk_fixture_u64(w, pin.identity.id.inode)
	digest := pin.stamp.digest
	walk_fixture_raw(w, []u8{pin.stamp.tag})
	walk_fixture_raw(w, digest[:])
	return true
}

@(private = "file")
walk_fixture_evidence :: proc(t: ^testing.T, f: ^Walk_Fixture, r: ^Approval_Request, leaf: cstring) -> bool {
	w := &f.evidence
	w^ = {}
	walk_fixture_raw(w, transmute([]u8)string("NOKO-STAGE-METADATA\x00\x01"))
	walk_fixture_u64(w, r.workspace.id.device)
	walk_fixture_u64(w, r.workspace.id.inode)
	walk_fixture_raw(w, r.bundle.generation[:])
	walk_fixture_raw(w, r.bundle.digest[:])
	if !walk_fixture_app_pin(t, f.app, r, w, dd.BUNDLE_NAME, .Directory) do return false
	for m in r.stage.members {
		path: [256]u8
		copy(path[:], m.name)
		flags: posix.O_Flags = {.NOFOLLOW, .NONBLOCK, .CLOEXEC}
		kind := Held_Metadata_Kind.File
		if m.kind == .Directory {
			flags += {.DIRECTORY}
			kind = .Directory
		}
		fd := posix.openat(f.app, cstring(raw_data(path[:])), flags)
		if !testing.expect(t, fd >= 0) do return false
		ok := walk_fixture_app_pin(t, fd, r, w, m.name, kind)
		closed := posix.close(fd)
		if !testing.expect(t, ok && closed == .OK) do return false
	}
	sum := dd.digest_bytes(w.bytes[:w.at])
	walk_fixture_raw(w, sum[:])
	return walk_fixture_write(t, posix.FD(os.fd(f.roots[.Run])), leaf, 0o400, w.bytes[:w.at])
}

@(private = "file")
walk_fixture_stage :: proc(t: ^testing.T, f: ^Walk_Fixture, r: ^Approval_Request) -> bool {
	ws := posix.FD(os.fd(f.roots[.Workspace]))
	f.stage = walk_fixture_dir(ws, WALK_STAGE_LEAF, 0o700)
	if !testing.expect(t, f.stage >= 0) do return false
	f.app = walk_fixture_dir(f.stage, dd.BUNDLE_NAME, 0o755)
	if !testing.expect(t, f.app >= 0) do return false
	dirs: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in dirs do fd = -1
	defer for fd in dirs[1:] {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	dirs[0] = f.app
	icon_size, icon_ok := walk_fixture_icon(f.icon[:])
	if !testing.expect(t, icon_ok) do return false
	short, version_err := dd.short_version(r.stage.version)
	if !testing.expect_value(t, version_err, dd.Error.None) do return false
	plist := fmt.tprintf(WALK_FIXTURE_PLIST, short, r.stage.build_number)
	layout := [dd.BUNDLE_MEMBER_COUNT]dd.Member{
		{name = "Contents", kind = .Directory, mode = 0o755},
		{name = "Contents/Info.plist", kind = .Plist, mode = 0o644},
		{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
		{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
		{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
		{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
		{name = "Contents/Resources", kind = .Directory, mode = 0o755},
		{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
	}
	parents, leaves := WALK_FIXTURE_PARENTS, WALK_FIXTURE_LEAVES
	for &m, i in r.stage.members {
		m = layout[i]
		parent, leaf := dirs[parents[i]], leaves[i]
		if m.kind == .Directory {
			dirs[i+1] = walk_fixture_dir(parent, leaf, m.mode)
			if !testing.expect(t, dirs[i+1] >= 0) do return false
			continue
		}
		bytes: []u8
		#partial switch m.kind {
		case .Executable: bytes = mem.slice_to_bytes(f.images[m.role][:])
		case .Plist: bytes = transmute([]u8)plist
		case .Icon: bytes = f.icon[:icon_size]
		}
		m.length, m.digest = u64(len(bytes)), dd.digest_bytes(bytes)
		if !walk_fixture_write(t, parent, leaf, m.mode, bytes) do return false
	}
	perms: u16 = 0o755
	for fd in dirs {
		if fd >= 0 && !testing.expect_value(t, posix.fchmod(fd, transmute(posix.mode_t)perms), .OK) do return false
	}
	r.icon = dd.digest_bytes(f.icon[:icon_size])
	w: Walk_Fixture_Wire
	walk_fixture_text(&w, "noko-desktop-tree/v1")
	walk_fixture_u32(&w, dd.BUNDLE_MEMBER_COUNT)
	for m in r.stage.members do walk_fixture_member(&w, m)
	r.stage.tree_digest = dd.digest_bytes(w.bytes[:w.at])
	w.at = 0
	walk_fixture_text(&w, "noko-desktop-bundle/v1")
	walk_fixture_raw(&w, r.bundle.generation[:])
	walk_fixture_raw(&w, r.stage.build_digest[:])
	walk_fixture_text(&w, r.stage.version)
	walk_fixture_u64(&w, r.stage.build_number)
	walk_fixture_u32(&w, dd.BUNDLE_MEMBER_COUNT)
	for m in r.stage.members do walk_fixture_member(&w, m)
	walk_fixture_raw(&w, r.stage.tree_digest[:])
	r.bundle.digest = dd.digest_bytes(w.bytes[:w.at])
	return walk_fixture_write(t, f.stage, "bundle.record", 0o600, w.bytes[:w.at]) &&
	       walk_fixture_evidence(t, f, r, WALK_EVIDENCE_LEAF)
}

// The wire fixture is local to this test file so the existing continuity
// fixture and its private symbols can remain unchanged.
@(private = "file")
walk_fixture_hex :: proc(id: dd.ID) -> string {
	out: [32]u8
	for b, i in id {
		copy(out[2*i:2*i+2], fmt.tprintf("%02x", b))
	}
	return fmt.tprintf("%s", string(out[:]))
}

@(private = "file")
walk_fixture_make :: proc(t: ^testing.T, f: ^Walk_Fixture) -> bool {
	f.build, f.stage, f.app = -1, -1, -1
	r, re := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	o, oe := approval_decode(Approval_Open, transmute([]u8)string(approval_vector_open_produce))
	if !testing.expect(t, re == .None && oe == .None) do return false
	if !walk_fixture_roots(t, f, &r) || !walk_fixture_build(t, f, &r) || !walk_fixture_stage(t, f, &r) do return false
	g := &o.grant
	g.workspace, g.metadata_owner, g.parent = r.workspace.id, r.metadata_owner.id, r.parent.id
	n, encoded := approval_encode(f.request_wire[:], r)
	if !testing.expect_value(t, encoded, dd.Error.None) do return false
	o.request_bytes = f.request_wire[:n]
	g.request = dd.digest_bytes(o.request_bytes)
	cmd := di.Image_Command{.Produce, r.build, r.bundle, di.Command_Request_Digest(g.request), {}}
	projected, err := approval_project(&o, g.request, g.policy, &r.stage, cmd, .Read_Authority)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	f.projection = projected
	f.expected, err = approval_source_expected(&f.projection)
	if !testing.expect_value(t, err, dd.Error.None) do return false
	p := &f.projection
	candidate := fmt.tprintf("%s/candidate-%s", r.parent.path, walk_fixture_hex(g.attempt))
	work := fmt.tprintf("%s/work-%s", r.parent.path, walk_fixture_hex(g.nonce))
	f.input = {
		grant = p.grant, authority = &p.authority, stage = &p.stage, policy = &p.policy,
		source = &f.expected, signing_text = p.signing_text, asset = p.asset, allocator = f.allocator,
		paths = {
			source = fmt.tprintf("%s/SOURCE", candidate), app = fmt.tprintf("%s/SOURCE/Noko.app", candidate),
			dmg = fmt.tprintf("%s/%s", candidate, p.asset), zip = fmt.tprintf("%s/archive.zip", work),
			entitlements = fmt.tprintf("%s/empty.plist", work), mountpoint = fmt.tprintf("%s/mount", work),
		},
	}
	if f.input.allocator.procedure == nil do f.input.allocator = context.allocator
	f.clock = 1
	baseline, inspected := source_fixture_inspect_baseline(t, walk_fixture_fd(f, .Workspace), walk_fixture_fd(f, .Run),
	                                                       &f.expected)
	if !inspected do return false
	f.baseline = baseline
	return true
}

@(private = "file")
walk_fixture_current :: proc(data: rawptr, b: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	f := (^Walk_Fixture)(data)
	if b.grant != f.input.grant || f.consumes != 1 do return {}, 0, engine_refuse(.Authority)
	if f.step_count == 0 || f.steps[f.step_count-1] != b.step {
		if f.step_count >= len(f.steps) do return {}, 0, engine_refuse(.Invalid)
		f.steps[f.step_count] = b.step
		f.step_count += 1
	}
	if b.step == f.stop do return {}, 0, engine_refuse(.Cancelled)
	g := b.grant
	if f.override_grant do g.nonce[0] ~= 1
	return g, f.clock, engine_ok()
}

@(private = "file")
walk_fixture_permission :: proc(data: rawptr, b: Engine_Boundary) -> Engine_Outcome {
	f := (^Walk_Fixture)(data)
	if b != (Engine_Boundary{f.input.grant, .Private_Copy}) || f.deny_containment || f.consumes != 1 {
		return engine_refuse(.Authority)
	}
	return engine_ok()
}

@(private = "file")
walk_fixture_fd :: proc(f: ^Walk_Fixture, root: Walk_Fixture_Root) -> posix.FD {
	return posix.FD(os.fd(f.roots[root]))
}

@(private = "file")
walk_fixture_open :: proc(f: ^Walk_Fixture) -> Engine_Outcome {
	// lifetime: the fixture, its host callbacks and every input view stay live through close.
	return source_walk_open(&f.owner, walk_fixture_fd(f, .Workspace), walk_fixture_fd(f, .Run),
	                        walk_fixture_fd(f, .Parent), &f.projection, &f.baseline, &f.input, f,
	                        walk_fixture_current, walk_fixture_permission)
}

@(private = "file")
walk_fixture_consume :: proc(data: rawptr, g: Engine_Grant) -> Engine_Outcome {
	f := (^Walk_Fixture)(data)
	if g != f.input.grant || f.consumes != 0 do return engine_refuse(.Authority)
	f.consumes += 1
	return engine_ok()
}

@(private = "file")
walk_fixture_effects :: proc(f: ^Walk_Fixture) -> Engine_Effects {
	return {
		data = f, consume = walk_fixture_consume, current = walk_fixture_current,
		read_source = proc(data: rawptr, b: Engine_Boundary, e: ^local.Release_Source_Expected) -> (^local.Release_Source, Engine_Outcome) {
			return source_walk_read_source(&((^Walk_Fixture)(data)).owner, b, e)
		},
		copy_source = proc(data: rawptr, b: Engine_Boundary, s: ^local.Release_Source) -> Engine_Outcome {
			return source_walk_copy_source(&((^Walk_Fixture)(data)).owner, b, s)
		},
		walk_stage_copy = proc(data: rawptr, b: Engine_Boundary) -> (Engine_Stage_Copy, Engine_Outcome) {
			return source_walk_stage_copy(&((^Walk_Fixture)(data)).owner, b)
		},
		keychain = proc(data: rawptr, b: Engine_Boundary) -> (Keychain_Observation, Engine_Outcome) {
			f := (^Walk_Fixture)(data)
			f.keychains += 1
			if b != (Engine_Boundary{f.input.grant, .Explicit_Keychain}) do return {}, engine_refuse(.Authority)
			return {f.input.policy.signing, true, true, true, true}, engine_ok()
		},
		preflight = proc(data: rawptr, _: Engine_Boundary, _: Engine_Tool_Request) -> (Tool_Preflight, Engine_Outcome) {
			((^Walk_Fixture)(data)).preflights += 1
			return {}, engine_refuse(.Invalid)
		},
		execute = proc(data: rawptr, _: Engine_Boundary, _: ^Tool_Invocation) -> (Tool_Execution, Tool_Observation, Engine_Outcome) {
			((^Walk_Fixture)(data)).executions += 1
			return {}, {}, engine_refuse(.Invalid)
		},
		measure = proc(_: rawptr, _: Engine_Boundary, _: Engine_Measure_Kind, _: string) -> (Engine_File, Engine_Outcome) {
			return {}, engine_refuse(.Invalid)
		},
		walk_app = proc(_: rawptr, _: Engine_Boundary, _: string, _: Attachment) -> (Engine_Walk, Engine_Outcome) {
			return {}, engine_refuse(.Invalid)
		},
		signature = proc(_: rawptr, _: Engine_Boundary, _: Tool_Target, _: string, _: Attachment) -> (Engine_Code_Observation, Engine_Outcome) {
			return {}, engine_refuse(.Invalid)
		},
		write_record = proc(_: rawptr, _: Engine_Boundary, _: Engine_Record_Kind, _: []u8) -> Engine_Outcome {
			return engine_refuse(.Invalid)
		},
		read_set = proc(_: rawptr, _: Engine_Boundary, _: Engine_Files_At) -> (Engine_Records, Engine_Outcome) {
			return {}, engine_refuse(.Invalid)
		},
		close_candidate = proc(_: rawptr, _: Engine_Boundary) -> Engine_Outcome { return engine_refuse(.Invalid) },
		cleanup = proc(data: rawptr, req: Engine_Cleanup_Request) -> Engine_Outcome {
			f := (^Walk_Fixture)(data)
			f.cleanups += 1
			if req.set != {} || req.attachment != {} || req.boundary.step != .Sign_Storage {
				return engine_refuse(.Invalid)
			}
			return source_walk_contain(&f.owner)
		},
	}
}

@(private = "file")
walk_fixture_prepared :: proc(t: ^testing.T, f: ^Walk_Fixture) -> (^local.Release_Source, ^local.Release_Source) {
	if !walk_fixture_make(t, f) || !testing.expect_value(t, walk_fixture_open(f), engine_ok()) ||
	   !testing.expect_value(t, walk_fixture_consume(f, f.input.grant), engine_ok()) {
		return nil, nil
	}
	first, a := source_walk_read_source(&f.owner, {f.input.grant, .Build_Argv}, &f.expected)
	second, b := source_walk_read_source(&f.owner, {f.input.grant, .Source_Recheck}, &f.expected)
	if !testing.expect(t, a == engine_ok() && b == engine_ok() && first != nil && second != nil) do return nil, nil
	return first, second
}

@(private = "file")
walk_fixture_gone :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring) {
	stat: posix.stat_t
	testing.expect_value(t, held_tree_named(parent, leaf, &stat), dd.Error.Membership)
}

@(test)
source_walk_real_engine_stops_before_signing :: proc(t: ^testing.T) {
	f: Walk_Fixture
	defer walk_fixture_close(t, &f)
	defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
	if !walk_fixture_make(t, &f) || !testing.expect_value(t, walk_fixture_open(&f), engine_ok()) do return
	f.stop = .Sign_Storage
	effects := walk_fixture_effects(&f)
	result := engine_produce(&f.input, &effects)
	testing.expect_value(t, result.outcome, engine_refuse(.Cancelled))
	testing.expect_value(t, result.row.s.progress.last, di.Effect.Private_Copy)
	testing.expect_value(t, result.row.s.progress.consumed, u8(1))
	testing.expect(t, result.produced == {} && result.receipt == {} && result.submissions == {})
	testing.expect(t, f.owner._walked && f.consumes == 1 && f.keychains == 1 && f.cleanups == 1 &&
	                  f.preflights == 0 && f.executions == 0)
	prefix := [?]di.Effect{.Produce_Grant, .Build_Argv, .Darwin_Stage, .Creation_Pins, .Source_Custody,
	                       .Explicit_Keychain, .Source_Recheck, .Private_Copy, .Sign_Storage}
	testing.expect(t, f.step_count == len(prefix) && f.steps == prefix)
	walk_fixture_gone(t, walk_fixture_fd(&f, .Parent), source_copy_leaf(&f.owner._copy, .Candidate))
	for node in f.owner._copy._nodes do testing.expect(t, !node.open && !node.owned)
}

@(test)
source_walk_returns_independent_unsigned_rows_and_bytes :: proc(t: ^testing.T) {
	f: Walk_Fixture
	defer walk_fixture_close(t, &f)
	defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
	first, second := walk_fixture_prepared(t, &f)
	if second == nil do return
	b := Engine_Boundary{f.input.grant, .Private_Copy}
	if !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) do return
	observed, out := source_walk_stage_copy(&f.owner, b)
	if !testing.expect_value(t, out, engine_ok()) do return
	testing.expect(t, observed.members == f.projection.stage.members && observed.root.device == b.grant.parent.device)
	app: posix.stat_t
	parent := walk_fixture_fd(&f, .Parent)
	candidate := source_copy_leaf(&f.owner._copy, .Candidate)
	path := fmt.tprintf("%s/SOURCE/Noko.app", string(candidate))
	path_z: [128]u8
	copy(path_z[:], path)
	if !testing.expect_value(t, posix.fstatat(parent, cstring(raw_data(path_z[:])), &app, {.SYMLINK_NOFOLLOW}), .OK) do return
	testing.expect_value(t, observed.root, walk_fixture_id(app))
	for member, i in observed.members {
		bytes := observed.files[i]
		if member.kind == .Directory {
			testing.expect(t, bytes == nil)
			continue
		}
		testing.expect(t, u64(len(bytes)) == member.length && dd.digest_bytes(bytes) == member.digest)
		testing.expect(t, slice.equal(bytes, second.files[i]) && raw_data(bytes) != raw_data(second.files[i]))
		testing.expect(t, raw_data(bytes) != raw_data(first.files[i]))
		slot := Source_Copy_Slot(i + int(Source_Copy_Slot.App) + 1)
		testing.expect(t, raw_data(bytes) != raw_data(f.owner._copy._files[slot].bytes))
	}
	repeated, denied := source_walk_stage_copy(&f.owner, b)
	testing.expect(t, repeated.root == {} && denied == engine_refuse(.Authority))
	testing.expect_value(t, source_walk_contain(&f.owner), engine_ok())
	walk_fixture_gone(t, parent, candidate)
}

@(test)
source_walk_refuses_each_changed_unsigned_node :: proc(t: ^testing.T) {
	for slot in Source_Copy_Slot {
		if slot < .App do continue
		f: Walk_Fixture
		defer walk_fixture_close(t, &f)
		defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
		_, second := walk_fixture_prepared(t, &f)
		if second == nil do return
		b := Engine_Boundary{f.input.grant, .Private_Copy}
		if !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) do return
		node := &f.owner._copy._nodes[slot]
		if !testing.expect_value(t, posix.fchmod(node.fd, transmute(posix.mode_t)u16(0o700)), .OK) do return
		copy, out := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, copy.root == {} && out == engine_refuse(.Metadata))
		retry, again := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, retry.root == {} && again == out)
		testing.expect_value(t, source_walk_contain(&f.owner).status, Engine_Status.Unknown)
		for held in f.owner._copy._nodes do testing.expect(t, !held.open)
		leaf := source_copy_leaf(&f.owner._copy, .Candidate)
		stat: posix.stat_t
		testing.expect_value(t, held_tree_named(walk_fixture_fd(&f, .Parent), leaf, &stat), dd.Error.None)
	}
}

@(test)
source_walk_refuses_stale_source_and_same_byte_evidence_replacement :: proc(t: ^testing.T) {
	for stale in ([?]bool{true, false}) {
		f: Walk_Fixture
		defer walk_fixture_close(t, &f)
		defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
		first, second := walk_fixture_prepared(t, &f)
		if second == nil do return
		b := Engine_Boundary{f.input.grant, .Private_Copy}
		if stale {
			testing.expect_value(t, source_walk_copy_source(&f.owner, b, first), engine_refuse(.Authority))
			testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_refuse(.Authority))
			testing.expect(t, f.owner._copy._self == nil)
			continue
		}
		if !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) do return
		run := walk_fixture_fd(&f, .Run)
		w := &f.evidence
		if !walk_fixture_write(t, run, "replacement", 0o400, w.bytes[:w.at]) ||
		   !testing.expect_value(t, posix.renameat(run, "replacement", run, WALK_EVIDENCE_LEAF), .OK) {
			return
		}
		copy, out := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, copy.root == {} && out == engine_refuse(.Identity))
		testing.expect(t, !f.owner._walked)
		testing.expect_value(t, source_walk_contain(&f.owner), engine_ok())
		walk_fixture_gone(t, walk_fixture_fd(&f, .Parent), source_copy_leaf(&f.owner._copy, .Candidate))
	}
}

@(test)
source_walk_fences_deadline_grant_and_cancel_before_readback :: proc(t: ^testing.T) {
	for fault in 0..<3 {
		f: Walk_Fixture
		defer walk_fixture_close(t, &f)
		defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
		_, second := walk_fixture_prepared(t, &f)
		if second == nil do return
		b := Engine_Boundary{f.input.grant, .Private_Copy}
		if !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) do return
		errors := [3]dd.Error{.Timeout, .Authority, .Cancelled}
		switch fault {
		case 0: f.clock = b.grant.deadline
		case 1: f.override_grant = true
		case 2: f.stop = .Private_Copy
		}
		copy, out := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, copy.root == {} && out == engine_refuse(errors[fault]))
		f.clock, f.override_grant, f.stop = 1, false, .None
		retry, again := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, retry.root == {} && again == out)
		f.deny_containment = true
		testing.expect_value(t, source_walk_contain(&f.owner), Engine_Outcome{.Unknown, .Authority, .None})
		for held in f.owner._copy._nodes do testing.expect(t, !held.open && held.owned)
	}
}

@(private = "file")
Walk_Fixture_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at, mutate_at: int,
	change_fd: posix.FD,
	changed: bool,
}

@(private = "file")
walk_fixture_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                              old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	a := (^Walk_Fixture_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		a.calls += 1
		if a.calls == a.mutate_at {
			a.changed = posix.fchmod(a.change_fd, transmute(posix.mode_t)u16(0o600)) == .OK
		}
		if a.calls == a.fail_at do return nil, .Out_Of_Memory
	}
	return a.backing.procedure(a.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
source_walk_reclaims_partial_file_readbacks_and_final_read_failure :: proc(t: ^testing.T) {
	// Five independent file buffers, then the final original-source read.
	for fail in 1..=6 {
		a := Walk_Fixture_Allocator{backing = context.allocator}
		f: Walk_Fixture
		defer walk_fixture_close(t, &f)
		defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
		if !walk_fixture_make(t, &f) do return
		// lifetime: a backs all allocations until after owner close.
		f.input.allocator = {walk_fixture_allocate, &a}
		if !testing.expect_value(t, walk_fixture_open(&f), engine_ok()) ||
		   !testing.expect_value(t, walk_fixture_consume(&f, f.input.grant), engine_ok()) {
			return
		}
		_, built := source_walk_read_source(&f.owner, {f.input.grant, .Build_Argv}, &f.expected)
		second, rechecked := source_walk_read_source(&f.owner, {f.input.grant, .Source_Recheck}, &f.expected)
		if !testing.expect(t, built == engine_ok() && rechecked == engine_ok() && second != nil) do return
		b := Engine_Boundary{f.input.grant, .Private_Copy}
		if !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) do return

		a.fail_at = a.calls + fail
		observed, failed := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, observed.root == {} && failed == (Engine_Outcome{.Failed, .Allocation, .None}))
		testing.expect_value(t, source_walk_contain(&f.owner), engine_ok())
		testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
		testing.expect(t, f.owner._second == nil && f.owner._read._first.allocator.procedure == nil)
		for file in f.owner._files do testing.expect(t, file.bytes == nil)
		for node in f.owner._copy._nodes do testing.expect(t, !node.open && !node.owned)
		walk_fixture_gone(t, walk_fixture_fd(&f, .Parent), source_copy_leaf(&f.owner._copy, .Candidate))
	}
}

@(test)
source_walk_refuses_foreign_names_and_preserves_sentinel :: proc(t: ^testing.T) {
	for name in ([?]cstring{"_CodeSignature", "CodeResources", "info.plist", "extra"}) {
		f: Walk_Fixture
		defer walk_fixture_close(t, &f)
		defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
		_, second := walk_fixture_prepared(t, &f)
		if second == nil do return
		b := Engine_Boundary{f.input.grant, .Private_Copy}
		parent := walk_fixture_fd(&f, .Parent)
		sentinel := transmute([]u8)string("outside the candidate")
		if !walk_fixture_write(t, parent, "sentinel", 0o600, sentinel) ||
		   !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) {
			return
		}
		dir := f.owner._copy._nodes[.Contents].fd
		// Case-insensitive filesystems require removing the old spelling before
		// introducing the distinct fixture node.
		if name == "info.plist" && !testing.expect_value(t, posix.unlinkat(dir, "Info.plist", {}), .OK) {
			return
		}
		if !walk_fixture_write(t, dir, name, 0o644, sentinel) do return
		// Account for the test's known parent change to exercise exact child
		// membership as well as the ordinary directory stat fence.
		stat: posix.stat_t
		if !testing.expect_value(t, posix.fstat(dir, &stat), .OK) do return
		f.owner._copy._nodes[.Contents].stat = stat
		copy, out := source_walk_stage_copy(&f.owner, b)
		testing.expect(t, copy.root == {} && (out == engine_refuse(.Membership) || out == engine_refuse(.Identity)))
		testing.expect_value(t, source_walk_contain(&f.owner).status, Engine_Status.Unknown)
		fd := posix.openat(parent, "sentinel", {.NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, fd >= 0) do return
		bytes: [64]u8
		n := posix.read(fd, raw_data(bytes[:]), len(bytes))
		closed := posix.close(fd)
		testing.expect(t, n == len(sentinel) && slice.equal(bytes[:len(sentinel)], sentinel) && closed == .OK)
	}
}

@(test)
source_walk_fences_a_sibling_mutated_during_file_observation :: proc(t: ^testing.T) {
	a := Walk_Fixture_Allocator{backing = context.allocator}
	f := Walk_Fixture{allocator = {walk_fixture_allocate, &a}}
	defer walk_fixture_close(t, &f)
	defer testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
	_, second := walk_fixture_prepared(t, &f)
	if second == nil do return
	b := Engine_Boundary{f.input.grant, .Private_Copy}
	if !testing.expect_value(t, source_walk_copy_source(&f.owner, b, second), engine_ok()) do return
	// Change an unaffected sibling after the observer has checked the plist
	// edge, while it allocates the first retained buffer.
	a.mutate_at, a.change_fd = a.calls + 1, f.owner._copy._nodes[.Icon].fd
	result, out := source_walk_stage_copy(&f.owner, b)
	testing.expect(t, a.changed && result.root == {} && out == engine_refuse(.Identity))
	testing.expect(t, f.owner._files[.Plist].bytes != nil && f.owner._files[.Icon].bytes == nil)
	testing.expect_value(t, source_walk_contain(&f.owner).status, Engine_Status.Unknown)
	testing.expect_value(t, source_walk_close(&f.owner), engine_ok())
	for file in f.owner._files do testing.expect(t, file.bytes == nil)
}
