#+build darwin
package callstep

import "core:crypto/sha2"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "decide"

@(private)
CONVERSATION_SCHEMA :: "CREATE TABLE conversations (run_id INTEGER PRIMARY KEY CHECK(run_id>0), execution BLOB NOT NULL, ordinal INTEGER NOT NULL, serial INTEGER NOT NULL, kind INTEGER NOT NULL, vendor BLOB NOT NULL, scope BLOB NOT NULL, seal BLOB NOT NULL CHECK(length(seal)=32), confirmed INTEGER NOT NULL CHECK(confirmed IN (0,1))) STRICT"

MAX_VENDOR_ID :: 256
MAX_EXECUTION_ID :: 64

Execution_ID :: struct {
	run: u64,
	ordinal: u32,
	serial: u32,
}

Vendor_Event_Kind :: enum u8 {None, Claude_Success}
Vendor_Event :: struct {
	kind: Vendor_Event_Kind,
	length: u16,
	bytes: [MAX_VENDOR_ID]u8,
}

Conversation_Source :: struct {
	id: Execution_ID,
	event: Vendor_Event,
	seal: [32]u8,
}

Conversation_Scope :: struct {
	uid, device, inode: u64,
	caller: [MAX_BINDING_BYTES]u8,
	caller_len: u16,
	profile: [32]u8,
}

// Borrowed by the coordinator through confirmation. A CLI invocation owns
// and wipes this value. The worker only publishes an event after physical join.
Conversation :: struct {
	scope: Conversation_Scope,
	source: Conversation_Source,
	issued: Execution_ID,
	event: Vendor_Event,
}

wipe_conversation :: proc(c: ^Conversation) {
	mem.zero_explicit(c,size_of(Conversation))
}

vendor_id :: proc(event: ^Vendor_Event) -> string {
	if event.kind != .Claude_Success || event.length == 0 || int(event.length) > len(event.bytes) {return ""}
	text := string(event.bytes[:event.length])
	for c,i in transmute([]u8)text {
		if c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' {continue}
		if i == 0 || (c != '-' && c != '_') {return ""}
	}
	return text
}

@(private)
canonical_number :: proc(s: string, bound: u64) -> (u64,bool) {
	if len(s) == 0 || (len(s) > 1 && s[0] == '0') {return 0,false}
	n: u64
	for c in transmute([]u8)s {
		if c < '0' || c > '9' {return 0,false}
		digit := u64(c-'0')
		if digit > bound || n > (bound-digit)/10 {return 0,false}
		n = n*10 + digit
	}
	return n,true
}

parse_conversation_ids :: proc(execution, session: string) -> (Execution_ID,bool) {
	if len(execution) > MAX_EXECUTION_ID || len(session) > 19 {return {},false}
	id: Execution_ID
	if execution != "" {
		if !strings.has_prefix(execution,"call-") {return {},false}
		body := execution[5:]
		first := strings.index_byte(body,'-')
		if first < 0 {return {},false}
		run, rest := body[:first],body[first+1:]
		second := strings.index_byte(rest,'-')
		if second < 0 {return {},false}
		ordinal, serial := rest[:second],rest[second+1:]
		r, a := canonical_number(run,u64(max(i64)))
		o, b := canonical_number(ordinal,127)
		s, c := canonical_number(serial,MAX_STEP_BUDGET)
		if !a || !b || !c || r == 0 || s == 0 {return {},false}
		id = {r,u32(o),u32(s)}
	}
	if session != "" {
		r, ok := canonical_number(session,u64(max(i64)))
		if !ok || r == 0 || (id.run != 0 && r != id.run) {return {},false}
		id.run = r
	}
	return id,id.run != 0
}

execution_text :: proc(id: Execution_ID, dst: ^[MAX_EXECUTION_ID]u8) -> string {
	pos := copy(dst[:],"call-")
	for n,i in ([3]u64{id.run,u64(id.ordinal),u64(id.serial)}) {
		if i != 0 {dst[pos] = '-'; pos += 1}
		number: [20]u8
		at := len(number)
		value := n
		for {
			at -= 1
			number[at] = u8('0'+value%10)
			value /= 10
			if value == 0 {break}
		}
		pos += copy(dst[pos:],number[at:])
	}
	return string(dst[:pos])
}

@(private)
conversation_owner :: proc(root: Store_Root) -> (Conversation_Scope,bool) {
	st: posix.stat_t
	if !private_directory(root) || posix.fstat(posix.FD(root.fd),&st) != .OK {return {},false}
	return {uid=u64(st.st_uid),device=u64(st.st_dev),inode=u64(st.st_ino)},true
}

@(private)
scope_matches_owner :: proc(root: Store_Root, scope: ^Conversation_Scope) -> bool {
	here, ok := conversation_owner(root)
	return ok && here.uid == scope.uid && here.device == scope.device && here.inode == scope.inode
}

