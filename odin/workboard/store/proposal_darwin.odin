#+build darwin
package store

import wb ".."
import turn "../../turnproposal"
import "core:crypto"
import "core:strings"
import "core:sys/posix"

TURN_SCHEMA := [?]cstring{
	"CREATE TABLE IF NOT EXISTS turn_proposal_schema (version INTEGER PRIMARY KEY CHECK(version=1)) STRICT",
	"INSERT OR IGNORE INTO turn_proposal_schema VALUES(1)",
	"CREATE TABLE IF NOT EXISTS turn_proposal_binding (proposal TEXT PRIMARY KEY REFERENCES proposals(proposal_id), grant_key TEXT UNIQUE NOT NULL CHECK(length(grant_key)=32), attempt_key TEXT UNIQUE NOT NULL CHECK(length(attempt_key)=64), topic TEXT NOT NULL CHECK(length(topic) BETWEEN 7 AND 70), task TEXT NOT NULL CHECK(length(task) BETWEEN 1 AND 20), board_version TEXT NOT NULL CHECK(length(board_version) BETWEEN 1 AND 20), task_revision TEXT NOT NULL CHECK(length(task_revision) BETWEEN 1 AND 20), owner_key TEXT NOT NULL CHECK(length(owner_key)=64), message TEXT NOT NULL CHECK(length(message) BETWEEN 1 AND 4096), admission TEXT NOT NULL CHECK(length(admission)=64), review TEXT NOT NULL CHECK(length(review)=64), authority_binding TEXT NOT NULL CHECK(length(authority_binding)=64), review_wire TEXT NOT NULL CHECK(length(review_wire) BETWEEN 1 AND 4096)) STRICT",
	"CREATE TABLE IF NOT EXISTS turn_proposal_decision (proposal TEXT PRIMARY KEY REFERENCES turn_proposal_binding(proposal), choice TEXT NOT NULL CHECK(choice IN ('Approved','Rejected')), review TEXT NOT NULL CHECK(length(review)=64), decided_at INTEGER NOT NULL CHECK(decided_at>0), decision_id TEXT UNIQUE NOT NULL CHECK(length(decision_id)=32), token TEXT UNIQUE REFERENCES approval_tokens(grant_id), command TEXT UNIQUE REFERENCES inbox_commands(idempotency_key), CHECK((choice='Approved' AND token IS NOT NULL AND command IS NOT NULL) OR (choice='Rejected' AND token IS NULL AND command IS NULL))) STRICT",
	"CREATE TABLE IF NOT EXISTS turn_proposal_delivery (command TEXT PRIMARY KEY REFERENCES turn_proposal_decision(command), principal TEXT NOT NULL CHECK(length(principal) BETWEEN 1 AND 128), request TEXT UNIQUE NOT NULL CHECK(length(request)=32), review TEXT NOT NULL CHECK(length(review)=64), authority TEXT NOT NULL CHECK(length(authority)=32), workflow TEXT NOT NULL CHECK(length(workflow) BETWEEN 1 AND 128), commit_id INTEGER, version INTEGER, revision INTEGER, CHECK((commit_id IS NULL AND version IS NULL AND revision IS NULL) OR (commit_id IS NOT NULL AND version IS NOT NULL AND revision IS NOT NULL AND commit_id>0 AND version>0 AND revision>0))) STRICT",
}

Turn_Binding :: struct {
	id, drone, digest, preview: string,
	grant, attempt, topic, task, board_version, task_revision, owner_key, message, admission, review, authority_binding, review_wire: string,
}

Turn_Record :: struct {
	binding: Turn_Binding,
	proposal: wb.Proposal_Record,
	decision_id, token, command: string,
}

Turn_Transaction :: struct {
	using connection: Proposal_Conn,
}

@(private)
proposal_table_present :: proc(db: rawptr, name: string) -> (found: bool, err: wb.Proposal_Error) {
	stmt := proposal_prepare(db, "SELECT type FROM sqlite_schema WHERE name=?1", {name}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return false, .None}
	if rc != 100 {return false, proposal_rc(rc)}
	kind, ok := proposal_text(stmt, 0)
	if !ok || kind != "table" || sqlite3_step(stmt) != 101 {return false, .Corrupt}
	return true, .None
}

