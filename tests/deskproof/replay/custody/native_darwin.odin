#+build darwin
package custody

import "core:fmt"
import "core:mem"
import "core:os"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

foreign import fixture_libc "system:c"
@(default_calling_convention = "c")
foreign fixture_libc {
	@(private, link_name = "flistxattr")
	list_xattr :: proc(fd: i32, list: rawptr, size: uint, flags: i32) -> int ---
	@(private, link_name = "fgetxattr")
	get_xattr :: proc(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> int ---
	@(private, link_name = "fsetxattr")
	set_xattr :: proc(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> i32 ---
}

@(private)
BUNDLE :: dd.Bundle_Pin{{0 = 1}, {0 = 2}}
@(private)
BUNDLE_OTHER :: dd.Bundle_Pin{{0 = 1}, {0 = 9}}
@(private)
CALLER :: dd.ID{0 = 3}
@(private)
RUN :: dd.ID{0 = 4}
@(private)
FOREIGN_ATTR :: "local.noko.deskproof"
@(private)
MEMBERS :: [8]dd.Member{
	{name = "Contents", kind = .Directory, mode = 0o755},
	{name = "Contents/Info.plist", kind = .Plist, mode = 0o644},
	{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
	{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755},
	{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755},
	{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755},
	{name = "Contents/Resources", kind = .Directory, mode = 0o755},
	{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644},
}
@(private)
LEAVES :: [9]cstring{"Noko.app", "Contents", "Info.plist", "MacOS", "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns"}
@(private)
PARENTS :: [9]int{-1, 0, 1, 1, 3, 3, 3, 1, 7}

@(private)
Fixture :: struct {
	site: Site,
	scratch, workspace_fd, store_fd, install_fd, stage_fd: posix.FD,
	workspace, store: local.Workspace,
	root: local.Root,
	root_id: dd.Root_ID,
	creation: local.Stage_Creation,
	install_review: dd.Digest,
	leased: bool,
	control_created, pending_created, candidate_created: dd.Root_ID,
	members_created: [dd.BUNDLE_MEMBER_COUNT]dd.Root_ID,
	acquires, releases, consumes, inspected, controls, pendings, candidates, members: int,
	stop, seen_stop: dd.Slot,
	stop_receipt, seen_receipt: dd.ID,
	used_nonces: [256]bool,
	problem: dd.Error,
}

@(private)
scratch_path :: proc(s: Site, buf: ^[1024]u8) -> (name: cstring, success: bool) {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 || string(base)[0] != '/' {
		return nil, fail(s, "TMPDIR", "absolute scratch directory", "missing or relative")
	}
	suffix :: "/desk-custody.XXXXXX"
	n := len(string(base))
	if n >= len(buf) - len(suffix) {
		return nil, fail(s, "fixture.path", "space for private suffix", n)
	}
	copy(buf[:], string(base))
	copy(buf[n:], suffix)
	dir := posix.mkdtemp(raw_data(buf[:]))
	return dir, dir != nil || fail(s, "fixture.mkdtemp", "private directory", posix.errno())
}

@(private)
fd_identity :: proc(fd: posix.FD) -> (id: dd.Root_ID) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK do return {}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private)
named_inode :: proc(fd: posix.FD, leaf: cstring) -> (u64, dd.Error) {
	st: posix.stat_t
	if posix.fstatat(fd, leaf, &st, {.SYMLINK_NOFOLLOW}) == .OK do return u64(st.st_ino), .None
	return 0, .None if posix.errno() == .ENOENT else .IO
}

@(private)
new_dir :: proc(s: Site, parent: posix.FD, leaf: cstring) -> (fd: posix.FD, success: bool) {
	if why := posix.mkdirat(parent, leaf, transmute(posix.mode_t)u16(0o700)); why != .OK {
		return -1, fail(s, string(leaf), posix.result.OK, why)
	}
	n := posix.openat(parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	return n, n >= 0 || fail(s, string(leaf), "open directory", posix.errno())
}

@(private)
init_fixture :: proc(f: ^Fixture, path: cstring) -> bool {
	s := f.site
	f.scratch = posix.open(path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if f.scratch < 0 do return fail(s, "fixture.open", "private scratch descriptor", posix.errno())
	f.workspace_fd = new_dir(s, f.scratch, "workspace") or_return
	f.store_fd = new_dir(s, f.scratch, "store") or_return
	f.install_fd = new_dir(s, f.scratch, "install") or_return
	f.stage_fd = new_dir(s, f.workspace_fd, "source") or_return
	workspace_err, store_err: dd.Error
	f.workspace, workspace_err = local.workspace_open(f.workspace_fd, fd_identity(f.workspace_fd))
	f.store, store_err = local.workspace_open(f.store_fd, fd_identity(f.store_fd))
	if !same(s, "fixture.workspaceOpen", dd.Error.None, workspace_err) ||
	   !same(s, "fixture.storeOpen", dd.Error.None, store_err) {return false}
	f.root_id = fd_identity(f.install_fd)
	return open_root(f)
}

@(private)
close_fixture :: proc(f: ^Fixture, path: cstring) -> bool {
	s := f.site
	ok := same(s, "fixture.rootClose", dd.Error.None, local.root_close(&f.root))
	ok = same(s, "fixture.workspaceClose", dd.Error.None, local.workspace_close(&f.workspace)) && ok
	ok = same(s, "fixture.storeClose", dd.Error.None, local.workspace_close(&f.store)) && ok
	fds := [5]posix.FD{f.stage_fd, f.install_fd, f.workspace_fd, f.store_fd, f.scratch}
	for fd in fds {
		if fd >= 0 do ok = same(s, "fixture.close", posix.result.OK, posix.close(fd)) && ok
	}
	err := os.remove_all(string(path))
	return (err == nil || fail(s, "fixture.remove", "removed owned scratch directory", err)) && ok
}

@(private)
bundle :: proc() -> (b: dd.Bundle) {
	b.version, b.build_number = "1.0.0", 1
	b.members = MEMBERS
	for &member, i in b.members {
		if member.kind == .Directory do continue
		data := [1]u8{u8(i + 1)}
		member.length, member.digest = 1, dd.digest_bytes(data[:])
	}
	return
}

@(private)
stage_tree :: proc(f: ^Fixture) -> bool {
	fds: [9]posix.FD
	for &fd in fds do fd = -1
	ok := populate(f, &fds)
	for fd in fds {
		if fd >= 0 do ok = same(f.site, "stage.member.close", posix.result.OK, posix.close(fd)) && ok
	}
	return ok
}

@(private)
populate :: proc(f: ^Fixture, fds: ^[9]posix.FD) -> bool {
	device := fd_identity(f.stage_fd).device
	cleanup: dd.Error
	parents, members := PARENTS, MEMBERS
	for leaf, i in LEAVES {
		parent := f.stage_fd if i == 0 else fds[parents[i]]
		if i == 0 || members[i - 1].kind == .Directory {
			fd, err := local.stage_create_directory(parent, leaf, device, &f.creation, i, &cleanup)
			fds[i] = fd
			if !same(f.site, "stage.directory", dd.Error.None, err) ||
			   !same(f.site, "stage.chmod", posix.result.OK, posix.fchmod(fd, transmute(posix.mode_t)u16(0o755))) {return false}
		} else {
			data := [1]u8{u8(i)}
			err := local.stage_write_member(parent, leaf, device, members[i - 1].mode, data[:], &f.creation, i, &cleanup)
			if !same(f.site, "stage.member", dd.Error.None, err) {return false}
		}
	}
	return same(f.site, "stage.cleanup", dd.Error.None, cleanup)
}

@(private)
acquire :: proc(user: rawptr, id: dd.Root_ID) -> dd.Error {
	f := (^Fixture)(user)
	if f.leased || id != f.root_id do return .Authority
	f.leased = true
	f.acquires += 1
	return .None
}

@(private)
release :: proc(user: rawptr) -> dd.Error {
	f := (^Fixture)(user)
	if !f.leased do return .Authority
	f.leased = false
	f.releases += 1
	return .None
}

@(private)
consume :: proc(user: rawptr, grant: dd.Grant) -> dd.Error {
	f := (^Fixture)(user)
	n := grant.nonce[0]
	if !f.leased || n == 0 || f.used_nonces[n] do return .Authority
	f.used_nonces[n] = true
	f.consumes += 1
	return .None
}

@(private)
source :: proc(w: ^local.Workspace, pin: dd.Bundle_Pin, _: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	if pin != BUNDLE && pin != BUNDLE_OTHER do return -1, {}, .Pin
	fd, _, err := local.workspace_descriptor(w)
	if err != .None do return -1, {}, err
	app := posix.openat(fd, "source/Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if app < 0 do return -1, {}, .IO
	return app, bundle(), .None
}

@(private)
inspect :: proc(root: ^local.Root, slot: dd.Slot, pin: dd.Bundle_Pin, _: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	if pin != BUNDLE && pin != BUNDLE_OTHER do return {}, {primary = .Pin}
	f := (^Fixture)(root.installer.user)
	if !f.leased do return {}, {primary = .Authority}
	fd, _, err := local.root_descriptor(root)
	if err != .None do return {}, {primary = err}
	inode, problem := named_inode(fd, local.slot_leaf(slot))
	if inode == 0 || problem != .None do return {}, {primary = .Identity}
	// The installer itself has already verified canonical membership and bytes.
	f.inspected += 1
	return bundle(), {decision = .Allow, publication = .Unchanged}
}

@(private)
created :: proc(user: rawptr, kind: local.Install_Creation, fd: posix.FD) {
	f := (^Fixture)(user)
	id := fd_identity(fd)
	if !f.leased || id == {} do f.problem = .Identity
	switch kind {
	case .Control:
		f.controls += 1
		f.control_created = id
	case .Pending:
		f.pendings += 1
		f.pending_created = id
	case .Candidate:
		f.candidates += 1
		f.candidate_created = id
	case .Member:
		if f.members < len(f.members_created) do f.members_created[f.members] = id
		f.members += 1
	}
}

@(private)
cancelled :: proc(user: rawptr) -> bool {
	f := (^Fixture)(user)
	if f.stop_receipt != {} {
		state: Record_Bytes
		if !read_record(f, &state) {
			f.problem = .IO
			return true
		}
		receipt := string(state.data[RECORD_RECEIPT:RECORD_RECEIPT + len(dd.ID{})])
		if receipt == string(f.stop_receipt[:]) {
			f.seen_receipt = f.stop_receipt
			return true
		}
	}
	if f.stop == .None do return false
	inode, err := named_inode(f.install_fd, local.slot_leaf(f.stop))
	if err != .None do f.problem = err
	if inode == 0 do return false
	f.seen_stop = f.stop
	return true
}

@(private)
open_root :: proc(f: ^Fixture) -> bool {
	err: dd.Error
	f.root, err = local.root_open(f.install_fd, f.root_id, &f.workspace)
	if !same(f.site, "root.open", dd.Error.None, err) do return false
	// lifetime: Fixture stays at the same address until root_close.
	err = local.installer_bind(&f.root, {
		user = f, caller = CALLER, run = RUN, decide = dd.decide, source = source, inspect = inspect,
		acquire = acquire, release = release, consume = consume, created = created,
		profile_compatible = proc(_: rawptr, _, _: dd.Bundle_Pin) -> bool {return true},
		cancelled = cancelled,
	})
	return same(f.site, "root.bind", dd.Error.None, err)
}

@(private)
preview_grant :: proc(f: ^Fixture, request: ^dd.Request, nonce: u8) -> (grant: dd.Grant, success: bool) {
	s := f.site
	step, preview := local.install_preview(&f.root, &f.workspace, request^)
	if !same(s, "preview.primary", dd.Error.None, preview.primary) ||
	   !same(s, "preview.cleanup", dd.Error.None, preview.cleanup) ||
	   !same(s, "preview.decision", dd.Decision.Allow, preview.decision) ||
	   !same(s, "preview.effect", dd.Effect.Preview, step.change.effect) ||
	   !same(s, "preview.publication", dd.Publication.Unchanged, preview.publication) ||
	   !same(s, "preview.firstEffect", dd.Effect.Write_Intent, step.preview[0].effect) ||
	   !same(s, "preview.consumes", false, f.used_nonces[nonce]) ||
	   step.review == {} || step.preview_count < 2 || step.preview_count > dd.MAX_CHANGES {
		return {}, fail(s, "preview", "bounded reviewed operation", step)
	}
	request.review = step.review
	return {
		caller = CALLER, run = RUN, nonce = {0 = nonce}, root = request.expect.root,
		verb = request.verb, sequence = request.expect.sequence, source = request.expect.current,
		desired = request.bundle, transaction = {0 = nonce}, review = request.review,
		deadline = max(u64), verified = true,
	}, true
}

@(private)
seal_tree :: proc(f: ^Fixture, w: ^local.Workspace) -> (dd.Error, bool) {
	cleanup: dd.Error
	result := local.stage_seal_metadata(w, f.stage_fd, "Noko.app", BUNDLE, f.creation, &cleanup)
	return result, same(f.site, "seal.cleanup", dd.Error.None, cleanup)
}

@(private)
set_foreign :: proc(s: Site, fd: posix.FD) -> bool {
	byte := u8(1)
	result := set_xattr(i32(fd), FOREIGN_ATTR, &byte, 1, 0, 0)
	return result == 0 || fail(s, "fixture.xattr", "foreign attribute installed", posix.errno())
}

@(private)
root_file :: proc(f: ^Fixture, path: cstring) -> (posix.FD, bool) {
	fd := posix.openat(f.install_fd, path, {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	return fd, fd >= 0 || fail(f.site, fmt.tprintf("root.%s", string(path)), "open file", posix.errno())
}

@(private)
bind_and_seal :: proc(f: ^Fixture) -> bool {
	if !same(f.site, "stage.bind", dd.Error.None, local.workspace_bind_stage_metadata(&f.workspace, &f.store)) {
		return false
	}
	err := seal_tree(f, &f.workspace) or_return
	return same(f.site, "stage.seal", dd.Error.None, err)
}
