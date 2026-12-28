#+build darwin
package delegatestore

import wb "../../workboard"

import delegate "../"
import "../../agentaccess"
import "core:strings"

@(private)
LAUNCH_SCHEMA :: "CREATE TABLE launch_evidence(id TEXT PRIMARY KEY REFERENCES drones(id), grant BLOB NOT NULL) STRICT"

Launch_Mode :: enum u8 {Invalid, Direct, Hosted, Detached}
Launch_Grant :: struct {
	binding: delegate.Topic_Binding,
	executable, home, work: delegate.Topic_File,
	generated_work: bool,
	mode: Launch_Mode,
	route: u64,
	explicit: bool,
}

// Fixed little-endian header, then exact length-prefixed strings. Format one
// is specific to the ordinary local send operation.
@(private)
GRANT_FORMAT :: 1
@(private)
GRANT_WORDS :: 20
@(private)
GRANT_TEXTS :: 7
@(private)
MAX_GRANT :: 2 * 1024 * 1024

@(private)
put_word :: proc(out: []u8, value: u64) {
	for i in 0 ..< 8 {out[i] = u8(value >> uint(8 * i))}
}

@(private)
word_at :: proc(data: string, index: int) -> (value: u64) {
	for i in 0 ..< 8 {value |= u64(data[8 * index + i]) << uint(8 * i)}
	return
}

// Borrowed through the caller's next temporary allocator reset.
@(private)
encode_grant :: proc(r: Record, l: Launch, grant: Launch_Grant) -> (string, delegate.Topic_Reason) {
	if r.id == "" || r.deadline_ms <= 0 {return "", .Invalid_Grant}
	b := grant.binding
	words := [GRANT_WORDS]u64{
		GRANT_FORMAT, u64(grant.explicit), u64(b.mode), b.app.device, b.app.inode,
		b.directory.device, b.directory.inode, b.bot, b.revision, u64(grant.mode),
		u64(grant.generated_work), grant.route, grant.executable.device, grant.executable.inode,
		grant.home.device, grant.home.inode, grant.work.device, grant.work.inode,
		u64(r.deadline_ms), u64(r.agent),
	}
	texts := [GRANT_TEXTS]string{r.id, r.topic, r.working_dir, r.model, l.text, l.executable, l.home}
	size := 8 * (len(words) + 2 + len(texts))
	for text in texts {
		if len(text) > MAX_GRANT - size || strings.contains(text, "\x00") {return "", .Invalid_Grant}
		size += len(text)
	}
	data, err := make([]u8, size, context.temp_allocator)
	if err != nil {return "", .Out_Of_Memory}
	for value, i in words {put_word(data[8*i:], value)}
	at := 8 * len(words)
	put_word(data[at:], u64(r.access.level))
	put_word(data[at+8:], u64(r.access.source))
	at += 16
	for text in texts {
		put_word(data[at:], u64(len(text)))
		at += 8
		at += copy(data[at:], text)
	}
	return string(data), .Allowed
}

@(private)
decode_grant :: proc(raw: string) -> (Launch_Grant, bool) {
	if len(raw) < 8 * (GRANT_WORDS + 2) || len(raw) > MAX_GRANT {return {}, false}
	v: [GRANT_WORDS]u64
	for &value, i in v {value = word_at(raw, i)}
	if v[0] != GRANT_FORMAT || v[1] != 1 || v[2] == 0 || v[2] > u64(max(delegate.Topic_Mode)) ||
	   v[7] == 0 || v[9] == 0 || v[9] > u64(max(Launch_Mode)) || v[10] > 1 ||
	   v[18] == 0 || v[18] > u64(max(i64)) || v[19] > u64(max(delegate.Agent)) ||
	   word_at(raw, GRANT_WORDS) > u64(max(agentaccess.Level)) ||
	   word_at(raw, GRANT_WORDS + 1) > u64(max(agentaccess.Source)) {
		return {}, false
	}
	mode := delegate.Topic_Mode(v[2])
	if (mode == .Pristine) != (v[8] == 0) {return {}, false}
	at := 8 * (GRANT_WORDS + 2)
	for _ in 0 ..< GRANT_TEXTS {
		if len(raw) - at < 8 {return {}, false}
		size := word_at(raw[at:], 0)
		at += 8
		if size > u64(len(raw) - at) {return {}, false}
		at += int(size)
	}
	if at != len(raw) {return {}, false}
	return Launch_Grant{
		binding = {{v[3], v[4]}, {v[5], v[6]}, v[7], v[8], mode},
		executable = {v[12], v[13]}, home = {v[14], v[15]}, work = {v[16], v[17]},
		mode = Launch_Mode(v[9]), generated_work = v[10] == 1, route = v[11], explicit = true,
	}, true
}

@(private)
read_grant :: proc(s: ^Store, id: string, allocation: ^bool = nil) -> (raw: string, status: Status) {
	if s.version < SCHEMA_VERSION {return "", .Not_Found}
	stmt := prepare(s.db, "SELECT grant FROM launch_evidence WHERE id=? AND length(grant)<=2097152", {id}) or_return
	defer _ = sqlite3_finalize(stmt)
	next_row(stmt) or_return
	return blob_at(stmt, 0, allocation)
}

@(private)
grant_row :: proc(s: ^Store, id: string, allocation: ^bool) -> (r: Record, launch: Launch, status: Status) {
	// The public read clamps malformed columns for display. Authority must
	// never use those clamped values.
	stmt := prepare(s.db, "SELECT " + COLUMNS + " FROM drones WHERE id=? AND agent BETWEEN 0 AND ?" +
		" AND access_level BETWEEN 0 AND ? AND access_source BETWEEN 0 AND ? AND state BETWEEN 0 AND ?" +
		" AND cancel_requested IN (0,1) AND deadline_ms>0",
		{id, i64(max(delegate.Agent)), i64(max(agentaccess.Level)), i64(max(agentaccess.Source)), i64(max(delegate.State))}) or_return
	defer _ = sqlite3_finalize(stmt)
	next_row(stmt) or_return
	r = read_record(stmt, allocation) or_return
	launch = read_launch(s, id, allocation) or_return
	return r, launch, .Ok
}


 // Recheck an immutable direct-admission row against the completed turn. The
 // caller holds its topic authority fence and compares the exact recorded input.
completed_admission :: proc(s: ^Store, id, topic, message: string, binding: delegate.Topic_Binding) -> (wb.Digest, bool) {
	raw, got := read_grant(s, id)
	if got != .Ok {return {}, false}
	grant, valid := decode_grant(raw)
	if !valid || grant.mode != .Direct || grant.binding != binding {return {}, false}
	allocation := false
	r, l, status := grant_row(s, id, &allocation)
	if status != .Ok || allocation || r.state != .Completed || r.cancel_requested || r.topic != topic || l.text != message {
		return {}, false
	}
	reencoded, why := encode_grant(r, l, grant)
	if why != .Allowed || reencoded != raw {return {}, false}
	return wb.sha256(transmute([]u8)raw), true
}
