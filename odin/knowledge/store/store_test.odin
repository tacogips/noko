#+test
#+build darwin
package knowledgestore

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import kn ".."

@(test)
truncated_owned_rows_return_empty :: proc(t: ^testing.T) {
	s := kn.state_init(context.allocator)
	defer kn.state_release(&s)
	added, aerr := append(&s.notebooks, kn.Notebook{})
	if !testing.expect(t, added == 1 && aerr == nil, "notebook not added") {return}
	// A complete topic followed by a missing revision or note fields.
	bytes := []u8{1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 0, 'x'}
	rn := Reader{data = bytes}
	n, nwhy := decode_note(&rn, &s, context.allocator)
	testing.expect(t, nwhy == .Corrupt && n.topic == "" && !n.has_topic && n.id == 0, "failed note must be empty")
	rt := Reader{data = bytes}
	tomb, twhy := decode_tombstone(&rt, &s, context.allocator)
	testing.expect(t, twhy == .Corrupt && tomb.topic == "" && !tomb.has_topic && tomb.id == 0, "failed tombstone must be empty")
	kn.note_release(&n, context.allocator)
	kn.tombstone_release(&tomb, context.allocator)
}

@(private = "file")
private_file :: proc(inode: u64, links: u64 = 1) -> Meta {
	return Meta{device = 7, inode = inode, links = links, size = 10, uid = 501, mode = 0o100600}
}

@(test)
replacement_by_distinct_private_inode_is_proven :: proc(t: ^testing.T) {
	testing.expect(t, replaced(1, private_file(1, 0), private_file(2), true, 7, 501), "unlinked held descriptor")
	testing.expect(t, replaced(1, private_file(2), private_file(3), true, 7, 501), "held already replaced once")
}

@(test)
unlinked_same_inode_needs_a_distinct_valid_replacement :: proc(t: ^testing.T) {
	testing.expect(t, replaced(1, private_file(1, 0), private_file(2), true, 7, 501), "renamed over after open")
	testing.expect(t, !replaced(1, private_file(1, 0), private_file(1), true, 7, 501), "same inode is no replacement")
	testing.expect(t, !replaced(1, private_file(1, 0), private_file(2), false, 7, 501), "name removed")
	testing.expect(t, !replaced(1, private_file(1, 0), private_file(2, 2), true, 7, 501), "hard linked replacement")
	testing.expect(t, !private_regular(Meta{device = 7, inode = 0, uid = 501, mode = 0o100600}, 7, 501), "zero inode")
	testing.expect(t, private_regular(private_file(1, 0), 7, 501), "link count is the caller's concern")
}

@(test)
replacement_fails_closed_otherwise :: proc(t: ^testing.T) {
	cur := private_file(2)
	testing.expect(t, !replaced(1, private_file(1), private_file(1), true, 7, 501), "same inode is no replacement")
	testing.expect(t, !replaced(1, private_file(1), cur, false, 7, 501), "missing name")
	bad := cur
	bad.mode = 0o100644
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "wrong permissions")
	bad = cur
	bad.uid = 0
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "wrong owner")
	bad = cur
	bad.links = 2
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "hard linked replacement")
	bad = cur
	bad.device = 8
	testing.expect(t, !replaced(1, private_file(1), bad, true, 7, 501), "foreign device")
	held := private_file(1)
	held.mode = 0o100666
	testing.expect(t, !replaced(1, held, cur, true, 7, 501), "held file not private")
	testing.expect(t, !replaced(1, private_file(1, 2), cur, true, 7, 501), "held file hard linked")
	held = private_file(1)
	held.mode = 0o120600
	testing.expect(t, !replaced(1, held, cur, true, 7, 501), "held link")
}

@(private = "file")
REUSE_SCOPES := [1]kn.Scope{{library = "lib", notebook = "book"}}

@(private = "file")
reuse_grant :: proc() -> kn.Grant {
	return kn.Grant{actor = .User, ops = {.Read, .Read_Content, .Create, .Attach}, scopes = REUSE_SCOPES[:]}
}

@(private = "file")
BLOB :: "reused object bytes"

@(private = "file")
Plant_Fault :: enum u8 {None, Open, Short_Write}

@(private = "file")
Watch :: struct {
	store:       ^Store, // lifetime: the handle that carries this probe
	root:        i32, // lifetime: the test's directory descriptor
	fail:        bool,
	plant:       string, // bytes a rival installs before the exclusive rename, if any
	plant_fault: Plant_Fault,
	planted:     bool, // the whole rival object is on disk and closed
	rival_inode: u64,
	syncs:       int,
	// State seen by the last directory sync.
	objects_identity: bool,
	before_image:     bool,
	image_version:    u64, // of the image on disk at that moment
	image_bindings:   int,
}

