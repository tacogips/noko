#+test
#+build darwin
package store

// Proposal resolution over real private directories under the isolated TMPDIR,
// which must be a resolved path. Run with one test thread.

import wb ".."
import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
cpath :: proc(root, rest: string) -> cstring {
	return strings.clone_to_cstring(fmt.tprintf("%s%s", root, rest), context.temp_allocator)
}

@(private = "file")
proposal_test_root :: proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil {testing.fail_now(t, "TMPDIR is required")}
	buf: [700]u8
	n := copy(buf[:len(buf) - 1], fmt.tprintf("%s/proposals.XXXXXX", strings.trim_right(string(base), "/")))
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private test directory")}
	return strings.clone(string(buf[:n]), context.temp_allocator)
}

// Removes only the names these tests create.
@(private = "file")
proposal_test_drop :: proc(root: string) {
	posix.unlink(cpath(root, "/bot/orchestrator.sqlite"))
	posix.rmdir(cpath(root, "/bot"))
	posix.rmdir(cpath(root, ""))
}

@(private = "file")
count :: proc(t: ^testing.T, root: string, sql: cstring) -> i64 {
	c, why := proposal_open(root, false)
	testing.expect_value(t, why, wb.Proposal_Error.None)
	if why != .None {return -1}
	defer proposal_close(&c)
	stmt, perr := proposal_prepare(c.db, sql, nil)
	testing.expect_value(t, perr, wb.Proposal_Error.None)
	defer sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != 100 {return -1}
	return sqlite3_column_int64(stmt, 0)
}

@(private = "file")
TOKENS :: "SELECT count(*) FROM approval_tokens WHERE issuer = 'Human' AND revoked = 0 AND digest = 'digest' AND origin = 'local' AND length(grant_id) = 32"
@(private = "file")
CONTINUATIONS :: "SELECT count(*) FROM inbox_commands WHERE idempotency_key = 'continue-approved:p1' AND command_kind = 'ContinueApproved' AND proposal_id = 'p1'"

@(private = "file")
seed :: proc(t: ^testing.T, root, id: string, created: i64) {
	testing.expect_value(t, proposal_seed_store(root, id, "drone", "digest", "{}", created, "local"), wb.Proposal_Error.None)
}

@(test)
stored_approval_resolves_once_with_one_token_and_intent :: proc(t: ^testing.T) {
	root := proposal_test_root(t)
	defer proposal_test_drop(root)
	seed(t, root, "p1", 1000)
	first := proposal_decide_store(root, "p1", .Approve, 1001)
	testing.expect_value(t, first.err, wb.Proposal_Error.None)
	testing.expect_value(t, first.next_status, wb.Proposal_Status.Approved)
	for decision in wb.Proposal_Decision {
		testing.expect_value(t, proposal_decide_store(root, "p1", decision, 1002).err, wb.Proposal_Error.Already_Decided)
	}
	testing.expect_value(t, count(t, root, TOKENS), 1)
	testing.expect_value(t, count(t, root, CONTINUATIONS), 1)
	testing.expect_value(t, count(t, root, "SELECT count(*) FROM proposals WHERE status = 'Approved' AND decided_at = 1001"), 1)
}

@(test)
stored_rejection_and_expiry_never_continue :: proc(t: ^testing.T) {
	root := proposal_test_root(t)
	defer proposal_test_drop(root)
	seed(t, root, "no", 1000)
	seed(t, root, "old", 1000)
	testing.expect_value(t, proposal_decide_store(root, "no", .Reject, 1001).err, wb.Proposal_Error.None)
	testing.expect_value(t, proposal_decide_store(root, "no", .Approve, 1002).err, wb.Proposal_Error.Already_Decided)
	late := 1000 + wb.PROPOSAL_EXPIRY_SECONDS
	testing.expect_value(t, proposal_decide_store(root, "old", .Approve, late).err, wb.Proposal_Error.Expired)
	testing.expect_value(t, proposal_decide_store(root, "old", .Approve, late).err, wb.Proposal_Error.Already_Decided)
	testing.expect_value(t, proposal_decide_store(root, "absent", .Approve, 1001).err, wb.Proposal_Error.Not_Found)
	testing.expect_value(t, count(t, root, "SELECT count(*) FROM approval_tokens"), 0)
	testing.expect_value(t, count(t, root, "SELECT count(*) FROM inbox_commands"), 0)
	testing.expect_value(t, count(t, root, "SELECT count(*) FROM proposals WHERE status IN ('Rejected', 'Expired')"), 2)
}

@(test)
absent_and_unsafe_stores_refuse_without_writing :: proc(t: ^testing.T) {
	root := proposal_test_root(t)
	defer proposal_test_drop(root)
	testing.expect_value(t, proposal_decide_store(root, "p1", .Approve, 1).err, wb.Proposal_Error.Not_Found)
	st: posix.stat_t
	testing.expect(t, posix.stat(cpath(root, "/bot"), &st) != .OK, "a read created the store")
	testing.expect_value(t, proposal_decide_store(root, "a b", .Approve, 1).err, wb.Proposal_Error.Invalid_Proposal)
	testing.expect_value(t, proposal_decide_store("relative", "p1", .Approve, 1).err, wb.Proposal_Error.Unsafe_Store)
	seed(t, root, "p1", 1000)
	testing.expect(t, posix.chmod(cpath(root, "/bot/orchestrator.sqlite"), {.IRUSR, .IWUSR, .IRGRP}) == .OK)
	testing.expect_value(t, proposal_decide_store(root, "p1", .Approve, 1001).err, wb.Proposal_Error.Unsafe_Store)
	testing.expect(t, posix.chmod(cpath(root, "/bot/orchestrator.sqlite"), {.IRUSR, .IWUSR}) == .OK)
	testing.expect_value(t, count(t, root, "SELECT count(*) FROM proposals WHERE status = 'Pending'"), 1)
}
