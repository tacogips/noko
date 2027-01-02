#+build darwin
package runhost

import sc "../sessioncli"
import tr "../taskreconcile"
import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

INBOUND_CLAIM_LIMIT :: 65_536
INBOUND_RETENTION_SECONDS :: 30 * 24 * 60 * 60
INBOUND_STEP_LIMIT :: 128
INBOUND_VALUE_LIMIT :: 8_000_000

Inbound_Platform :: enum {Invalid, Telegram, Discord, Slack}
Inbound_Key :: struct {origin, workflow, receipt: string}

// Only the serve dispatcher constructs this value, from the live source, exact
// independent reply grant and pinned catalog definition. All bytes are borrowed
// for each call. Endpoint is the public service base, without any credential.
Inbound_Binding :: struct {
	key: Inbound_Key,
	platform: Inbound_Platform,
	caller, source, rule, account, channel, target, capability, operation, endpoint: string,
	source_grants_sha256, reply_grants_sha256, workflow_sha256, instance_sha256: string,
	sequence, environment: i64,
	source_bytes, input, entry, worker_step, worker_node: string,
}

Inbound_ID :: struct {
	value: [40]u8,
}
inbound_session_id :: proc(id: ^Inbound_ID) -> string {
	return string(id.value[:])
}

// Serial and nonblocking. The source and receipt log are owned by the caller.
// reserve checks log capacity for this exact session ID without writing a row.
// current rechecks the pinned live source, catalog head, reply grant and stop.
Inbound_Admission :: struct {
	user: rawptr,
	reserve: proc(user: rawptr, id: Inbound_ID) -> Inbound_Status,
	current: Inbound_Authority,
}

Inbound_Authority :: #type proc(user: rawptr, binding: Inbound_Binding) -> bool

// Move-only and thread-confined. Close before the store. The only way to get a
// handle is a winning, confirmed admission. Recovery cannot issue one.
Inbound_Custody :: struct {
	store: ^Inbound_Store,
	lock: i32,
	id: Inbound_ID,
}

inbound_custody_close :: proc(c: ^Inbound_Custody) -> bool {
	if c.store == nil {return true}
	ok := inbound_close_fd(c.lock)
	c^ = {}
	return ok
}

@(private)
inbound_new_id :: proc() -> Inbound_ID {
	raw: [16]u8
	crypto.rand_bytes(raw[:])
	result: Inbound_ID
	copy(result.value[:8], "session-")
	inbound_hex_into(raw[:], result.value[8:])
	return result
}

@(private)
inbound_hex_into :: proc(bytes, dst: []u8) {
	hex := "0123456789abcdef"
	for byte, i in bytes {
		dst[2*i], dst[2*i+1] = hex[byte>>4], hex[byte&15]
	}
}

@(private)
inbound_digest :: proc(text: string, domain := "") -> [64]u8 {
	hash: sha2.Context_256
	sum: [32]u8
	sha2.init_256(&hash)
	if domain != "" {
		sha2.update(&hash, transmute([]u8)domain)
		sha2.update(&hash, {0})
	}
	sha2.update(&hash, transmute([]u8)text)
	sha2.final(&hash, sum[:])
	result: [64]u8
	inbound_hex_into(sum[:], result[:])
	return result
}

@(private)
inbound_id_text :: proc(s: string) -> bool {
	if len(s) < 1 || len(s) > 128 {return false}
	for c in s {
		if !(c >= 'A' && c <= 'Z' || c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '.' || c == '_' || c == '-') {return false}
	}
	return true
}

@(private)
inbound_hex_text :: proc(s: string, n: int) -> bool {
	if len(s) != n {return false}
	for c in s {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return false}
	}
	return true
}

