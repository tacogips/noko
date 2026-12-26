#+test
#+build darwin
package websettings_local

// Native tests over real private directories. The gate passes a canonical
// absolute private directory with -define:WEBSETTINGS_TEST_ROOT. Every test
// makes its own directory below it and uses freshly generated material only.

import ws ".."
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

TEST_ROOT :: #config(WEBSETTINGS_TEST_ROOT, "")

@(private = "file")
NOW :: i64(1000)

@(private = "file")
fixtures: int

@(private = "file")
c :: proc(s: string) -> cstring {
	return strings.clone_to_cstring(s, context.temp_allocator)
}

@(private = "file")
fixture :: proc(t: ^testing.T) -> (dir: string, store: Store) {
	testing.expect(t, TEST_ROOT != "", "WEBSETTINGS_TEST_ROOT must name a private absolute directory")
	fixtures += 1
	dir = fmt.tprintf("%s/store%d", TEST_ROOT, fixtures)
	testing.expect(t, posix.mkdir(c(dir), transmute(posix.mode_t)u16(0o700)) == .OK)
	err: Error
	store, err = open(dir)
	testing.expect_value(t, err, Error.None)
	return
}

@(private = "file")
request :: proc(t: ^testing.T) -> ws.Issue_Request {
	body := `{"name":"native","scope":"read"}`
	parsed, ok := ws.parse_issue(transmute([]u8)body, NOW)
	testing.expect(t, ok)
	return parsed
}

@(private = "file")
slurp :: proc(t: ^testing.T, path: string) -> []u8 {
	fd := posix.open(c(path), {})
	testing.expect(t, i32(fd) >= 0)
	if i32(fd) < 0 {return nil}
	defer posix.close(fd)
	buf := make([]u8, 1 << 20, context.temp_allocator)
	total := 0
	for total < len(buf) {
		room := len(buf) - total
		n := posix.read(fd, raw_data(buf[total:]), uint(room))
		if n <= 0 {break}
		total += int(n)
	}
	return buf[:total]
}

@(private = "file")
current :: proc(t: ^testing.T, store: ^Store) -> ws.State {
	state: ws.State
	testing.expect_value(t, read(store, &state), Error.None)
	return state
}

@(test)
only_the_digest_persists_and_revocation_survives_reopen :: proc(t: ^testing.T) {
	dir, store := fixture(t)
	empty := current(t, &store)
	testing.expect(t, empty.require_client_key && empty.count == 0 && empty.revision == 0)

	token: [ws.TOKEN_LEN]u8
	record, revision, code := issue(&store, request(t), NOW, &token)
	testing.expect(t, code == .Created && revision == 1)
	testing.expect(t, ws.token_admitted(string(token[:])))

	database := string(slurp(t, fmt.tprintf("%s/settings.db", dir)))
	testing.expect(t, !strings.contains(database, string(token[:])))
	testing.expect(t, !strings.contains(database, string(token[len(ws.TOKEN_PREFIX):])))
	digest := digest_of(token[:])
	testing.expect(t, strings.contains(database, string(digest[:])))

	id := ws.text_of(&record.id)
	_, _, revoked := revoke(&store, id, 2000)
	testing.expect_value(t, revoked, ws.Code.Ok)
	repeated, _, again := revoke(&store, id, 3000)
	testing.expect(t, again == .Ok && repeated.revoked_at == 2000)
	_, policy := set_policy(&store, false)
	testing.expect_value(t, policy, ws.Code.Ok)

	reopened, err := open(dir)
	testing.expect_value(t, err, Error.None)
	state := current(t, &reopened)
	testing.expect(t, !state.require_client_key && state.count == 1 && state.revision == 3)
	testing.expect(t, state.keys[0].record.revoked_at == 2000 && state.keys[0].digest == digest)
}

