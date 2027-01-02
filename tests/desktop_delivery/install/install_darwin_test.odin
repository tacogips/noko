#+build darwin
package delivery_install_test

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd "../../../odin/desktopdelivery"
import local "../../../odin/desktopdelivery/local"

foreign import fixture_libc "system:c"
@(default_calling_convention = "c")
foreign fixture_libc {
	@(link_name = "flistxattr")
	fixture_list_xattrs :: proc(fd: i32, names: rawptr, size: uint, flags: i32) -> int ---
	@(link_name = "fgetxattr")
	fixture_get_xattr :: proc(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> int ---
	@(link_name = "fsetxattr")
	fixture_set_xattr :: proc(fd: i32, name: cstring, value: rawptr, size: uint, position: u32, flags: i32) -> i32 ---
	@(link_name = "fremovexattr")
	fixture_remove_xattr :: proc(fd: i32, name: cstring, flags: i32) -> i32 ---
	@(link_name = "acl_get_fd_np")
	fixture_get_acl :: proc(fd, kind: i32) -> rawptr ---
	@(link_name = "acl_free")
	fixture_free_acl :: proc(acl: rawptr) -> i32 ---
}

CALLER :: dd.ID{0 = 1}
RUN :: dd.ID{0 = 2}
PIN_A :: dd.Bundle_Pin{dd.ID{0 = 3}, dd.Digest{0 = 4}}
PIN_B :: dd.Bundle_Pin{dd.ID{0 = 5}, dd.Digest{0 = 6}}

Fixture :: struct {
	leased, busy, compatible, cancel_on_copy, cancel_after_receipt, cancel_during_cleanup: bool,
	seen: [256]bool,
	watch_fd: posix.FD,
	stop_after_swap_from, before_receipt: u64,
	t: ^testing.T,
	staged: [2][dd.BUNDLE_MEMBER_COUNT+1]Raw_Metadata,
	created: []Raw_Metadata,
	created_count: int,
	inject_creation: bool,
	inject_kind: local.Install_Creation,
	inject_file: bool,
	injected: dd.Root_ID,
	alter_state, state_altered: bool,
	old_state_byte: u8,
	clock_control: ^Clock_Control,
}

mode :: proc(m: u16) -> posix.mode_t {return transmute(posix.mode_t)m}

id :: proc(fd: posix.FD) -> dd.Root_ID {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK do return {}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

directory :: proc(parent: posix.FD, name: cstring, m: u16) -> posix.FD {
	if posix.mkdirat(parent, name, mode(0o700)) != .OK do return -1
	fd := posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd >= 0 && posix.fchmod(fd, mode(m)) != .OK {
		_ = posix.close(fd)
		return -1
	}
	return fd
}

artifact :: proc(parent: posix.FD, name: cstring, b: u8, m: u16) -> bool {
	fd := posix.openat(parent, name, {.CREAT, .EXCL, .WRONLY, .CLOEXEC}, mode(0o600))
	if fd < 0 do return false
	bytes := [1]u8{b}
	ok := posix.fchmod(fd, mode(m)) == .OK && posix.write(fd, raw_data(bytes[:]), 1) == 1
	return posix.close(fd) == .OK && ok
}

fixture_byte :: proc(pin: dd.Bundle_Pin, i: int) -> u8 {return pin.generation[0] + u8(i)}

fixture_stage :: proc(t: ^testing.T, ws: ^local.Workspace, workspace: posix.FD, pin: dd.Bundle_Pin, generation: cstring, baseline: ^[dd.BUNDLE_MEMBER_COUNT+1]Raw_Metadata, publish_evidence := true) {
	gen := directory(workspace, generation, 0o700)
	if !testing.expect(t, gen >= 0) do return
	defer testing.expect(t, posix.close(gen) == .OK)
	creation: local.Stage_Creation
	cleanup: dd.Error
	fds: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in fds do fd = -1
	defer {
		for fd in fds {
			if fd >= 0 do testing.expect(t, posix.close(fd) == .OK)
		}
	}
	parents := [9]int{-1, 0, 1, 1, 3, 3, 3, 1, 7}
	leaves := [9]cstring{"Noko.app", "Contents", "Info.plist", "MacOS", "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns"}
	b := fixture_bundle(pin)
	device := id(gen).device
	for leaf, i in leaves {
		parent := gen if i == 0 else fds[parents[i]]
		if i == 0 || b.members[i-1].kind == .Directory {
			fd, err := local.stage_create_directory(parent, leaf, device, &creation, i, &cleanup)
			if !testing.expect_value(t, err, .None) do return
			fds[i] = fd
			baseline[i] = fixture_raw_metadata(t, fd)
			if !testing.expect(t, posix.fchmod(fd, mode(0o755)) == .OK) do return
			testing.expect(t, fixture_raw_metadata(t, fd) == baseline[i], "Stage directory metadata changed across chmod")
		} else {
			bytes := [1]u8{fixture_byte(pin, i-1)}
			err := local.stage_write_member(parent, leaf, device, b.members[i-1].mode, bytes[:], &creation, i, &cleanup)
			if !testing.expect_value(t, err, .None) do return
			fd := posix.openat(parent, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
			if !testing.expect(t, fd >= 0) do return
			fds[i] = fd
			baseline[i] = fixture_raw_metadata(t, fd)
		}
	}
	if publish_evidence {
		testing.expect_value(t, local.stage_seal_metadata(ws, gen, "Noko.app", pin, creation, &cleanup), .None)
	}
	testing.expect_value(t, cleanup, .None)
}

fixture_bundle :: proc(pin: dd.Bundle_Pin) -> dd.Bundle {
	b := dd.Bundle{version = "1.0.0", build_number = u64(pin.generation[0])}
	b.members = {
		{name = "Contents", kind = .Directory, mode = 0o755},
		{name = "Contents/Info.plist", kind = .Plist, mode = 0o644, length = 1},
		{name = "Contents/MacOS", kind = .Directory, mode = 0o755},
		{name = "Contents/MacOS/noko", kind = .Executable, role = .CLI, mode = 0o755, length = 1},
		{name = "Contents/MacOS/noko-app", kind = .Executable, role = .App, mode = 0o755, length = 1},
		{name = "Contents/MacOS/noko-storage", kind = .Executable, role = .Storage, mode = 0o755, length = 1},
		{name = "Contents/Resources", kind = .Directory, mode = 0o755},
		{name = "Contents/Resources/NokoAppIcon.icns", kind = .Icon, mode = 0o644, length = 1},
	}
	for &m, i in b.members {
		if m.length == 0 do continue
		bytes := [1]u8{fixture_byte(pin, i)}
		ctx: sha2.Context_256
		sha2.init_256(&ctx)
		sha2.update(&ctx, bytes[:])
		sha2.final(&ctx, m.digest[:])
	}
	return b
}

fixture_source :: proc(workspace: ^local.Workspace, pin: dd.Bundle_Pin, _: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	if pin != PIN_A && pin != PIN_B do return -1, {}, .Pin
	fd, _, err := local.workspace_descriptor(workspace)
	if err != .None do return -1, {}, err
	gen := posix.openat(fd, "gen a" if pin == PIN_A else "gen b", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if gen < 0 do return -1, {}, .IO
	app := posix.openat(gen, "Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if posix.close(gen) != .OK || app < 0 {
		if app >= 0 do _ = posix.close(app)
		return -1, {}, .IO
	}
	return app, fixture_bundle(pin), .None
}

fixture_inspect :: proc(root: ^local.Root, slot: dd.Slot, pin: dd.Bundle_Pin, _: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	if pin != PIN_A && pin != PIN_B do return {}, {primary = .Pin}
	fd, _, err := local.root_descriptor(root)
	if err != .None do return {}, {primary = err}
	st: posix.stat_t
	if posix.fstatat(fd, local.slot_leaf(slot), &st, {.SYMLINK_NOFOLLOW}) != .OK do return {}, {primary = .IO}
	f := (^Fixture)(root.installer.user)
	if f.alter_state && !f.state_altered {
		state := posix.openat(fd, ".delivery-control/state", {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if state < 0 do return {}, {primary = .IO}
		read := posix.pread(state, &f.old_state_byte, 1, STATE_CUSTODY_OFFSET)
		byte := f.old_state_byte ~ 1
		f.state_altered = read == 1 && posix.pwrite(state, &byte, 1, STATE_CUSTODY_OFFSET) == 1
		if posix.close(state) != .OK || !f.state_altered do return {}, {primary = .IO}
	}
	return fixture_bundle(pin), {decision = .Allow, publication = .Unchanged}
}

fixture_acquire :: proc(user: rawptr, _: dd.Root_ID) -> dd.Error {
	f := cast(^Fixture)user
	if f.leased || f.busy do return .Busy
	f.leased = true
	return .None
}

fixture_release :: proc(user: rawptr) -> dd.Error {
	f := cast(^Fixture)user
	if !f.leased do return .Authority
	f.leased = false
	return .None
}

fixture_consume :: proc(user: rawptr, grant: dd.Grant) -> dd.Error {
	f := cast(^Fixture)user
	n := grant.nonce[0]
	if !f.leased || f.seen[n] do return .Authority
	f.seen[n] = true
	return .None
}

fixture_profile :: proc(user: rawptr, _, _: dd.Bundle_Pin) -> bool {
	return (cast(^Fixture)user).compatible
}

fixture_cancel :: proc(user: rawptr) -> bool {
	f := cast(^Fixture)user
	if f.cancel_on_copy && file_inode(f.watch_fd, ".delivery-candidate") != 0 do return true
	if f.cancel_after_receipt {
		// The first metadata replacement after both retirements is the receipt.
		tree_retired := file_inode(f.watch_fd, ".delivery-retired-current") != 0 &&
			file_inode(f.watch_fd, ".delivery-retired-previous") != 0
		if tree_retired {
			record := file_inode(f.watch_fd, ".delivery-control/state")
			if f.before_receipt == 0 do f.before_receipt = record
			return record != f.before_receipt
		}
	}
	if f.cancel_during_cleanup && file_inode(f.watch_fd, ".delivery-retired-current") != 0 &&
	   file_inode(f.watch_fd, ".delivery-retired-current/Contents/Resources/NokoAppIcon.icns") == 0 {
		return true
	}
	return f.stop_after_swap_from != 0 && file_inode(f.watch_fd, "Noko.app") != f.stop_after_swap_from
}

fixture_root :: proc(t: ^testing.T, fd: posix.FD, ws: ^local.Workspace, f: ^Fixture) -> local.Root {
	root, err := local.root_open(fd, id(fd), ws)
	testing.expect_value(t, err, .None)
	// lifetime: the caller's Fixture remains live until it closes this Root.
	err = local.installer_bind(&root, {
		user = f, caller = CALLER, run = RUN,
		decide = dd.decide, inspect = fixture_inspect, source = fixture_source,
		acquire = fixture_acquire, release = fixture_release, consume = fixture_consume,
		profile_compatible = fixture_profile, cancelled = fixture_cancel, created = fixture_created,
	})
	testing.expect_value(t, err, .None)
	return root
}

request_grant :: proc(t: ^testing.T, root: ^local.Root, ws: ^local.Workspace, request: ^dd.Request, nonce: u8) -> dd.Grant {
	step, preview := local.install_preview(root, ws, request^)
	testing.expect_value(t, preview.primary, .None)
	testing.expect_value(t, step.change.effect, .Preview)
	request.review = step.review
	transaction := step.transaction
	if request.verb != .Recover {
		// The production preview leaves forward transaction selection to the launcher.
		testing.expect_value(t, transaction, dd.ID{})
		transaction = dd.ID{0 = nonce}
	}
	desired := request.expect.current if request.verb == .Recover else request.bundle
	return {caller = CALLER, run = RUN, nonce = {0 = nonce}, root = request.expect.root,
		verb = request.verb, sequence = request.expect.sequence, source = request.expect.current,
		desired = desired, transaction = transaction, review = step.review,
		deadline = max(u64), verified = true}
}

file_inode :: proc(parent: posix.FD, name: cstring) -> u64 {
	st: posix.stat_t
	if posix.fstatat(parent, name, &st, {.SYMLINK_NOFOLLOW}) != .OK do return 0
	return u64(st.st_ino)
}

entry_mode :: proc(parent: posix.FD, name: cstring) -> u16 {
	st: posix.stat_t
	if posix.fstatat(parent, name, &st, {.SYMLINK_NOFOLLOW}) != .OK do return 0
	return transmute(u16)st.st_mode & 0o7777
}

file_byte :: proc(parent: posix.FD, name: cstring) -> int {
	fd := posix.openat(parent, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 do return -1
	bytes: [2]u8
	n := posix.read(fd, raw_data(bytes[:]), 2)
	if posix.close(fd) != .OK || n != 1 do return -1
	return int(bytes[0])
}

// Report object observations only if the first copy returned an identity error.
// The test still asserts the original outcome and the durable candidate state.
diagnose_copy_node :: proc(t: ^testing.T, parent: posix.FD, name: cstring, is_directory: bool) {
	named, opened: posix.stat_t
	if posix.fstatat(parent, name, &named, {.SYMLINK_NOFOLLOW}) != .OK {
		testing.expectf(t, false, "%s named stat failed: %v", name, posix.errno())
		return
	}
	flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK}
	if is_directory do flags += {.DIRECTORY}
	fd := posix.openat(parent, name, flags)
	if !testing.expectf(t, fd >= 0, "%s open failed: %v", name, posix.errno()) do return
	defer testing.expect(t, posix.close(fd) == .OK)
	testing.expect(t, posix.fstat(fd, &opened) == .OK)
	attrs := fixture_list_xattrs(i32(fd), nil, 0, 0)
	attr_errno := posix.errno()
	provenance := fixture_get_xattr(i32(fd), "com.apple.provenance", nil, 0, 0, 0)
	acl := fixture_get_acl(i32(fd), 0x100) // ACL_TYPE_EXTENDED
	acl_errno := posix.errno()
	acl_present := acl != nil
	if acl_present do testing.expect_value(t, fixture_free_acl(acl), 0)
	testing.expectf(t, false,
		"first copy refused at %s (named/open device %v/%v, inode %v/%v, mode %o/%o, uid %v/%v, flags %x/%x, named/open ctime %v/%v, xattr bytes %v errno %v, provenance bytes %v, ACL present %v errno %v)",
		name, named.st_dev, opened.st_dev, named.st_ino, opened.st_ino, named.st_mode, opened.st_mode,
		named.st_uid, opened.st_uid, named.st_flags, opened.st_flags, named.st_ctim, opened.st_ctim,
		attrs, attr_errno, provenance, acl_present, acl_errno)
}

@(test)
native_installer_reopen_swap_rollback_uninstall_and_refusals :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return
	path: [1024]u8
	prefix := string(base)
	suffix :: "/delivery install.XXXXXXXX"
	if !testing.expect(t, len(prefix) + len(suffix) < len(path)) do return
	copy(path[:], prefix)
	copy(path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, made != nil) do return
	// Teardown is confined to the temporary directory created above.
	defer testing.expect(t, os.remove_all(string(made)) == nil)
	run := posix.open(made, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, run >= 0) do return
	defer testing.expect(t, posix.close(run) == .OK)
	wsfd := directory(run, "workspace", 0o700)
	dst := directory(run, "install", 0o700)
	profile := directory(run, "profile", 0o700)
	if !testing.expect(t, wsfd >= 0 && dst >= 0 && profile >= 0) do return
	defer testing.expect(t, posix.close(wsfd) == .OK)
	defer testing.expect(t, posix.close(dst) == .OK)
	defer testing.expect(t, posix.close(profile) == .OK)
	testing.expect(t, artifact(profile, "private", 77, 0o600))
	testing.expect(t, artifact(dst, "unrelated", 88, 0o600))
	sentinel := file_inode(profile, "private")
	unrelated := file_inode(dst, "unrelated")

	ws, err := local.workspace_open(wsfd, id(wsfd))
	if !testing.expect_value(t, err, .None) do return
	defer testing.expect_value(t, local.workspace_close(&ws), .None)
	store, store_error := local.workspace_open(run, id(run))
	if !testing.expect_value(t, store_error, .None) do return
	defer testing.expect_value(t, local.workspace_close(&store), .None)
	// lifetime: store stays pinned throughout staging, apply and reopen.
	if !testing.expect_value(t, local.workspace_bind_stage_metadata(&ws, &store), .None) do return
	observations, allocation := make([]Raw_Metadata, 512)
	if !testing.expect_value(t, allocation, nil) do return
	defer delete(observations)
	f := Fixture{compatible = true, watch_fd = dst, t = t, created = observations}
	fixture_stage(t, &ws, wsfd, PIN_A, "gen a", &f.staged[0])
	fixture_stage(t, &ws, wsfd, PIN_B, "gen b", &f.staged[1])
	root := fixture_root(t, dst, &ws, &f)
	defer testing.expect_value(t, local.root_close(&root), .None)
	empty := dd.State{root = id(dst)}
	first := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	plan, preview := local.install_preview(&root, &ws, first)
	testing.expect_value(t, preview.primary, .None)
	testing.expect(t, plan.preview_count >= 2)
	testing.expect_value(t, plan.preview[0].effect, .Write_Intent)
	testing.expect_value(t, plan.preview[1], dd.Change{
		effect = .Copy_Candidate, destination = .Candidate, before_source = {pin = PIN_A},
	})
	g := request_grant(t, &root, &ws, &first, 1)
	testing.expect_value(t, file_inode(dst, ".delivery-control"), 0)
	testing.expect_value(t, local.apply(&root, &ws, first, nil).primary, .Authority)
	f.busy = true
	testing.expect_value(t, local.apply(&root, &ws, first, &g).primary, .Busy)
	f.busy = false
	// Cancel after authority but before copying the first member. The durable
	// preparation records scratch identity, so a fresh owner can recover it.
	f.cancel_on_copy = true
	cancelled := local.apply(&root, &ws, first, &g)
	if cancelled.primary == .Identity {
		diagnose_copy_node(t, dst, ".delivery-control", true)
		if file_inode(dst, ".delivery-control/state") == 0 {
			if file_inode(dst, ".delivery-control/.pending") != 0 {
				diagnose_copy_node(t, dst, ".delivery-control/.pending", false)
			}
		} else {
			diagnose_copy_node(t, dst, ".delivery-control/state", false)
			diagnose_copy_node(t, wsfd, "gen a/Noko.app", true)
			if file_inode(dst, ".delivery-candidate") != 0 do diagnose_copy_node(t, dst, ".delivery-candidate", true)
		}
	}
	testing.expect_value(t, cancelled.primary, .Cancelled)
	testing.expect_value(t, cancelled.publication, .Recovery_Required)
	testing.expect_value(t, cancelled.transaction, g.transaction)
	testing.expect_value(t, cancelled.cleanup, .None)
	testing.expect(t, .Candidate in cancelled.remaining)
	testing.expect(t, f.seen[1] && !f.leased)
	candidate := posix.openat(dst, ".delivery-candidate", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, candidate >= 0) do return
	testing.expect_value(t, file_inode(candidate, "Contents"), 0)
	fixture_expect_created(&f, candidate)
	fixture_expect_published(&f, dst)
	testing.expect(t, posix.close(candidate) == .OK)
	testing.expect_value(t, file_inode(dst, "Noko.app"), 0)
	f.cancel_on_copy = false
	testing.expect_value(t, local.root_close(&root), .None)
	root = fixture_root(t, dst, &ws, &f)
	recover := dd.Request{verb = .Recover, expect = empty, transaction = g.transaction}
	fresh := request_grant(t, &root, &ws, &recover, 2)
	testing.expect_value(t, local.apply(&root, &ws, recover, &fresh).primary, .None)
	testing.expect_value(t, local.apply(&root, &ws, recover, &fresh).primary, .None)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
	testing.expect_value(t, local.apply(&root, &ws, first, &g).primary, .Authority)
	g.nonce = {0 = 3}
	installed := local.apply(&root, &ws, first, &g)
	testing.expect_value(t, installed.primary, .None)
	testing.expect_value(t, installed.publication, .Committed)
	a := file_inode(dst, "Noko.app")
	fixture_expect_tree(&f, dst, "Noko.app")
	fixture_expect_published(&f, dst)
	source_a := file_inode(wsfd, "gen a/Noko.app")
	testing.expect(t, a != 0 && source_a != 0 && a != source_a)
	testing.expect_value(t, entry_mode(dst, ".delivery-control"), u16(0o700))
	testing.expect_value(t, entry_mode(dst, ".delivery-control/state"), u16(0o600))
	testing.expect_value(t, entry_mode(dst, "Noko.app"), u16(0o755))
	testing.expect_value(t, entry_mode(dst, "Noko.app/Contents/MacOS/noko"), u16(0o755))
	testing.expect_value(t, entry_mode(dst, "Noko.app/Contents/Info.plist"), u16(0o644))
	testing.expect_value(t, file_byte(dst, "Noko.app/Contents/MacOS/noko"), int(fixture_byte(PIN_A, 3)))
	testing.expect_value(t, local.root_close(&root), .None)
	root = fixture_root(t, dst, &ws, &f)
	status := local.apply(&root, &ws, {verb = .Status}, nil)
	testing.expect_value(t, status.state, installed.state)

	upgrade := dd.Request{verb = .Install, expect = status.state, bundle = PIN_B}
	g = request_grant(t, &root, &ws, &upgrade, 4)
	f.compatible = false
	testing.expect_value(t, local.apply(&root, &ws, upgrade, &g).primary, .Authority)
	f.compatible = true
	f.watch_fd = dst
	f.stop_after_swap_from = a
	switched := local.apply(&root, &ws, upgrade, &g)
	testing.expect_value(t, switched.primary, .Cancelled)
	testing.expect_value(t, switched.publication, .Recovery_Required)
	testing.expect_value(t, switched.state, status.state)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), a)
	testing.expect(t, file_inode(dst, "Noko.app") != a)
	fixture_expect_tree(&f, dst, "Noko.app")
	fixture_expect_tree(&f, dst, ".delivery-candidate")
	fixture_expect_published(&f, dst)
	f.stop_after_swap_from = 0
	testing.expect_value(t, local.root_close(&root), .None)
	root = fixture_root(t, dst, &ws, &f)
	inverse := dd.Request{verb = .Recover, expect = status.state, transaction = g.transaction}
	inverse_grant := request_grant(t, &root, &ws, &inverse, 7)
	wrong_recovery := inverse_grant
	wrong_recovery.desired = {}
	testing.expect_value(t, local.apply(&root, &ws, inverse, &wrong_recovery).primary, .Authority)
	testing.expect(t, !f.seen[7])
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), a)
	restored := local.apply(&root, &ws, inverse, &inverse_grant)
	testing.expect_value(t, restored.primary, .None)
	testing.expect_value(t, restored.state, status.state)
	testing.expect_value(t, file_inode(dst, "Noko.app"), a)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
	g.nonce = {0 = 8}
	upgraded := local.apply(&root, &ws, upgrade, &g)
	testing.expect_value(t, upgraded.primary, .None)
	b := file_inode(dst, "Noko.app")
	testing.expect(t, b != 0 && b != a)
	testing.expect_value(t, file_inode(dst, ".delivery-previous"), a)

	rollback := dd.Request{verb = .Rollback, expect = upgraded.state, bundle = PIN_A}
	g = request_grant(t, &root, &ws, &rollback, 5)
	rolled := local.apply(&root, &ws, rollback, &g)
	testing.expect_value(t, rolled.primary, .None)
	testing.expect_value(t, rolled.state.current, PIN_A)
	testing.expect_value(t, rolled.state.previous, PIN_B)
	testing.expect_value(t, file_inode(dst, "Noko.app"), a)
	testing.expect_value(t, file_inode(dst, ".delivery-previous"), b)
	testing.expect_value(t, local.apply(&root, &ws, rollback, &g).state.sequence, rolled.state.sequence)
	rollback.review = {}
	_, stale := local.install_preview(&root, &ws, rollback)
	testing.expect_value(t, stale.primary, .Stale)

	return_to_b := dd.Request{verb = .Rollback, expect = rolled.state, bundle = PIN_B}
	back_grant := request_grant(t, &root, &ws, &return_to_b, 9)
	returned := local.apply(&root, &ws, return_to_b, &back_grant)
	testing.expect_value(t, returned.primary, .None)
	testing.expect_value(t, returned.state.current, PIN_B)
	testing.expect_value(t, file_inode(dst, "Noko.app"), b)
	testing.expect_value(t, file_inode(dst, ".delivery-previous"), a)

	remove := dd.Request{verb = .Uninstall, expect = returned.state}
	g = request_grant(t, &root, &ws, &remove, 6)
	// An unrelated directory substituted for a retained generation must
	// survive, even when its name is the expected previous slot.
	testing.expect(t, posix.renameat(dst, ".delivery-previous", dst, "held fixture generation") == .OK)
	substitute := directory(dst, ".delivery-previous", 0o755)
	if !testing.expect(t, substitute >= 0) do return
	testing.expect_value(t, local.apply(&root, &ws, remove, &g).primary, .Identity)
	testing.expect_value(t, file_inode(dst, ".delivery-previous"), id(substitute).inode)
	testing.expect(t, posix.close(substitute) == .OK)
	testing.expect(t, posix.unlinkat(dst, ".delivery-previous", {.REMOVEDIR}) == .OK)
	testing.expect(t, posix.renameat(dst, "held fixture generation", dst, ".delivery-previous") == .OK)
	// A hostile file added after preview blocks uninstall before retirement.
	app := posix.openat(dst, "Noko.app", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if !testing.expect(t, app >= 0) do return
	defer testing.expect(t, posix.close(app) == .OK)
	testing.expect(t, artifact(app, "unknown", 1, 0o600))
	injected := local.apply(&root, &ws, remove, &g)
	testing.expect_value(t, injected.primary, .Membership)
	testing.expect_value(t, injected.publication, .Recovery_Required)
	testing.expect(t, !f.seen[6])
	testing.expect_value(t, file_inode(dst, "Noko.app"), b)
	testing.expect(t, posix.unlinkat(app, "unknown", {}) == .OK)
	removed := local.apply(&root, &ws, remove, &g)
	testing.expect_value(t, removed.primary, .None)
	testing.expect_value(t, removed.publication, .Committed)
	testing.expect_value(t, removed.state.current, dd.Bundle_Pin{})
	testing.expect_value(t, removed.state.previous, dd.Bundle_Pin{})
	testing.expect_value(t, local.root_close(&root), .None)
	root = fixture_root(t, dst, &ws, &f)
	testing.expect_value(t, local.apply(&root, &ws, remove, &g).state.sequence, removed.state.sequence)
	testing.expect_value(t, local.apply(&root, &ws, {verb = .Status}, nil).state, removed.state)
	testing.expect_value(t, file_inode(dst, "Noko.app"), 0)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-current"), 0)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-previous"), 0)
	testing.expect_value(t, file_inode(profile, "private"), sentinel)
	testing.expect_value(t, file_byte(profile, "private"), 77)
	testing.expect_value(t, file_byte(dst, "unrelated"), 88)
	testing.expect_value(t, file_inode(dst, "unrelated"), unrelated)

	native_refuse_changed_source_mode(t, wsfd, dst, &ws, &root, &f, removed.state)
	native_refuse_staged_xattr(t, wsfd, dst, &ws, &root, &f, removed.state)
	native_metadata_refusals(t, run, wsfd, &ws, &f)
	native_recover_committed_retirement(t, dst, &ws, &root, &f, removed.state)
	testing.expect_value(t, file_inode(profile, "private"), sentinel)
	testing.expect_value(t, file_byte(profile, "private"), 77)
	testing.expect_value(t, file_byte(dst, "unrelated"), 88)
	testing.expect_value(t, file_inode(dst, "unrelated"), unrelated)
}