@(private)
inbound_binding_valid :: proc(b: Inbound_Binding) -> bool {
	if b.platform == .Invalid || b.sequence <= 0 || b.environment <= 0 || b.caller != sc.LOCAL_OWNER ||
	   !inbound_id_text(b.key.workflow) || !inbound_id_text(b.key.receipt) ||
	   !inbound_id_text(b.source) || !inbound_id_text(b.rule) || !inbound_id_text(b.channel) ||
	   !inbound_id_text(b.target) || !inbound_id_text(b.capability) || !inbound_id_text(b.entry) || !inbound_id_text(b.worker_step) || !inbound_id_text(b.worker_node) {return false}
	if len(b.key.origin) != 33 + len(b.key.workflow) || !inbound_hex_text(b.key.origin[:32], 32) ||
	   b.key.origin[32] != '/' || b.key.origin[33:] != b.key.workflow {return false}
	for digest in ([]string{b.workflow_sha256, b.instance_sha256, b.source_grants_sha256, b.reply_grants_sha256}) {
		if !inbound_hex_text(digest, 64) {return false}
	}
	if len(b.account) == 0 || len(b.account) > 1024 || !utf8.valid_string(b.account) ||
	   len(b.endpoint) > 1024 || !strings.has_prefix(b.endpoint, "https://") || len(b.endpoint) <= len("https://") ||
	   !utf8.valid_string(b.endpoint) || strings.contains_any(b.endpoint, "@?#") ||
	   len(b.source_bytes) == 0 || len(b.source_bytes) > 1024 * 1024 || !utf8.valid_string(b.source_bytes) ||
	   len(b.input) == 0 || len(b.input) > INBOUND_VALUE_LIMIT || !utf8.valid_string(b.input) {return false}
	for text in ([]string{b.account,b.endpoint}) {
		for byte in transmute([]u8)text {
			if byte < 32 || byte == 127 {return false}
		}
	}
	// The graph is checked by the catalog. Independently pin its exact bytes.
	revision := inbound_digest(b.source_bytes)
	if string(revision[:]) != b.workflow_sha256 {return false}
	raw: [32]u8
	for &byte, i in raw {
		hi, lo := revision[2*i], revision[2*i+1]
		hi = hi - '0' if hi <= '9' else hi - 'a' + 10
		lo = lo - '0' if lo <= '9' else lo - 'a' + 10
		byte = hi << 4 | lo
	}
	instance := inbound_digest(string(raw[:]), "noko/inbound-chat-reply/v1")
	if string(instance[:]) != b.instance_sha256 {return false}
	switch b.platform {
	case .Telegram: return b.operation == "sendMessage" && inbound_telegram_target(b.target)
	case .Discord: return b.operation == "channel.messages.create"
	case .Slack: return b.operation == "chat.postMessage"
	case .Invalid: return false
	}
	return false
}

@(private)
inbound_telegram_target :: proc(s: string) -> bool {
	number: i64
	for c in s {
		if c < '0' || c > '9' {return false}
		digit := i64(c - '0')
		if number > (max(i64) - digit) / 10 {return false}
		number = number * 10 + digit
	}
	return number > 0
}

// Persist the witness with the pending event before admission. An unchanged
// pending head can recover even when the old grant or catalog head is gone.
Inbound_Witness :: distinct [64]u8

inbound_binding_witness :: proc(b: Inbound_Binding) -> (witness: Inbound_Witness, ok: bool) {
	if !inbound_binding_valid(b) {return}
	return inbound_witness_of(b), true
}

@(private)
inbound_witness_of :: proc(b: Inbound_Binding) -> Inbound_Witness {
	hash: sha2.Context_256
	sum: [32]u8
	sha2.init_256(&hash)
	sha2.update(&hash, transmute([]u8)string("noko/inbound-custody/v1"))
	for text in ([]string{b.key.origin,b.key.workflow,b.key.receipt,b.caller,b.source,b.rule,b.account,b.channel,b.target,
		b.capability,b.operation,b.endpoint,b.source_grants_sha256,b.reply_grants_sha256,b.workflow_sha256,b.instance_sha256,
		b.source_bytes,b.input,b.entry,b.worker_step,b.worker_node}) {
		inbound_hash_number(&hash, u64(len(text)))
		sha2.update(&hash, transmute([]u8)text)
	}
	for number in ([]u64{u64(b.sequence),u64(b.environment),u64(b.platform)}) {
		inbound_hash_number(&hash, number)
	}
	sha2.final(&hash, sum[:])
	witness: Inbound_Witness
	inbound_hex_into(sum[:], witness[:])
	return witness
}

