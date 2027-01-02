#+test
#+build darwin
package gmail

// What real mail carries that the short synthetic ids of the other tests do
// not, the fixed words of a refusal, the mailbox binding and the save file.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import transport "../transport"

@(private = "file")
run_length :: proc(n: int) -> string {
	return strings.repeat("a", n, context.temp_allocator)
}

@(private = "file")
cstr :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(test)
attachment_ids_have_their_own_limit :: proc(t: ^testing.T) {
	get := proc(id: string) -> Status {
		_, st := parse({"attachment", "get", "--account", "acct1", "--message", "m1", "--id", id})
		return st
	}
	testing.expect_value(t, get(run_length(2048)), Status.Ok)
	testing.expect_value(t, get(run_length(2049)), Status.Invalid)
	testing.expect_value(t, get(""), Status.Invalid)
	// A message id keeps its own limit of 128.
	_, st := parse({"message", "get", "--account", "acct1", "--id", run_length(129)})
	testing.expect_value(t, st, Status.Invalid)
	_, st = parse({"attachment", "get", "--account", "acct1", "--message", run_length(129), "--id", "a1"})
	testing.expect_value(t, st, Status.Invalid)
	// The target and the part reader use the same limit.
	_, tst := attachment_target("m1", run_length(2048), context.temp_allocator)
	testing.expect_value(t, tst, Status.Ok)
	_, tst = attachment_target("m1", run_length(2049), context.temp_allocator)
	testing.expect_value(t, tst, Status.Invalid)
	body := strings.concatenate(
		{`{"id":"m1","threadId":"t1","payload":{"partId":"","parts":[{"partId":"1","filename":"f","body":{"attachmentId":"`, run_length(700), `","size":1}}]}}`},
		context.temp_allocator,
	)
	_, parts, dst := project_detail(transmute([]u8)body, "m1", context.temp_allocator)
	testing.expect_value(t, dst, Status.Ok)
	testing.expect(t, len(parts) == 1 && len(parts[0].key) == 700)
}

