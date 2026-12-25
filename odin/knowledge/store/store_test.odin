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
	append(&s.notebooks, kn.Notebook{})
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
Watch :: struct {
	store: ^Store, // lifetime: the handle that carries this probe
	root:  i32, // lifetime: the test's directory descriptor
	fail:  bool,
	plant: string, // bytes a rival installs before the exclusive rename, if any
	syncs: int,
	// State seen by the last directory sync.
	objects_identity: bool,
	before_image:     bool,
}

@(private = "file")
watch_step :: proc(data: rawptr, step: Object_Step, objfd: i32) -> bool {
	w := cast(^Watch)data
	switch step {
	case .Before_Install:
		if w.plant == "" {return true}
		digest := kn.content_id_of(transmute([]u8)string(BLOB))
		buf: [65]u8
		fd := posix.openat(posix.FD(objfd), object_name(&buf, digest), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {return true}
		posix.fchmod(fd, transmute(posix.mode_t)u16(0o600))
		posix.write(fd, raw_data(w.plant), uint(len(w.plant)))
		posix.close(fd)
	case .Sync_Objects:
		w.syncs += 1
		named, found, ok := named_meta(w.root, OBJECTS_NAME)
		opened, mok := fd_meta(objfd)
		w.objects_identity = ok && found && mok && named.device == opened.device && named.inode == opened.inode
		w.before_image = !w.store.needs_reload
		return !w.fail
	}
	return true
}

// A private directory holding one note.
@(private = "file")
Reuse :: struct {
	path: cstring,
	dir:  i32,
}

@(private = "file")
reuse_open :: proc(t: ^testing.T, r: ^Reuse) -> bool {
	cwd: [posix.PATH_MAX + 1]u8
	if !testing.expect(t, posix.realpath(".", raw_data(cwd[:])) != nil) {return false}
	template := strings.concatenate({string(cstring(&cwd[0])), "/knowledge-reuse-XXXXXX"}, context.temp_allocator)
	buf := make([]u8, len(template) + 1, context.temp_allocator)
	copy(buf, template)
	if !testing.expect(t, posix.mkdtemp(raw_data(buf)) != nil) {return false}
	r.path = cstring(raw_data(buf))
	r.dir = i32(posix.open(r.path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if !testing.expect(t, r.dir >= 0) {return false}
	s, why := open(r.dir)
	if !testing.expect_value(t, why, kn.Reason.None) {return false}
	defer close(s)
	made := apply(s, 0, reuse_grant(), kn.Create{id = 1, library = "lib", notebook = "book", category = .Knowledge, markdown = "# note"})
	return testing.expect_value(t, made.reason, kn.Reason.None)
}

@(private = "file")
reuse_close :: proc(r: ^Reuse) {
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
	posix.rmdir(r.path)
}

@(private = "file")
object_entries :: proc(r: ^Reuse) -> (count: int) {
	objfd := posix.openat(posix.FD(r.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if objfd < 0 {return 0}
	listing := posix.fdopendir(objfd)
	if listing == nil {
		posix.close(objfd)
		return -1
	}
	defer posix.closedir(listing) // closes objfd
	for {
		e := posix.readdir(listing)
		if e == nil {break}
		name := string(cstring(&e.d_name[0]))
		if name != "." && name != ".." {count += 1}
	}
	return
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
	testing.expect_value(t, result, kn.Result{reason = .IO})
	testing.expect(t, version == 1 && revision == 1 && bindings == 0, "no binding may be published")
}

@(private = "file")
expect_recovery :: proc(t: ^testing.T, r: ^Reuse, w: ^Watch) {
	w.fail, w.plant = false, ""
	result, version, revision, bindings := watched_attach(t, r, w, 1, 1)
	testing.expect(t, result.reason == .None && result.changed, "attach after the sync works")
	testing.expect(t, version == 2 && revision == 2 && bindings == 1, "one binding")
	testing.expect_value(t, object_entries(r), 1)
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
		testing.expect_value(t, object_entries(&r), 1)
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
		testing.expect_value(t, object_entries(&r), 1) // the stage is gone
		expect_recovery(t, &r, &w)
	}
	// A different object under the digest is a conflict and is never synced.
	{
		r: Reuse
		if !reuse_open(t, &r) {return}
		defer reuse_close(&r)
		w := Watch{plant = "xxxxxx object bytes"}
		result, version, _, bindings := watched_attach(t, &r, &w, 1, 1)
		testing.expect_value(t, result, kn.Result{reason = .Object_Conflict})
		testing.expect(t, w.syncs == 0 && version == 1 && bindings == 0, "conflict publishes nothing")
		w.plant = ""
		result, _, _, _ = watched_attach(t, &r, &w, 1, 1)
		testing.expect_value(t, result, kn.Result{reason = .Object_Conflict})
		testing.expect_value(t, w.syncs, 0)
	}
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

	failures := 0
	for allowed in 0 ..< 256 {
		budget := Row_Budget{context.allocator, allowed}
		state, why := decode(image, mem.Allocator{row_budget_proc, &budget})
		if why == .None {
			again, again_why := encode(&state, context.allocator)
			testing.expect(t, again_why == .None && string(again) == string(image), "round trip")
			delete(again)
			kn.state_release(&state)
			break
		}
		failures += 1
		testing.expect_value(t, why, kn.Reason.Out_Of_Memory)
		testing.expect(t, state.version == 0 && len(state.notes) == 0 && len(state.tombs) == 0 && len(state.libraries) == 0, "a failed state must be zero")
		kn.state_release(&state)
	}
	// Both rows allocate, so the late failures are inside them.
	testing.expectf(t, failures > 13, "only %d allocation failures", failures)
}
