#+build darwin
package cache

// Typed cache operations. Each validates store-independent input first, then
// works inside one immediate transaction that publishes only on success.

import policy "../cachepolicy"
import "core:mem"
import "core:slice"
import "core:strings"

@(private)
MAXIMUM_TIME_MS :: 253_402_300_799_999

@(private)
Row :: struct {
	exists:      bool,
	scope:       string, // stored spelling
	key:         string,
	fetched:     i64,
	revision:    string,
	bytes:       i64,
	protect:     bool,
	payload_len: i64,
}

@(private)
MATCH :: " WHERE cache_nfc(scope)=cache_nfc(?1) AND cache_nfc(key)=cache_nfc(?2)"

@(private)
flag_value :: proc(flag: bool) -> i64 {
	return 1 if flag else 0
}

@(private)
read_row :: proc(db: rawptr, scope, key: string) -> (row: Row, err: Error) {
	stmt := prepare(db, "SELECT scope,key,fetched_ms,revision,byte_count,protected,length(CAST(payload_json AS BLOB)) FROM cache_entries" + MATCH, scope, key) or_return
	defer finalize(stmt)
	found := step(stmt) or_return
	if !found {
		return
	}
	row.exists = true
	row.scope = column_string(stmt, 0) or_return
	row.key = column_string(stmt, 1) or_return
	row.fetched = column_int(stmt, 2) or_return
	row.revision = column_string(stmt, 3) or_return
	row.bytes = column_int(stmt, 4) or_return
	flag := column_int(stmt, 5) or_return
	row.protect = flag != 0
	row.payload_len = column_int(stmt, 6) or_return
	if row.fetched < 0 || row.fetched > MAXIMUM_TIME_MS || row.bytes < 0 {
		return row, .Foreign_Database
	}
	return
}

@(private)
read_payload :: proc(db: rawptr, scope, key: string) -> (payload: string, err: Error) {
	stmt := prepare(db, "SELECT payload_json FROM cache_entries" + MATCH, scope, key) or_return
	defer finalize(stmt)
	found := step(stmt) or_return
	if !found {
		return "", .Foreign_Database
	}
	raw := column_string(stmt, 0) or_return
	value, ok := policy.parse(raw)
	if !ok {
		return "", .Foreign_Database
	}
	return policy.canonical(value), .None
}

@(private)
entry_of :: proc(scope, key: string, row: Row, limits: Policy) -> Entry {
	return Entry {
		key = strings.clone(key),
		scope = strings.clone(scope),
		revision = row.revision,
		fetched_at = policy.format_ms(row.fetched),
		expires_at = policy.format_ms(row.fetched + limits.ttl_seconds * 1000),
		byte_count = row.bytes,
		protect = row.protect,
	}
}

@(private)
read_policy :: proc(db: rawptr) -> (limits: Policy, err: Error) {
	limits.ttl_seconds = query_int(db, "SELECT ttl_seconds FROM cache_policy WHERE id=1") or_return
	limits.max_bytes = query_int(db, "SELECT max_bytes FROM cache_policy WHERE id=1") or_return
	if !policy.policy_valid(limits) {
		return limits, .Foreign_Database
	}
	return
}

@(private)
expire :: proc(db: rawptr, limits: Policy, now_ms: i64) -> (count: i64, err: Error) {
	return execute(db, "DELETE FROM cache_entries WHERE fetched_ms<=?1", policy.expiry_cutoff(now_ms, limits.ttl_seconds))
}

@(private)
evict :: proc(db: rawptr, limits: Policy) -> (count: i64, err: Error) {
	rows: [dynamic]policy.Row_Rank
	total: i64
	{
		stmt := prepare(db, "SELECT access_seq,scope,key,byte_count,protected FROM cache_entries") or_return
		defer finalize(stmt)
		for {
			found := step(stmt) or_return
			if !found {
				break
			}
			row: policy.Row_Rank
			row.seq = column_int(stmt, 0) or_return
			row.scope = column_string(stmt, 1) or_return
			row.key = column_string(stmt, 2) or_return
			row.bytes = column_int(stmt, 3) or_return
			flag := column_int(stmt, 4) or_return
			row.protected = flag != 0
			if row.bytes < 0 || row.bytes > max(i64) - total {
				return 0, .Foreign_Database
			}
			total += row.bytes
			append(&rows, row)
		}
	}
	for {
		index, decision := policy.next_victim(rows[:], total, limits.max_bytes)
		switch decision {
		case .Within:
			return count, .None
		case .Protected_Full:
			return count, .Protected_Capacity
		case .Evict:
		}
		victim := rows[index]
		_ = execute(db, "DELETE FROM cache_entries WHERE scope=?1 AND key=?2", victim.scope, victim.key) or_return
		total -= victim.bytes
		unordered_remove(&rows, index)
		count += 1
	}
}

