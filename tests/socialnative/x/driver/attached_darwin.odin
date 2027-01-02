package main

import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:sys/posix"
import auth "../../../../odin/connectors/auth"
import journal "../../../../odin/connectors/intentstore"
import sa "../../../../odin/connectors/socialauth"
import soc "../../../../odin/connectors/soceffects"

@(private)
ATTACHED_JOURNAL_FIXTURE :: #config(NOKO_X_ATTACHED_JOURNAL_FIXTURE, false)

@(private)
attached_cut_dir: posix.FD

// The driver runs one invocation. The pinned directory is owned by main
// through the synchronous execution and callback.
@(private)
attached_cut :: proc(user: rawptr, at: soc.Fault, ordinal: u32) -> bool {
	if cut(user, at, ordinal) {return true}
	fd := posix.openat(attached_cut_dir, ".x-attached-cut",
		{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {fail("create attached cut observation")}
	event: [64]u8
	line := fmt.bprintf(event[:], "%v@%d\n", at, ordinal)
	// No sync here. The observer must not sync the writer's journal.
	written := journal.write_all(fd, transmute([]u8)line)
	closed := posix.close(fd) == .OK
	if !written || !closed {fail("write attached cut observation")}
	return false
}

@(private)
attached_inspect :: proc(dir: posix.FD, args: []string, a: mem.Allocator) {
	if len(args) != 3 || len(args[0]) != 32 {fail("attached inspection coordinates")}
	dev, dev_ok := strconv.parse_u64(args[1], 10)
	ino, ino_ok := strconv.parse_u64(args[2], 10)
	info: posix.stat_t
	if !dev_ok || !ino_ok || posix.fstat(dir, &info) != .OK ||
	   dev != u64(info.st_dev) || ino != u64(info.st_ino) {
		fail("attached journal directory identity")
	}
	id: soc.Intent_ID
	decoded, err := hex.decode(transmute([]u8)args[0], a)
	if err != nil || len(decoded) != len(id) {fail("attached journal intent")}
	copy(id[:], decoded)
	when ATTACHED_JOURNAL_FIXTURE {
		if !soc.x_attached_fixture_inspect(dir, id) {fail("attached journal inspection")}
	}
}

@(private)
attached_login_ids :: proc(env: ^sa.Env, a: mem.Allocator) {
	attached_login_id(env, .X_Writer, "xw", "x:writer", a)
	attached_login_id(env, .X_Reader, "xr", "x:reader", a)
}

@(private)
attached_login_id :: proc(env: ^sa.Env, profile: sa.Profile, alias, subject: string,
                          a: mem.Allocator) {
	record, observed := sa.observe(env, profile, alias)
	defer auth.summary_destroy(&record)
	if observed != .Ok || record.state != .Active || record.login == {} ||
	   record.subject != subject || record.generation != 1 {
		fail("attached synthetic writer identity")
	}
	login := ([16]u8)(record.login)
	encoded, err := hex.encode(login[:], a)
	if err != nil {fail("encode attached login identity")}
	fmt.println(string(encoded), record.generation)
}
