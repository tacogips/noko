#+test
package authlocal

// Native store tests over synthetic records below AUTHUSERS_TEST_ROOT. Token
// values stay in memory and never appear in a failure message.

import au ".."
import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:thread"

TEST_ROOT :: #config(AUTHUSERS_TEST_ROOT, "")

@(private = "file")
ORIGIN :: "http://localhost:8787"

@(private = "file")
NOW :: i64(1_800_000_000) * 1_000_000_000

@(private = "file")
join :: proc(parts: ..string) -> string {
	return strings.concatenate(parts, context.temp_allocator)
}

@(private = "file")
cpath :: proc(path: string) -> cstring {
	return strings.clone_to_cstring(path, context.temp_allocator)
}

// A fresh case directory, 0700. The store root below it does not exist yet.
@(private = "file")
case_root :: proc(t: ^testing.T, name: string) -> string {
	testing.expect(t, TEST_ROOT != "", "AUTHUSERS_TEST_ROOT is required")
	dir := join(TEST_ROOT, "/", name)
	testing.expect(t, posix.mkdir(cpath(dir), transmute(posix.mode_t)u16(0o700)) == .OK, "case directory")
	return join(dir, "/store")
}

@(private = "file")
put :: proc(t: ^testing.T, root, name, text: string, mode: u16 = 0o600) {
	_ = posix.mkdir(cpath(root), transmute(posix.mode_t)u16(0o700))
	path := cpath(join(root, "/", name))
	_ = posix.unlink(path)
	fd := i32(posix.open(path, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)mode))
	testing.expect(t, fd >= 0, "fixture open")
	defer close_fd(fd)
	testing.expect(t, posix.fchmod(posix.FD(fd), transmute(posix.mode_t)mode) == .OK, "fixture mode")
	testing.expect(t, write_all(fd, transmute([]u8)text), "fixture write")
}

// The stored bytes and inode, in temporary memory.
@(private = "file")
stored :: proc(root: string) -> (text: string, inode: u64) {
	dir, _, status := open_root(root, false)
	if status != .Ok {return "", 0}
	defer close_fd(dir)
	data, found, ok := read_store(dir, context.temp_allocator)
	if !found || !ok {return "", 0}
	st: posix.stat_t
	_ = posix.fstatat(posix.FD(dir), STORE_NAME, &st, {.SYMLINK_NOFOLLOW})
	return string(data), u64(st.st_ino)
}

@(private = "file")
opened :: proc(t: ^testing.T, root: string, origin := ORIGIN) -> Service {
	service, err := open(root, origin)
	testing.expect_value(t, err, Error.None)
	return service
}

@(private = "file")
issue :: proc(t: ^testing.T, service: ^Service, name: string, opts := Options{now = NOW}) -> Error {
	issued, err := invite(service, name, opts)
	release_issued(&issued)
	return err
}

@(private = "file")
EMPTY_STORE :: `{"version":2,"origin":"http://localhost:8787","users":[` +
	`{"id":"00000000-0000-4000-8000-000000000001","name":"ada","enabled":true,"credentials":[]},` +
	`{"id":"00000000-0000-4000-8000-000000000002","name":"bob","enabled":true,"credentials":[]}]}`

@(test)
invitations_persist_and_reopen :: proc(t: ^testing.T) {
	root := case_root(t, "persist")
	service := opened(t, root)
	_, absent := stored(root)
	testing.expect_value(t, absent, u64(0))
	first, err := invite(&service, "  zed ", {now = NOW})
	testing.expect_value(t, err, Error.None)
	defer release_issued(&first)
	testing.expect_value(t, len(first.token), TOKEN_BYTES)
	testing.expect_value(t, first.expires, NOW + au.INVITE_TTL_NS)
	second, err2 := invite(&service, "amy", {now = NOW + 1})
	testing.expect_value(t, err2, Error.None)
	defer release_issued(&second)
	third, err3 := invite(&service, "zed", {now = NOW + 2})
	testing.expect_value(t, err3, Error.None)
	defer release_issued(&third)
	testing.expect_value(t, third.user, first.user)
	testing.expect(t, string(third.token) != string(first.token), "tokens repeat")

	text, _ := stored(root)
	digest, ok := digest_of(first.token, context.allocator)
	testing.expect(t, ok && strings.contains(text, string(digest[:])), "digest is not stored")
	testing.expect(t, !strings.contains(text, string(first.token)), "plaintext is stored")

	again := opened(t, root)
	rows, rows_err := users(&again)
	testing.expect_value(t, rows_err, Error.None)
	defer release_rows(&rows)
	testing.expect_value(t, len(rows.users), 2)
	testing.expect_value(t, rows.users[0].name, "amy")
	testing.expect_value(t, rows.users[1].name, "zed")
	testing.expect_value(t, rows.users[1].id, first.user)
}