@(private)
inbound_hash_number :: proc(hash: ^sha2.Context_256, number: u64) {
	bytes: [8]u8
	for &byte, i in bytes {byte = u8(number >> uint(8*i))}
	sha2.update(hash, bytes[:])
}

@(private)
inbound_binding_json :: proc(db: rawptr, b: Inbound_Binding, a: mem.Allocator) -> (string, bool) {
	return inbound_value(db, `SELECT json_object('kind','inbound-chat-reply','caller',?1,'source',?2,'rule',?3,
		'account',?4,'channel',?5,'target',?6,'capability',?7,'operation',?8,'endpoint',?9,
		'sourceGrantsSha256',?10,'replyGrantsSha256',?11,'workflowSha256',?12,'instanceSha256',?13,
		'sequence',?14,'environment',?15,'entry',?16,'platform',?17,'workerStep',?18,'workerNode',?19)
		WHERE json_valid(?20) AND json_type(?20)='object'`,
		{b.caller,b.source,b.rule,b.account,b.channel,b.target,b.capability,b.operation,b.endpoint,
		 b.source_grants_sha256,b.reply_grants_sha256,b.workflow_sha256,b.instance_sha256,b.sequence,b.environment,b.entry,
		 i64(b.platform),b.worker_step,b.worker_node,b.input}, a)
}

@(private)
inbound_lookup :: proc(db: rawptr, binding: Inbound_Binding, encoded: string, a: mem.Allocator, verify_custody := true) -> (Inbound_ID, Inbound_Status) {
	key := binding.key
	witness := inbound_witness_of(binding)
	found, ok := inbound_value(db, `SELECT CASE WHEN b.origin IS r.origin AND b.workflow IS r.workflow AND b.receipt IS r.receipt
		AND b.binding IS ?4 AND b.source IS ?5 AND b.input IS ?6 AND b.witness IS ?7 THEN b.session_id ELSE '-' END
		FROM workflow_inbound_receipts r LEFT JOIN workflow_inbound_receipt_state s USING(origin,workflow,receipt)
		LEFT JOIN workflow_inbound_bindings b USING(session_id) WHERE (r.origin,r.workflow,r.receipt)=(?1,?2,?3)`,
		{key.origin,key.workflow,key.receipt,encoded,binding.source_bytes,binding.input,string(witness[:])}, a)
	if !ok {return {}, inbound_sql_status(db)}
	if found == "" {return {}, .No_Effect} // no claim; private lookup result only
	id: Inbound_ID
	if len(found) != len(id.value) || !strings.has_prefix(found, "session-") || !inbound_hex_text(found[8:], 32) {
		return {}, .Conflict
	}
	copy(id.value[:], found)
	if verify_custody && !inbound_recoverable(db, found, a) {return {}, .Conflict}
	return id, .Duplicate
}

@(private)
inbound_lock_dir :: proc(store: ^Inbound_Store, create: bool) -> i32 {
	dir := store.sessions
	for leaf in ([]cstring{".noko", "session-locks"}) {
		child := inbound_dir(dir, leaf)
		if child < 0 && create && rh_errno()^ == ENOENT {
			if posix.mkdirat(posix.FD(dir), leaf, transmute(posix.mode_t)u16(0o700)) == .OK || rh_errno()^ == EEXIST {
				child = inbound_dir(dir, leaf)
			}
		}
		matched := inbound_private_fd(child, 0o040000) && inbound_match_leaf(dir, leaf, child, 0o040000)
		closed := dir == store.sessions || inbound_close_fd(dir)
		if !closed || !matched {
			_ = inbound_close_fd(child)
			return -1
		}
		dir = child
	}
	return dir
}

@(private)
inbound_lock_name :: proc(id: Inbound_ID) -> [46]u8 {
	name: [46]u8
	prefix := id.value
	copy(name[:40], prefix[:])
	copy(name[40:], ".lock")
	return name
}