// A verified pin still needs an admissible staged descriptor at copy time.
// Recovery of the written intent cannot claim a candidate that was never opened.
native_refuse_changed_source_mode :: proc(
	t: ^testing.T, wsfd, dst: posix.FD, ws: ^local.Workspace, root: ^local.Root, f: ^Fixture, empty: dd.State,
) {
	request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	grant := request_grant(t, root, ws, &request, 14)
	gen := posix.openat(wsfd, "gen a", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, gen >= 0) do return
	defer testing.expect(t, posix.close(gen) == .OK)
	app := posix.openat(gen, "Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, app >= 0) do return
	defer testing.expect(t, posix.close(app) == .OK)
	if !testing.expect(t, posix.fchmod(app, mode(0o700)) == .OK) do return
	rejected := local.apply(root, ws, request, &grant)
	testing.expect(t, posix.fchmod(app, mode(0o755)) == .OK)
	testing.expect_value(t, rejected.primary, .Identity)
	testing.expect_value(t, rejected.publication, .Recovery_Required)
	testing.expect_value(t, rejected.transaction, grant.transaction)
	testing.expect_value(t, rejected.state, empty)
	testing.expect_value(t, file_inode(dst, "Noko.app"), 0)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
	testing.expect_value(t, file_inode(gen, "Noko.app"), id(app).inode)

	testing.expect_value(t, local.root_close(root), .None)
	root^ = fixture_root(t, dst, ws, f)
	recover := dd.Request{verb = .Recover, expect = empty, transaction = grant.transaction}
	recovery_grant := request_grant(t, root, ws, &recover, 15)
	recovered := local.apply(root, ws, recover, &recovery_grant)
	testing.expect_value(t, recovered.primary, .None)
	testing.expect_value(t, recovered.state, empty)
	testing.expect_value(t, recovered.publication, .Unchanged)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
}

// The same staged inode and manifest pin still fail the native object check if
// a resource outside the manifest is added as an extended attribute.
native_refuse_staged_xattr :: proc(
	t: ^testing.T, wsfd, dst: posix.FD, ws: ^local.Workspace, root: ^local.Root, f: ^Fixture, empty: dd.State,
) {
	request := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	grant := request_grant(t, root, ws, &request, 17)
	gen := posix.openat(wsfd, "gen a", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, gen >= 0) do return
	defer testing.expect(t, posix.close(gen) == .OK)
	app := posix.openat(gen, "Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, app >= 0) do return
	defer testing.expect(t, posix.close(app) == .OK)
	baseline := f.staged[0][0]
	if !testing.expect(t, fixture_raw_metadata(t, app) == baseline, "Staged root metadata differs from its creation baseline") do return
	if !fixture_add_attribute(t, app, baseline) do return
	rejected := local.apply(root, ws, request, &grant)
	testing.expect_value(t, fixture_remove_xattr(i32(app), FIXTURE_ATTR, 0), 0)
	testing.expect(t, fixture_raw_metadata(t, app) == baseline, "Staged root metadata differs from its creation baseline")
	testing.expect_value(t, rejected.primary, .Identity)
	testing.expect_value(t, rejected.publication, .Recovery_Required)
	testing.expect_value(t, rejected.transaction, grant.transaction)
	testing.expect_value(t, rejected.state, empty)
	testing.expect(t, f.seen[17])
	testing.expect(t, .Candidate in rejected.remaining)
	testing.expect_value(t, file_inode(dst, "Noko.app"), 0)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
	testing.expect_value(t, file_inode(gen, "Noko.app"), id(app).inode)

	testing.expect_value(t, local.root_close(root), .None)
	root^ = fixture_root(t, dst, ws, f)
	recover := dd.Request{verb = .Recover, expect = empty, transaction = grant.transaction}
	recovery_grant := request_grant(t, root, ws, &recover, 18)
	recovered := local.apply(root, ws, recover, &recovery_grant)
	testing.expect_value(t, recovered.primary, .None)
	testing.expect_value(t, recovered.state, empty)
	testing.expect_value(t, recovered.publication, .Unchanged)
	testing.expect_value(t, file_inode(dst, ".delivery-candidate"), 0)
}

// Keep this scenario in the counted installer entry. It exercises a committed
// recovery across a fresh descriptor owner with both retirements outstanding.
native_recover_committed_retirement :: proc(
	t: ^testing.T, dst: posix.FD, ws: ^local.Workspace, root: ^local.Root, f: ^Fixture, empty: dd.State,
) {
	first := dd.Request{verb = .Install, expect = empty, bundle = PIN_A}
	first_grant := request_grant(t, root, ws, &first, 10)
	a := local.apply(root, ws, first, &first_grant)
	if !testing.expect_value(t, a.primary, .None) do return
	a_inode := file_inode(dst, "Noko.app")
	testing.expect(t, a_inode != 0)

	second := dd.Request{verb = .Install, expect = a.state, bundle = PIN_B}
	second_grant := request_grant(t, root, ws, &second, 11)
	b := local.apply(root, ws, second, &second_grant)
	if !testing.expect_value(t, b.primary, .None) do return
	b_inode := file_inode(dst, "Noko.app")
	testing.expect(t, b_inode != 0 && b_inode != a_inode)

	remove := dd.Request{verb = .Uninstall, expect = b.state}
	remove_grant := request_grant(t, root, ws, &remove, 12)
	f.cancel_after_receipt = true
	stopped := local.apply(root, ws, remove, &remove_grant)
	f.cancel_after_receipt = false
	if !testing.expect_value(t, stopped.primary, .Cancelled) do return
	testing.expect_value(t, stopped.publication, .Recovery_Required)
	testing.expect_value(t, stopped.transaction, remove_grant.transaction)
	testing.expect_value(t, stopped.state.sequence, b.state.sequence + 1)
	testing.expect_value(t, stopped.state.current, dd.Bundle_Pin{})
	testing.expect_value(t, stopped.state.previous, dd.Bundle_Pin{})
	testing.expect_value(t, file_inode(dst, ".delivery-retired-current"), b_inode)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-previous"), a_inode)
	testing.expect_value(t, file_inode(dst, "Noko.app"), 0)

	testing.expect_value(t, local.root_close(root), .None)
	root^ = fixture_root(t, dst, ws, f)
	recover := dd.Request{verb = .Recover, expect = stopped.state, transaction = stopped.transaction}
	recover_grant := request_grant(t, root, ws, &recover, 13)
	f.cancel_during_cleanup = true
	partial := local.apply(root, ws, recover, &recover_grant)
	f.cancel_during_cleanup = false
	if !testing.expect_value(t, partial.primary, .Cancelled) do return
	testing.expect_value(t, partial.publication, .Recovery_Required)
	testing.expect_value(t, partial.state, stopped.state)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-current"), b_inode)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-current/Contents/Resources/NokoAppIcon.icns"), 0)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-previous"), a_inode)

	testing.expect_value(t, local.root_close(root), .None)
	root^ = fixture_root(t, dst, ws, f)
	recover.review = {}
	recover_grant = request_grant(t, root, ws, &recover, 16)
	for _ in 0..<2 {
		finished := local.apply(root, ws, recover, &recover_grant)
		testing.expect_value(t, finished.primary, .None)
		testing.expect_value(t, finished.publication, .Committed)
		testing.expect_value(t, finished.state, stopped.state)
		testing.expect_value(t, finished.transaction, stopped.transaction)
	}
	testing.expect_value(t, file_inode(dst, ".delivery-retired-current"), 0)
	testing.expect_value(t, file_inode(dst, ".delivery-retired-previous"), 0)
	testing.expect_value(t, file_inode(dst, "Noko.app"), 0)
}