@(test)
revocation_repeats_publish_nothing :: proc(t: ^testing.T) {
	root := case_root(t, "revoke")
	service := opened(t, root)
	testing.expect_value(t, revoke_user(&service, "ada"), Error.Missing)
	testing.expect_value(t, revoke_key(&service, "missing"), Error.Missing)
	_, absent := stored(root)
	testing.expect_value(t, absent, u64(0))
	st: posix.stat_t
	testing.expect(t, posix.lstat(cpath(root), &st) != .OK, "a refusal created the root")

	testing.expect_value(t, issue(t, &service, "ada"), Error.None)
	testing.expect_value(t, issue(t, &service, "bob"), Error.None)
	testing.expect_value(t, revoke_user(&service, "ada"), Error.None)
	text, inode := stored(root)
	testing.expect_value(t, revoke_user(&service, "ada"), Error.None)
	testing.expect_value(t, revoke_user(&service, "nobody"), Error.Missing)
	testing.expect_value(t, issue(t, &service, "ada"), Error.Disabled)
	testing.expect_value(t, revoke_key(&service, "missing"), Error.Missing)
	rows, err := users(&service)
	testing.expect_value(t, err, Error.None)
	defer release_rows(&rows)
	testing.expect(t, len(rows.users) == 2 && !rows.users[0].enabled && rows.users[1].enabled, "peer changed")
	after, after_inode := stored(root)
	testing.expect(t, after == text && after_inode == inode, "a repeat or refusal wrote")
	testing.expect_value(t, strings.count(after, `"userId"`), 1)
}

@(test)
credential_entries_refuse_every_operation :: proc(t: ^testing.T) {
	root := case_root(t, "credential")
	service := opened(t, root)
	// An inert entry. It is not a usable passkey and proves refusal only.
	fixture, _ := strings.replace(EMPTY_STORE, `"credentials":[]`, `"credentials":[{"id":"inert"}]`, 1, context.temp_allocator)
	put(t, root, STORE_NAME, fixture)
	text, inode := stored(root)
	_, err := open(root, ORIGIN)
	testing.expect_value(t, err, Error.Unavailable)
	testing.expect_value(t, issue(t, &service, "eve"), Error.Unavailable)
	_, list_err := users(&service)
	testing.expect_value(t, list_err, Error.Unavailable)
	testing.expect_value(t, revoke_user(&service, "bob"), Error.Unavailable)
	testing.expect_value(t, revoke_key(&service, "inert"), Error.Unavailable)
	after, after_inode := stored(root)
	testing.expect(t, after == text && after_inode == inode, "refused store changed")
}

@(test)
unsafe_and_malformed_state_is_refused :: proc(t: ^testing.T) {
	root := case_root(t, "unsafe")
	put(t, root, STORE_NAME, EMPTY_STORE)
	_, ok_err := open(root, ORIGIN)
	testing.expect_value(t, ok_err, Error.None)
	_, mismatch := open(root, "https://noko.example.test")
	testing.expect_value(t, mismatch, Error.Origin_Mismatch)

	replaced :: proc(old, new: string) -> string {
		out, _ := strings.replace(EMPTY_STORE, old, new, 1, context.temp_allocator)
		return out
	}
	bad := [?]string {
		"",
		"{}",
		replaced(`"version":2`, `"version":1`),
		replaced(`"version":2`, `"version":2,"version":2`),
		replaced(`"version":2`, `"version":2,"extra":true`),
		replaced(`"name":"ada"`, `"name":"ada","handle":"old"`),
		replaced(`"name":"bob"`, `"name":"ada"`),
		replaced(`000000000002`, `000000000001`),
		replaced(`00000000-0000-4000-8000-000000000001`, `00000000-0000-0000-0000-000000000000`),
		replaced(`"name":"ada"`, `"name":" ada"`),
		replaced(`]}]}`, `]}],"invitations":{"short":{"userId":"00000000-0000-4000-8000-000000000001","expiresAt":"2027-01-15T08:00:00Z"}}}`),
		join(EMPTY_STORE, "x"),
	}
	for text, index in bad {
		put(t, root, STORE_NAME, text)
		_, err := open(root, ORIGIN)
		testing.expectf(t, err == .Unavailable, "case %d gave %v", index, err)
	}

	oversized := make([]u8, FILE_LIMIT + 1, context.temp_allocator)
	for &b in oversized {b = ' '}
	copy(oversized, EMPTY_STORE)
	put(t, root, STORE_NAME, string(oversized))
	_, big := open(root, ORIGIN)
	testing.expect_value(t, big, Error.Unavailable)

	put(t, root, STORE_NAME, EMPTY_STORE, 0o644)
	_, wide := open(root, ORIGIN)
	testing.expect_value(t, wide, Error.Unavailable)
	put(t, root, STORE_NAME, EMPTY_STORE)
	testing.expect(t, posix.link(cpath(join(root, "/", STORE_NAME)), cpath(join(root, "/second"))) == .OK)
	_, linked := open(root, ORIGIN)
	testing.expect_value(t, linked, Error.Unavailable)
	_ = posix.unlink(cpath(join(root, "/second")))

	testing.expect(t, posix.symlink(cpath(root), cpath(join(root, "-link"))) == .OK)
	_, through_link := open(join(root, "-link"), ORIGIN)
	testing.expect_value(t, through_link, Error.Unavailable)
	testing.expect(t, posix.chmod(cpath(root), transmute(posix.mode_t)u16(0o750)) == .OK)
	_, shared := open(root, ORIGIN)
	testing.expect_value(t, shared, Error.Unavailable)
	testing.expect(t, posix.chmod(cpath(root), transmute(posix.mode_t)u16(0o700)) == .OK)
	for path in ([?]string{"relative", "/", join(root, "/../store")}) {
		_, err := open(path, ORIGIN)
		testing.expect_value(t, err, Error.Unavailable)
	}
}