// Install the rival's object under the digest. Nothing partial is left, so a
// failed planting looks to the store like no rival at all.
@(private = "file")
plant_rival :: proc(w: ^Watch, objfd: i32) -> bool {
	digest := kn.content_id_of(transmute([]u8)string(BLOB))
	buf: [65]u8
	name := object_name(&buf, digest)
	if w.plant_fault == .Open {return false}
	fd := posix.openat(posix.FD(objfd), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	want := len(w.plant) - (1 if w.plant_fault == .Short_Write else 0)
	moded := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	wrote := posix.write(fd, raw_data(w.plant), uint(want))
	closed := posix.close(fd) == .OK
	if !moded || int(wrote) != len(w.plant) || !closed {
		posix.unlinkat(posix.FD(objfd), name, {})
		return false
	}
	m, found, ok := named_meta(objfd, name)
	w.rival_inode = m.inode
	return ok && found
}

// The setup of a collision row: the planted rival is still the object under the
// digest.
@(private = "file")
rival_kept :: proc(r: ^Reuse, w: ^Watch) -> bool {
	objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if objfd < 0 {return false}
	defer posix.close(objfd)
	buf: [65]u8
	m, found, ok := named_meta(i32(objfd), object_name(&buf, kn.content_id_of(transmute([]u8)string(BLOB))))
	return w.planted && ok && found && m.inode == w.rival_inode
}

@(private = "file")
watch_step :: proc(data: rawptr, step: Object_Step, objfd: i32) -> bool {
	w := cast(^Watch)data
	switch step {
	case .Image_Staged:
	case .Before_Install:
		if w.plant != "" {w.planted = plant_rival(w, objfd)}
	case .Installed:
	case .Sync_Objects:
		w.syncs += 1
		named, found, ok := named_meta(w.root, OBJECTS_NAME)
		opened, mok := fd_meta(objfd)
		w.objects_identity = ok && found && mok && named.device == opened.device && named.inode == opened.inode
		w.before_image = !w.store.needs_reload
		on_disk, why := load(w.store, context.allocator)
		if why == .None {
			w.image_version, w.image_bindings = on_disk.version, len(on_disk.bindings)
			kn.state_release(&on_disk)
		} else {
			w.image_version, w.image_bindings = max(u64), -1
		}
		return !w.fail
	}
	return true
}

// A private directory holding one note.
@(private = "file")
Reuse :: struct {
	path: cstring, // lifetime: the allocator given to reuse_setup
	dir:  i32, // owned: reuse_close releases it, -1 when there is none
}

// The setup step that failed.
@(private = "file")
Setup_Step :: enum u8 {Done, Path, Directory, Store, Seed}

// Build the directory and its note. A failed step releases everything taken so
// far. `seed` is the grant of the first write and `mode` the directory's mode.
@(private = "file")
reuse_setup :: proc(r: ^Reuse, seed: kn.Grant, mode: u16 = 0o700, allocator := context.temp_allocator) -> (step: Setup_Step) {
	r^ = {dir = -1}
	done := false
	defer if !done {reuse_close(r)}
	cwd: [posix.PATH_MAX + 1]u8
	if posix.realpath(".", raw_data(cwd[:])) == nil {return .Path}
	template, cerr := strings.concatenate({string(cstring(&cwd[0])), "/knowledge-reuse-XXXXXX"}, allocator)
	if cerr != nil {return .Path}
	buf, berr := make([]u8, len(template) + 1, allocator)
	if berr != nil {return .Path}
	copy(buf, template)
	if posix.mkdtemp(raw_data(buf)) == nil {return .Directory}
	r.path = cstring(raw_data(buf))
	r.dir = i32(posix.open(r.path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if r.dir < 0 || posix.fchmod(posix.FD(r.dir), transmute(posix.mode_t)mode) != .OK {return .Directory}
	s, why := open(r.dir)
	if why != .None {return .Store}
	defer close(s)
	made := apply(s, 0, seed, kn.Create{id = 1, library = "lib", notebook = "book", category = .Knowledge, markdown = "# note"})
	if made.reason != .None {return .Seed}
	done = true
	return .Done
}

@(private = "file")
reuse_open :: proc(t: ^testing.T, r: ^Reuse) -> bool {
	step := reuse_setup(r, reuse_grant())
	return testing.expectf(t, step == .Done, "setup failed at %v", step)
}

@(private = "file")
reuse_close :: proc(r: ^Reuse) {
	if r.dir >= 0 {
		digest := kn.content_id_of(transmute([]u8)string(BLOB))
		buf: [65]u8
		objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if objfd >= 0 {
			posix.unlinkat(objfd, object_name(&buf, digest), {})
			posix.close(objfd)
		}
		posix.unlinkat(posix.FD(r.dir), OBJECTS_NAME, {.REMOVEDIR})
		posix.unlinkat(posix.FD(r.dir), IMAGE_NAME, {})
		posix.close(posix.FD(r.dir))
		r.dir = -1
	}
	if r.path != nil {posix.rmdir(r.path)}
}

// The number the next open would take; it moves when a descriptor is leaked.
@(private = "file")
next_descriptor :: proc(t: ^testing.T) -> i32 {
	fd := posix.open("/dev/null", {.CLOEXEC})
	testing.expect(t, fd >= 0 && posix.close(fd) == .OK)
	return i32(fd)
}

// Each setup step refused alone leaves no descriptor and is never a success.
@(private = "file")
refused_setups_release_everything :: proc(t: ^testing.T) {
	Case :: struct {
		allocations: int, // served before the allocator refuses
		mode:        u16,
		seeded:      bool,
		step:        Setup_Step,
	}
	for c in ([]Case{
		{0, 0o700, true, .Path},
		{1, 0o700, true, .Path},
		{2, 0o755, true, .Store},
		{2, 0o700, false, .Seed},
		{2, 0o700, true, .Done},
	}) {
		before := next_descriptor(t)
		budget := Row_Budget{context.temp_allocator, c.allocations}
		r: Reuse
		step := reuse_setup(&r, reuse_grant() if c.seeded else kn.Grant{}, c.mode, mem.Allocator{row_budget_proc, &budget})
		testing.expectf(t, step == c.step, "%v: %v", c, step)
		if step != .Done {
			testing.expectf(t, r.dir == -1 && next_descriptor(t) == before, "%v: a descriptor was kept", c)
			continue
		}
		// The caller's descriptor survives a real close of the store.
		s, why := open(r.dir)
		if testing.expect_value(t, why, kn.Reason.None) {
			close(s)
			m, ok := fd_meta(r.dir)
			testing.expect(t, ok && dir_ok(m), "the caller's descriptor")
		}
		reuse_close(&r)
		testing.expect_value(t, next_descriptor(t), before)
	}
}

// Faults of one listing of the objects directory.
@(private = "file")
Listing_Fault :: enum u8 {
	None,
	Late_Error, // the listing fails after its last entry
}

// How many entries objects/ holds. ok is true only for a listing read to its
// end, and the count means nothing without it.
@(private = "file")
object_entries :: proc(r: ^Reuse, fault := Listing_Fault.None) -> (count: int, ok: bool) {
	objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if objfd < 0 {return 0, false}
	listing := posix.fdopendir(objfd)
	if listing == nil {
		posix.close(objfd)
		return 0, false
	}
	defer posix.closedir(listing) // closes objfd
	for {
		sys_errno()^ = 0
		e := posix.readdir(listing)
		if e == nil {break}
		name := string(cstring(&e.d_name[0]))
		if name != "." && name != ".." {count += 1}
	}
	if fault == .Late_Error {sys_errno()^ = i32(EINTR)}
	return count, sys_errno()^ == 0
}

@(private = "file")
expect_entries :: proc(t: ^testing.T, r: ^Reuse, want: int, loc := #caller_location) {
	count, ok := object_entries(r)
	testing.expect(t, ok, "objects/ cannot be listed", loc = loc)
	testing.expect_value(t, count, want, loc = loc)
}

// Is the digest a name in objects/? ok is false when the lookup failed, and
// found then says nothing.
@(private = "file")
digest_named :: proc(objfd: i32) -> (found: bool, ok: bool) {
	buf: [65]u8
	_, found, ok = named_meta(objfd, object_name(&buf, kn.content_id_of(transmute([]u8)string(BLOB))))
	return
}

// The helpers that judge the object rows report what they could not see.
@(private = "file")
object_observations_fail_closed :: proc(t: ^testing.T) {
	r: Reuse
	if !reuse_open(t, &r) {return}
	defer reuse_close(&r)
	_, listed := object_entries(&r)
	testing.expect(t, !listed, "a missing objects/ was listed")
	w: Watch
	result, _, _, _ := watched_attach(t, &r, &w, 1, 1)
	testing.expect_value(t, result.reason, kn.Reason.None)
	count, ok := object_entries(&r)
	testing.expect(t, ok && count == 1, "a clean end of the listing")
	late, late_ok := object_entries(&r, .Late_Error)
	testing.expect(t, late == 1 && !late_ok, "a late read error was accepted")

	objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if !testing.expect(t, objfd >= 0) {return}
	defer posix.close(objfd)
	found, looked := digest_named(i32(objfd))
	testing.expect(t, looked && found, "the installed object")
	buf: [65]u8
	testing.expect(t, posix.unlinkat(objfd, object_name(&buf, kn.content_id_of(transmute([]u8)string(BLOB))), {}) == .OK)
	found, looked = digest_named(i32(objfd))
	testing.expect(t, looked && !found, "genuine absence")
	// No directory descriptor: the lookup itself fails.
	_, looked = digest_named(-1)
	testing.expect(t, !looked, "a failed lookup proved absence")
}

// Attach through a fresh handle, watched, and report the durable state after it.
@(private = "file")
watched_attach :: proc(t: ^testing.T, r: ^Reuse, w: ^Watch, version, revision: u64) -> (result: kn.Result, after_version, after_revision: u64, bindings: int) {
	s, why := open(r.dir)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	w.store, w.root = s, r.dir
	s.probe = {w, watch_step}
	result = attach(s, version, reuse_grant(), 1, revision, "text/plain", transmute([]u8)string(BLOB))
	close(s)

	reopened, rwhy := open(r.dir)
	if !testing.expect_value(t, rwhy, kn.Reason.None) {return}
	defer close(reopened)
	state, lwhy := snapshot(reopened)
	if !testing.expect_value(t, lwhy, kn.Reason.None) {return}
	defer kn.state_release(&state)
	after_version, bindings = state.version, len(state.bindings)
	summary, dwhy := kn.detail(&state, reuse_grant(), 1, context.allocator)
	if !testing.expect_value(t, dwhy, kn.Reason.None) {return}
	after_revision = summary.revision
	kn.summary_release(&summary, context.allocator)
	return
}

@(private = "file")
expect_refused_until_synced :: proc(t: ^testing.T, r: ^Reuse, w: ^Watch) {
	w.fail = true
	before := w.syncs
	result, version, revision, bindings := watched_attach(t, r, w, 1, 1)
	testing.expect_value(t, w.syncs, before + 1)
	testing.expect(t, w.objects_identity && w.before_image, "sync must be of objects/, before the image")
	testing.expect(t, w.image_version == 1 && w.image_bindings == 0, "the old image is on disk at the sync")
	testing.expect_value(t, result, kn.Result{reason = .IO})
	testing.expect(t, version == 1 && revision == 1 && bindings == 0, "no binding may be published")
}

@(private = "file")
expect_recovery :: proc(t: ^testing.T, r: ^Reuse, w: ^Watch) {
	w.fail, w.plant = false, ""
	result, version, revision, bindings := watched_attach(t, r, w, 1, 1)
	testing.expect(t, result.reason == .None && result.changed, "attach after the sync works")
	testing.expect(t, version == 2 && revision == 2 && bindings == 1, "one binding")
	expect_entries(t, r, 1)
	again, again_version, _, again_bindings := watched_attach(t, r, w, 2, 2)
	testing.expect(t, again.reason == .None && !again.changed, "duplicate attach is unchanged")
	testing.expect(t, again_version == 2 && again_bindings == 1, "still one binding")

	s, why := open(r.dir)
	if !testing.expect_value(t, why, kn.Reason.None) {return}
	defer close(s)
	got, rwhy := read_attachment(s, reuse_grant(), 1, 2, kn.content_id_of(transmute([]u8)string(BLOB)))
	testing.expect(t, rwhy == .None && string(got.bytes) == BLOB, "exact bytes")
	attachment_release(&got, context.allocator)
}

@(test)
reused_objects_are_confirmed_before_binding :: proc(t: ^testing.T) {
	// An interrupted install leaves the renamed object, then two retries meet a
	// failing directory sync.
	{
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		s, why := open(r.dir)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		s.cut = 5
		cut := attach(s, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
		close(s)
		testing.expect_value(t, cut.reason, kn.Reason.IO)
		expect_entries(t, &r, 1)
		w: Watch
		expect_refused_until_synced(t, &r, &w)
		expect_refused_until_synced(t, &r, &w)
		expect_recovery(t, &r, &w)
	}
	// A rival installs the same bytes between the absence check and the rename.
	{
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Watch{plant = BLOB}
		expect_refused_until_synced(t, &r, &w)
		testing.expect(t, rival_kept(&r, &w), "the rival was not planted and kept")
		expect_entries(t, &r, 1) // the stage is gone
		expect_recovery(t, &r, &w)
	}
	// A different object under the digest is a conflict and is never synced.
	{
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Watch{plant = "xxxxxx object bytes"}
		result, version, _, bindings := watched_attach(t, &r, &w, 1, 1)
		testing.expect(t, rival_kept(&r, &w), "the rival was not planted and kept")
		testing.expect_value(t, result, kn.Result{reason = .Object_Conflict})
		testing.expect(t, w.syncs == 0 && version == 1 && bindings == 0, "conflict publishes nothing")
		w.plant = ""
		result, _, _, _ = watched_attach(t, &r, &w, 1, 1)
		testing.expect_value(t, result, kn.Result{reason = .Object_Conflict})
		testing.expect_value(t, w.syncs, 0)
	}
	// A rival that was never planted fails the setup, although the failing sync
	// gives the same refusal as a matching collision.
	for fault in ([]Plant_Fault{.Open, .Short_Write}) {
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Watch{plant = BLOB, plant_fault = fault}
		expect_refused_until_synced(t, &r, &w)
		testing.expectf(t, !w.planted && !rival_kept(&r, &w), "%v passed the setup", fault)
	}
	refused_setups_release_everything(t)
	substituted_image_stages_are_left_alone(t)
	substituted_objects_are_never_bound(t)
	linked_stages_are_left_alone(t)
	changed_stage_bytes_are_never_installed(t)
	moved_objects_are_never_bound(t)
	object_observations_fail_closed(t)
	// A fresh install syncs the directory once.
	{
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w: Watch
		result, _, _, bindings := watched_attach(t, &r, &w, 1, 1)
		testing.expect(t, result.reason == .None && result.changed && bindings == 1, "fresh install")
		testing.expect(t, w.syncs == 1 && w.objects_identity && w.before_image, "fresh sync")
	}
}

@(private = "file")
OTHER_BYTES :: "xxxxxx object bytes" // as long as BLOB

// Puts another file under the stage name, or under the digest once installed.
@(private = "file")
Substitute :: struct {
	t:        ^testing.T, // lifetime: the running test
	store:    ^Store, // lifetime: the handle that carries this probe
	at:       Object_Step,
	collide:  bool, // another writer also installs the true object
	refuse:   bool, // the step fails, so the cleanup meets the substitute
	hits:     int,
	name:     [128]u8, // the substituted name, NUL terminated
	inode:    u64,
}

@(private = "file")
put_object :: proc(objfd: i32, name: cstring, text: string) -> bool {
	fd := posix.openat(posix.FD(objfd), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	moded := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	wrote := posix.write(fd, raw_data(text), uint(len(text)))
	return posix.close(fd) == .OK && moded && int(wrote) == len(text)
}

@(private = "file")
substitute_step :: proc(data: rawptr, step: Object_Step, objfd: i32) -> bool {
	w := cast(^Substitute)data
	if step != w.at {return true}
	w.hits += 1
	digest := kn.content_id_of(transmute([]u8)string(BLOB))
	final_buf: [65]u8
	final := object_name(&final_buf, digest)
	name := final
	stage_buf: [128]u8
	if step == .Before_Install {
		name = num_name(&stage_buf, OBJECT_STAGE, u64(posix.getpid()), w.store.stage_seq)
	}
	copy(w.name[:len(w.name) - 1], string(name))
	testing.expect(w.t, posix.renameat(posix.FD(objfd), name, posix.FD(objfd), "moved") == .OK)
	testing.expect(w.t, put_object(objfd, name, OTHER_BYTES))
	if w.collide {testing.expect(w.t, put_object(objfd, final, BLOB))}
	m, found, ok := named_meta(objfd, name)
	testing.expect(w.t, ok && found)
	w.inode = m.inode
	return !w.refuse
}

@(private = "file")
substituted_objects_are_never_bound :: proc(t: ^testing.T) {
	Case :: struct {
		at:      Object_Step,
		collide: bool,
		refuse:  bool,
		reason:  kn.Reason,
		entries: int, // the substitute, the moved stage and any true object
	}
	for c in ([]Case{
		{.Before_Install, false, false, .Unsafe_Path, 2},
		{.Before_Install, true, false, .Unsafe_Path, 3},
		{.Before_Install, false, true, .IO, 2},
		{.Installed, false, false, .Unsafe_Path, 2},
	}) {
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Substitute{t = t, at = c.at, collide = c.collide, refuse = c.refuse}
		s, why := open(r.dir)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		w.store = s
		s.probe = {&w, substitute_step}
		result := attach(s, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
		close(s)
		testing.expect_value(t, w.hits, 1)
		testing.expect_value(t, result, kn.Result{reason = c.reason})
		expect_entries(t, &r, c.entries)

		reopened, rwhy := open(r.dir)
		if !testing.expect_value(t, rwhy, kn.Reason.None) {return}
		state, lwhy := snapshot(reopened)
		testing.expect_value(t, lwhy, kn.Reason.None)
		testing.expectf(t, state.version == 1 && len(state.bindings) == 0, "%v: the image changed", c)
		kn.state_release(&state)
		close(reopened)

		objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, objfd >= 0) {return}
		name := cstring(&w.name[0])
		m, found, ok := named_meta(i32(objfd), name)
		testing.expectf(t, ok && found && m.inode == w.inode && m.size == u64(len(OTHER_BYTES)), "%v: the substitute was disturbed", c)
		digest := kn.content_id_of(transmute([]u8)string(BLOB))
		buf: [65]u8
		_, under_digest, looked := named_meta(i32(objfd), object_name(&buf, digest))
		testing.expectf(t, looked, "%v: the digest lookup failed", c)
		// A substitute found under the digest after the rename stays there.
		testing.expectf(t, under_digest == (c.collide || c.at == .Installed), "%v: digest name %v", c, under_digest)
		posix.unlinkat(objfd, name, {})
		posix.unlinkat(objfd, "moved", {})
		posix.close(objfd)
	}
}

// The publisher does not report its stage name, so the directory is listed.
@(private = "file")
image_stage_name :: proc(dir: i32, out: ^[128]u8, fault := Listing_Fault.None) -> (found, ok: bool) {
	out^ = {}
	if dir < 0 {return false, false}
	fd := posix.openat(posix.FD(dir), ".", {.DIRECTORY, .CLOEXEC})
	if fd < 0 {return false, false}
	listing := posix.fdopendir(fd)
	if listing == nil {
		posix.close(fd)
		return false, false
	}
	valid := true
	for {
		sys_errno()^ = 0
		e := posix.readdir(listing)
		if e == nil {
			valid = sys_errno()^ == 0 && fault != .Late_Error
			break
		}
		name := string(cstring(&e.d_name[0]))
		if strings.has_prefix(name, STAGE_PREFIX) {
			if found || len(name) >= len(out) {
				valid = false
				break
			}
			copy(out[:], name)
			found = true
		}
	}
	closed := posix.closedir(listing) == .OK
	return found, valid && closed
}

// Moves the image stage aside and puts another file under its name.
@(private = "file")
Image_Swap :: struct {
	t:      ^testing.T, // lifetime: the running test
	refuse: bool, // the step fails, so the cleanup meets the substitute
	hits:   int,
	name:   [128]u8, // the stage name, NUL terminated
	inode:  u64,
}

@(private = "file")
image_swap_step :: proc(data: rawptr, step: Object_Step, dir: i32) -> bool {
	w := cast(^Image_Swap)data
	if step != .Image_Staged {return true}
	w.hits += 1
	stage_found, listed := image_stage_name(dir, &w.name)
	if !testing.expect(w.t, listed && stage_found, "image stage observation failed or stage missing") {return false}
	name := cstring(&w.name[0])
	testing.expect(w.t, posix.renameat(posix.FD(dir), name, posix.FD(dir), "moved") == .OK)
	testing.expect(w.t, put_object(dir, name, OTHER_BYTES))
	m, found, ok := named_meta(dir, name)
	testing.expect(w.t, ok && found)
	w.inode = m.inode
	return !w.refuse
}

@(private = "file")
substituted_image_stages_are_left_alone :: proc(t: ^testing.T) {
	for refuse in ([]bool{false, true}) {
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Image_Swap{t = t, refuse = refuse}
		s, why := open(r.dir)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		s.probe = {&w, image_swap_step}
		result := apply(s, 1, reuse_grant(), kn.Create{id = 2, library = "lib", notebook = "book", category = .Knowledge, markdown = "# two"})
		testing.expect_value(t, result, kn.Result{reason = .IO if refuse else .Unsafe_Path})
		testing.expect(t, w.hits == 1 && !s.needs_reload)
		state, lwhy := snapshot(s)
		testing.expect_value(t, lwhy, kn.Reason.None)
		testing.expect_value(t, state.version, 1)
		kn.state_release(&state)
		close(s)
		name := cstring(&w.name[0])
		m, found, ok := named_meta(r.dir, name)
		testing.expectf(t, ok && found && m.inode == w.inode && m.size == u64(len(OTHER_BYTES)), "refuse %v: the substitute was disturbed", refuse)
		posix.unlinkat(posix.FD(r.dir), name, {})
		posix.unlinkat(posix.FD(r.dir), "moved", {})
	}
}

// What happens to the private stage just before its last check.
@(private = "file")
Relink :: struct {
	t:      ^testing.T, // lifetime: the running test
	store:  ^Store, // lifetime: the handle that carries this probe
	link:   bool, // move the stage aside and link it back under its name
	refuse: bool, // the step fails
	hits:   int,
	name:   [128]u8, // the stage name, NUL terminated
	staged: Meta, // the stage before anything was done to it
}

@(private = "file")
relink_step :: proc(data: rawptr, step: Object_Step, objfd: i32) -> bool {
	w := cast(^Relink)data
	if step != .Before_Install {return true}
	w.hits += 1
	name_buf: [128]u8
	name := num_name(&name_buf, OBJECT_STAGE, u64(posix.getpid()), w.store.stage_seq)
	copy(w.name[:len(w.name) - 1], string(name))
	m, found, ok := named_meta(objfd, name)
	testing.expect(w.t, ok && found && m.links == 1, "no private stage")
	w.staged = m
	if w.link {
		testing.expect(w.t, posix.renameat(posix.FD(objfd), name, posix.FD(objfd), "moved") == .OK)
		testing.expect(w.t, posix.linkat(posix.FD(objfd), "moved", posix.FD(objfd), name, {}) == .OK)
	}
	return !w.refuse
}

// A second link to the stage keeps its inode but is no longer private, so
// neither the install nor the cleanup may touch a name.
@(private = "file")
linked_stages_are_left_alone :: proc(t: ^testing.T) {
	Case :: struct {
		link:    bool,
		refuse:  bool,
		reason:  kn.Reason,
		entries: int,
	}
	for c in ([]Case{
		{true, false, .Unsafe_Path, 2},
		{true, true, .IO, 2},
		{false, true, .IO, 0}, // an untouched private stage is removed
	}) {
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Relink{t = t, link = c.link, refuse = c.refuse}
		s, why := open(r.dir)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		w.store = s
		s.probe = {&w, relink_step}
		result := attach(s, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
		close(s)
		testing.expect_value(t, w.hits, 1)
		testing.expect_value(t, result, kn.Result{reason = c.reason})
		expect_entries(t, &r, c.entries)

		reopened, rwhy := open(r.dir)
		if !testing.expect_value(t, rwhy, kn.Reason.None) {return}
		state, lwhy := snapshot(reopened)
		testing.expect_value(t, lwhy, kn.Reason.None)
		testing.expectf(t, state.version == 1 && len(state.bindings) == 0, "%v: the image changed", c)
		kn.state_release(&state)
		close(reopened)

		objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if !testing.expect(t, objfd >= 0) {return}
		name := cstring(&w.name[0])
		if c.link {
			for held in ([]cstring{name, "moved"}) {
				m, found, ok := named_meta(i32(objfd), held)
				testing.expectf(t, ok && found && m.device == w.staged.device && m.inode == w.staged.inode && m.links == 2, "%v: %s was disturbed", c, held)
			}
		}
		under_digest, looked := digest_named(i32(objfd))
		testing.expectf(t, looked && !under_digest, "%v: digest name", c)
		posix.unlinkat(objfd, name, {})
		posix.unlinkat(objfd, "moved", {})
		posix.close(objfd)
	}
}

@(private = "file")
Row_Budget :: struct {
	backing:   mem.Allocator,
	remaining: int,
}

@(private = "file")
row_budget_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	budget := cast(^Row_Budget)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if budget.remaining == 0 {return nil, .Out_Of_Memory}
		budget.remaining -= 1
	}
	return budget.backing.procedure(budget.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private = "file")
empty_note :: proc(n: kn.Note) -> bool {
	return n.id == 0 && !n.has_topic && n.topic == "" && n.library == "" && n.notebook == "" && n.title == "" && n.markdown == "" && n.tags == nil
}

// Fails every allocation of populated note and tombstone rows, and of a whole
// checksummed image, in turn.
@(test)
failed_row_allocations_return_empty :: proc(t: ^testing.T) {
	s := kn.state_init(context.allocator)
	defer kn.state_release(&s)
	scopes := [1]kn.Scope{{library = "lib", notebook = "book", topic = "topic"}}
	writer := kn.Grant{actor = .User, ops = {.List, .Read, .Read_Content, .Create, .Delete}, scopes = scopes[:]}
	tags := [2]kn.Tag{{class = .Custom, custom = "area", value = "one"}, {class = .Custom, custom = "kind", value = "two"}}
	made := kn.apply(&s, 0, writer, kn.Create{id = 1, library = "lib", notebook = "book", topic = "topic", category = .Knowledge, tags = tags[:], markdown = "# title"})
	testing.expect_value(t, made.reason, kn.Reason.None)
	doomed := kn.apply(&s, 1, writer, kn.Create{id = 2, library = "lib", notebook = "book", topic = "topic", category = .Knowledge, markdown = "# gone"})
	testing.expect_value(t, doomed.reason, kn.Reason.None)
	removed := kn.apply(&s, 2, writer, kn.Delete{id = 2, expected_revision = 1})
	testing.expect_value(t, removed.reason, kn.Reason.None)
	image, encode_why := encode(&s, context.allocator)
	if !testing.expect_value(t, encode_why, kn.Reason.None) {return}
	defer delete(image)

	note_at := kn.HEADER_BYTES + (2 + len("lib")) + (4 + 2 + len("book"))
	note_end := len(image) - kn.CHECKSUM_BYTES
	note_failures, tomb_failures, tomb_at := 0, 0, 0
	for allowed in 0 ..< 64 {
		budget := Row_Budget{context.allocator, allowed}
		r := Reader{data = image[:note_end], at = note_at}
		n, why := decode_note(&r, &s, mem.Allocator{row_budget_proc, &budget})
		if why == .None {
			testing.expect(t, n.topic == "topic" && n.markdown == "# title" && len(n.tags) == 2 && n.library == "lib")
			tomb_at = r.at
			kn.note_release(&n, context.allocator)
			break
		}
		note_failures += 1
		testing.expect_value(t, why, kn.Reason.Out_Of_Memory)
		testing.expect(t, empty_note(n), "a failed note must be empty")
		kn.note_release(&n, context.allocator)
	}
	// Topic, body, tag list, four tag texts, library, notebook and title.
	testing.expect_value(t, note_failures, 10)
	if !testing.expect(t, tomb_at > note_at) {return}
	for allowed in 0 ..< 64 {
		budget := Row_Budget{context.allocator, allowed}
		r := Reader{data = image[:note_end], at = tomb_at}
		tomb, why := decode_tombstone(&r, &s, mem.Allocator{row_budget_proc, &budget})
		if why == .None {
			testing.expect(t, tomb.topic == "topic" && tomb.library == "lib" && tomb.notebook == "book")
			kn.tombstone_release(&tomb, context.allocator)
			break
		}
		tomb_failures += 1
		testing.expect_value(t, why, kn.Reason.Out_Of_Memory)
		testing.expect(t, tomb == kn.Tombstone{}, "a failed tombstone must be empty")
		kn.tombstone_release(&tomb, context.allocator)
	}
	testing.expect_value(t, tomb_failures, 3)

	// A sweep that never gets through proves nothing about late failures.
	failures, decoded := decode_sweep(t, image, rising = true)
	testing.expectf(t, sweep_is_complete(failures, decoded), "%d allocation failures, decoded %v", failures, decoded)
	starved_failures, starved_decoded := decode_sweep(t, image, rising = false)
	testing.expect(t, starved_failures == DECODE_CAP && !starved_decoded && !sweep_is_complete(starved_failures, starved_decoded))
}

@(private = "file")
DECODE_CAP :: 256

// Both rows allocate, so the late failures are inside them, and the sweep ends
// with the whole image read back.
@(private = "file")
sweep_is_complete :: proc(failures: int, decoded: bool) -> bool {
	return decoded && failures > 13
}

// Decode with a budget that rises by one, or stays empty, until it succeeds.
@(private = "file")
decode_sweep :: proc(t: ^testing.T, image: []u8, rising: bool) -> (failures: int, decoded: bool) {
	for allowed in 0 ..< DECODE_CAP {
		budget := Row_Budget{context.allocator, allowed if rising else 0}
		state, why := decode(image, mem.Allocator{row_budget_proc, &budget})
		if why == .None {
			testing.expect(t, len(state.notes) == 1 && len(state.tombs) == 1, "the note and the tombstone")
			again, again_why := encode(&state, context.allocator)
			decoded = again_why == .None && string(again) == string(image)
			testing.expect(t, decoded, "round trip")
			delete(again)
			kn.state_release(&state)
			return
		}
		failures += 1
		testing.expect_value(t, why, kn.Reason.Out_Of_Memory)
		testing.expect(t, state.version == 0 && len(state.notes) == 0 && len(state.tombs) == 0 && len(state.libraries) == 0, "a failed state must be zero")
		kn.state_release(&state)
	}
	return
}

// Changes the bytes of the stage in place, keeping its inode.
@(private = "file")
Rewrite :: struct {
	store:    ^Store, // lifetime: the handle that carries this probe
	at:       Object_Step,
	truncate: bool, // else one byte is overwritten
	hits:     int,
	done:     bool,
}

@(private = "file")
rewrite_step :: proc(data: rawptr, step: Object_Step, dirfd: i32) -> bool {
	w := cast(^Rewrite)data
	if step != w.at {return true}
	w.hits += 1
	buf: [128]u8
	if step == .Image_Staged {
		stage_found, listed := image_stage_name(dirfd, &buf)
		if !listed {return false}
		if !stage_found {return true}
	} else {
		num_name(&buf, OBJECT_STAGE, u64(posix.getpid()), w.store.stage_seq)
	}
	name := cstring(&buf[0])
	m, found, ok := named_meta(dirfd, name)
	if !ok || !found || m.size == 0 {return true}
	fd := posix.openat(posix.FD(dirfd), name, {.WRONLY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return true}
	if w.truncate {
		w.done = posix.ftruncate(fd, posix.off_t(m.size - 1)) == .OK
	} else {
		other := [1]u8{'!'} // neither the image nor BLOB starts with it
		w.done = posix.write(fd, raw_data(other[:]), 1) == 1
	}
	if posix.close(fd) != .OK {w.done = false}
	return true // the step succeeds: only the byte check can refuse
}

@(private = "file")
expect_version :: proc(t: ^testing.T, r: ^Reuse, version: u64, bindings: int, loc := #caller_location) {
	s, why := open(r.dir)
	if !testing.expect_value(t, why, kn.Reason.None, loc = loc) {return}
	defer close(s)
	state, lwhy := snapshot(s)
	if !testing.expect_value(t, lwhy, kn.Reason.None, loc = loc) {return}
	defer kn.state_release(&state)
	testing.expect_value(t, state.version, version, loc = loc)
	testing.expect_value(t, len(state.bindings), bindings, loc = loc)
}

@(private = "file")
changed_stage_bytes_are_never_installed :: proc(t: ^testing.T) {
	Case :: struct {
		at:       Object_Step,
		truncate: bool,
	}
	for c in ([]Case{{.Image_Staged, true}, {.Image_Staged, false}, {.Before_Install, true}, {.Before_Install, false}}) {
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Rewrite{at = c.at, truncate = c.truncate}
		s, why := open(r.dir)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		w.store = s
		s.probe = {&w, rewrite_step}
		second := kn.Create{id = 2, library = "lib", notebook = "book", category = .Knowledge, markdown = "# two"}
		result: kn.Result
		if c.at == .Image_Staged {
			result = apply(s, 1, reuse_grant(), second)
		} else {
			result = attach(s, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
		}
		testing.expectf(t, w.hits == 1 && w.done, "%v: the stage was not changed", c)
		testing.expectf(t, result == kn.Result{reason = .Unsafe_Path}, "%v: %v", c, result)
		testing.expectf(t, !s.needs_reload, "%v: nothing was renamed", c)
		close(s)
		expect_version(t, &r, 1, 0)
		left: [128]u8
		found, listed := image_stage_name(r.dir, &left)
		if !testing.expectf(t, listed && !found, "%v: stage listing failed or an image stage stayed", c) {return}
		bad_found, bad_ok := image_stage_name(-1, &left)
		late_found, late_ok := image_stage_name(r.dir, &left, .Late_Error)
		testing.expect(t, !bad_found && !bad_ok && !late_found && !late_ok,
			"an unsuccessful stage listing must never prove absence")
		if c.at == .Before_Install {expect_entries(t, &r, 0)}

		// The same operation works once nothing interferes.
		retry, rwhy := open(r.dir)
		if !testing.expect_value(t, rwhy, kn.Reason.None) {return}
		if c.at == .Image_Staged {
			result = apply(retry, 1, reuse_grant(), second)
		} else {
			result = attach(retry, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
		}
		close(retry)
		testing.expectf(t, result.reason == .None && result.changed, "%v: retry %v", c, result)
		expect_version(t, &r, 2, 1 if c.at == .Before_Install else 0)
	}
}

// Replaces objects/ or the file under the digest when the directory is about to
// be synced.
@(private = "file")
Displace :: struct {
	root:      i32, // lifetime: the test's directory descriptor
	directory: bool, // else the digest
	hits:      int,
	inode:     u64, // of the substitute
}

@(private = "file")
displace_step :: proc(data: rawptr, step: Object_Step, objfd: i32) -> bool {
	w := cast(^Displace)data
	if step != .Sync_Objects {return true}
	w.hits += 1
	if w.directory {
		if posix.renameat(posix.FD(w.root), OBJECTS_NAME, posix.FD(w.root), "objects.moved") != .OK {return true}
		if posix.mkdirat(posix.FD(w.root), OBJECTS_NAME, transmute(posix.mode_t)u16(0o700)) != .OK {return true}
		m, _, _ := named_meta(w.root, OBJECTS_NAME)
		w.inode = m.inode
	} else {
		buf: [65]u8
		name := object_name(&buf, kn.content_id_of(transmute([]u8)string(BLOB)))
		if posix.renameat(posix.FD(objfd), name, posix.FD(objfd), "moved") != .OK {return true}
		if !put_object(objfd, name, BLOB) {return true}
		m, _, _ := named_meta(objfd, name)
		w.inode = m.inode
	}
	return true // the sync succeeds: only the recheck can refuse
}

@(private = "file")
moved_objects_are_never_bound :: proc(t: ^testing.T) {
	Case :: struct {
		directory, reused: bool,
	}
	for c in ([]Case{{true, false}, {true, true}, {false, false}, {false, true}}) {
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		if c.reused {
			// An interrupted install leaves the renamed object.
			s, why := open(r.dir)
			if !testing.expect_value(t, why, kn.Reason.None) {return}
			s.cut = 5
			cut := attach(s, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
			close(s)
			testing.expect_value(t, cut.reason, kn.Reason.IO)
			expect_entries(t, &r, 1)
		}
		w := Displace{root = r.dir, directory = c.directory}
		s, why := open(r.dir)
		if !testing.expect_value(t, why, kn.Reason.None) {return}
		s.probe = {&w, displace_step}
		result := attach(s, 1, reuse_grant(), 1, 1, "text/plain", transmute([]u8)string(BLOB))
		close(s)
		testing.expectf(t, w.hits == 1 && w.inode != 0, "%v: nothing was displaced", c)
		testing.expectf(t, result == kn.Result{reason = .Unsafe_Path}, "%v: %v", c, result)
		expect_version(t, &r, 1, 0)

		if c.directory {
			m, found, ok := named_meta(r.dir, OBJECTS_NAME)
			testing.expectf(t, ok && found && m.inode == w.inode, "%v: the substitute was disturbed", c)
			testing.expect(t, posix.unlinkat(posix.FD(r.dir), OBJECTS_NAME, {.REMOVEDIR}) == .OK)
			testing.expect(t, posix.renameat(posix.FD(r.dir), "objects.moved", posix.FD(r.dir), OBJECTS_NAME) == .OK)
		} else {
			objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, objfd >= 0) {return}
			buf: [65]u8
			m, found, ok := named_meta(i32(objfd), object_name(&buf, kn.content_id_of(transmute([]u8)string(BLOB))))
			testing.expectf(t, ok && found && m.inode == w.inode, "%v: the substitute was disturbed", c)
			testing.expect(t, posix.unlinkat(objfd, "moved", {}) == .OK)
			posix.close(objfd)
		}
		nothing: Watch
		expect_recovery(t, &r, &nothing)
	}
}