@(private)
read_stats :: proc(db: rawptr, limits: Policy, expired_count, evicted_count: i64) -> (stats: Stats, err: Error) {
	stats.entry_count = query_int(db, "SELECT count(*) FROM cache_entries") or_return
	stats.byte_count = query_int(db, "SELECT coalesce(sum(byte_count),0) FROM cache_entries") or_return
	stats.protected_byte_count = query_int(db, "SELECT coalesce(sum(CASE WHEN protected=1 THEN byte_count ELSE 0 END),0) FROM cache_entries") or_return
	stats.expired_count = expired_count
	stats.evicted_count = evicted_count
	stats.policy = limits
	return
}

@(private)
next_sequence :: proc(db: rawptr) -> (n: i64, err: Error) {
	n = query_int(db, "SELECT sequence FROM cache_policy WHERE id=1") or_return
	if n < 0 || n == max(i64) {
		return 0, .Invalid
	}
	n += 1
	_ = execute(db, "UPDATE cache_policy SET sequence=?1 WHERE id=1", n) or_return
	return
}

@(private)
bounded :: proc(result: Result, limit: i64) -> Error {
	return .Oversized if i64(len(encode_result(result))) > limit else .None
}

// Nonempty unless allowed, at most 1024 and unique after composition.
@(private)
check_batch :: proc(scope: string, keys: []string, allow_empty: bool) -> Error {
	if !policy.valid_name(scope, 512) || len(keys) > policy.MAX_BATCH || (!allow_empty && len(keys) == 0) {
		return .Invalid
	}
	seen: map[string]bool
	for key in keys {
		if !policy.valid_name(key, 1024) {
			return .Invalid
		}
		composed, converted := nfc(key)
		if !converted {
			return .Io
		}
		if composed in seen {
			return .Invalid
		}
		seen[composed] = true
	}
	return .None
}

// The arena of one operation and the latched allocator that fills it.
@(private)
start :: proc(store: Store, allocator: mem.Allocator) -> (^Arena, mem.Allocator) {
	arena := arena_make(allocator)
	if arena == nil {
		return nil, mem.nil_allocator()
	}
	backing := arena_allocator(arena)
	when CACHE_FAULTS {
		if store.probe != nil {
			store.probe.inner = backing
			backing = {probe_proc, store.probe}
		}
	}
	// lifetime: the latch lives in the arena, so it outlives every allocation.
	arena.latch = {backing = backing}
	return arena, policy.latch_allocator(&arena.latch)
}

// Any failed allocation may have shortened a parsed document, a key or a result,
// so it decides over whatever the operation concluded from them.
@(private)
settled :: proc(arena: ^Arena, err: Error) -> Error {
	return .Io if arena.latch.failed else err
}

// One per-operation scratch array, checked before it is indexed. The arrays share
// arena blocks, so fault builds name the array to refuse.
@(private)
scratch_array :: proc(store: Store, $T: typeid, count: int, point: Fault) -> (out: []T, ok: bool) {
	when CACHE_FAULTS {
		if store.fault == point {
			return nil, false
		}
	}
	made, err := make([]T, count)
	if err != nil || len(made) != count {
		return nil, false
	}
	return made, true
}

// ---- reference snapshots

@(private)
References :: struct {
	order:    []string, // composed keys in binary order
	revision: map[string]string,
}

@(private)
Node :: struct {
	value: policy.Value,
	depth: int,
}