@(test)
root_file_is_an_attachment :: proc(t: ^testing.T) {
	cases := [?]struct {
		body: string,
		key:  string,
	} {
		{`{"id":"m1","threadId":"t1","payload":{"partId":"","filename":"a.txt","mimeType":"text/plain","body":{"attachmentId":"x","size":3}}}`, "x"},
		{`{"id":"m1","threadId":"t1","payload":{"filename":"a.txt","mimeType":"text/plain","body":{"size":3}}}`, "p."},
	}
	for c in cases {
		_, parts, st := project_detail(transmute([]u8)c.body, "m1", context.temp_allocator)
		testing.expect_value(t, st, Status.Ok)
		if !testing.expect_value(t, len(parts), 1) {continue}
		testing.expect_value(t, parts[0].part, "")
		testing.expect_value(t, parts[0].key, c.key)
		testing.expect_value(t, parts[0].filename, "a.txt")
	}
	// Below the root the rule is unchanged.
	child := `{"id":"m1","threadId":"t1","payload":{"partId":"","parts":[{"partId":"","filename":"a.txt"}]}}`
	_, _, st := project_detail(transmute([]u8)child, "m1", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
	odd_root := `{"id":"m1","threadId":"t1","payload":{"partId":"x","filename":"a.txt"}}`
	_, _, st = project_detail(transmute([]u8)odd_root, "m1", context.temp_allocator)
	testing.expect_value(t, st, Status.Bad_Response)
}

@(test)
odd_names_do_not_block :: proc(t: ^testing.T) {
	part_of := proc(t: ^testing.T, fields: string) -> Part {
		body := strings.concatenate({`{"id":"m1","threadId":"t1","payload":{"partId":"","parts":[{"partId":"1",`, fields, `}]}}`}, context.temp_allocator)
		_, parts, st := project_detail(transmute([]u8)body, "m1", context.temp_allocator)
		testing.expect_value(t, st, Status.Ok)
		if len(parts) != 1 {
			testing.expectf(t, false, "%s gave %d parts", fields, len(parts))
			return {}
		}
		return parts[0]
	}
	// 254 bytes and one two byte letter: the letter does not fit in 255.
	long := strings.concatenate({`"filename":"`, run_length(254), "é", `"`}, context.temp_allocator)
	testing.expect_value(t, part_of(t, long).filename, run_length(254))
	testing.expect_value(t, part_of(t, `"filename":"a\u0000b"`).filename, "a")
	odd := part_of(t, `"filename":"f","mimeType":"text/ plain","body":{"attachmentId":"x","size":1}`)
	testing.expect_value(t, odd.mime, "")
	status, download := plan_part(odd)
	testing.expect_value(t, status, Part_Status.Metadata_Only)
	testing.expect(t, !download)
}

@(test)
reasons_come_from_fixed_words :: proc(t: ^testing.T) {
	cases := [?]struct {
		status: int,
		body:   string,
		want:   Reason,
	} {
		{403, `{"error":{"errors":[{"reason":"rateLimitExceeded"}]}}`, .Rate},
		{403, `{"error":{"errors":[{"reason":"userRateLimitExceeded"}]}}`, .Rate},
		{403, `{"error":{"errors":[{"reason":"dailyLimitExceeded"}]}}`, .Rate},
		{403, `{"error":{"errors":[{"reason":"quotaExceeded"}]}}`, .Rate},
		{403, `{"error":{"errors":[{"reason":"accessNotConfigured"}]}}`, .Api_Disabled},
		{403, `{"error":{"details":[{"reason":"SERVICE_DISABLED"}]}}`, .Api_Disabled},
		{403, `{"error":{"errors":[{"reason":"insufficientPermissions"}]}}`, .Scope},
		{403, `{"error":{"details":[{"reason":"ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]}}`, .Scope},
		{429, "", .Rate},
		{403, `{"error":{"errors":[{"reason":"forbidden"}]}}`, .None},
		{403, "", .None},
		// Prose that quotes another word does not count.
		{403, `{"error":{"message":"quotaExceeded","errors":[{"reason":"insufficientPermissions"}]}}`, .Scope},
		{403, `{"error":{"message":"insufficientPermissions","errors":[{"reason":"rateLimitExceeded"}]}}`, .Rate},
		{403, `{"error":{"errors":[{"reason":"forbidden","message":"SERVICE_DISABLED"}]}}`, .None},
		{403, `{"reason":"rateLimitExceeded","error":{"status":"quotaExceeded"}}`, .None},
		{403, `{"error":{"errors":[{"reason":"rateLimitExceededNot"}]}}`, .None},
		// An escaped value is the word it spells.
		{403, `{"error":{"errors":[{"reason":"rateLimit\u0045xceeded"}]}}`, .Rate},
		// Both lists are read; a limit comes first.
		{403, `{"error":{"errors":[{"reason":"insufficientPermissions"}],"details":[7,{"reason":"quotaExceeded"}]}}`, .Rate},
		// Unsound or unexpected shapes name nothing.
		{403, `{"error":{"errors":[{"reason":"rateLimitExceeded"}]}`, .None},
		{403, `rateLimitExceeded`, .None},
		{403, `{"error":"rateLimitExceeded"}`, .None},
		{403, `{"error":{"errors":{"reason":"rateLimitExceeded"}}}`, .None},
	}
	for c in cases {
		testing.expectf(t, reason_of_body(c.status, transmute([]u8)c.body) == c.want, "%d %s", c.status, c.body)
	}
}

@(test)
mailbox_binds_once :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	s, st := store_open(fmt.tprintf("%s/gmail.db", root), true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_bind_mailbox(&s, "work", "a@example.test"), Status.Ok)
	// A refused copy of the stored address is a storage failure, not another
	// mailbox: Denied is what a run reports as one. The binding stays.
	refused := Flaky{backing = context.temp_allocator, only = len("a@example.test")}
	lost: Status
	{
		context.temp_allocator = flaky_allocator(&refused)
		lost = store_bind_lower(&s, "work", "a@example.test")
	}
	testing.expect_value(t, lost, Status.Storage)
	testing.expect_value(t, refused.refused, len("a@example.test"))
	testing.expect_value(t, store_bind_mailbox(&s, "work", "A@Example.TEST"), Status.Ok)
	testing.expect_value(t, store_bind_mailbox(&s, "work", "b@example.test"), Status.Denied)
	// Another account name binds its own mailbox.
	testing.expect_value(t, store_bind_mailbox(&s, "home", "b@example.test"), Status.Ok)
	row, ok := prepare(&s, "SELECT address FROM mailboxes WHERE account='work'")
	if !testing.expect(t, ok) {return}
	defer sqlite3_finalize(row.h)
	testing.expect_value(t, sqlite3_step(row.h), i32(SQLITE_ROW))
	testing.expect_value(t, col_text(row, 0, context.temp_allocator), "a@example.test")
}

