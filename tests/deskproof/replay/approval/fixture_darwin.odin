#+build darwin
package approval

import "core:crypto/sha2"
import "core:mem"
import "core:os"
import "core:sys/posix"
import dd "../../../../odin/desktopdelivery"
import local "../../../../odin/desktopdelivery/local"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "flock")
	flock :: proc(fd, operation: i32) -> i32 ---
	@(private, link_name = "clock_gettime_nsec_np")
	clock_ns :: proc(clock: i32) -> u64 ---
}

@(private)
POSIX_OK :: type_of(posix.close(posix.FD(0))).OK

@(private)
Fixture :: struct {
	root: local.Root,
	workspace, store: local.Workspace,
	parent_fd, work_fd, root_fd: posix.FD,
	path: [1024]u8,
	created: bool,
	root_id: dd.Root_ID,
	snapshot: dd.Snapshot,
	lease, incompatible, refuse_consume, command_stages: bool,
	acquires, releases, consumes: int,
	last_nonce: dd.ID,
	attempt: ^Attempt,
	consume_probe: proc(^Fixture, dd.Grant) -> dd.Error,
	stop_from: dd.Root_ID,
}

@(private)
tag_id :: proc(n: u64) -> dd.ID {return {0 = u8(n)}}
@(private)
tag_digest :: proc(n: u64) -> dd.Digest {return {0 = u8(n)}}
@(private)
pin :: proc(n: u64) -> dd.Bundle_Pin {
	if n == 0 {return {}}
	return {tag_id(n), tag_digest(n)}
}

@(private)
file_id :: proc(fd: posix.FD, leaf: cstring = nil) -> dd.Root_ID {
	st: posix.stat_t
	err := posix.fstat(fd, &st) if leaf == nil else posix.fstatat(fd, leaf, &st, {.SYMLINK_NOFOLLOW})
	if err != .OK {return {}}
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private)
generation :: proc(p: dd.Bundle_Pin) -> cstring {
	switch p {
	case pin(1): return "generation-a"
	case pin(2): return "generation-b"
	case pin(3): return "generation-c"
	}
	return nil
}

@(private)
directory :: proc(parent: posix.FD, name: cstring) -> posix.FD {
	if posix.mkdirat(parent, name, transmute(posix.mode_t)u16(0o700)) != .OK {return -1}
	return posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
}

