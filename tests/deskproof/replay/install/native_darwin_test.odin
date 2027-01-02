#+build darwin
package install

import "core:mem"
import "core:os"
import "core:sys/posix"
import "core:testing"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

CALLER :: dd.ID{0 = 11}
RUN :: dd.ID{0 = 12}

Install_Fixture :: struct {
	fd: posix.FD,
	leased: bool,
	acquires, releases, consumes: int,
	spent: [256]bool,
	cancel_from: dd.Root_ID,
}

fixture_mode :: proc(mode: u16) -> posix.mode_t {return transmute(posix.mode_t)mode}

fixture_directory :: proc(parent: posix.FD, leaf: cstring) -> posix.FD {
	if posix.mkdirat(parent, leaf, fixture_mode(0o700)) != .OK do return -1
	return posix.openat(parent, leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

fixture_id :: proc(fd: posix.FD) -> dd.Root_ID {
	stat: posix.stat_t
	if posix.fstat(fd, &stat) != .OK do return {}
	return {u64(u32(stat.st_dev)), u64(stat.st_ino)}
}

fixture_slot :: proc(t: ^testing.T, fd: posix.FD, slot: dd.Slot) -> dd.Root_ID {
	stat: posix.stat_t
	err := posix.fstatat(fd, local.slot_leaf(slot), &stat, {.SYMLINK_NOFOLLOW})
	if err != .OK && posix.errno() == .ENOENT do return {}
	if !testing.expect_value(t, err, .OK) do return {}
	return {u64(u32(stat.st_dev)), u64(stat.st_ino)}
}

fixture_generation :: proc(pin: dd.Bundle_Pin) -> cstring {
	if pin == A.pin do return "generation-a"
	if pin == B.pin do return "generation-b"
	if pin == C.pin do return "generation-c"
	return nil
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
	for &member, i in b.members {
		if member.length != 0 {
			data := [1]u8{pin.generation[0] + u8(i)}
			member.digest = dd.digest_bytes(data[:])
		}
	}
	return b
}

fixture_stage :: proc(t: ^testing.T, ws: ^local.Workspace, fd: posix.FD, pin: dd.Bundle_Pin) -> bool {
	gen := fixture_directory(fd, fixture_generation(pin))
	if !testing.expect(t, gen >= 0) do return false
	defer testing.expect_value(t, posix.close(gen), .OK)
	device := fixture_id(gen).device
	bundle := fixture_bundle(pin)
	creation: local.Stage_Creation
	cleanup: dd.Error
	fds: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &member_fd in fds do member_fd = -1
	defer {
		for member_fd in fds {
			if member_fd >= 0 do testing.expect_value(t, posix.close(member_fd), .OK)
		}
	}
	parents := [9]int{-1, 0, 1, 1, 3, 3, 3, 1, 7}
	leaves := [9]cstring{"Noko.app", "Contents", "Info.plist", "MacOS",
	                    "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns"}
	for leaf, i in leaves {
		parent := gen
		if i != 0 do parent = fds[parents[i]]
		member: dd.Member
		if i != 0 do member = bundle.members[i-1]
		if i == 0 || member.kind == .Directory {
			member_fd, err := local.stage_create_directory(parent, leaf, device, &creation, i, &cleanup)
			if !testing.expect_value(t, err, .None) do return false
			fds[i] = member_fd
			if !testing.expect_value(t, posix.fchmod(member_fd, fixture_mode(0o755)), .OK) do return false
		} else {
			data := [1]u8{pin.generation[0] + u8(i - 1)}
			err := local.stage_write_member(parent, leaf, device, member.mode, data[:], &creation, i, &cleanup)
			if !testing.expect_value(t, err, .None) do return false
		}
	}
	return testing.expect_value(t, local.stage_seal_metadata(ws, gen, "Noko.app", pin, creation, &cleanup), .None) &&
	       testing.expect_value(t, cleanup, .None)
}

fixture_source :: proc(ws: ^local.Workspace, pin: dd.Bundle_Pin, _: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	gen := fixture_generation(pin)
	if gen == nil do return -1, {}, .Pin
	fd, _, err := local.workspace_descriptor(ws)
	if err != .None do return -1, {}, err
	dir := posix.openat(fd, gen, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 do return -1, {}, .IO
	app := posix.openat(dir, "Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	closed := posix.close(dir)
	if closed != .OK || app < 0 {
		if app >= 0 do _ = posix.close(app)
		return -1, {}, .IO
	}
	return app, fixture_bundle(pin), .None
}

fixture_inspect :: proc(root: ^local.Root, slot: dd.Slot, pin: dd.Bundle_Pin, _: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	if fixture_generation(pin) == nil do return {}, {primary = .Pin}
	fd, _, err := local.root_descriptor(root)
	if err != .None do return {}, {primary = err}
	stat: posix.stat_t
	if posix.fstatat(fd, local.slot_leaf(slot), &stat, {.SYMLINK_NOFOLLOW}) != .OK do return {}, {primary = .IO}
	return fixture_bundle(pin), {decision = .Allow, publication = .Unchanged}
}

fixture_acquire :: proc(user: rawptr, root: dd.Root_ID) -> dd.Error {
	f := (^Install_Fixture)(user)
	if f.leased || root != fixture_id(f.fd) do return .Busy
	f.leased = true
	f.acquires += 1
	return .None
}

fixture_release :: proc(user: rawptr) -> dd.Error {
	f := (^Install_Fixture)(user)
	if !f.leased do return .Authority
	f.leased = false
	f.releases += 1
	return .None
}

fixture_consume :: proc(user: rawptr, grant: dd.Grant) -> dd.Error {
	f := (^Install_Fixture)(user)
	nonce := grant.nonce[0]
	if !f.leased || nonce == 0 || f.spent[nonce] do return .Authority
	f.spent[nonce] = true
	f.consumes += 1
	return .None
}

fixture_cancelled :: proc(user: rawptr) -> bool {
	f := (^Install_Fixture)(user)
	if f.cancel_from == {} do return false
	stat: posix.stat_t
	if posix.fstatat(f.fd, local.slot_leaf(.Current), &stat, {.SYMLINK_NOFOLLOW}) != .OK do return false
	return (dd.Root_ID{u64(u32(stat.st_dev)), u64(stat.st_ino)}) != f.cancel_from
}

fixture_compatible :: proc(_: rawptr, _, _: dd.Bundle_Pin) -> bool {return true}

fixture_bind :: proc(root: ^local.Root, ws: ^local.Workspace, f: ^Install_Fixture) -> dd.Error {
	opened, err := local.root_open(f.fd, fixture_id(f.fd), ws)
	if err != .None do return err
	root^ = opened
	// lifetime: f remains at its caller-owned address through root_close.
	err = local.installer_bind(root, {
		user = f, caller = CALLER, run = RUN, decide = dd.decide,
		acquire = fixture_acquire, release = fixture_release, consume = fixture_consume,
		profile_compatible = fixture_compatible, cancelled = fixture_cancelled,
		source = fixture_source, inspect = fixture_inspect,
	})
	if err != .None {
		if local.root_close(root) != .None do return .IO
	}
	return err
}

fixture_review :: proc(t: ^testing.T, root: ^local.Root, ws: ^local.Workspace, request: ^dd.Request,
                       nonce: u8, count: int, first: dd.Change) -> (grant: dd.Grant, ok: bool) {
	p, out := local.install_preview(root, ws, request^)
	if !testing.expect_value(t, out.decision, .Allow) ||
	   !testing.expect_value(t, out.primary, .None) ||
	   !testing.expect_value(t, out.cleanup, .None) ||
	   !testing.expect_value(t, out.state, request.expect) ||
	   !testing.expect_value(t, p.change.effect, .Preview) ||
	   !testing.expect_value(t, p.preview_count, count) ||
	   !testing.expect_value(t, p.preview[0], first) ||
	   !testing.expect(t, p.review != {}) { return {}, false }
	transaction := dd.ID{0 = nonce}
	if request.verb == .Recover {
		if !testing.expect_value(t, p.transaction, request.transaction) do return {}, false
		transaction = p.transaction
	} else if !testing.expect_value(t, p.transaction, dd.ID{}) {
		return {}, false
	}
	request.review = p.review
	return {
		caller = CALLER, run = RUN, nonce = {0 = nonce}, root = request.expect.root,
		verb = request.verb, sequence = request.expect.sequence, source = request.expect.current,
		desired = request.expect.current if request.verb == .Recover else request.bundle,
		transaction = transaction, review = request.review, deadline = max(u64), verified = true,
	}, true
}

@(test)
public_install_reopens_after_interrupted_inverse_swap :: proc(t: ^testing.T) {
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "Use the coordinator's private TMPDIR") do return
	prefix := string(base)
	suffix :: "/deskproof install.XXXXXXXX"
	path: [1024]u8
	if !testing.expect(t, len(prefix) > 0 && prefix[0] == '/' && len(prefix) + len(suffix) < len(path)) do return
	copy(path[:], prefix)
	copy(path[len(prefix):], suffix)
	made := posix.mkdtemp(raw_data(path[:]))
	if !testing.expect(t, made != nil) do return
	defer testing.expect_value(t, os.remove_all(string(made)), nil)
	run := posix.open(made, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, run >= 0) do return
	defer testing.expect_value(t, posix.close(run), .OK)
	source := fixture_directory(run, "workspace")
	if !testing.expect(t, source >= 0) do return
	defer testing.expect_value(t, posix.close(source), .OK)
	destination := fixture_directory(run, "install")
	if !testing.expect(t, destination >= 0) do return
	defer testing.expect_value(t, posix.close(destination), .OK)

	store, store_error := local.workspace_open(run, fixture_id(run))
	if !testing.expect_value(t, store_error, .None) do return
	defer testing.expect_value(t, local.workspace_close(&store), .None)
	ws, error := local.workspace_open(source, fixture_id(source))
	if !testing.expect_value(t, error, .None) do return
	defer testing.expect_value(t, local.workspace_close(&ws), .None)
	// lifetime: store outlives ws and all calls that borrow its stage metadata.
	if !testing.expect_value(t, local.workspace_bind_stage_metadata(&ws, &store), .None) do return
	for pin in ([3]dd.Bundle_Pin{A.pin, B.pin, C.pin}) {
		if !fixture_stage(t, &ws, source, pin) do return
	}

	f := Install_Fixture{fd = destination}
	root: local.Root
	if !testing.expect_value(t, fixture_bind(&root, &ws, &f), .None) do return
	defer testing.expect_value(t, local.root_close(&root), .None)
	original := dd.State{root = fixture_id(destination)}
	write := dd.Change{effect = .Write_Intent}
	for pin, i in ([2]dd.Bundle_Pin{B.pin, A.pin}) {
		request := dd.Request{verb = .Install, expect = original, bundle = pin}
		grant, reviewed := fixture_review(t, &root, &ws, &request, u8(i + 1), 5 + i, write)
		if !reviewed do return
		out := local.apply(&root, &ws, request, &grant)
		if !testing.expect_value(t, out.decision, .Allow) ||
		   !testing.expect_value(t, out.primary, .None) ||
		   !testing.expect_value(t, out.cleanup, .None) ||
		   !testing.expect_value(t, out.publication, .Committed) ||
		   !testing.expect_value(t, out.transaction, grant.transaction) { return }
		original = {original.root, original.sequence + 1, pin, original.current}
		if !testing.expect_value(t, out.state, original) do return
	}
	a := fixture_slot(t, destination, .Current)
	b := fixture_slot(t, destination, .Previous)
	if !testing.expect(t, a != {} && b != {} && a != b) do return

	upgrade := dd.Request{verb = .Install, expect = original, bundle = C.pin}
	grant, reviewed := fixture_review(t, &root, &ws, &upgrade, 3, 9, write)
	if !reviewed do return
	f.cancel_from = a
	cut := local.apply(&root, &ws, upgrade, &grant)
	c := fixture_slot(t, destination, .Current)
	if !testing.expect(t, c != {} && c != a && c != b) ||
	   !testing.expect_value(t, cut.primary, .Cancelled) ||
	   !testing.expect_value(t, cut.cleanup, .None) ||
	   !testing.expect_value(t, cut.publication, .Recovery_Required) ||
	   !testing.expect_value(t, cut.state, original) ||
	   !testing.expect_value(t, cut.transaction, grant.transaction) ||
	   !testing.expect_value(t, cut.remaining, bit_set[dd.Slot]{.Current, .Candidate, .Retired_Previous}) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Candidate), a) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Retired_Previous), b) { return }

	if !testing.expect_value(t, local.root_close(&root), .None) ||
	   !testing.expect_value(t, fixture_bind(&root, &ws, &f), .None) { return }
	recover := dd.Request{verb = .Recover, expect = original, transaction = grant.transaction}
	f.cancel_from = {}
	undo_grant, undo_reviewed := fixture_review(t, &root, &ws, &recover, 4, 5, {
		effect = .Swap, source = .Current, destination = .Candidate,
		before_source = {c, C.pin}, before_destination = {a, A.pin},
	})
	if !undo_reviewed do return
	wrong := undo_grant
	wrong.desired = {}
	refused := local.apply(&root, &ws, recover, &wrong)
	if !testing.expect_value(t, refused.decision, .Unauthorized) ||
	   !testing.expect_value(t, refused.primary, .Authority) ||
	   !testing.expect_value(t, refused.cleanup, .None) ||
	   !testing.expect_value(t, refused.publication, .Recovery_Required) ||
	   !testing.expect_value(t, refused.remaining, cut.remaining) ||
	   !testing.expect_value(t, refused.state, original) ||
	   !testing.expect_value(t, f.consumes, 3) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Current), c) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Candidate), a) { return }
	f.cancel_from = c
	undo_cut := local.apply(&root, &ws, recover, &undo_grant)
	if !testing.expect_value(t, undo_cut.primary, .Cancelled) ||
	   !testing.expect_value(t, undo_cut.cleanup, .None) ||
	   !testing.expect_value(t, undo_cut.publication, .Recovery_Required) ||
	   !testing.expect_value(t, undo_cut.state, original) ||
	   !testing.expect_value(t, undo_cut.transaction, grant.transaction) ||
	   !testing.expect_value(t, undo_cut.remaining, cut.remaining) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Current), a) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Candidate), c) ||
	   !testing.expect_value(t, fixture_slot(t, destination, .Retired_Previous), b) { return }

	if !testing.expect_value(t, local.root_close(&root), .None) ||
	   !testing.expect_value(t, fixture_bind(&root, &ws, &f), .None) { return }
	f.cancel_from = {}
	recover.review = {}
	resume, resume_reviewed := fixture_review(t, &root, &ws, &recover, 5, 4, {
		effect = .Move_Exclusive, source = .Retired_Previous, destination = .Previous,
		before_source = {b, B.pin},
	})
	if !resume_reviewed do return
	if !testing.expect(t, resume.review != undo_grant.review) do return
	out := local.apply(&root, &ws, recover, &resume)
	if !testing.expect_value(t, out.decision, .Allow) ||
	   !testing.expect_value(t, out.primary, .None) ||
	   !testing.expect_value(t, out.cleanup, .None) ||
	   !testing.expect_value(t, out.publication, .Unchanged) ||
	   !testing.expect_value(t, out.state, original) ||
	   !testing.expect_value(t, out.transaction, grant.transaction) ||
	   !testing.expect_value(t, out.remaining, bit_set[dd.Slot]{.Current, .Previous}) { return }

	if !testing.expect_value(t, local.root_close(&root), .None) ||
	   !testing.expect_value(t, fixture_bind(&root, &ws, &f), .None) { return }
	recover.review = {}
	complete, repeat := local.install_preview(&root, &ws, recover)
	testing.expect_value(t, complete.change.effect, .Complete)
	testing.expect_value(t, complete.resolution, dd.Resolution{grant.transaction, resume.review, original.sequence, false})
	testing.expect_value(t, repeat, out)
	status := local.apply(&root, &ws, {verb = .Status}, nil)
	testing.expect_value(t, status, dd.Outcome{
		decision = .Allow, publication = .Committed, transaction = {0 = 2},
		remaining = {.Current, .Previous}, state = original,
	})
	testing.expect_value(t, fixture_slot(t, destination, .Current), a)
	testing.expect_value(t, fixture_slot(t, destination, .Previous), b)
	for slot in ([3]dd.Slot{.Candidate, .Retired_Current, .Retired_Previous}) {
		testing.expect_value(t, fixture_slot(t, destination, slot), dd.Root_ID{})
	}
	testing.expect_value(t, f.consumes, 5)
	testing.expect_value(t, f.acquires, 13)
	testing.expect_value(t, f.releases, f.acquires)
	testing.expect(t, !f.leased)
}