@(test)
save_never_replaces :: proc(t: ^testing.T) {
	root := make_root(t)
	path := fmt.tprintf("%s/out.bin", root)
	link := fmt.tprintf("%s/link.bin", root)
	defer {
		posix.unlink(cstr(path))
		posix.unlink(cstr(link))
		posix.rmdir(cstr(root))
	}
	data := []u8{0, 1, 2, 255}
	testing.expect(t, save_absent(path))
	st, reason := save_new(path, data)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, reason, Reason.None)
	written, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, string(written), string(data))
	info: posix.stat_t
	testing.expect_value(t, posix.lstat(cstr(path), &info), posix.result.OK)
	testing.expect_value(t, u32(transmute(posix._mode_t)info.st_mode) & 0o7777, u32(0o600))
	// An existing file is refused and unchanged.
	testing.expect(t, !save_absent(path))
	st, reason = save_new(path, []u8{9})
	testing.expect_value(t, st, Status.Invalid)
	testing.expect_value(t, reason, Reason.File_Exists)
	written, err = os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(written), string(data))
	// So is a link, and its target.
	testing.expect_value(t, posix.symlink(cstr(path), cstr(link)), posix.result.OK)
	testing.expect(t, !save_absent(link))
	st, reason = save_new(link, []u8{9})
	testing.expect_value(t, st, Status.Invalid)
	written, err = os.read_entire_file(path, context.temp_allocator)
	testing.expect_value(t, string(written), string(data))
	// A missing folder leaves nothing.
	missing := fmt.tprintf("%s/absent/out.bin", root)
	st, reason = save_new(missing, data)
	testing.expect_value(t, st, Status.Storage)
	testing.expect_value(t, reason, Reason.File_Failed)
	testing.expect(t, save_absent(missing))
}

@(private = "file")
Fault :: struct {
	fail:    transport.Save_Step,
	install: transport.Save_Step, // another writer takes the name before this step
	path:    string,
	ran:     bool,
}

@(private = "file")
fault_at :: proc(data: rawptr, step: transport.Save_Step) -> bool {
	f := (^Fault)(data)
	if step == f.install {
		f.ran = true
		other := "theirs"
		_ = os.write_entire_file(f.path, transmute([]u8)other)
	}
	return step != f.fail
}

// Cleanup removes only what the save created. A competing file keeps its bytes,
// whether the save then fails in a write, a close or at publication, and a
// folder that cannot be synced leaves the published file.
@(test)
a_failed_save_never_removes_the_file_of_another_writer :: proc(t: ^testing.T) {
	check_creation_failures(t)
	data := []u8{0, 1, 2, 255}
	cases := [?]struct {
		fail, install: transport.Save_Step,
		st:            Status,
		reason:        Reason,
	} {
		{.Write, .Write, .Storage, .File_Failed},
		{.Close, .Close, .Storage, .File_Failed},
		// No injected failure: the exclusive rename itself refuses.
		{.Sync_Dir, .Publish, .Invalid, .File_Exists},
	}
	for c in cases {
		root := make_root(t)
		path := fmt.tprintf("%s/out.bin", root)
		defer {
			posix.unlink(cstr(path))
			// Fails when a part file was left behind.
			testing.expect_value(t, posix.rmdir(cstr(root)), posix.result.OK)
		}
		fault := Fault{fail = c.fail, install = c.install, path = path}
		st, reason := save_new(path, data, {fault_at, &fault})
		testing.expect(t, fault.ran)
		testing.expect_value(t, st, c.st)
		testing.expect_value(t, reason, c.reason)
		written, err := os.read_entire_file(path, context.temp_allocator)
		testing.expect(t, err == nil)
		testing.expect_value(t, string(written), "theirs")
	}

	// Without another writer a failed write leaves no file at all, and a failed
	// folder sync after publication leaves the whole file.
	root := make_root(t)
	path := fmt.tprintf("%s/out.bin", root)
	long := fmt.tprintf("%s/%s", root, run_length(255))
	defer {
		posix.unlink(cstr(path))
		posix.unlink(cstr(long))
		testing.expect_value(t, posix.rmdir(cstr(root)), posix.result.OK)
	}
	// Install names a step that the failed write never reaches.
	fault := Fault{fail = .Write, install = .Publish, path = path}
	st, reason := save_new(path, data, {fault_at, &fault})
	testing.expect_value(t, st, Status.Storage)
	testing.expect_value(t, reason, Reason.File_Failed)
	testing.expect(t, save_absent(path))
	fault = Fault{fail = .Sync_Dir, install = .Sync_Dir, path = fmt.tprintf("%s/unused", root)}
	defer posix.unlink(cstr(fault.path))
	st, reason = save_new(path, data, {fault_at, &fault})
	testing.expect_value(t, st, Status.Storage)
	testing.expect_value(t, reason, Reason.File_Unsynced)
	written, err := os.read_entire_file(path, context.temp_allocator)
	testing.expect(t, err == nil)
	testing.expect_value(t, string(written), string(data))
	// A name of the longest length still saves, through a shorter sibling name.
	st, _ = save_new(long, data)
	testing.expect_value(t, st, Status.Ok)
}