@(private)
inbound_lock_current :: proc(store: ^Inbound_Store, id: Inbound_ID, fd: i32) -> bool {
	if !inbound_current(store) {return false}
	dir := inbound_lock_dir(store, false)
	if dir < 0 {return false}
	name := inbound_lock_name(id)
	current := inbound_match_leaf(dir, cstring(&name[0]), fd, 0o100000)
	return inbound_close_fd(dir) && current
}

@(private)
inbound_session_lock :: proc(store: ^Inbound_Store, id: Inbound_ID, unique := false) -> (i32, Inbound_Status) {
	if !inbound_current(store) {return -1, .Unavailable}
	dir := inbound_lock_dir(store, true)
	if dir < 0 {return -1, .Unavailable}
	name := inbound_lock_name(id)
	flags: posix.O_Flags = {.CREAT,.RDWR,.NOFOLLOW,.CLOEXEC,.NONBLOCK}
	if unique {flags += {.EXCL}}
	fd := i32(posix.openat(posix.FD(dir), cstring(&name[0]), flags, transmute(posix.mode_t)u16(0o600)))
	busy_name := fd < 0 && unique && rh_errno()^ == EEXIST
	closed := inbound_close_fd(dir)
	if closed && busy_name {return -1, .Busy}
	if !closed || !inbound_lock_current(store, id, fd) {
		_ = inbound_close_fd(fd)
		return -1, .Unavailable
	}
	if sd_flock(fd, 2 | 4) != 0 {
		busy := rh_errno()^ == 35
		if !inbound_close_fd(fd) {return -1, .Unknown}
		return -1, .Busy if busy else .Unavailable
	}
	return fd, .Committed
}

// Remove only a fresh unpublished lock file, while still holding that inode.
@(private)
inbound_discard_lock :: proc(store: ^Inbound_Store, id: Inbound_ID, fd: i32) -> bool {
	if !inbound_current(store) {return false}
	dir := inbound_lock_dir(store, false)
	if dir < 0 {return false}
	name := inbound_lock_name(id)
	leaf := cstring(&name[0])
	removed := inbound_match_leaf(dir, leaf, fd, 0o100000) &&
		posix.unlinkat(posix.FD(dir), leaf, {}) == .OK
	return inbound_close_fd(dir) && removed
}

@(private)
INBOUND_PRUNE :: cstring(`INSERT INTO temp.inbound_prunable SELECT s.rowid, s.workflow, s.receipt FROM workflow_inbound_receipt_state AS s WHERE s.rowid IN (
	SELECT rowid FROM workflow_inbound_receipt_state INDEXED BY workflow_inbound_retention_delivered
	WHERE origin=?1 AND outcome='delivered' AND delivered_at<=?2
	UNION ALL
	SELECT rowid FROM workflow_inbound_receipt_state INDEXED BY workflow_inbound_retention_terminal
	WHERE origin=?1 AND outcome IN ('rejected','no_effect') AND terminal_at<=?2)
	AND terminal_at IS NOT NULL
	AND EXISTS (SELECT 1 FROM workflow_inbound_bindings b JOIN workflow_runtime_snapshots rt USING(session_id)
		JOIN workflow_session_claims c USING(session_id)
		WHERE b.session_id=s.session_id AND (b.origin,b.workflow,b.receipt)=(s.origin,s.workflow,s.receipt)
		AND c.generation='1' AND c.phase='released'
		AND json_extract(rt.header_json,'$.status') IN ('completed','failed','cancelled'))
	AND NOT EXISTS (SELECT 1 FROM workflow_session_claims c WHERE c.session_id=s.session_id AND c.phase<>'released')
	AND NOT EXISTS (SELECT 1 FROM workflow_attempt_proofs p WHERE p.session_id=s.session_id AND p.settled<>1)
	AND (CASE s.outcome
		WHEN 'no_effect' THEN NOT EXISTS (SELECT 1 FROM workflow_inbound_attempts a WHERE a.session_id=s.session_id)
		ELSE EXISTS (SELECT 1 FROM workflow_inbound_attempts a JOIN workflow_attempt_proofs p ON (p.session_id,p.attempt_id)=(a.session_id,a.attempt)
			WHERE a.session_id=s.session_id AND a.result=s.outcome AND p.settled=1) END)`)

