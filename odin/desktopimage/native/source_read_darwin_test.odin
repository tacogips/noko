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

foreign import source_fixture_libc "system:c"
foreign source_fixture_libc {
	@(private = "file", link_name = "flock")
	source_fixture_flock :: proc "c"(fd, operation: i32) -> i32 ---
}

@(private = "file")
SOURCE_BUILD_LEAF :: "build-2f000000000000000000000000000000"
@(private = "file")
SOURCE_STAGE_LEAF :: "stage-00000000000000000000000000000053"
@(private = "file")
SOURCE_EVIDENCE_LEAF :: "stage-metadata-00000000000000000000000000000053"
@(private = "file")
SOURCE_FIXTURE_PLIST :: #load("../../../packaging/desktop/stage-info.plist.in", string)

@(private = "file")
Source_Fixture_Wire :: struct {
	bytes: [8192]u8,
	at: int,
}

@(private = "file")
source_fixture_raw :: proc(w: ^Source_Fixture_Wire, bytes: []u8) {
	copy(w.bytes[w.at:w.at+len(bytes)], bytes)
	w.at += len(bytes)
}

@(private = "file")
source_fixture_u32 :: proc(w: ^Source_Fixture_Wire, n: u32) {
	v := [1]u32be{u32be(n)}
	source_fixture_raw(w, mem.slice_to_bytes(v[:]))
}

@(private = "file")
source_fixture_u64 :: proc(w: ^Source_Fixture_Wire, n: u64) {
	v := [1]u64be{u64be(n)}
	source_fixture_raw(w, mem.slice_to_bytes(v[:]))
}

@(private = "file")
source_fixture_text :: proc(w: ^Source_Fixture_Wire, s: string) {
	source_fixture_u32(w, u32(len(s)))
	source_fixture_raw(w, transmute([]u8)s)
}

@(private = "file")
source_fixture_member :: proc(w: ^Source_Fixture_Wire, m: dd.Member) {
	d := m.digest
	source_fixture_text(w, m.name)
	source_fixture_u32(w, u32(m.kind))
	source_fixture_u32(w, u32(m.role))
	source_fixture_u32(w, u32(m.mode))
	source_fixture_u64(w, m.length)
	source_fixture_raw(w, d[:])
}

@(private = "file")
source_fixture_be32 :: proc(out: []u8, n: u32) {
	v := [1]u32be{u32be(n)}
	copy(out, mem.slice_to_bytes(v[:]))
}

@(private = "file")
source_fixture_png_chunk :: proc(out: []u8, name: string, payload: []u8) -> int {
	end := 8 + len(payload)
	source_fixture_be32(out[0:4], u32(len(payload)))
	copy(out[4:], name)
	copy(out[8:], payload)
	source_fixture_be32(out[end:end+4], hash.crc32(out[4:end]))
	return end+4
}

@(private = "file")
source_fixture_icon :: proc(out: []u8) -> (int, bool) {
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
		source_fixture_be32(header[0:4], u32(side))
		source_fixture_be32(header[4:8], u32(side))
		header[8] = 8
		at += source_fixture_png_chunk(out[at:], "IHDR", header[:])
		at += source_fixture_png_chunk(out[at:], "IDAT", compressed[:])
		at += source_fixture_png_chunk(out[at:], "IEND", nil)
		source_fixture_be32(out[start+4:start+8], u32(at-start))
	}
	copy(out, "icns")
	source_fixture_be32(out[4:8], u32(at))
	return at, true
}

@(private = "file")
Source_Fixture_Root :: enum { Workspace, Run, Export, Toolchain, Parent }

@(private = "file")
Source_Fixture :: struct {
	tmp: string,
	roots: [Source_Fixture_Root]^os.File,
	canonical: [Source_Fixture_Root][1024]u8,
	build, stage, app: posix.FD,
	images: [dd.Role][27]u32le,
	icon: [64*1024]u8,
	evidence: Source_Fixture_Wire,
	projection: Approval_Projection,
	expected: local.Release_Source_Expected,
	baseline: local.Release_Baseline,
	input: Engine_Input,
	request_wire: [8192]u8,
	clock: u64,
	seen: int,
	fail_at: int,
	reply: Engine_Outcome,
	different_grant: bool,
}

@(private = "file")
source_fixture_id :: proc(s: posix.stat_t) -> dd.Root_ID {
	return {u64(u32(s.st_dev)), u64(s.st_ino)}
}