@(private)
collect_references :: proc(text, scope: string) -> (refs: References, err: Error) {
	snapshot, ok := policy.parse(text)
	if !ok || (snapshot.kind != .Object && snapshot.kind != .Array) {
		return refs, .Invalid
	}
	wanted, wanted_ok := nfc(scope)
	if !wanted_ok {
		return refs, .Io
	}
	stack: [dynamic]Node
	append(&stack, Node{snapshot, 0})
	order: [dynamic]string
	nodes := 0
	for len(stack) > 0 {
		node := pop(&stack)
		nodes += 1
		if node.depth > policy.MAX_REFERENCE_DEPTH || nodes > policy.MAX_NODES {
			return refs, .Invalid
		}
		value := node.value
		#partial switch value.kind {
		case .Object:
			key, has_key := policy.member(value, "key")
			revision, has_revision := policy.member(value, "revision")
			if !has_key || !has_revision {
				for m in policy.sorted_members(value.members) {
					append(&stack, Node{m.value, node.depth + 1})
				}
				continue
			}
			other, has_scope := policy.member(value, "scope")
			if has_scope && other.kind == .String {
				theirs, converted := nfc(other.text)
				if !converted {
					return refs, .Io
				}
				if theirs != wanted {
					continue
				}
			}
			if key.kind != .String || revision.kind != .String || !policy.valid_name(key.text, 1024) || !policy.valid_revision(revision.text) {
				return refs, .Invalid
			}
			composed, converted := nfc(key.text)
			if !converted {
				return refs, .Io
			}
			if old, found := refs.revision[composed]; found {
				if old != revision.text {
					return refs, .Revision_Conflict
				}
				continue
			}
			refs.revision[composed] = revision.text
			append(&order, composed)
			if len(order) > policy.MAX_REFERENCES {
				return refs, .Invalid
			}
		case .Array:
			for item in value.items {
				append(&stack, Node{item, node.depth + 1})
			}
		}
	}
	slice.sort(order[:])
	refs.order = order[:]
	return
}

@(private)
reconcile_rows :: proc(db: rawptr, scope: string, refs: References, out: ^[dynamic]Lookup) -> Error {
	for key in refs.order {
		row := read_row(db, scope, key) or_return
		if policy.check_revision(row.exists, row.revision, refs.revision[key], true) == .Conflict {
			return .Revision_Conflict
		}
	}
	Held :: struct {
		key:     string,
		protect: bool,
	}
	rows: [dynamic]Held
	{
		stmt := prepare(db, "SELECT key,protected FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) ORDER BY key", scope) or_return
		defer finalize(stmt)
		for {
			found := step(stmt) or_return
			if !found {
				break
			}
			key := column_string(stmt, 0) or_return
			flag := column_int(stmt, 1) or_return
			append(&rows, Held{key, flag != 0})
		}
	}
	for row in rows {
		composed, converted := nfc(row.key)
		if !converted {
			return .Io
		}
		desired := composed in refs.revision
		if desired != row.protect {
			_ = execute(db, "UPDATE cache_entries SET protected=?3" + MATCH, scope, row.key, flag_value(desired)) or_return
			append(out, Lookup{key = row.key, status = "protected" if desired else "released"})
		}
	}
	for key in refs.order {
		row := read_row(db, scope, key) or_return
		if !row.exists {
			append(out, Lookup{key = key, status = "missing", reason = "notFound"})
		}
	}
	return .None
}

// ---- configure and prune

@(private)
apply_policy :: proc(db: rawptr, change: Maybe(Policy), now_ms: i64, out: ^Result) -> Error {
	limits := read_policy(db) or_return
	expired_count := expire(db, limits, now_ms) or_return
	if next, ok := change.?; ok {
		_ = execute(db, "UPDATE cache_policy SET ttl_seconds=?1,max_bytes=?2 WHERE id=1", next.ttl_seconds, next.max_bytes) or_return
		limits = next
		more := expire(db, limits, now_ms) or_return
		expired_count += more
	}
	evicted := evict(db, limits) or_return
	out.stats = read_stats(db, limits, expired_count, evicted) or_return
	return bounded(out^, MAXIMUM_FRAME_BYTES)
}

@(private)
run_policy :: proc(store: Store, id: string, change: Maybe(Policy), now_ms: i64, out: ^Result) -> Error {
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_policy(conn.db, change, now_ms, out))
}