@(test)
injected_faults_keep_or_report_the_commit :: proc(t: ^testing.T) {
	root := case_root(t, "faults")
	service := opened(t, root)
	testing.expect_value(t, issue(t, &service, "ada"), Error.None)
	text, inode := stored(root)
	for fault in ([?]Fault{.Entropy, .Clock, .Lock, .Write, .File_Sync, .Rename}) {
		testing.expect_value(t, issue(t, &service, "bob", {now = NOW, fault = fault}), Error.Unavailable)
		after, after_inode := stored(root)
		testing.expectf(t, after == text && after_inode == inode, "%v changed the store", fault)
	}
	for fault in ([?]Fault{.Lock, .Write, .File_Sync, .Rename}) {
		testing.expect_value(t, revoke_user(&service, "ada", {fault = fault}), Error.Unavailable)
		after, _ := stored(root)
		testing.expectf(t, after == text, "%v changed the store", fault)
	}
	testing.expect_value(t, issue(t, &service, "bob", {now = NOW, fault = .Directory_Sync}), Error.Uncertain)
	rows, err := users(&service)
	testing.expect_value(t, err, Error.None)
	defer release_rows(&rows)
	testing.expect_value(t, len(rows.users), 2)
	// A revocation past the rename is reported as uncertain and is visible on reopen.
	testing.expect_value(t, revoke_user(&service, "ada", {fault = .Directory_Sync}), Error.Uncertain)
	again := opened(t, root)
	revoked, revoked_err := users(&again)
	testing.expect_value(t, revoked_err, Error.None)
	defer release_rows(&revoked)
	testing.expect(t, len(revoked.users) == 2 && !revoked.users[0].enabled && revoked.users[1].enabled)
	// No staging file is left behind, so a removed fault commits normally.
	testing.expect_value(t, revoke_user(&service, "bob"), Error.None)
}

@(private = "file")
Refusing :: struct {
	inner:     mem.Allocator,
	remaining: int,
}

@(private = "file")
refusing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]u8, mem.Allocator_Error) {
	r := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if r.remaining == 0 {return nil, .Out_Of_Memory}
		r.remaining -= 1
	}
	return r.inner.procedure(r.inner.data, mode, size, alignment, old_memory, old_size, location)
}

@(test)
allocation_failures_release_and_keep_the_store :: proc(t: ^testing.T) {
	root := case_root(t, "memory")
	service := opened(t, root)
	testing.expect_value(t, issue(t, &service, "ada"), Error.None)
	text, _ := stored(root)
	// Fail each allocation in turn until the operation gets all it needs.
	for budget in 0 ..< 16 {
		refusing := Refusing{context.allocator, budget}
		allocator := mem.Allocator{refusing_proc, &refusing}
		rows, err := users(&service, allocator)
		if err == .None {
			release_rows(&rows)
			break
		}
		testing.expect_value(t, err, Error.Unavailable)
		testing.expectf(t, budget < 15, "no budget succeeded")
	}
	refusing := Refusing{context.allocator, 0}
	issued, err := invite(&service, "bob", {now = NOW}, mem.Allocator{refusing_proc, &refusing})
	release_issued(&issued)
	testing.expect_value(t, err, Error.Unavailable)
	after, _ := stored(root)
	testing.expect(t, after == text, "allocation failure wrote")
}

@(private = "file")
Writer :: struct {
	root, name: string,
	err:        Error,
}

@(private = "file")
write_one :: proc(w: ^Writer) {
	// The test tracking allocator is not shared across threads.
	context.allocator = runtime.heap_allocator()
	service, err := open(w.root, ORIGIN, context.allocator)
	if err != .None {
		w.err = err
		return
	}
	issued, invite_err := invite(&service, w.name, {now = NOW}, context.allocator)
	release_issued(&issued)
	w.err = invite_err
}

@(test)
concurrent_writers_lose_nothing :: proc(t: ^testing.T) {
	root := case_root(t, "writers")
	names := [?]string{"a", "b", "c", "d", "e", "f"}
	writers: [len(names)]Writer
	threads: [len(names)]^thread.Thread
	for name, i in names {
		writers[i] = Writer{root, name, .Unavailable}
		threads[i] = thread.create_and_start_with_poly_data(&writers[i], write_one)
	}
	for worker in threads {
		thread.join(worker)
		thread.destroy(worker)
	}
	for w in writers {testing.expect_value(t, w.err, Error.None)}
	service := opened(t, root)
	rows, err := users(&service)
	testing.expect_value(t, err, Error.None)
	defer release_rows(&rows)
	testing.expect_value(t, len(rows.users), len(names))
}