@(private = "file")
source_fixture_dir :: proc(parent: posix.FD, leaf: cstring, mode: u16) -> posix.FD {
	if posix.mkdirat(parent, leaf, transmute(posix.mode_t)mode) != .OK do return -1
	return posix.openat(parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

@(private = "file")
source_fixture_write :: proc(t: ^testing.T, parent: posix.FD, leaf: cstring, mode: u16, bytes: []u8) -> bool {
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
source_fixture_close :: proc(t: ^testing.T, f: ^Source_Fixture) {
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
source_fixture_roots :: proc(t: ^testing.T, f: ^Source_Fixture, r: ^Approval_Request) -> bool {
	tmp, made := os.make_directory_temp("", "noko source continuity-*", context.allocator)
	if !testing.expect_value(t, made, nil) do return false
	f.tmp = tmp
	dirs := [Source_Fixture_Root]string{
		.Workspace = "run owner/workspace",
		.Run = "run owner",
		.Export = "reviewed export",
		.Toolchain = "reviewed tools",
		.Parent = "release parent",
	}
	if !testing.expect_value(t, os.make_directory(fmt.tprintf("%s/run owner", tmp), os.perm(0o700)), nil) do return false
	roots: [Source_Fixture_Root]local.Release_Source_Root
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
		roots[i] = {source_fixture_id(st), string(path[:n])}
	}
	r.workspace, r.metadata_owner = roots[.Workspace], roots[.Run]
	r.source, r.toolchain, r.parent = roots[.Export], roots[.Toolchain], roots[.Parent]
	return testing.expect(t, source_fixture_flock(i32(os.fd(f.roots[.Run])), 2 | 4) == 0)
}

@(private = "file")
source_fixture_build :: proc(t: ^testing.T, f: ^Source_Fixture, r: ^Approval_Request) -> bool {
	r.build.generation = {0 = 0x2f}
	r.bundle.generation = {15 = 0x53}
	ws := posix.FD(os.fd(f.roots[.Workspace]))
	f.build = source_fixture_dir(ws, SOURCE_BUILD_LEAF, 0o700)
	if !testing.expect(t, f.build >= 0) do return false
	leaves := [dd.Role]cstring{.App = "noko-app", .CLI = "noko", .Storage = "noko-storage"}
	entries := [dd.Role]string{.App = "odin/cmd/noko-app", .CLI = "odin/cmd/noko", .Storage = "odin/cmd/noko-storage"}
	vets := [dd.Role]string{
		.App = "-vet-packages:main,appservice,appmodel,appdecide,appshell,runs_screen,rundecide,runtrace,timeline_screen,operations_screen",
		.CLI = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,searchcli,workcli,workplan,workview,quotacli,storagecli",
		.Storage = "-vet-packages:main,storage",
	}
	w: Source_Fixture_Wire
	source_fixture_text(&w, "noko-desktop-build/v1")
	source_fixture_raw(&w, r.build.generation[:])
	source_fixture_text(&w, r.stage.version)
	source_fixture_u64(&w, r.stage.build_number)
	source_fixture_text(&w, r.revision)
	source_fixture_raw(&w, r.source_snapshot[:])
	source_fixture_raw(&w, r.toolchain_snapshot[:])
	source_fixture_u32(&w, u32(dd.Build_Mode.Release))
	source_fixture_text(&w, "darwin_arm64")
	source_fixture_u32(&w, u32(len(r.dependencies)))
	for dependency in r.dependencies {
		digest := dependency.identity
		source_fixture_text(&w, dependency.name)
		source_fixture_raw(&w, digest[:])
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
		source_fixture_u32(&w, u32(count))
		for word in words[:count] do source_fixture_text(&w, word)

		f.images[role] = ENGINE_TEST_MACH
		f.images[role][26] = u32le(1+u32(role))
		bytes := mem.slice_to_bytes(f.images[role][:])
		if !source_fixture_write(t, f.build, leaves[role], 0o755, bytes) do return false
		source_fixture_member(&w, {leaf, .Executable, role, 0o755, u64(len(bytes)), dd.digest_bytes(bytes)})
	}
	bytes := w.bytes[:w.at]
	r.build.digest = dd.digest_bytes(bytes)
	r.stage.build_digest = r.build.digest
	return source_fixture_write(t, f.build, "build.record", 0o600, bytes)
}

@(private = "file")
SOURCE_FIXTURE_LEAVES :: [?]cstring{"Contents", "Info.plist", "MacOS", "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns"}
@(private = "file")
SOURCE_FIXTURE_PARENTS :: [?]int{0, 1, 1, 3, 3, 3, 1, 7}

@(private = "file")
source_fixture_app_pin :: proc(t: ^testing.T, fd: posix.FD, r: ^Approval_Request, w: ^Source_Fixture_Wire,
                              slot: string, kind: Held_Metadata_Kind) -> bool {
	scope := Held_Metadata_Scope{r.run, r.attempt, {0 = 1}, r.workspace.id, r.workspace.id, slot, kind}
	pin, seen := held_metadata_reobserve(fd, scope, {mode = .No_Ticket}, nil)
	if !testing.expect_value(t, seen, Held_Metadata_Failure{}) do return false
	source_fixture_u64(w, pin.identity.id.device)
	source_fixture_u64(w, pin.identity.id.inode)
	digest := pin.stamp.digest
	source_fixture_raw(w, []u8{pin.stamp.tag})
	source_fixture_raw(w, digest[:])
	return true
}

@(private = "file")
source_fixture_evidence :: proc(t: ^testing.T, f: ^Source_Fixture, r: ^Approval_Request, leaf: cstring) -> bool {
	w := &f.evidence
	w^ = {}
	source_fixture_raw(w, transmute([]u8)string("NOKO-STAGE-METADATA\x00\x01"))
	source_fixture_u64(w, r.workspace.id.device)
	source_fixture_u64(w, r.workspace.id.inode)
	source_fixture_raw(w, r.bundle.generation[:])
	source_fixture_raw(w, r.bundle.digest[:])
	if !source_fixture_app_pin(t, f.app, r, w, dd.BUNDLE_NAME, .Directory) do return false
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
		ok := source_fixture_app_pin(t, fd, r, w, m.name, kind)
		closed := posix.close(fd)
		if !testing.expect(t, ok && closed == .OK) do return false
	}
	sum := dd.digest_bytes(w.bytes[:w.at])
	source_fixture_raw(w, sum[:])
	return source_fixture_write(t, posix.FD(os.fd(f.roots[.Run])), leaf, 0o400, w.bytes[:w.at])
}

@(private = "file")
source_fixture_stage :: proc(t: ^testing.T, f: ^Source_Fixture, r: ^Approval_Request) -> bool {
	ws := posix.FD(os.fd(f.roots[.Workspace]))
	f.stage = source_fixture_dir(ws, SOURCE_STAGE_LEAF, 0o700)
	if !testing.expect(t, f.stage >= 0) do return false
	f.app = source_fixture_dir(f.stage, dd.BUNDLE_NAME, 0o755)
	if !testing.expect(t, f.app >= 0) do return false
	dirs: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in dirs do fd = -1
	defer for fd in dirs[1:] {
		if fd >= 0 do testing.expect_value(t, posix.close(fd), .OK)
	}
	dirs[0] = f.app
	icon_size, icon_ok := source_fixture_icon(f.icon[:])
	if !testing.expect(t, icon_ok) do return false
	short, version_err := dd.short_version(r.stage.version)
	if !testing.expect_value(t, version_err, dd.Error.None) do return false
	plist := fmt.tprintf(SOURCE_FIXTURE_PLIST, short, r.stage.build_number)
	layout := ENGINE_SIGNED_LAYOUT
	parents, leaves := SOURCE_FIXTURE_PARENTS, SOURCE_FIXTURE_LEAVES
	for entry, i in layout[1:dd.BUNDLE_MEMBER_COUNT+1] {
		m := &r.stage.members[i]
		m.name, m.role, m.mode = entry.path, entry.role, entry.mode
		parent := dirs[parents[i]]
		leaf := leaves[i]
		if entry.kind == .Directory {
			m.kind = .Directory
			dirs[i+1] = source_fixture_dir(parent, leaf, 0o755)
			if !testing.expect(t, dirs[i+1] >= 0) do return false
			continue
		}
		bytes: []u8
		#partial switch entry.kind {
		case .Executable:
			m.kind, bytes = .Executable, mem.slice_to_bytes(f.images[m.role][:])
		case .Plist:
			m.kind, bytes = .Plist, transmute([]u8)plist
		case .Icon:
			m.kind, bytes = .Icon, f.icon[:icon_size]
		}
		m.length, m.digest = u64(len(bytes)), dd.digest_bytes(bytes)
		if !source_fixture_write(t, parent, leaf, m.mode, bytes) do return false
	}
	perms: u16 = 0o755
	for fd in dirs {
		if fd >= 0 && !testing.expect_value(t, posix.fchmod(fd, transmute(posix.mode_t)perms), .OK) do return false
	}
	r.icon = dd.digest_bytes(f.icon[:icon_size])
	w: Source_Fixture_Wire
	source_fixture_text(&w, "noko-desktop-tree/v1")
	source_fixture_u32(&w, dd.BUNDLE_MEMBER_COUNT)
	for m in r.stage.members do source_fixture_member(&w, m)
	r.stage.tree_digest = dd.digest_bytes(w.bytes[:w.at])
	w.at = 0
	source_fixture_text(&w, "noko-desktop-bundle/v1")
	source_fixture_raw(&w, r.bundle.generation[:])
	source_fixture_raw(&w, r.stage.build_digest[:])
	source_fixture_text(&w, r.stage.version)
	source_fixture_u64(&w, r.stage.build_number)
	source_fixture_u32(&w, dd.BUNDLE_MEMBER_COUNT)
	for m in r.stage.members do source_fixture_member(&w, m)
	source_fixture_raw(&w, r.stage.tree_digest[:])
	r.bundle.digest = dd.digest_bytes(w.bytes[:w.at])
	return source_fixture_write(t, f.stage, "bundle.record", 0o600, w.bytes[:w.at]) &&
	       source_fixture_evidence(t, f, r, SOURCE_EVIDENCE_LEAF)
}

// Independently inventory the published fixture before any consumed read.
@(private)
source_fixture_inspect_baseline :: proc(t: ^testing.T, ws_fd, run_fd: posix.FD,
                                        expected: ^local.Release_Source_Expected) -> (local.Release_Baseline, bool) {
	ws, ws_err := local.workspace_open(ws_fd, expected.workspace.id)
	if !testing.expect_value(t, ws_err, dd.Error.None) do return {}, false
	run, run_err := local.workspace_open(run_fd, expected.metadata_owner.id)
	baseline: local.Release_Baseline
	ok := testing.expect_value(t, run_err, dd.Error.None)
	if ok {
		ok = testing.expect_value(t, local.workspace_bind_stage_metadata(&ws, &run), dd.Error.None)
		if ok {
			allowed := dd.Outcome{decision = .Allow, publication = .Unchanged}
			build, observed := local.inspect_build_baseline(&ws, expected.build, context.allocator)
			ok = testing.expect_value(t, observed, allowed)
			if ok {
				roots := local.Release_Baseline_Roots{expected.workspace, expected.metadata_owner, expected.source,
				                                    expected.toolchain}
				baseline, observed = local.inspect_release_baseline(&ws, roots, &build, expected.bundle, context.allocator)
				ok = testing.expect_value(t, observed, allowed)
			}
		}
	}
	ws_closed := local.workspace_close(&ws)
	run_closed := local.workspace_close(&run)
	ws_ok := testing.expect_value(t, ws_closed, dd.Error.None)
	run_ok := testing.expect_value(t, run_closed, dd.Error.None)
	if !ok || !ws_ok || !run_ok do return {}, false
	return baseline, true
}

@(private = "file")
source_fixture_make :: proc(t: ^testing.T, f: ^Source_Fixture) -> bool {
	f.build, f.stage, f.app = -1, -1, -1
	r, re := approval_decode(Approval_Request, transmute([]u8)string(approval_vector_request))
	o, oe := approval_decode(Approval_Open, transmute([]u8)string(approval_vector_open_produce))
	if !testing.expect(t, re == .None && oe == .None) do return false
	if !source_fixture_roots(t, f, &r) || !source_fixture_build(t, f, &r) || !source_fixture_stage(t, f, &r) do return false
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
	candidate := fmt.tprintf("%s/candidate", r.parent.path)
	work := fmt.tprintf("%s/work", r.parent.path)
	f.input = {
		grant = p.grant, authority = &p.authority, stage = &p.stage, policy = &p.policy,
		source = &f.expected, signing_text = p.signing_text, asset = p.asset, allocator = context.allocator,
		paths = {
			source = fmt.tprintf("%s/SOURCE", candidate), app = fmt.tprintf("%s/SOURCE/Noko.app", candidate),
			dmg = fmt.tprintf("%s/%s", candidate, p.asset), zip = fmt.tprintf("%s/archive.zip", work),
			entitlements = fmt.tprintf("%s/empty.plist", work), mountpoint = fmt.tprintf("%s/mount", work),
		},
	}
	f.clock = 1
	ws, run := posix.FD(os.fd(f.roots[.Workspace])), posix.FD(os.fd(f.roots[.Run]))
	baseline, inspected := source_fixture_inspect_baseline(t, ws, run, &f.expected)
	if !inspected do return false
	f.baseline = baseline
	return true
}

// This offline callback observes the supplied boundary and supplies test clock
// samples. It never starts a tool, touches an account or issues a grant.
@(private = "file")
source_fixture_current :: proc(data: rawptr, boundary: Engine_Boundary) -> (Engine_Grant, u64, Engine_Outcome) {
	f := (^Source_Fixture)(data)
	f.seen += 1
	if boundary.grant != f.input.grant ||
	   (boundary.step != .Build_Argv && boundary.step != .Source_Recheck && boundary.step != .Private_Copy) {
		return {}, 0, engine_refuse(.Authority)
	}
	if f.seen == f.fail_at do return {}, f.clock, f.reply
	grant := f.input.grant
	if f.different_grant do grant.nonce[0] ~= 1
	return grant, f.clock, engine_ok()
}

@(private = "file")
source_fixture_open :: proc(f: ^Source_Fixture, owner: ^Source_Read_Owner) -> Engine_Outcome {
	// lifetime: the fixture and its allocator stay live through owner close.
	return source_read_open(owner, posix.FD(os.fd(f.roots[.Workspace])), posix.FD(os.fd(f.roots[.Run])),
	                        &f.projection, &f.baseline, &f.input, f, source_fixture_current)
}

@(private = "file")
source_fixture_read :: proc(f: ^Source_Fixture, owner: ^Source_Read_Owner, step: di.Effect) -> (^local.Release_Source, Engine_Outcome) {
	return source_read(owner, {f.input.grant, step}, &f.expected)
}

@(private = "file")
source_fixture_equal :: proc(t: ^testing.T, first, second: ^local.Release_Source) {
	if !testing.expect(t, first != nil && second != nil && first != second) do return
	testing.expect(t, first.build == second.build && first.bundle == second.bundle &&
	                  first.target == second.target && first.revision == second.revision &&
	                  first.description == second.description)
	testing.expect(t, local.release_source_same_continuity(first, second))
	for bytes, i in first.files {
		testing.expect(t, slice.equal(bytes, second.files[i]))
		if first.description.members[i].kind == .Directory {
			testing.expect(t, bytes == nil && second.files[i] == nil)
		} else {
			testing.expect(t, raw_data(bytes) != raw_data(second.files[i]))
		}
	}
}

@(private = "file")
source_fixture_replace_evidence :: proc(t: ^testing.T, f: ^Source_Fixture, reseal: bool) -> bool {
	run := posix.FD(os.fd(f.roots[.Run]))
	if reseal {
		if !source_fixture_evidence(t, f, &f.projection._source_request, "replacement") do return false
	} else {
		w := &f.evidence
		if !source_fixture_write(t, run, "replacement", 0o400, w.bytes[:w.at]) do return false
	}
	return testing.expect_value(t, posix.renameat(run, "replacement", run, SOURCE_EVIDENCE_LEAF), .OK)
}

@(private = "file")
source_fixture_replace_staged_cli :: proc(t: ^testing.T, f: ^Source_Fixture) -> bool {
	bytes := mem.slice_to_bytes(f.images[.CLI][:])
	return source_fixture_write(t, f.stage, "replacement", 0o755, bytes) &&
	       testing.expect_value(t, posix.renameat(f.stage, "replacement", f.app, "Contents/MacOS/noko"), .OK) &&
	       source_fixture_replace_evidence(t, f, true)
}

@(test)
source_read_retains_two_real_snapshots_and_compares_the_original :: proc(t: ^testing.T) {
	f: Source_Fixture
	defer source_fixture_close(t, &f)
	if !source_fixture_make(t, &f) do return
	owner: Source_Read_Owner
	defer testing.expect_value(t, source_read_close(&owner), engine_ok())
	if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return
	first, build := source_fixture_read(&f, &owner, .Build_Argv)
	second, recheck := source_fixture_read(&f, &owner, .Source_Recheck)
	if !testing.expect(t, build == engine_ok() && recheck == engine_ok()) do return
	source_fixture_equal(t, first, second)
	testing.expect(t, local.baseline_matches(&f.baseline, first) && local.baseline_matches(&f.baseline, second))
	copy_boundary := Engine_Boundary{f.input.grant, .Private_Copy}
	testing.expect_value(t, source_read_copy_gate(&owner, copy_boundary, second), engine_ok())
	testing.expect_value(t, source_read_final(&owner, copy_boundary, second), engine_ok())
	source_fixture_equal(t, first, second)

	// Replace a staged executable with exactly the same bytes and regenerate
	// valid evidence for its new inode. Independently pin the replacement for
	// a separate owner to demonstrate it can still pass the locked read.
	if !source_fixture_replace_staged_cli(t, &f) do return
	ws, run := posix.FD(os.fd(f.roots[.Workspace])), posix.FD(os.fd(f.roots[.Run]))
	replacement, inspected := source_fixture_inspect_baseline(t, ws, run, &f.expected)
	if !inspected do return
	fresh: Source_Read_Owner
	defer testing.expect_value(t, source_read_close(&fresh), engine_ok())
	opened := source_read_open(&fresh, ws, run, &f.projection, &replacement, &f.input, &f, source_fixture_current)
	if !testing.expect_value(t, opened, engine_ok()) do return
	replaced, admitted := source_fixture_read(&f, &fresh, .Build_Argv)
	if !testing.expect(t, admitted == engine_ok() && replaced != nil) do return
	testing.expect(t, replaced.description == first.description && slice.equal(replaced.files[3], first.files[3]))
	testing.expect(t, !local.release_source_same_continuity(first, replaced))
	testing.expect_value(t, source_read_final(&owner, copy_boundary, second), engine_refuse(.Identity))
	source_fixture_equal(t, first, second)
	seen := f.seen
	testing.expect_value(t, source_read_final(&owner, copy_boundary, second), engine_refuse(.Identity))
	testing.expect_value(t, f.seen, seen)
}

@(test)
source_read_refuses_equal_evidence_replacement_and_first_pointer :: proc(t: ^testing.T) {
	f: Source_Fixture
	defer source_fixture_close(t, &f)
	if !source_fixture_make(t, &f) do return
	for replace_evidence in ([?]bool{false, true}) {
		owner: Source_Read_Owner
		defer testing.expect_value(t, source_read_close(&owner), engine_ok())
		if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return
		first, built := source_fixture_read(&f, &owner, .Build_Argv)
		if !testing.expect(t, built == engine_ok() && first != nil) do return
		if replace_evidence && !source_fixture_replace_evidence(t, &f, false) do return
		second, checked := source_fixture_read(&f, &owner, .Source_Recheck)
		if replace_evidence {
			testing.expect(t, second == nil && checked == engine_refuse(.Identity))
		} else {
			if !testing.expect(t, second != nil && checked == engine_ok()) do return
			boundary := Engine_Boundary{f.input.grant, .Private_Copy}
			testing.expect_value(t, source_read_copy_gate(&owner, boundary, first), engine_refuse(.Authority))
			testing.expect_value(t, source_read_final(&owner, boundary, second), engine_refuse(.Authority))
		}
	}
}

@(test)
source_read_requires_valid_independent_baseline :: proc(t: ^testing.T) {
	f: Source_Fixture
	defer source_fixture_close(t, &f)
	if !source_fixture_make(t, &f) do return
	ws, run := posix.FD(os.fd(f.roots[.Workspace])), posix.FD(os.fd(f.roots[.Run]))
	owner: Source_Read_Owner
	defer testing.expect_value(t, source_read_close(&owner), engine_ok())
	empty: local.Release_Baseline
	for baseline, i in ([?]^local.Release_Baseline{nil, &empty}) {
		err := dd.Error.Authority if i == 0 else dd.Error.Identity
		out := source_read_open(&owner, ws, run, &f.projection, baseline, &f.input, &f, source_fixture_current)
		testing.expect_value(t, out, engine_refuse(err))
		got, read := source_fixture_read(&f, &owner, .Build_Argv)
		testing.expect(t, got == nil && read == engine_refuse(.Authority) && f.seen == 0)
	}
	if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return
	got, read := source_fixture_read(&f, &owner, .Build_Argv)
	testing.expect(t, read == engine_ok() && local.baseline_matches(&f.baseline, got))
}

@(private = "file")
source_fixture_change_build_mtime :: proc(t: ^testing.T, f: ^Source_Fixture) -> bool {
	fd := posix.openat(f.build, "noko", {.NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, fd >= 0) do return false
	defer testing.expect_value(t, posix.close(fd), .OK)
	before, after: posix.stat_t
	if !testing.expect_value(t, posix.fstat(fd, &before), .OK) do return false
	times := [2]posix.timespec{{0, posix.UTIME_OMIT}, {1, 0}}
	if before.st_mtim.tv_sec == 1 do times[1].tv_sec = 2
	return testing.expect_value(t, posix.futimens(fd, &times), .OK) &&
	       testing.expect_value(t, posix.fstat(fd, &after), .OK) &&
	       testing.expect(t, source_fixture_id(before) == source_fixture_id(after) &&
	                         before.st_mtim.tv_sec != after.st_mtim.tv_sec)
}

@(test)
source_read_refuses_baseline_drift_at_each_read :: proc(t: ^testing.T) {
	Drift :: enum { Evidence_Replacement, Build_Mtime, Resealed_Staged_Identity }
	for step in ([?]di.Effect{.Build_Argv, .Source_Recheck, .Private_Copy}) {
		for drift in Drift {
			f: Source_Fixture
			defer source_fixture_close(t, &f)
			if !source_fixture_make(t, &f) do return
			owner: Source_Read_Owner
			defer testing.expect_value(t, source_read_close(&owner), engine_ok())
			if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return

			first, second: ^local.Release_Source
			if step != .Build_Argv {
				built: Engine_Outcome
				first, built = source_fixture_read(&f, &owner, .Build_Argv)
				if !testing.expect(t, first != nil && built == engine_ok()) do return
			}
			boundary := Engine_Boundary{f.input.grant, step}
			if step == .Private_Copy {
				rechecked: Engine_Outcome
				second, rechecked = source_fixture_read(&f, &owner, .Source_Recheck)
				if !testing.expect(t, second != nil && rechecked == engine_ok()) do return
				if !testing.expect_value(t, source_read_copy_gate(&owner, boundary, second), engine_ok()) do return
			}
			switch drift {
			case .Evidence_Replacement: if !source_fixture_replace_evidence(t, &f, false) do return
			case .Build_Mtime: if !source_fixture_change_build_mtime(t, &f) do return
			case .Resealed_Staged_Identity: if !source_fixture_replace_staged_cli(t, &f) do return
			}

			if step == .Private_Copy {
				testing.expect_value(t, source_read_final(&owner, boundary, second), engine_refuse(.Identity))
			} else {
				got, out := source_fixture_read(&f, &owner, step)
				testing.expect(t, got == nil && out == engine_refuse(.Identity))
			}
			// A failed read must leave the already accepted snapshots intact and fence all further work.
			testing.expect(t, (owner._first.allocator.procedure != nil) == (first != nil) &&
			                  (owner._second.allocator.procedure != nil) == (second != nil))
			if first != nil do testing.expect(t, local.baseline_matches(&f.baseline, first))
			if second != nil do source_fixture_equal(t, first, second)
			seen := f.seen
			got, again := source_fixture_read(&f, &owner, step)
			testing.expect(t, got == nil && again == engine_refuse(.Identity) && f.seen == seen)
		}
	}
}

@(private = "file")
Source_Fixture_Allocator :: struct {
	backing: mem.Allocator,
	calls, fail_at: int,
}

@(private = "file")
source_fixture_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                                old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	state := (^Source_Fixture_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at do return nil, .Out_Of_Memory
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
source_read_fences_allocation_failures_across_all_reads :: proc(t: ^testing.T) {
	f: Source_Fixture
	defer source_fixture_close(t, &f)
	if !source_fixture_make(t, &f) do return
	for failed_read in ([?]di.Effect{.Build_Argv, .Source_Recheck, .Private_Copy}) {
		a := Source_Fixture_Allocator{backing = context.allocator}
		// lifetime: the owner and its snapshots are closed before allocator state leaves this iteration.
		f.input.allocator = {procedure = source_fixture_allocate, data = &a}
		defer f.input.allocator = context.allocator
		owner: Source_Read_Owner
		defer testing.expect_value(t, source_read_close(&owner), engine_ok())
		if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return
		if failed_read == .Build_Argv do a.fail_at = a.calls + 1
		first, built := source_fixture_read(&f, &owner, .Build_Argv)
		failure := Engine_Outcome{.Failed, .Allocation, .None}
		if failed_read == .Build_Argv {
			testing.expect(t, first == nil && built == failure)
			continue
		}
		if !testing.expect(t, first != nil && built == engine_ok()) do return
		if failed_read == .Source_Recheck do a.fail_at = a.calls + 1
		second, rechecked := source_fixture_read(&f, &owner, .Source_Recheck)
		if failed_read == .Source_Recheck {
			testing.expect(t, second == nil && rechecked == failure)
		} else {
			if !testing.expect(t, second != nil && rechecked == engine_ok()) do return
			a.fail_at = a.calls + 1
			boundary := Engine_Boundary{f.input.grant, .Private_Copy}
			testing.expect_value(t, source_read_final(&owner, boundary, second), failure)
			testing.expect(t, local.release_source_same_continuity(first, second))
		}
		seen := f.seen
		retry, refused := source_fixture_read(&f, &owner, .Source_Recheck)
		testing.expect(t, retry == nil && refused == failure && f.seen == seen)
	}
}

@(test)
source_read_fences_wrong_input_order_and_busy_lock :: proc(t: ^testing.T) {
	f: Source_Fixture
	defer source_fixture_close(t, &f)
	if !source_fixture_make(t, &f) do return
	for fault in 0..<3 {
		owner: Source_Read_Owner
		defer testing.expect_value(t, source_read_close(&owner), engine_ok())
		if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return
		before := f.seen
		switch fault {
		case 0:
			substitute := f.expected
			got, refused := source_read(&owner, {f.input.grant, .Build_Argv}, &substitute)
			testing.expect(t, got == nil && refused == engine_refuse(.Authority) && f.seen == before)
		case 1:
			got, refused := source_fixture_read(&f, &owner, .Source_Recheck)
			testing.expect(t, got == nil && refused == engine_refuse(.Authority) && f.seen == before)
		case 2:
			ws := posix.FD(os.fd(f.roots[.Workspace]))
			lock := posix.openat(ws, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, lock >= 0) do return
			if !testing.expect(t, source_fixture_flock(i32(lock), 2 | 4) == 0) {
				testing.expect_value(t, posix.close(lock), .OK)
				return
			}
			got, refused := source_fixture_read(&f, &owner, .Build_Argv)
			closed := posix.close(lock)
			testing.expect(t, got == nil && refused == engine_refuse(.Busy) && closed == .OK)
			before = f.seen
			got, refused = source_fixture_read(&f, &owner, .Build_Argv)
			testing.expect(t, got == nil && refused == engine_refuse(.Busy) && f.seen == before)
		}
	}
}

@(test)
source_read_checks_authority_clock_cleanup_and_lock_release :: proc(t: ^testing.T) {
	f: Source_Fixture
	defer source_fixture_close(t, &f)
	if !source_fixture_make(t, &f) do return
	ws, run := posix.FD(os.fd(f.roots[.Workspace])), posix.FD(os.fd(f.roots[.Run]))
	owner: Source_Read_Owner
	defer testing.expect_value(t, source_read_close(&owner), engine_ok())

	if !testing.expect_value(t, source_read_open(&owner, ws, ws, &f.projection, &f.baseline, &f.input,
	                                             &f, source_fixture_current),
	                         engine_refuse(.Identity)) {
		return
	}
	for fault in 0..<6 {
		if !testing.expect_value(t, source_fixture_open(&f, &owner), engine_ok()) do return
		f.clock = 2
		first, read := source_fixture_read(&f, &owner, .Build_Argv)
		if !testing.expect(t, first != nil && read == engine_ok()) do return
		expected := engine_refuse(.Authority)
		switch fault {
		case 0:
			f.clock = f.input.grant.deadline // equality is expired
			expected = engine_refuse(.Timeout)
		case 1:
			f.clock = 1
		case 2:
			f.different_grant = true
		case 3:
			f.fail_at = f.seen + 3 // while deliverylocal holds the work lock
			f.reply = engine_refuse(.Cancelled)
			expected = f.reply
		case 4:
			f.fail_at = f.seen + 3
			f.reply = {.Unknown, .None, .IO}
			expected = f.reply
		case 5:
			f.fail_at = f.seen + 3
			f.reply = {.Unknown, .Cancelled, .IO}
			expected = f.reply
		}
		next, stopped := source_fixture_read(&f, &owner, .Source_Recheck)
		testing.expect(t, next == nil && stopped == expected)
		f.clock, f.different_grant, f.fail_at = 2, false, 0
		seen := f.seen
		next, stopped = source_fixture_read(&f, &owner, .Source_Recheck)
		testing.expect(t, next == nil && stopped == expected && f.seen == seen)
		lock := posix.openat(ws, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, lock >= 0) do return
		locked := source_fixture_flock(i32(lock), 2 | 4)
		closed := posix.close(lock)
		testing.expect(t, locked == 0 && closed == .OK)
		if !testing.expect_value(t, source_read_close(&owner), engine_ok()) do return
	}
	other := posix.openat(run, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, other >= 0) do return
	locked := source_fixture_flock(i32(other), 2 | 4)
	why := posix.errno()
	closed := posix.close(other)
	testing.expect(t, locked < 0 && why == .EWOULDBLOCK && closed == .OK)
}