make_conversation_scope :: proc(root: Store_Root, caller: ^decide.Binding, executable, workdir, home, model: string) -> (Conversation_Scope,bool) {
	s, owned := conversation_owner(root)
	if !owned {return {},false}
	if caller != nil {
		length, ok := encode_binding(caller^,s.caller[:])
		if !ok {return {},false}
		s.caller_len = u16(length)
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	frame(&h,"noko/call-conversation/profile/v1")
	frame(&h,"claude-code")
	frame(&h,executable)
	frame(&h,workdir)
	frame(&h,home)
	frame(&h,model)
	frame(&h,"medium")
	sha2.final(&h,s.profile[:])
	return s,true
}

@(private)
scope_bytes :: proc(s: ^Conversation_Scope, dst: []u8) -> ([]u8,bool) {
	if int(s.caller_len) > len(s.caller) || len(dst) < 56+int(s.caller_len) {return nil,false}
	for n,i in ([3]u64{s.uid,s.device,s.inode}) {
		for j in 0..<8 {dst[8*i+j] = u8(n >> u64(56-8*j))}
	}
	n := 24+copy(dst[24:],s.profile[:])
	n += copy(dst[n:],s.caller[:s.caller_len])
	return dst[:n],true
}

@(private)
conversation_seal :: proc(execution, vendor: string, scope: []u8, receipt: [32]u8, confirmed: bool) -> (out: [32]u8) {
	h: sha2.Context_256
	sha2.init_256(&h)
	frame(&h,"noko/call-conversation/v1")
	frame(&h,execution)
	frame(&h,"claude-success")
	frame(&h,vendor)
	frame(&h,string(scope))
	digest := receipt
	frame(&h,string(digest[:]))
	frame(&h,"confirmed" if confirmed else "pending")
	sha2.final(&h,out[:])
	return
}

@(private)
column_blob :: proc(stmt: rawptr, col: i32, limit: int) -> ([]u8,bool) {
	if sqlite3_column_type(stmt,col) != SQLITE_BLOB {return nil,false}
	n := int(sqlite3_column_bytes(stmt,col))
	if n < 1 || n > limit {return nil,false}
	ptr := ([^]u8)(sqlite3_column_blob(stmt,col))
	if ptr == nil {return nil,false}
	return ptr[:n],true
}

@(private)
write_conversation :: proc(db: rawptr, run_id: u64, c: ^Conversation, receipt: [32]u8) -> Error {
	if c.issued.run != run_id || c.issued.serial == 0 {return .Refused}
	vendor := vendor_id(&c.event)
	if vendor == "" {return .Refused}
	scope: [56+MAX_BINDING_BYTES]u8
	data, ok := scope_bytes(&c.scope,scope[:])
	if !ok {return .Refused}
	execution_buf: [MAX_EXECUTION_ID]u8
	exec := execution_text(c.issued,&execution_buf)
	digest := conversation_seal(exec,vendor,data,receipt,false)
	return sql_run(db,"INSERT INTO conversations(run_id,execution,ordinal,serial,kind,vendor,scope,seal,confirmed) VALUES(?1,?2,?3,?4,1,?5,?6,?7,0)",
		{i64(run_id),transmute([]u8)exec,i64(c.issued.ordinal),i64(c.issued.serial),transmute([]u8)vendor,data,digest[:]})
}

// Reads both rows in the caller's transaction. The only retained copy is in
// out, which belongs to the caller and is wiped on every failure path.
@(private)
read_conversation :: proc(db: rawptr, wanted: Execution_ID, scope: Conversation_Scope, binding, output: []u8,
                              confirmed: bool, out: ^Conversation_Source, actual_receipt: ^[32]u8 = nil) -> (err: Error) {
	receipt: [32]u8
	row := store_read(db,wanted.run,binding,output,true,&receipt) or_return
	if row.phase != .Terminal || row.status != .Completed || row.issues != 1 || !row.has_output {return .Refused}
	stmt := sql_prepare(db,"SELECT execution,ordinal,serial,kind,vendor,scope,seal,confirmed FROM conversations WHERE run_id=?1",
		{i64(wanted.run)}) or_return
	defer if stmt != nil {_ = sqlite3_finalize(stmt)}
	if sqlite3_step(stmt) != SQLITE_ROW {return .Refused}
	for col in ([?]i32{1,2,3,7}) {
		if sqlite3_column_type(stmt,col) != SQLITE_INTEGER {return .Corrupt}
	}
	ordinal, serial := sqlite3_column_int64(stmt,1), sqlite3_column_int64(stmt,2)
	if ordinal < 0 || ordinal > 127 || serial <= 0 || serial > MAX_STEP_BUDGET ||
	   sqlite3_column_int64(stmt,3) != i64(Vendor_Event_Kind.Claude_Success) ||
	   sqlite3_column_int64(stmt,7) != i64(int(confirmed)) {return .Refused}
	id := Execution_ID{wanted.run,u32(ordinal),u32(serial)}
	if wanted.serial != 0 && wanted != id {return .Refused}
	text: [MAX_EXECUTION_ID]u8
	exec := execution_text(id,&text)
	stored_execution, exec_ok := column_blob(stmt,0,MAX_EXECUTION_ID)
	vendor, vendor_ok := column_blob(stmt,4,MAX_VENDOR_ID)
	stored_scope, scope_ok := column_blob(stmt,5,56+MAX_BINDING_BYTES)
	stored_seal, seal_ok := column_blob(stmt,6,32)
	scope_copy := scope
	scope_buf: [56+MAX_BINDING_BYTES]u8
	data, fits := scope_bytes(&scope_copy,scope_buf[:])
	if !exec_ok || !vendor_ok || !scope_ok || !seal_ok || !fits || string(stored_execution) != exec ||
	   string(stored_scope) != string(data) {return .Refused}
	candidate := Conversation_Source{id=id,event={kind=.Claude_Success,length=u16(len(vendor))}}
	defer _ = mem.zero_explicit(&candidate,size_of(candidate))
	copy(candidate.event.bytes[:],vendor)
	secret := vendor_id(&candidate.event)
	if secret == "" || strings.contains(string(output[:row.length]),secret) {return .Refused}
	digest := conversation_seal(exec,secret,data,receipt,confirmed)
	if string(stored_seal) != string(digest[:]) {return .Corrupt}
	if sqlite3_step(stmt) != SQLITE_DONE {return .Corrupt}
	closing := stmt
	stmt = nil
	if rc := sqlite3_finalize(closing); rc != SQLITE_OK {return sql_status(rc)}
	count := sql_count(db,"SELECT count(*) FROM conversations WHERE execution=?1",{transmute([]u8)exec}) or_return
	if count != 1 {return .Refused}
	candidate.seal = digest
	out^ = candidate
	if actual_receipt != nil {actual_receipt^ = receipt}
	return .None
}

lookup_conversation :: proc(root: Store_Root, id: Execution_ID, binding: decide.Binding, c: ^Conversation) -> Error {
	if c == nil || id.run == 0 || id.run > u64(max(i64)) || binding.route != .Agent ||
	   !scope_matches_owner(root,&c.scope) {return .Refused}
	encoded: [MAX_BINDING_BYTES]u8
	len_, ok := encode_binding(binding,encoded[:])
	if !ok {return .Refused}
	db := open_store(root,.Existing) or_return
	readback: [MAX_OUTPUT]u8
	defer _ = mem.zero_explicit(raw_data(readback[:]),len(readback))
	candidate: Conversation_Source
	defer _ = mem.zero_explicit(&candidate,size_of(candidate))
	status := sql_run(db,"BEGIN")
	if status == .None {
		status = read_conversation(db,id,c.scope,encoded[:len_],readback[:],true,&candidate)
		closed_tx := sql_run(db,"COMMIT" if status == .None else "ROLLBACK")
		if status == .None {status = closed_tx}
	}
	closed := close_store(db)
	if status != .None {return status}
	if closed != .None {return closed}
	if candidate.id.ordinal != binding.ordinal {return .Refused}
	c.source = candidate
	return .None
}

@(private)
confirm_conversation :: proc(db: rawptr, c: ^Conversation, binding, readback: []u8) -> (err: Error) {
	sql_run(db,"BEGIN IMMEDIATE") or_return
	defer if err != .None {_ = sql_run(db,"ROLLBACK")}
	pending: Conversation_Source
	defer _ = mem.zero_explicit(&pending,size_of(pending))
	receipt: [32]u8
	read_conversation(db,c.issued,c.scope,binding,readback,false,&pending,&receipt) or_return
	if pending.event != c.event {return .Corrupt}
	text: [MAX_EXECUTION_ID]u8
	exec := execution_text(c.issued,&text)
	scope_buf: [56+MAX_BINDING_BYTES]u8
	scope, ok := scope_bytes(&c.scope,scope_buf[:])
	if !ok {return .Refused}
	confirmed := conversation_seal(exec,vendor_id(&pending.event),scope,receipt,true)
	sql_run(db,"UPDATE conversations SET confirmed=1,seal=?1 WHERE run_id=?2 AND confirmed=0 AND seal=?3",
		{confirmed[:],i64(c.issued.run),pending.seal[:]}) or_return
	if sqlite3_changes(db) != 1 {return .Corrupt}
	return sql_run(db,"COMMIT")
}