@(private)
fixture_open :: proc(s: Site, f: ^Fixture) -> bool {
	f.parent_fd, f.work_fd, f.root_fd = -1, -1, -1
	tmp := string(posix.getenv("TMPDIR"))
	if len(tmp) == 0 || tmp[0] != '/' {
		return fail(s, "fixture.TMPDIR", "absolute private scratch", tmp)
	}
	resolved: [4096]u8
	if posix.realpath(posix.getenv("TMPDIR"), raw_data(resolved[:])) == nil {
		return fail(s, "fixture.TMPDIR", "resolved directory", posix.errno())
	}
	base := string(cstring(raw_data(resolved[:])))
	suffix :: "/desk-approval.XXXXXX"
	if len(base) + len(suffix) >= len(f.path) {
		return fail(s, "fixture.path", "room for private suffix", base)
	}
	n := copy(f.path[:], base)
	copy(f.path[n:], suffix)
	made := posix.mkdtemp(raw_data(f.path[:]))
	if made == nil {return fail(s, "fixture.mkdtemp", "private directory", posix.errno())}
	f.created = true
	f.parent_fd = posix.open(made, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if f.parent_fd < 0 {return fail(s, "fixture.parent", "open directory", posix.errno())}
	f.work_fd = directory(f.parent_fd, "workspace")
	f.root_fd = directory(f.parent_fd, "install")
	if f.work_fd < 0 || f.root_fd < 0 {return fail(s, "fixture.directories", "open children", posix.errno())}
	return bind_fixture(s, f, f.parent_fd)
}

@(private)
bind_fixture :: proc(s: Site, f: ^Fixture, store_fd: posix.FD) -> bool {
	f.root_id = file_id(f.root_fd)
	err: dd.Error
	f.store, err = local.workspace_open(store_fd, file_id(store_fd))
	if !same(s, "fixture.store", dd.Error.None, err) {return false}
	f.workspace, err = local.workspace_open(f.work_fd, file_id(f.work_fd))
	if !same(s, "fixture.workspace", dd.Error.None, err) {return false}
	err = local.workspace_bind_stage_metadata(&f.workspace, &f.store)
	if !same(s, "fixture.stageMetadata", dd.Error.None, err) {return false}
	f.root, err = local.root_open(f.root_fd, f.root_id, &f.workspace)
	if !same(s, "fixture.root", dd.Error.None, err) {return false}
	// lifetime: replay owns Fixture at a fixed address until root_close.
	source := command_source if f.command_stages else fixture_source
	err = local.installer_bind(&f.root, {
		user = f, caller = tag_id(1), run = tag_id(1),
		decide = fixture_decide, inspect = fixture_inspect, source = source,
		acquire = fixture_acquire, release = fixture_release, consume = fixture_consume,
		profile_compatible = fixture_compatible, cancelled = fixture_cancelled,
	})
	return same(s, "fixture.bind", dd.Error.None, err)
}

@(private)
fixture_close :: proc(s: Site, f: ^Fixture) -> bool {
	ok := same(s, "cleanup.root", dd.Error.None, local.root_close(&f.root))
	ok = same(s, "cleanup.workspace", dd.Error.None, local.workspace_close(&f.workspace)) && ok
	ok = same(s, "cleanup.store", dd.Error.None, local.workspace_close(&f.store)) && ok
	fds := [?]posix.FD{f.root_fd, f.work_fd, f.parent_fd}
	for fd in fds {
		if fd >= 0 {ok = same(s, "cleanup.descriptor", POSIX_OK, posix.close(fd)) && ok}
	}
	if f.created {
		err := os.remove_all(string(cstring(raw_data(f.path[:]))))
		ok = (err == nil || fail(s, "cleanup.directory", "removed private directory", err)) && ok
	}
	return ok
}

@(private)
fixture_decide :: proc(r: dd.Request, snapshot: dd.Snapshot, grant: dd.Grant) -> (dd.Step, dd.Decision) {
	// lifetime: the calling fixture owns context.user_ptr throughout local.apply
	// and local.install_preview, whose policy callbacks are synchronous.
	f := (^Fixture)(context.user_ptr)
	f.snapshot = snapshot
	return dd.decide(r, snapshot, grant)
}

@(private)
fixture_acquire :: proc(user: rawptr, root: dd.Root_ID) -> dd.Error {
	f := (^Fixture)(user)
	if f.lease || root != f.root_id {return .Busy}
	f.lease = true
	f.acquires += 1
	return .None
}

@(private)
fixture_release :: proc(user: rawptr) -> dd.Error {
	f := (^Fixture)(user)
	if !f.lease {return .Authority}
	f.lease = false
	f.releases += 1
	return .None
}

@(private)
fixture_consume :: proc(user: rawptr, g: dd.Grant) -> dd.Error {
	f := (^Fixture)(user)
	if !f.lease || g.nonce == {} || g.nonce == f.last_nonce {return .Authority}
	f.last_nonce = g.nonce
	f.consumes += 1
	if f.attempt != nil {return observe_consume(f.attempt, g)}
	if f.consume_probe != nil {return f.consume_probe(f, g)}
	if f.refuse_consume {return .Authority}
	return .None
}

@(private)
fixture_compatible :: proc(user: rawptr, from, to: dd.Bundle_Pin) -> bool {
	f := (^Fixture)(user)
	return !f.incompatible && from != {} && to != {} && from != to
}

@(private)
fixture_cancelled :: proc(user: rawptr) -> bool {
	f := (^Fixture)(user)
	return f.stop_from != {} && file_id(f.root_fd, "Noko.app") != f.stop_from
}

@(private)
fixture_bundle :: proc(p: dd.Bundle_Pin) -> dd.Bundle {
	b := dd.Bundle{version = "1.0.0", build_number = u64(p.generation[0])}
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
		if m.length != 0 {
			payload := [1]u8{p.generation[0] + u8(i)}
			ctx: sha2.Context_256
			sha2.init_256(&ctx)
			sha2.update(&ctx, payload[:])
			sha2.final(&ctx, m.digest[:])
		}
	}
	return b
}