@(private)
turn_legacy_guard :: proc(db: rawptr, id, origin: string) -> wb.Proposal_Error {
	if origin == turn.ORIGIN || strings.has_prefix(id, turn.ID_PREFIX) {return .Invalid_Proposal}
	present := proposal_table_present(db, "turn_proposal_binding") or_return
	if !present {return .None}
	stmt := proposal_prepare(db, "SELECT 1 FROM turn_proposal_binding WHERE proposal=?1", {id}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	switch rc {
	case 101: return .None
	case 100: return .Invalid_Proposal
	}
	return proposal_rc(rc)
}

@(private)
turn_schema_check :: proc(db: rawptr) -> wb.Proposal_Error {
	stmt := proposal_prepare(db, "PRAGMA journal_mode", {}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != 100 {return proposal_rc(rc) if rc != 101 else .Corrupt}
	mode, valid := proposal_text(stmt,0)
	if !valid || mode != "delete" {return .Unsafe_Store}
	return turn_schema_version(db)
}

@(private)
turn_schema_version :: proc(db: rawptr) -> wb.Proposal_Error {
	present := proposal_table_present(db, "turn_proposal_schema") or_return
	if !present {return .Not_Found}
	stmt := proposal_prepare(db, "SELECT version FROM turn_proposal_schema", {}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != 100 || sqlite3_column_type(stmt, 0) != 1 || sqlite3_column_int64(stmt, 0) != 1 ||
	   sqlite3_step(stmt) != 101 {return .Corrupt}
	return .None
}

turn_open :: proc(root: string) -> (out: Turn_Transaction, err: wb.Proposal_Error) {
	c := proposal_open(root, false) or_return
	why := turn_schema_check(c.db)
	if why != .None {
		proposal_close(&c)
		return {}, why
	}
	return {c}, .None
}

turn_close :: proc(tx: ^Turn_Transaction) -> wb.Proposal_Error {
	if tx.db == nil {return .None}
	err := wb.Proposal_Error.None
	if sqlite3_get_autocommit(tx.db) == 0 {err = proposal_exec(tx.db, "ROLLBACK")}
	if sqlite3_close(tx.db) != 0 {err = .IO}
	if posix.close(posix.FD(tx.dir)) != .OK {err = .IO}
	tx^ = {}
	return err
}

turn_commit :: proc(tx: ^Turn_Transaction, root: string, new_entry := false) -> wb.Proposal_Error {
	root_fd := proposal_open_root(root) or_return
	synced := !new_entry || sync_fd(root_fd)
	named := posix.openat(posix.FD(root_fd), PROPOSAL_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if posix.close(posix.FD(root_fd)) != .OK || !synced {
		if named >= 0 {_ = posix.close(named)}
		return .IO
	}
	if named < 0 {return .Unsafe_Store}
	wanted, safe_named := proposal_private_dir(i32(named))
	held, safe_held := proposal_private_dir(tx.dir)
	file, found, safe_file := named_meta(i32(named), PROPOSAL_DB)
	if posix.close(named) != .OK {return .IO}
	if !safe_named || !safe_held || wanted.device != held.device || wanted.inode != held.inode ||
	   !safe_file || !found || !file_ok(file,held.device) ||
	   file.device != tx.file.device || file.inode != tx.file.inode {
		return .Unsafe_Store
	}
	if new_entry && !sync_fd(tx.dir) {return .IO}
	return proposal_commit(&tx.connection)
}

@(private)
turn_column :: proc(stmt: rawptr, col: i32, limit: int) -> (string, wb.Proposal_Error) {
	n := sqlite3_column_bytes(stmt, col)
	if n < 1 || int(n) > limit {return "", .Corrupt}
	s, ok := proposal_text(stmt, col)
	if !ok {return "", .Corrupt}
	val, e := strings.clone(s, context.temp_allocator)
	return val, .Out_Of_Memory if e != nil else .None
}

@(private)
turn_review_valid :: proc(wire: []u8, b: ^Turn_Binding, grant: ^turn.Grant) -> bool {
	r := turn.Wire_Reader{bytes = wire}
	if string(turn.read_bytes(&r)) != "noko.turn.review.v1" {return false}
	claim := turn.read_bytes(&r)
	if len(claim) == 0 || len(claim) > 768 {return false}
	data: turn.Digest
	preview := turn.preview_digest(b.preview)
	if string(turn.read_bytes(&r)) != string(grant.id[:]) ||
	   !turn.hex_decode(data[:],b.admission) || string(turn.read_bytes(&r)) != string(data[:]) ||
	   !turn.hex_decode(data[:],b.digest) || string(turn.read_bytes(&r)) != string(data[:]) ||
	   string(turn.read_bytes(&r)) != string(grant.authority[:]) ||
	   string(turn.read_bytes(&r)) != string(preview[:]) {return false}
	// Drone and project device and inode, followed by the grant and target.
	for _ in 0 ..< 4 {if turn.read_number(&r) == 0 {return false}}
	if turn.read_number(&r) != u64(grant.expires) || turn.read_number(&r) != u64(grant.version) ||
	   turn.read_number(&r) != u64(grant.revision) {return false}
	for value in ([]string{b.drone,b.id,"Update",string(grant.workflow[:grant.workflow_len]),string(grant.node[:grant.node_len])}) {
		if string(turn.read_bytes(&r)) != value {return false}
	}
	return !r.failed && r.at == len(r.bytes)
}

@(private)
turn_binding_valid :: proc(binding: Turn_Binding) -> bool {
	b := binding
	grant, decoded := turn.decode(b.message)
	if !decoded || !turn.id_valid(b.id) || len(b.drone) != 36 || len(b.preview) < 1 || len(b.preview) > 32768 {return false}
	grant_key: [16]u8
	bytes: turn.Digest
	_, topic_ok := wb.topic_make(b.topic)
	if !topic_ok || !turn.hex_decode(grant_key[:], b.grant) || grant_key != grant.id ||
	   !turn.hex_decode(bytes[:], b.attempt) || !turn.hex_decode(bytes[:], b.owner_key) ||
	   !turn.hex_decode(bytes[:], b.admission) || !turn.hex_decode(bytes[:], b.review) ||
	   !turn.hex_decode(bytes[:], b.authority_binding) ||
	   !turn.hex_decode(bytes[:], b.digest) || bytes != turn.message_digest(b.message) {return false}
	wire: [2048]u8
	size := len(b.review_wire) / 2
	if size < 1 || size > len(wire) || !turn.hex_decode(wire[:size],b.review_wire) ||
	   !turn.hex_decode(bytes[:],b.review) || turn.Digest(wb.sha256(wire[:size])) != bytes ||
	   !turn_review_valid(wire[:size],&b,&grant) {return false}
	_, task_ok := turn.positive_counter(b.task)
	_, version_ok := turn.positive_counter(b.board_version)
	_, revision_ok := turn.positive_counter(b.task_revision)
	return task_ok && version_ok && revision_ok
}

turn_read :: proc(tx: ^Turn_Transaction, id: string) -> (out: Turn_Record, err: wb.Proposal_Error) {
	if !turn.id_valid(id) {return {}, .Invalid_Proposal}
	stmt := proposal_prepare(tx.db, "SELECT p.drone_id,p.digest,p.preview_json,p.origin,p.status,p.created_at,p.decided_at,b.grant_key,b.attempt_key,b.topic,b.task,b.board_version,b.task_revision,b.owner_key,b.message,b.admission,b.review,b.authority_binding,b.review_wire FROM proposals p LEFT JOIN turn_proposal_binding b ON b.proposal=p.proposal_id WHERE p.proposal_id=?1", {id}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return {}, .Not_Found}
	if rc != 100 {return {}, proposal_rc(rc)}
	origin, origin_ok := proposal_text(stmt, 3)
	status, status_ok := proposal_text(stmt, 4)
	if !origin_ok || origin != turn.ORIGIN || !status_ok || sqlite3_column_type(stmt, 5) != 1 {return {}, .Corrupt}
	r := Turn_Record{binding = {id = id}}
	r.proposal.created_at = sqlite3_column_int64(stmt, 5)
	if r.proposal.created_at <= 0 {return {}, .Corrupt}
	switch status {
	case "Pending": r.proposal.status = .Pending
	case "Approved": r.proposal.status = .Approved
	case "Rejected": r.proposal.status = .Rejected
	case: return {}, .Corrupt
	}
	if r.proposal.status == .Pending {
		if sqlite3_column_type(stmt, 6) != 5 {return {}, .Corrupt}
	} else {
		if sqlite3_column_type(stmt, 6) != 1 {return {}, .Corrupt}
		r.proposal.has_decided_at = true
		r.proposal.decided_at = sqlite3_column_int64(stmt, 6)
		if r.proposal.decided_at < r.proposal.created_at ||
		   r.proposal.decided_at - r.proposal.created_at >= wb.PROPOSAL_EXPIRY_SECONDS {return {}, .Corrupt}
	}
	b := &r.binding
	b.drone = turn_column(stmt, 0, 36) or_return
	b.digest = turn_column(stmt, 1, 64) or_return
	b.preview = turn_column(stmt, 2, 32768) or_return
	fields := [?]^string{&b.grant, &b.attempt, &b.topic, &b.task, &b.board_version, &b.task_revision, &b.owner_key, &b.message, &b.admission, &b.review, &b.authority_binding, &b.review_wire}
	limits := [?]int{32, 64, 70, 20, 20, 20, 64, turn.MAX_MESSAGE, 64, 64, 64, 4096}
	for field, i in fields {field^ = turn_column(stmt, i32(i + 7), limits[i]) or_return}
	if !turn_binding_valid(b^) {return {}, .Corrupt}
	turn_read_decision(tx.db, &r) or_return
	return r, .None
}

@(private)
turn_read_decision :: proc(db: rawptr, r: ^Turn_Record) -> wb.Proposal_Error {
	stmt := proposal_prepare(db, "SELECT choice,review,decided_at,decision_id,token,command FROM turn_proposal_decision WHERE proposal=?1", {r.binding.id}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if r.proposal.status == .Pending {
		if rc == 101 {return .None}
		return .Corrupt if rc == 100 else proposal_rc(rc)
	}
	if rc != 100 {return .Corrupt if rc == 101 else proposal_rc(rc)}
	choice, choice_ok := proposal_text(stmt, 0)
	review, review_ok := proposal_text(stmt, 1)
	if !choice_ok || choice != PROPOSAL_STATUS_NAMES[r.proposal.status] ||
	   !review_ok || review != r.binding.review || sqlite3_column_type(stmt, 2) != 1 ||
	   sqlite3_column_int64(stmt, 2) != r.proposal.decided_at {return .Corrupt}
	r.decision_id = turn_column(stmt, 3, 32) or_return
	decision_id: [16]u8
	if !turn.hex_decode(decision_id[:],r.decision_id) || decision_id == {} {return .Corrupt}
	if r.proposal.status == .Rejected {
		if sqlite3_column_type(stmt, 4) != 5 || sqlite3_column_type(stmt, 5) != 5 {return .Corrupt}
		return .None
	}
	r.token = turn_column(stmt, 4, 32) or_return
	r.command = turn_column(stmt, 5, len("continue-approved:") + wb.MAX_PROPOSAL_ID) or_return
	token: [16]u8
	if !turn.hex_decode(token[:], r.token) || token == {} ||
	   !strings.has_prefix(r.command, "continue-approved:") ||
	   r.command[len("continue-approved:"):] != r.binding.id {return .Corrupt}
	return .None
}

turn_create :: proc(root: string, binding: Turn_Binding, data: rawptr, clock: proc(rawptr) -> (i64, bool)) -> wb.Proposal_Error {
	if clock == nil || !turn_binding_valid(binding) {return .Invalid_Proposal}
	c := proposal_open(root, true) or_return
	tx := Turn_Transaction{c}
	result := turn_create_locked(&tx,root,binding,data,clock)
	turn_close(&tx) or_return
	return result
}

@(private)
turn_create_locked :: proc(tx: ^Turn_Transaction, root: string, binding: Turn_Binding,
                           data: rawptr, clock: proc(rawptr) -> (i64, bool)) -> wb.Proposal_Error {
	present := proposal_table_present(tx.db, "turn_proposal_schema") or_return
	if !present {
		for sql in TURN_SCHEMA {proposal_exec(tx.db, sql) or_return}
	}
	turn_schema_check(tx.db) or_return
	now, live := clock(data)
	if !live || now <= 0 {return .Invalid_Proposal}
	old, why := turn_read(tx, binding.id)
	if why == .None {return .None if old.binding == binding else .Invalid_Proposal}
	if why != .Not_Found {return why}
	b := binding
	proposal_exec(tx.db, "INSERT INTO proposals VALUES(?1,?2,?3,?4,'Pending',?5,NULL,?6)", b.id, b.drone, b.digest, b.preview, now, turn.ORIGIN) or_return
	proposal_exec(tx.db, "INSERT INTO turn_proposal_binding VALUES(?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13)", b.id, b.grant, b.attempt, b.topic, b.task, b.board_version, b.task_revision, b.owner_key, b.message, b.admission, b.review, b.authority_binding, b.review_wire) or_return
	return turn_commit(tx,root,true)
}

// The caller holds the live authority locks and samples trusted time after
// opening this transaction. The comparison and decision share that transaction.
turn_decide :: proc(tx: ^Turn_Transaction, live: Turn_Binding, choice: wb.Proposal_Decision, now: i64) -> wb.Proposal_Error {
	row := turn_read(tx, live.id) or_return
	if row.binding != live || now < row.proposal.created_at {return .Invalid_Proposal}
	out := wb.proposal_decide(true, row.proposal, choice, now)
	if out.err != .None {return out.err}
	status := PROPOSAL_STATUS_NAMES[out.next_status]
	proposal_exec(tx.db, "UPDATE proposals SET status=?2,decided_at=?3 WHERE proposal_id=?1 AND status='Pending'", live.id, status, now) or_return
	if sqlite3_changes(tx.db) != 1 {return .Already_Decided}
	random: [16]u8
	encoded: [32]u8
	crypto.rand_bytes(random[:])
	if random == {} || !turn.hex_encode(encoded[:],random[:]) {return .IO}
	decision_id := string(encoded[:])
	if !out.issue_token {
		return proposal_exec(tx.db, "INSERT INTO turn_proposal_decision VALUES(?1,?2,?3,?4,?5,NULL,NULL)",
			live.id,status,live.review,now,decision_id)
	}
	crypto.rand_bytes(random[:])
	token_text: [32]u8
	if random == {} || !turn.hex_encode(token_text[:],random[:]) {return .IO}
	token := string(token_text[:])
	command, e := strings.concatenate({"continue-approved:", live.id}, context.temp_allocator)
	if e != nil {return .Out_Of_Memory}
	proposal_exec(tx.db, "INSERT INTO approval_tokens VALUES(?1,?2,'Human',?3,0)", token, live.digest, turn.ORIGIN) or_return
	proposal_exec(tx.db, "INSERT INTO inbox_commands VALUES(?1,'ContinueApproved',?2,?3)", command, live.id, now) or_return
	return proposal_exec(tx.db, "INSERT INTO turn_proposal_decision VALUES(?1,?2,?3,?4,?5,?6,?7)",
		live.id,status,live.review,now,decision_id,token,command)
}

Turn_Delivery :: struct {
	principal, request, review, authority, workflow: string,
	commit, version, revision: i64,
}

turn_check_command :: proc(tx: ^Turn_Transaction, r: Turn_Record, require_unrevoked: bool) -> wb.Proposal_Error {
	if r.proposal.status != .Approved {return .Invalid_Proposal}
	stmt := proposal_prepare(tx.db, "SELECT t.digest,t.issuer,t.origin,t.revoked,c.command_kind,c.proposal_id,c.created_at FROM approval_tokens t CROSS JOIN inbox_commands c WHERE t.grant_id=?1 AND c.idempotency_key=?2", {r.token,r.command}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != 100 {return .Corrupt if rc == 101 else proposal_rc(rc)}
	digest, digest_ok := proposal_text(stmt, 0)
	issuer, issuer_ok := proposal_text(stmt, 1)
	origin, origin_ok := proposal_text(stmt, 2)
	kind, kind_ok := proposal_text(stmt, 4)
	id, id_ok := proposal_text(stmt, 5)
	if !digest_ok || digest != r.binding.digest || !issuer_ok || issuer != "Human" ||
	   !origin_ok || origin != turn.ORIGIN || !kind_ok || kind != "ContinueApproved" ||
	   !id_ok || id != r.binding.id || sqlite3_column_type(stmt, 3) != 1 ||
	   sqlite3_column_type(stmt, 6) != 1 || sqlite3_column_int64(stmt, 6) != r.proposal.decided_at {
		return .Corrupt
	}
	revoked := sqlite3_column_int64(stmt, 3)
	if revoked != 0 && (revoked != 1 || require_unrevoked) {return .Invalid_Proposal}
	return .None
}

turn_read_delivery :: proc(tx: ^Turn_Transaction, command: string) -> (out: Turn_Delivery, err: wb.Proposal_Error) {
	stmt := proposal_prepare(tx.db, "SELECT principal,request,review,authority,workflow,commit_id,version,revision FROM turn_proposal_delivery WHERE command=?1", {command}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == 101 {return {}, .Not_Found}
	if rc != 100 {return {}, proposal_rc(rc)}
	d: Turn_Delivery
	d.principal = turn_column(stmt, 0, 128) or_return
	d.request = turn_column(stmt, 1, 32) or_return
	d.review = turn_column(stmt, 2, 64) or_return
	d.authority = turn_column(stmt, 3, 32) or_return
	d.workflow = turn_column(stmt, 4, 128) or_return
	if sqlite3_column_type(stmt, 5) == 5 {
		if sqlite3_column_type(stmt, 6) != 5 || sqlite3_column_type(stmt, 7) != 5 {return {}, .Corrupt}
		return d, .None
	}
	for col in i32(5) ..= 7 {
		if sqlite3_column_type(stmt, col) != 1 || sqlite3_column_int64(stmt, col) <= 0 {return {}, .Corrupt}
	}
	d.commit, d.version, d.revision = sqlite3_column_int64(stmt, 5), sqlite3_column_int64(stmt, 6), sqlite3_column_int64(stmt, 7)
	return d, .None
}

turn_prepare_delivery :: proc(tx: ^Turn_Transaction, command: string, d: Turn_Delivery) -> wb.Proposal_Error {
	return proposal_exec(tx.db, "INSERT INTO turn_proposal_delivery VALUES(?1,?2,?3,?4,?5,?6,NULL,NULL,NULL)", command, d.principal, d.request, d.review,d.authority,d.workflow)
}

turn_acknowledge :: proc(tx: ^Turn_Transaction, row: Turn_Record, d: Turn_Delivery) -> wb.Proposal_Error {
	proposal_exec(tx.db, "UPDATE turn_proposal_delivery SET commit_id=?2,version=?3,revision=?4 WHERE command=?1 AND commit_id IS NULL AND principal=?5 AND request=?6 AND review=?7 AND authority=?8 AND workflow=?9", row.command, d.commit, d.version, d.revision, d.principal, d.request, d.review,d.authority,d.workflow) or_return
	if sqlite3_changes(tx.db) != 1 {return .Corrupt}
	// A result on this unique command is also its permanent expenditure.
	return .None
}