@(test)
faults_leave_the_store_unchanged :: proc(t: ^testing.T) {
	_, store := fixture(t)
	for fault in ([]Fault{.Entropy, .Lock, .Corrupt, .Commit}) {
		token: [ws.TOKEN_LEN]u8
		_, _, code := issue(&store, request(t), NOW, &token, fault)
		testing.expect_value(t, code, ws.Code.Unavailable)
		testing.expect(t, token == [ws.TOKEN_LEN]u8{}, "a refused issue must not release a token")
		state := current(t, &store)
		testing.expect(t, state.count == 0 && state.revision == 0)
	}
	_, _, unknown := revoke(&store, "absent", NOW)
	testing.expect_value(t, unknown, ws.Code.Not_Found)
}

@(test)
contention_and_unsafe_files_are_refused :: proc(t: ^testing.T) {
	dir, store := fixture(t)
	held := posix.open(c(dir), {.DIRECTORY})
	testing.expect(t, i32(held) >= 0 && ws_flock(i32(held), LOCK_EX | LOCK_NB) == 0)
	state: ws.State
	testing.expect_value(t, read(&store, &state), Error.Busy)
	posix.close(held)
	testing.expect_value(t, read(&store, &state), Error.None)

	database := fmt.tprintf("%s/settings.db", dir)
	testing.expect(t, posix.chmod(c(database), transmute(posix.mode_t)u16(0o644)) == .OK)
	testing.expect_value(t, read(&store, &state), Error.Unsafe)
	testing.expect(t, posix.chmod(c(database), transmute(posix.mode_t)u16(0o600)) == .OK)
	testing.expect_value(t, read(&store, &state), Error.None)

	// A link in place of the database is never followed.
	testing.expect(t, posix.unlink(c(database)) == .OK)
	testing.expect(t, posix.symlink("/dev/null", c(database)) == .OK)
	testing.expect_value(t, read(&store, &state), Error.Unsafe)

	parent := fmt.tprintf("%s/unsafe-ancestor", TEST_ROOT)
	child := fmt.tprintf("%s/settings", parent)
	private_mode := transmute(posix.mode_t)u16(0o700)
	testing.expect(t, posix.mkdir(c(parent), private_mode) == .OK)
	testing.expect(t, posix.mkdir(c(child), private_mode) == .OK)
	testing.expect(t, posix.chmod(c(parent), transmute(posix.mode_t)u16(0o770)) == .OK)
	_, err := open(child)
	testing.expect_value(t, err, Error.Unsafe)
	info: posix.stat_t
	database_under_parent := c(fmt.tprintf("%s/settings.db", child))
	testing.expect(t, posix.lstat(database_under_parent, &info) != .OK && posix.errno() == .ENOENT)
	testing.expect(t, posix.chmod(c(parent), private_mode) == .OK)
	// open validates and closes its SQLite session before returning.
	trusted, trusted_err := open(child)
	testing.expect_value(t, trusted_err, Error.None)
	testing.expect_value(t, read(&trusted, &state), Error.None)
	testing.expect(t, state.count == 0 && state.revision == 0)
}

@(test)
a_corrupt_database_is_refused :: proc(t: ^testing.T) {
	dir, _ := fixture(t)
	database := fmt.tprintf("%s/settings.db", dir)
	fd := posix.open(c(database), {.WRONLY, .TRUNC})
	testing.expect(t, i32(fd) >= 0)
	junk := "not a database, only synthetic bytes that fill a header"
	testing.expect(t, posix.write(fd, raw_data(junk), uint(len(junk))) == len(junk))
	posix.close(fd)
	_, err := open(dir)
	testing.expect(t, err == .Corrupt || err == .Unavailable)
}

@(test)
capacity_holds_in_the_database :: proc(t: ^testing.T) {
	_, store := fixture(t)
	token: [ws.TOKEN_LEN]u8
	for _ in 0 ..< ws.MAX_KEYS {
		_, _, code := issue(&store, request(t), NOW, &token)
		testing.expect_value(t, code, ws.Code.Created)
	}
	_, _, full := issue(&store, request(t), NOW, &token)
	testing.expect_value(t, full, ws.Code.Capacity)
	testing.expect(t, token == [ws.TOKEN_LEN]u8{})
	state := current(t, &store)
	testing.expect(t, state.count == ws.MAX_KEYS && state.revision == ws.MAX_KEYS)
}
