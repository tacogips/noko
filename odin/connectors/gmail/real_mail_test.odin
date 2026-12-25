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
	_, ok := attachment_target("m1", run_length(2048), context.temp_allocator)
	testing.expect(t, ok)
	_, ok = attachment_target("m1", run_length(2049), context.temp_allocator)
	testing.expect(t, !ok)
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
