#+build darwin
package keylocal

// The listener side: one frozen claim, then identification and dispatch
// decisions for each request. Every call reopens and revalidates the store and
// commits the observed floor. No decision is cached. A returned error means the
// listener must stop serving.

import sk ".."
import "core:crypto"
import "core:mem"
import "core:time"

// Keep at a stable address. The path is copied, nothing else is retained.
Store :: struct {
	path:        [PATH_LIMIT]u8,
	path_len:    int,
	dir_device:  u64,
	dir_inode:   u64,
	db_device:   u64,
	db_inode:    u64,
	mount:       sk.Mount,
	launch_wall: u64,
	launch_tick: time.Tick,
}

// One identified caller. It carries no authority by itself: dispatch decides
// again from the durable row.
Caller :: struct {
	id:     [ID_BYTES]u8,
	scopes: sk.Scopes,
}

@(private)
store_path :: proc(store: ^Store) -> string {
	return string(store.path[:store.path_len])
}

@(private)
service_bound :: proc(store: ^Store) -> u64 {
	elapsed := time.tick_since(store.launch_tick)
	return store.launch_wall + u64(max(elapsed, 0) / time.Second)
}

// Claim a strictly increasing generation before readiness. The claim is never
// rolled back.
mount :: proc(
	store: ^Store,
	dir: string,
	instance: [ID_BYTES]u8,
	generation: u64,
	host: sk.Host,
	ceiling: sk.Scopes,
	opts := Options{},
) -> Error {
	store^ = {}
	if !path_ok(dir) {return .Unsafe}
	s: Session
	defer close_session(&s)
	open_session(&s, dir, nil, nil) or_return
	begin(&s) or_return
	wall := opts.wall
	if wall == 0 {wall = wall_seconds()}
	tick := time.tick_now()
	trusted := sample(&s, Options{wall = wall}, 0)
	next, claimed := sk.claim(s.ledger, generation, host)
	if !trusted || s.instance != instance || !claimed {
		commit(&s) or_return
		return .Refused
	}
	s.ledger = next
	commit(&s) or_return
	store.path_len = copy(store.path[:], dir)
	store.dir_device, store.dir_inode = s.dir_meta.device, s.dir_meta.inode
	store.db_device, store.db_inode = s.db_meta.device, s.db_meta.inode
	store.mount = sk.Mount{instance = words(instance), generation = generation, host = host, ceiling = ceiling}
	store.launch_wall, store.launch_tick = wall, tick
	return .None
}

@(private)
token_shape :: proc(token: string) -> bool {
	if len(token) != TOKEN_BYTES || token[:4] != "nk1_" {return false}
	for i in 4 ..< TOKEN_BYTES {
		c := token[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {return false}
	}
	return true
}

// ok only for exactly one current grant matching the whole digest.
identify :: proc(store: ^Store, token: string, opts := Options{}) -> (caller: Caller, ok: bool, err: Error) {
	if store.path_len == 0 {return {}, false, .Unavailable}
	if !token_shape(token) {return {}, false, .None}
	digest := digest_of(transmute([]u8)token)
	defer mem.zero_explicit(&digest, size_of(digest))
	s: Session
	defer close_session(&s)
	open_session(&s, store_path(store), store, nil) or_return
	begin(&s) or_return
	trusted := sample(&s, opts, service_bound(store))
	stmt := sql_prepare(s.db, SELECT_ROWS, nil) or_return
	matches := 0
	match: Row
	bad := false
	rc := sqlite3_step(stmt)
	for rc == SQLITE_ROW {
		row, valid := read_row(stmt)
		if !valid {
			bad = true
			break
		}
		if crypto.compare_constant_time(digest[:], row.digest[:]) == 1 {
			matches += 1
			match = row
		}
		rc = sqlite3_step(stmt)
	}
	_ = sqlite3_finalize(stmt)
	if bad {return {}, false, .Corrupt}
	if rc != SQLITE_DONE {return {}, false, sql_status(rc)}
	commit(&s) or_return
	if matches != 1 || sk.current(s.ledger, match.grant, store.mount, trusted) != .Admit {
		return {}, false, .None
	}
	return Caller{id = match.id, scopes = sk.effective(match.grant, store.mount)}, true, .None
}

// The final gate before a resolver or domain open. Its commit orders this
// dispatch against revocation.
dispatch :: proc(store: ^Store, id: [ID_BYTES]u8, required: sk.Scopes, opts := Options{}) -> (decision: sk.Decision, err: Error) {
	if store.path_len == 0 {return .Fenced, .Unavailable}
	s: Session
	defer close_session(&s)
	open_session(&s, store_path(store), store, nil) or_return
	begin(&s) or_return
	trusted := sample(&s, opts, service_bound(store))
	row, found := load_row(&s, id) or_return
	decision = .Pending
	if found {decision = sk.admit(s.ledger, row.grant, store.mount, trusted, required)}
	commit(&s) or_return
	return decision, .None
}