configure :: proc(store: Store, id: string, limits: Policy, now_ms: i64, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.policy_valid(limits) || !policy.valid_id(id, false) || now_ms < 0 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_policy(store, id, limits, now_ms, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

prune :: proc(store: Store, id: string, now_ms: i64, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_policy(store, id, nil, now_ms, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

// ---- put

@(private)
Prepared :: struct {
	source:   Put,
	fetched:  i64,
	payload:  string,
	bytes:    i64,
	revision: policy.Revision,
}

@(private)
prepare_put :: proc(entry: Put) -> (p: Prepared, err: Error) {
	fetched, time_ok := policy.parse_rfc3339(entry.fetched_at)
	value, payload_ok := policy.parse(entry.payload)
	if !time_ok || !payload_ok {
		return p, .Invalid
	}
	return Prepared{source = entry, fetched = fetched, payload = policy.canonical(value)}, .None
}

@(private)
charge :: proc(p: Prepared, scope: string) -> i64 {
	return i64(len(p.payload)) + i64(len(p.source.key)) + i64(len(scope)) + policy.ROW_OVERHEAD
}

// Store one prepared row under its stored spelling. Protection only grows.
@(private)
write_row :: proc(db: rawptr, scope: string, p: Prepared, revision: string, seq: i64) -> Error {
	row := read_row(db, scope, p.source.key) or_return
	stored_scope := row.scope if row.exists else scope
	stored_key := row.key if row.exists else p.source.key
	_ = execute(
		db,
		"INSERT INTO cache_entries(scope,key,payload_json,fetched_ms,revision,byte_count,access_seq,protected) VALUES(?1,?2,?3,?4,?5,?6,?7,?8) ON CONFLICT(scope,key) DO UPDATE SET payload_json=excluded.payload_json,fetched_ms=excluded.fetched_ms,revision=excluded.revision,byte_count=excluded.byte_count,access_seq=excluded.access_seq,protected=max(cache_entries.protected,excluded.protected)",
		stored_scope,
		stored_key,
		p.payload,
		p.fetched,
		revision,
		p.bytes,
		seq,
		flag_value(p.source.protect),
	) or_return
	return .None
}

// The two lists a batch grows, each appended in one procedure so that a fault
// build can refuse the growth of one. A lost element latches the arena, so
// nothing of the batch is committed.
@(private)
accept_row :: proc(accepted: ^[dynamic]Prepared, p: Prepared) {
	append(accepted, p)
}

@(private)
report_stored :: proc(results: ^[dynamic]Lookup, row: Lookup) {
	append(results, row)
}

@(private)
apply_put :: proc(db: rawptr, scope: string, prepared: []Prepared, now_ms: i64, refs: Maybe(References), skip_newer: bool, out: ^Result) -> Error {
	limits := read_policy(db) or_return
	results: [dynamic]Lookup
	accepted: [dynamic]Prepared
	total: i64
	for item in prepared {
		p := item
		if !policy.fetched_admissible(p.fetched, now_ms, limits.ttl_seconds) {
			return .Invalid
		}
		row := read_row(db, scope, p.source.key) or_return
		if row.exists && !policy.replaces(row.fetched, p.fetched) {
			if !skip_newer {
				return .Invalid
			}
			append(&results, Lookup{key = strings.clone(p.source.key), status = "skipped", reason = "newerEntry"})
			continue
		}
		p.bytes = charge(p, scope)
		total += p.bytes
		if total > min(limits.max_bytes, MAXIMUM_FRAME_BYTES) {
			return .Oversized
		}
		b := strings.builder_make()
		strings.write_string(&b, `{"fetchedAt":`)
		policy.write_string(&b, policy.format_ms(p.fetched))
		strings.write_string(&b, `,"key":`)
		policy.write_string(&b, p.source.key)
		strings.write_string(&b, `,"payload":`)
		strings.write_string(&b, p.payload)
		strings.write_byte(&b, '}')
		p.revision = policy.content_revision(scope, strings.to_string(b))
		accept_row(&accepted, p)
	}
	expired_count := expire(db, limits, now_ms) or_return
	if retained, ok := refs.?; ok {
		released: [dynamic]Lookup
		reconcile_rows(db, scope, retained, &released) or_return
	}
	protected_batch: i64
	for item in accepted {
		p := item
		seq := next_sequence(db) or_return
		write_row(db, scope, p, string(p.revision[:]), seq) or_return
		row := read_row(db, scope, p.source.key) or_return
		if row.protect {
			protected_batch += row.bytes
		}
		report_stored(&results, Lookup{key = strings.clone(p.source.key), status = "stored", has_entry = true, entry = entry_of(scope, p.source.key, row, limits)})
	}
	protected_total := query_int(db, "SELECT coalesce(sum(byte_count),0) FROM cache_entries WHERE protected=1") or_return
	if !policy.protected_fits(protected_total, protected_batch, total, limits.max_bytes) {
		return .Protected_Capacity
	}
	evicted := evict(db, limits) or_return
	out.results = results[:]
	out.stats = read_stats(db, limits, expired_count, evicted) or_return
	return bounded(out^, MAXIMUM_FRAME_BYTES)
}

@(private)
run_put :: proc(store: Store, id, scope: string, entries: []Put, now_ms: i64, references: Maybe(string), skip_newer: bool, out: ^Result) -> Error {
	names, named := scratch_array(store, string, len(entries), .Refuse_First_Array)
	if !named {
		return .Io
	}
	for entry, i in entries {
		names[i] = entry.key
	}
	check_batch(scope, names, false) or_return
	refs: Maybe(References)
	if text, ok := references.?; ok {
		refs = collect_references(text, scope) or_return
	}
	prepared, held := scratch_array(store, Prepared, len(entries), .Refuse_Second_Array)
	if !held {
		return .Io
	}
	for entry, i in entries {
		prepared[i] = prepare_put(entry) or_return
	}
	// An incomplete snapshot or payload never reaches the store.
	if out.arena.latch.failed {
		return .Io
	}
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_put(conn.db, scope, prepared, now_ms, refs, skip_newer, out))
}

// Insert a batch atomically. references is an optional snapshot document.
put :: proc(store: Store, id, scope: string, entries: []Put, now_ms: i64, references: Maybe(string) = nil, skip_newer := false, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_put(store, id, scope, entries, now_ms, references, skip_newer, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

// ---- keys and get

@(private)
apply_keys :: proc(db: rawptr, scope: string, limit: int, out: ^Keys) -> Error {
	listed: [dynamic]string
	{
		stmt := prepare(db, "SELECT key FROM cache_entries WHERE cache_nfc(scope)=cache_nfc(?1) ORDER BY key LIMIT ?2", scope, i64(limit)) or_return
		defer finalize(stmt)
		for {
			found := step(stmt) or_return
			if !found {
				break
			}
			key := column_string(stmt, 0) or_return
			append(&listed, key)
		}
	}
	out.keys = listed[:]
	return .Oversized if len(encode_keys(out^)) > MAXIMUM_FRAME_BYTES else .None
}

@(private)
run_keys :: proc(store: Store, id, scope: string, limit: int, out: ^Keys) -> Error {
	conn := open_conn(store, id, policy.reserved_name(id), nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_keys(conn.db, scope, limit, out))
}

// Enumerate keys without changing access order or expiring rows.
keys :: proc(store: Store, id, scope: string, limit := 1000, allocator := context.allocator) -> (result: Keys, err: Error) {
	if !policy.valid_id(id, true) || !policy.valid_name(scope, 512) || limit < 1 || limit > 1000 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_keys(store, id, scope, limit, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_keys(&result)
	}
	return
}

@(private)
apply_get :: proc(db: rawptr, scope: string, wanted: []string, now_ms, max_bytes: i64, touch: bool, out: ^Result) -> Error {
	limits := read_policy(db) or_return
	results: [dynamic]Lookup
	used: i64
	for key in wanted {
		row := read_row(db, scope, key) or_return
		item := Lookup{key = strings.clone(key), status = "miss"}
		switch {
		case !row.exists:
			item.reason = "notFound"
		case policy.expired(row.fetched, now_ms, limits.ttl_seconds):
			item.reason = "expired"
		case:
			size := max(row.bytes, row.payload_len)
			if size > max_bytes - used {
				return .Oversized
			}
			used += size
			item.status = "hit"
			item.has_entry = true
			item.entry = entry_of(scope, key, row, limits)
			item.entry.payload = read_payload(db, scope, key) or_return
			if touch {
				seq := next_sequence(db) or_return
				_ = execute(db, "UPDATE cache_entries SET access_seq=?3" + MATCH, scope, key, seq) or_return
			}
		}
		append(&results, item)
	}
	expired_count := expire(db, limits, now_ms) or_return
	out.results = results[:]
	out.stats = read_stats(db, limits, expired_count, 0) or_return
	return bounded(out^, max_bytes)
}

@(private)
run_get :: proc(store: Store, id, scope: string, wanted: []string, now_ms, max_bytes: i64, touch: bool, out: ^Result) -> Error {
	check_batch(scope, wanted, true) or_return
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_get(conn.db, scope, wanted, now_ms, max_bytes, touch, out))
}

// Read a batch in request order. touch updates eviction order, never TTL.
get :: proc(store: Store, id, scope: string, wanted: []string, now_ms: i64, max_bytes: i64 = MAXIMUM_FRAME_BYTES, touch := true, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 || max_bytes < 1 || max_bytes > MAXIMUM_FRAME_BYTES {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_get(store, id, scope, wanted, now_ms, max_bytes, touch, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

// ---- revision checked mutations

@(private)
apply_delete :: proc(db: rawptr, scope: string, entries: []Reference, now_ms: i64, out: ^Result) -> Error {
	limits := read_policy(db) or_return
	expired_count := expire(db, limits, now_ms) or_return
	for entry in entries {
		row := read_row(db, scope, entry.key) or_return
		switch policy.check_revision(row.exists, row.revision, entry.revision, true) {
		case .Conflict:
			return .Revision_Conflict
		case .Skip:
		case .Apply:
			changed := execute(db, "DELETE FROM cache_entries" + MATCH, scope, entry.key) or_return
			out.deleted_count += changed
		}
	}
	out.stats = read_stats(db, limits, expired_count, 0) or_return
	return bounded(out^, MAXIMUM_FRAME_BYTES)
}

@(private)
check_revisions :: proc(scope: string, names, revisions: []string) -> Error {
	check_batch(scope, names, false) or_return
	for revision in revisions {
		if !policy.valid_revision(revision) {
			return .Invalid
		}
	}
	return .None
}

@(private)
run_delete :: proc(store: Store, id, scope: string, entries: []Reference, now_ms: i64, out: ^Result) -> Error {
	names, named := scratch_array(store, string, len(entries), .Refuse_First_Array)
	revisions, held := scratch_array(store, string, len(entries), .Refuse_Second_Array)
	if !named || !held {
		return .Io
	}
	for entry, i in entries {
		names[i] = entry.key
		revisions[i] = entry.revision
	}
	check_revisions(scope, names, revisions) or_return
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_delete(conn.db, scope, entries, now_ms, out))
}

// Delete existing rows only if every live revision matches.
delete_entries :: proc(store: Store, id, scope: string, entries: []Reference, now_ms: i64, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_delete(store, id, scope, entries, now_ms, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

@(private)
apply_protect :: proc(db: rawptr, scope: string, entries: []Protection, now_ms: i64, out: ^Result) -> Error {
	limits := read_policy(db) or_return
	expired_count := expire(db, limits, now_ms) or_return
	results: [dynamic]Lookup
	for entry in entries {
		row := read_row(db, scope, entry.key) or_return
		if policy.check_revision(row.exists, row.revision, entry.revision, false) != .Apply {
			return .Revision_Conflict
		}
		_ = execute(db, "UPDATE cache_entries SET protected=?3" + MATCH, scope, entry.key, flag_value(entry.protect)) or_return
		row.protect = entry.protect
		append(&results, Lookup {
			key = strings.clone(entry.key),
			status = "protected" if entry.protect else "released",
			has_entry = true,
			entry = entry_of(scope, entry.key, row, limits),
		})
	}
	out.results = results[:]
	out.stats = read_stats(db, limits, expired_count, 0) or_return
	return bounded(out^, MAXIMUM_FRAME_BYTES)
}

@(private)
run_protect :: proc(store: Store, id, scope: string, entries: []Protection, now_ms: i64, out: ^Result) -> Error {
	names, named := scratch_array(store, string, len(entries), .Refuse_First_Array)
	revisions, held := scratch_array(store, string, len(entries), .Refuse_Second_Array)
	if !named || !held {
		return .Io
	}
	for entry, i in entries {
		names[i] = entry.key
		revisions[i] = entry.revision
	}
	check_revisions(scope, names, revisions) or_return
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_protect(conn.db, scope, entries, now_ms, out))
}

protect :: proc(store: Store, id, scope: string, entries: []Protection, now_ms: i64, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_protect(store, id, scope, entries, now_ms, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

@(private)
apply_reconcile :: proc(db: rawptr, scope: string, refs: References, now_ms: i64, out: ^Result) -> Error {
	limits := read_policy(db) or_return
	expired_count := expire(db, limits, now_ms) or_return
	results: [dynamic]Lookup
	reconcile_rows(db, scope, refs, &results) or_return
	out.results = results[:]
	out.stats = read_stats(db, limits, expired_count, 0) or_return
	return bounded(out^, MAXIMUM_FRAME_BYTES)
}

@(private)
run_reconcile :: proc(store: Store, id, scope, snapshot: string, now_ms: i64, out: ^Result) -> Error {
	if !policy.valid_name(scope, 512) {
		return .Invalid
	}
	refs := collect_references(snapshot, scope) or_return
	if out.arena.latch.failed {
		return .Io
	}
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, out.arena, apply_reconcile(conn.db, scope, refs, now_ms, out))
}

// Protect exactly the rows a committed snapshot document retains.
reconcile :: proc(store: Store, id, scope, snapshot: string, now_ms: i64, allocator := context.allocator) -> (result: Result, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	result.arena = arena
	context.allocator = scratch
	err = run_reconcile(store, id, scope, snapshot, now_ms, &result)
	err = settled(arena, err)
	if err != .None {
		destroy_result(&result)
	}
	return
}

// ---- exchange

@(private)
apply_exchange :: proc(db: rawptr, scope: string, item: Prepared, expected: Maybe(string), now_ms, max_output: i64, out: ^policy.Revision) -> Error {
	p := item
	limits := read_policy(db) or_return
	if !policy.fetched_admissible(p.fetched, now_ms, limits.ttl_seconds) {
		return .Invalid
	}
	row := read_row(db, scope, p.source.key) or_return
	live := row.exists && !policy.expired(row.fetched, now_ms, limits.ttl_seconds)
	want, has_expected := expected.?
	if !policy.check_exchange(live, row.revision, has_expected, want) {
		return .Revision_Conflict
	}
	p.bytes = charge(p, scope)
	if p.bytes > min(limits.max_bytes, MAXIMUM_FRAME_BYTES) {
		return .Oversized
	}
	seq := next_sequence(db) or_return
	revision := policy.exchange_revision(seq)
	// {"revision":"..."} is the whole output.
	if i64(len(`{"revision":""}`) + len(revision)) > max_output {
		return .Oversized
	}
	_ = expire(db, limits, now_ms) or_return
	protected_total := query_int(db, "SELECT coalesce(sum(byte_count),0) FROM cache_entries WHERE protected=1") or_return
	old_protected: i64 = row.bytes if live && row.protect else 0
	if !policy.protected_fits(protected_total, old_protected, p.bytes, limits.max_bytes) {
		return .Protected_Capacity
	}
	write_row(db, scope, p, string(revision[:]), seq) or_return
	_ = evict(db, limits) or_return
	out^ = revision
	return .None
}

@(private)
run_exchange :: proc(store: Store, id, scope: string, entry: Put, expected: Maybe(string), now_ms, max_output: i64, arena: ^Arena, out: ^policy.Revision) -> Error {
	keys := [1]string{entry.key}
	check_batch(scope, keys[:], false) or_return
	if want, ok := expected.?; ok && !policy.valid_revision(want) {
		return .Invalid
	}
	item := prepare_put(entry) or_return
	conn := open_conn(store, id, false, nil) or_return
	defer close_conn(&conn)
	return publish(store, &conn, arena, apply_exchange(conn.db, scope, item, expected, now_ms, max_output, out))
}

// Replace one live row only when its revision matches. No expected revision
// requires absence.
exchange :: proc(store: Store, id, scope: string, entry: Put, expected: Maybe(string), now_ms: i64, max_output: i64 = MAXIMUM_FRAME_BYTES, allocator := context.allocator) -> (revision: policy.Revision, err: Error) {
	if !policy.valid_id(id, false) || now_ms < 0 || max_output < 1 || max_output > MAXIMUM_FRAME_BYTES {
		return {}, .Invalid
	}
	arena, scratch := start(store, allocator)
	if arena == nil {
		return {}, .Io
	}
	defer arena_destroy(arena)
	context.allocator = scratch
	err = run_exchange(store, id, scope, entry, expected, now_ms, max_output, arena, &revision)
	err = settled(arena, err)
	if err != .None {
		revision = {}
	}
	return
}