@(private)
inbound_publish :: proc(db: rawptr, id: string, b: Inbound_Binding, encoded: string, at: tr.Instant) -> bool {
	stamp: [tr.TIMESTAMP_BYTES]u8
	now := tr.format_rfc3339(at, .Auto, &stamp)
	key := b.key
	witness := inbound_witness_of(b)
	return now != "" &&
		task_write(db, "INSERT INTO workflow_inbound_receipts(origin,workflow,receipt) VALUES(?1,?2,?3)", {key.origin,key.workflow,key.receipt}, 1) &&
		task_write(db, `INSERT INTO workflow_inbound_receipt_state(origin,workflow,receipt,session_id,created_at,outcome)
			VALUES(?1,?2,?3,?4,?5,'pending')`, {key.origin,key.workflow,key.receipt,id,at.seconds}, 1) &&
		task_write(db, `INSERT INTO workflow_runtime_snapshots(session_id,root_session_id,parent_session_id,header_json)
			VALUES(?1,?1,NULL,json_object('sessionId',?1,'rootSessionId',?1,'parentSessionId',NULL,'workflowId',?2,
			'status','created','failureKind',NULL,'createdAt',?3,'updatedAt',?3,'currentStepId',?4,
			'_rielaExecutionCount',0,'_rielaExecutionWitness',?5,'messages',json('[]')))`,
			{id,key.workflow,now,b.entry,"4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"}, 1) &&
		task_write(db, "INSERT INTO workflow_execution_owners(session_id,owner,workflow_name) VALUES(?1,?2,?3)", {id,sc.LOCAL_OWNER,key.workflow}, 1) &&
		task_write(db, "INSERT INTO workflow_execution_admissions(session_id,version,admission_json) VALUES(?1,1,?2)", {id,transmute([]u8)encoded}, 1) &&
		task_write(db, "INSERT INTO workflow_claim_protocol(session_id,version) VALUES(?1,1)", {id}, 1) &&
		task_write(db, "INSERT INTO workflow_session_claims(session_id,generation,owner,phase) VALUES(?1,'1',?2,'reserved')", {id,sc.LOCAL_OWNER}, 1) &&
		task_write(db, "INSERT INTO workflow_inbound_bindings(session_id,origin,workflow,receipt,binding,source,input,witness) VALUES(?1,?2,?3,?4,?5,?6,?7,?8)",
			{id,key.origin,key.workflow,key.receipt,encoded,b.source_bytes,b.input,string(witness[:])}, 1)
}

@(private)
inbound_prune :: proc(db: rawptr, origin: string, at: tr.Instant, before: i64) -> bool {
	if at.seconds < INBOUND_RETENTION_SECONDS {return true}
	if !task_write(db, "CREATE TEMP TABLE inbound_prunable(rowid INTEGER PRIMARY KEY, workflow TEXT NOT NULL, receipt TEXT NOT NULL)") ||
	   !task_write(db, INBOUND_PRUNE, {origin,at.seconds-INBOUND_RETENTION_SECONDS}) {return false}
	count, read := task_count(db, "SELECT count(*) FROM temp.inbound_prunable")
	if !read || count < 0 || count > before {return false}
	if !task_write(db, "DELETE FROM workflow_inbound_receipt_state WHERE rowid IN (SELECT rowid FROM temp.inbound_prunable)", nil, i32(count)) ||
	   !task_write(db, `DELETE FROM workflow_inbound_receipts WHERE origin=?1 AND (workflow,receipt) IN
			(SELECT workflow,receipt FROM temp.inbound_prunable)`, {origin}, i32(count)) {return false}
	after := inbound_claim_count(db, origin) or_return
	return after == before - count
}

@(private)
inbound_claim_count :: proc(db: rawptr, origin: string) -> (i64, bool) {
	return task_count(db, "SELECT COALESCE((SELECT count FROM workflow_inbound_receipt_counts WHERE origin=?1),0)", {origin})
}