@(private)
fixture_source :: proc(w: ^local.Workspace, p: dd.Bundle_Pin, _: mem.Allocator) -> (posix.FD, dd.Bundle, dd.Error) {
	name := generation(p)
	if name == nil {return -1, {}, .Pin}
	fd, _, err := local.workspace_descriptor(w)
	if err != .None {return -1, {}, err}
	gen := posix.openat(fd, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if gen < 0 {return -1, {}, .IO}
	app := posix.openat(gen, "Noko.app", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if posix.close(gen) != .OK || app < 0 {
		if app >= 0 {_ = posix.close(app)}
		return -1, {}, .IO
	}
	return app, fixture_bundle(p), .None
}

@(private)
fixture_inspect :: proc(r: ^local.Root, slot: dd.Slot, p: dd.Bundle_Pin, allocator: mem.Allocator) -> (dd.Bundle, dd.Outcome) {
	fd, _, err := local.root_descriptor(r)
	if err != .None {return {}, {primary = err}}
	f := (^Fixture)(r.installer.user)
	if f.command_stages {
		box, manifest, o := local.open_staged(&f.workspace, p, allocator)
		if o.primary != .None || o.cleanup != .None {return {}, o}
		defer delete(manifest, allocator)
		b, _, inspected := local.inspect_at(fd, local.slot_leaf(slot), manifest, p, allocator)
		if posix.close(box) != .OK && inspected.cleanup == .None {inspected.cleanup = .IO}
		return b, inspected
	}
	if generation(p) == nil || file_id(fd, local.slot_leaf(slot)) == {} {
		return {}, {primary = .Identity}
	}
	// The native adapter independently verifies the real tree against its
	// durable inventory before comparing this manifest, including file bytes.
	return fixture_bundle(p), {decision = .Allow, publication = .Unchanged}
}

@(private)
stage_members :: proc(s: Site, f: ^Fixture, gen: posix.FD, p: dd.Bundle_Pin) -> bool {
	creation: local.Stage_Creation
	cleanup: dd.Error
	fds: [dd.BUNDLE_MEMBER_COUNT+1]posix.FD
	for &fd in fds {fd = -1}
	parents := [9]int{-1, 0, 1, 1, 3, 3, 3, 1, 7}
	leaves := [9]cstring{"Noko.app", "Contents", "Info.plist", "MacOS", "noko", "noko-app", "noko-storage", "Resources", "NokoAppIcon.icns"}
	b := fixture_bundle(p)
	ok := true
	for leaf, i in leaves {
		parent := gen if i == 0 else fds[parents[i]]
		err: dd.Error
		if i == 0 || b.members[i-1].kind == .Directory {
			fds[i], err = local.stage_create_directory(parent, leaf, f.root_id.device, &creation, i, &cleanup)
			if err == .None && posix.fchmod(fds[i], transmute(posix.mode_t)u16(0o755)) != .OK {err = .IO}
		} else {
			payload := [1]u8{p.generation[0] + u8(i-1)}
			err = local.stage_write_member(parent, leaf, f.root_id.device, b.members[i-1].mode, payload[:], &creation, i, &cleanup)
		}
		if !same(s, "stage.member", dd.Error.None, err) {
			ok = false
			break
		}
	}
	if ok {
		err := local.stage_seal_metadata(&f.workspace, gen, "Noko.app", p, creation, &cleanup)
		ok = same(s, "stage.seal", dd.Error.None, err)
	}
	for fd in fds {
		if fd >= 0 {ok = same(s, "stage.close", POSIX_OK, posix.close(fd)) && ok}
	}
	return same(s, "stage.cleanup", dd.Error.None, cleanup) && ok
}

@(private)
stage :: proc(s: Site, f: ^Fixture, p: dd.Bundle_Pin) -> bool {
	gen := directory(f.work_fd, generation(p))
	if gen < 0 {return fail(s, "stage.directory", "open generation directory", posix.errno())}
	ok := stage_members(s, f, gen, p)
	return same(s, "stage.generation.close", POSIX_OK, posix.close(gen)) && ok
}

@(private)
live_deadline :: proc() -> u64 {
	now := clock_ns(4)
	window :: 60_000_000_000
	return now + window if now != 0 && now <= max(u64) - window else 0
}

@(private)
native_grant :: proc(r: dd.Request, tx, nonce: dd.ID) -> dd.Grant {
	return {
		caller = tag_id(1), run = tag_id(1), nonce = nonce, root = r.expect.root,
		verb = r.verb, sequence = r.expect.sequence, source = r.expect.current,
		desired = r.expect.current if r.verb == .Recover else r.bundle,
		transaction = tx, review = r.review, verified = true,
		deadline = live_deadline(),
	}
}

@(private)
native_preview :: proc(s: Site, f: ^Fixture, r: dd.Request) -> (dd.Step, dd.Outcome, bool) {
	before, leases := f.consumes, f.acquires
	step, out := local.install_preview(&f.root, &f.workspace, r)
	ok := same(s, "preview.decision", dd.Decision.Allow, out.decision) &&
		same(s, "preview.primary", dd.Error.None, out.primary) &&
		same(s, "preview.cleanup", dd.Error.None, out.cleanup) &&
		same(s, "preview.consumeCount", before, f.consumes) &&
		same(s, "preview.lease", false, f.lease) &&
		same(s, "preview.acquireCount", leases+1, f.acquires) &&
		same(s, "preview.leaseBalance", f.acquires, f.releases)
	return step, out, ok
}

@(private)
seed_install :: proc(s: Site, f: ^Fixture, state: dd.State, p: dd.Bundle_Pin, serial: u64) -> (dd.Outcome, bool) {
	r := dd.Request{verb = .Install, expect = state, bundle = p}
	step, _, ok := native_preview(s, f, r)
	if !ok || !same(s, "seed.preview.effect", dd.Effect.Preview, step.change.effect) {return {}, false}
	r.review = step.review
	g := native_grant(r, tag_id(serial), tag_id(serial))
	before := f.consumes
	out := local.apply(&f.root, &f.workspace, r, &g)
	return out, same(s, "seed.consumeCount", before+1, f.consumes) &&
		same(s, "seed.cleanup", dd.Error.None, out.cleanup) &&
		same(s, "seed.leaseBalance", f.acquires, f.releases)
}