// A created part file that was never identified is left with its folder. One
// that was identified goes, with its folder, when the mode cannot be set.
@(private = "file")
check_creation_failures :: proc(t: ^testing.T) {
	for step in ([]transport.Save_Step{.Identify, .Chmod}) {
		root := make_root(t)
		path := fmt.tprintf("%s/out.bin", root)
		// Install names a step that the failed creation never reaches.
		fault := Fault{fail = step, install = .Publish, path = path}
		st, reason := save_new(path, []u8{1}, {fault_at, &fault})
		testing.expect_value(t, st, Status.Storage)
		testing.expect_value(t, reason, Reason.File_Failed)
		testing.expect(t, save_absent(path))
		if step == .Identify {
			staging := staging_in(root)
			if !testing.expect(t, staging != "") {continue}
			body := fmt.tprintf("%s/body", staging)
			info: posix.stat_t
			testing.expect_value(t, posix.lstat(cstr(body), &info), posix.result.OK)
			testing.expect_value(t, int(info.st_size), 0)
			testing.expect_value(t, posix.unlink(cstr(body)), posix.result.OK)
			testing.expect_value(t, posix.rmdir(cstr(staging)), posix.result.OK)
		}
		testing.expect_value(t, posix.rmdir(cstr(root)), posix.result.OK)
	}
}

// The staging folder that a save made in root, as a path.
@(private = "file")
staging_in :: proc(root: string) -> string {
	d := posix.opendir(cstr(root))
	if d == nil {return ""}
	defer posix.closedir(d)
	for entry := posix.readdir(d); entry != nil; entry = posix.readdir(d) {
		name := string(cstring(raw_data(entry.d_name[:])))
		if strings.has_suffix(name, ".part") {return fmt.aprintf("%s/%s", root, name, allocator = context.temp_allocator)}
	}
	return ""
}

@(private = "file")
Substitute :: enum u8 {
	Body,        // another file takes the name of the part file
	Folder,      // another folder, with a file, takes the name of the staging folder
	Empty_Folder, // another empty folder does, before the part file exists
}

@(private = "file")
Takeover :: struct {
	fail, at:       transport.Save_Step,
	kind:           Substitute,
	root:           string,
	find:           proc(root: string) -> string, // of the staging folder
	staging, aside: string,
	done:           bool, // every step of the takeover succeeded
	later:          int, // steps of the save that ran after the takeover
	// Folder identities and modes right after an Empty_Folder takeover.
	ours, theirs:   posix.stat_t,
}

// Moves what the save created and puts something else under its former name.
// It stops at the first step that fails, before a path is built from it.
@(private = "file")
take_over :: proc(data: rawptr, step: transport.Save_Step) -> bool {
	f := (^Takeover)(data)
	if f.done {f.later += 1}
	if step != f.at {return step != f.fail}
	f.staging = f.find(f.root)
	if f.staging == "" {return false}
	body, berr := strings.concatenate({f.staging, "/body"}, context.temp_allocator)
	if berr != nil {return false}
	// The part file moves inside its folder, the folder moves inside the root.
	parts := [2]string{f.staging, "/moved"} if f.kind == .Body else [2]string{f.root, "/aside"}
	aside, aerr := strings.concatenate(parts[:], context.temp_allocator)
	if aerr != nil {return false}
	source := body if f.kind == .Body else f.staging
	if posix.rename(cstr(source), cstr(aside)) != 0 {return false}
	f.aside = aside
	if f.kind != .Body && posix.mkdir(cstr(f.staging), {.IRUSR, .IWUSR, .IXUSR}) != .OK {return false}
	if f.kind == .Empty_Folder {
		// A mode of its own shows whether the save changed it.
		if posix.chmod(cstr(f.staging), {.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP}) != .OK {return false}
		if posix.lstat(cstr(f.aside), &f.ours) != .OK || posix.lstat(cstr(f.staging), &f.theirs) != .OK {return false}
	} else {
		other := "theirs"
		if os.write_entire_file(body, transmute([]u8)other) != nil {return false}
	}
	f.done = true
	return step != f.fail
}

// The only source of the paths that are read and removed after a takeover.
// Without a whole takeover there is none.
@(private = "file")
substitute_body :: proc(state: Takeover) -> (body: string, ok: bool) {
	if !state.done {return "", false}
	made, err := strings.concatenate({state.staging, "/body"}, context.temp_allocator)
	return made, err == nil
}

// A takeover that cannot find the folder, and one that the save never reaches,
// lead to no path at all.
@(private = "file")
check_failed_setups :: proc(t: ^testing.T) {
	lost :: proc(root: string) -> string {return ""}
	for reached in ([]bool{true, false}) {
		root := make_root(t)
		// A missing folder fails the save before any step.
		path := fmt.tprintf("%s/out.bin", root) if reached else fmt.tprintf("%s/absent/out.bin", root)
		state := Takeover{fail = .Write, at = .Write, kind = .Body, root = root, find = lost if reached else staging_in}
		st, _ := save_new(path, []u8{1}, {take_over, &state})
		testing.expect_value(t, st, Status.Storage)
		testing.expect(t, !state.done && state.staging == "" && state.aside == "")
		body, ok := substitute_body(state)
		testing.expect(t, !ok && body == "")
		// The save removed what it had made itself.
		testing.expect_value(t, posix.rmdir(cstr(root)), posix.result.OK)
	}
}

// Both folders are still the same, with the same mode, and empty.
@(private = "file")
expect_untouched :: proc(t: ^testing.T, path: string, before: posix.stat_t) {
	after: posix.stat_t
	if !testing.expect_value(t, posix.lstat(cstr(path), &after), posix.result.OK) {return}
	testing.expect(t, after.st_dev == before.st_dev && after.st_ino == before.st_ino)
	testing.expect_value(t, transmute(u16)after.st_mode, transmute(u16)before.st_mode)
}

// A part file or folder that somebody else put in place of ours is never
// published and never removed, whether the save fails or goes on to publish.
@(test)
a_save_neither_publishes_nor_removes_a_substitute :: proc(t: ^testing.T) {
	check_failed_setups(t)
	data := []u8{0, 1, 2, 255}
	cases := [?]struct {
		fail, at: transport.Save_Step,
		kind:     Substitute,
	} {
		{.Open_Folder, .Open_Folder, .Empty_Folder},
		// The open succeeds: the identity check itself has to refuse.
		{.Write, .Open_Folder, .Empty_Folder},
		{.Identify, .Identify, .Body},
		{.Chmod, .Chmod, .Body},
		{.Write, .Write, .Body},
		{.Close, .Close, .Body},
		// No injected failure: the publication itself has to refuse.
		{.Sync_Dir, .Publish, .Body},
		{.Sync_Dir, .Publish, .Folder},
	}
	for c in cases {
		root := make_root(t)
		path := fmt.tprintf("%s/out.bin", root)
		state := Takeover{fail = c.fail, at = c.at, kind = c.kind, root = root, find = staging_in}
		st, reason := save_new(path, data, {take_over, &state})
		testing.expect_value(t, st, Status.Storage)
		testing.expect_value(t, reason, Reason.File_Failed)
		testing.expect(t, save_absent(path))
		// An incomplete takeover leaves its folder as it is.
		body, ok := substitute_body(state)
		if !testing.expectf(t, ok, "%v: the takeover failed", c.at) {continue}

		if c.kind == .Empty_Folder {
			// No body and no later step: the folder was never taken as ours.
			testing.expect_value(t, state.later, 0)
			testing.expect_value(t, transmute(u16)state.theirs.st_mode & 0o777, u16(0o750))
			testing.expect(t, state.ours.st_ino != state.theirs.st_ino)
			expect_untouched(t, state.aside, state.ours)
			expect_untouched(t, state.staging, state.theirs)
		} else {
			written, err := os.read_entire_file(body, context.temp_allocator)
			testing.expect(t, err == nil)
			testing.expect_value(t, string(written), "theirs")
			testing.expect_value(t, posix.unlink(cstr(body)), posix.result.OK)
		}
		if c.kind == .Body {
			testing.expect_value(t, posix.unlink(cstr(state.aside)), posix.result.OK)
		} else {
			// The moved folder is empty: it had no part file yet, or ours was
			// removed through the held folder.
			testing.expect_value(t, posix.rmdir(cstr(state.aside)), posix.result.OK)
		}
		testing.expect_value(t, posix.rmdir(cstr(state.staging)), posix.result.OK)
		testing.expect_value(t, posix.rmdir(cstr(root)), posix.result.OK)
	}
}
