#+build darwin
package meshstore

// Public writers and typed readers. Arguments are borrowed for the call. Every
// column is copied before its statement steps again. On a returned error the
// result value holds nothing the caller may use or destroy.

import rules "../meshrules"
import "core:mem"
import "core:strings"

// Insert or replace the local configuration. A changed role or environment
// needs reset, and reset alone confirms deletion of all peer state and queues.
// It also retires the sub tasks. Reset is Busy while a server holds the store
// and is refused while a task may still have a running agent.
initialize :: proc(root: string, config: Config_Input, reset: bool) -> (refusal: rules.Refusal, err: Error) {
	if !rules.env_valid(config.env_id) || !rules.socket_valid(config.socket) {
		return .None, .Invalid
	}
	if config.role == .Sub && !config.has_listen {
		return .None, .Invalid
	}
	if config.has_listen {
		address, ok := rules.parse_socket_addr(config.listen)
		if !ok || !rules.is_tailnet(address) {
			return .None, .Invalid
		}
	}
	c, _ := open_conn(root, .Init) or_return
	defer close_conn(&c)
	// Held until close_conn: no server starts while the reset is in progress.
	if reset {lock_directory(c.dir, LOCK_EX) or_return}

	facts := rules.Init_Facts{reset = reset}
	if reset {facts.active = active_tasks(c.db) or_return}
	{
		stmt := prepare(c.db, "SELECT role, env_id FROM mesh_config WHERE singleton=1", nil) or_return
		defer sqlite3_finalize(stmt)
		more := next_row(stmt) or_return
		if more {
			role := col_view(stmt, 0) or_return
			env := col_view(stmt, 1) or_return
			facts.exists = true
			facts.same_role = role == rules.role_name(config.role)
			facts.same_env = env == config.env_id
		}
	}
	verdict := rules.decide_init(facts)
	if verdict.refusal != .None {
		return verdict.refusal, .None
	}
	if verdict.clear {
		statements := [?]cstring {
			"DELETE FROM mesh_peer_addrs",
			"DELETE FROM peer_bindings",
			"DELETE FROM peers",
			"DELETE FROM telemetry_cache",
			"DELETE FROM delegate_policy",
			"DELETE FROM outbox",
			"DELETE FROM dead_letters",
		}
		for sql in statements {
			change(c.db, sql) or_return
		}
		retire_tasks(c.db) or_return
	}
	listen: Arg
	if config.has_listen {
		listen = config.listen
	}
	change(c.db, "INSERT INTO mesh_config(singleton,env_id,role,listen,tailscale_socket) VALUES(1,?1,?2,?3,?4) ON CONFLICT(singleton) DO UPDATE SET env_id=excluded.env_id,role=excluded.role,listen=excluded.listen,tailscale_socket=excluded.tailscale_socket", config.env_id, rules.role_name(config.role), listen, config.socket) or_return
	commit(&c) or_return
	return .None, .None
}

// Enroll a peer, or refresh only its address when the identity is unchanged.
peer_add :: proc(root, env, peer_id: string, role: rules.Role, has_addr: bool, addr: string) -> (refusal: rules.Refusal, err: Error) {
	if !rules.env_valid(env) || !rules.peer_valid(peer_id) {
		return .None, .Invalid
	}
	if has_addr {
		if _, ok := rules.parse_socket_addr(addr); !ok {
			return .None, .Invalid
		}
	}
	c, present := open_conn(root, .Write) or_return
	if !present {
		return .Not_Initialized, .None
	}
	defer close_conn(&c)

	facts := rules.Add_Facts{has_addr = has_addr}
	{
		stmt := prepare(c.db, "SELECT role, env_id FROM mesh_config WHERE singleton=1", nil) or_return
		defer sqlite3_finalize(stmt)
		more := next_row(stmt) or_return
		if more {
			local_role := col_view(stmt, 0) or_return
			local_env := col_view(stmt, 1) or_return
			facts.initialized = true
			facts.is_local_env = env == local_env
			facts.opposite_role = rules.role_name(role) != local_role
			facts.local_is_main = local_role == rules.ROLE_MAIN
		}
	}
	{
		stmt := prepare(c.db, "SELECT peer_id, role FROM peers WHERE env_id=?1", {env}) or_return
		defer sqlite3_finalize(stmt)
		more := next_row(stmt) or_return
		if more {
			old_id := col_view(stmt, 0) or_return
			old_role := col_view(stmt, 1) or_return
			facts.enrolled = true
			facts.same_identity = old_id == peer_id && old_role == rules.role_name(role)
		}
	}
	taken := scalar(c.db, "SELECT count(*) FROM peers WHERE peer_id=?1 AND env_id<>?2", peer_id, env) or_return
	bound := scalar(c.db, "SELECT count(*) FROM peer_bindings WHERE (env_id=?1 AND peer_id<>?2) OR (env_id<>?1 AND peer_id=?2)", env, peer_id) or_return
	facts.peer_id_taken = taken != 0
	facts.binding_conflict = bound != 0

	verdict := rules.decide_add(facts)
	if verdict.refusal != .None {
		return verdict.refusal, .None
	}
	if verdict.insert {
		change(c.db, "INSERT INTO peers(env_id,peer_id,role) VALUES(?1,?2,?3)", env, peer_id, rules.role_name(role)) or_return
	}
	address: Arg
	if has_addr {
		address = addr
	}
	change(c.db, "INSERT INTO mesh_peer_addrs(env_id,addr) VALUES(?1,?2) ON CONFLICT(env_id) DO UPDATE SET addr=excluded.addr", env, address) or_return
	commit(&c) or_return
	return .None, .None
}

// Delete one environment. A missing store or peer is success. Queues remain.
peer_remove :: proc(root, env: string) -> (err: Error) {
	if !rules.env_valid(env) {
		return .Invalid
	}
	c, present := open_conn(root, .Write) or_return
	if !present {
		return .None
	}
	defer close_conn(&c)
	statements := [?]cstring {
		"DELETE FROM peer_bindings WHERE env_id=?1",
		"DELETE FROM mesh_peer_addrs WHERE env_id=?1",
		"DELETE FROM telemetry_cache WHERE env=?1",
		"DELETE FROM delegate_policy WHERE env=?1",
		"DELETE FROM peers WHERE env_id=?1",
	}
	for sql in statements {
		change(c.db, sql, env) or_return
	}
	return commit(&c)
}

// Replace the ordered tag list of an enrolled peer.
policy_set :: proc(root, env: string, tags: []string) -> (refusal: rules.Refusal, err: Error) {
	if !rules.env_valid(env) || !rules.tags_valid(tags) {
		return .None, .Invalid
	}
	c, present := open_conn(root, .Write) or_return
	if !present {
		return rules.decide_policy(false), .None
	}
	defer close_conn(&c)
	enrolled := scalar(c.db, "SELECT count(*) FROM peers WHERE env_id=?1", env) or_return
	refusal = rules.decide_policy(enrolled != 0)
	if refusal != .None {
		return refusal, .None
	}
	// Valid tags hold no byte that needs a JSON escape. The buffer holds the
	// largest admitted list, so encoding cannot fail or drop bytes.
	raw: [rules.TAGS_MAX * (rules.TAG_MAX + 3) + 1]u8
	raw[0] = '['
	n := 1
	for tag, i in tags {
		if i > 0 {
			raw[n] = ','
			n += 1
		}
		raw[n] = '"'
		n += 1
		n += copy(raw[n:], tag)
		raw[n] = '"'
		n += 1
	}
	raw[n] = ']'
	n += 1
	change(c.db, "INSERT INTO delegate_policy(env,allow_tags) VALUES(?1,?2) ON CONFLICT(env) DO UPDATE SET allow_tags=excluded.allow_tags", env, string(raw[:n])) or_return
	commit(&c) or_return
	return .None, .None
}

read_config :: proc(root: string, allocator := context.allocator) -> (config: Config, found: bool, err: Error) {
	c, present := open_conn(root, .Read) or_return
	if !present {
		return {allocator = allocator}, false, .None
	}
	defer close_conn(&c)
	stmt := prepare(c.db, "SELECT env_id,role,listen,tailscale_socket FROM mesh_config WHERE singleton=1", nil) or_return
	defer sqlite3_finalize(stmt)
	more := next_row(stmt) or_return
	if !more {
		return {allocator = allocator}, false, .None
	}
	// Built aside and published once: a result is copied out before any defer runs.
	built := Config{allocator = allocator}
	published := false
	defer if !published {
		config_destroy(&built)
	}
	built.env_id = col_owned(stmt, 0, allocator) or_return
	role := col_view(stmt, 1) or_return
	parsed, ok := rules.role_parse(role)
	if !ok {
		return {}, false, .Corrupt
	}
	built.role = parsed
	if !col_is_null(stmt, 2) {
		built.listen = col_owned(stmt, 2, allocator) or_return
		built.has_listen = true
	}
	built.socket = col_owned(stmt, 3, allocator) or_return
	published = true
	return built, true, .None
}

@(private)
read_peer :: proc(stmt: rawptr, p: ^Peer, allocator: mem.Allocator) -> Error {
	p.env_id = col_owned(stmt, 0, allocator) or_return
	p.peer_id = col_owned(stmt, 1, allocator) or_return
	role := col_view(stmt, 2) or_return
	parsed, ok := rules.role_parse(role)
	if !ok || !rules.env_valid(p.env_id) || !rules.peer_valid(p.peer_id) {
		return .Corrupt
	}
	p.role = parsed
	if !col_is_null(stmt, 3) {
		p.addr = col_owned(stmt, 3, allocator) or_return
		p.has_addr = true
		if _, good := rules.parse_socket_addr(p.addr); !good {
			return .Corrupt
		}
	}
	if !col_is_null(stmt, 4) {
		p.received_at_ms = col_int(stmt, 4) or_return
		raw := col_view(stmt, 5) or_return
		snapshot := decode_snapshot(raw, allocator) or_return
		defer snapshot_free(&snapshot, allocator)
		if snapshot.node_id != p.env_id || snapshot.role != p.role {
			return .Corrupt
		}
		p.active_drones = snapshot.active_drones
		p.has_telemetry = true
	}
	return .None
}

// The peers, then every dead letter target counted once, both in binary order so
// that one merge pairs them. Only a text target can name a peer.
@(private)
PEER_ROWS :: "SELECT p.env_id,p.peer_id,p.role,a.addr,t.received_at,t.snapshot FROM peers p LEFT JOIN mesh_peer_addrs a ON a.env_id=p.env_id LEFT JOIN telemetry_cache t ON t.env=p.env_id ORDER BY p.env_id COLLATE BINARY"
@(private)
DEAD_COUNTS :: "SELECT target_env,count(*) FROM dead_letters WHERE typeof(target_env)='text' GROUP BY target_env ORDER BY target_env COLLATE BINARY"

when ODIN_TEST {
	// A test fails the nth statement step of the next peer read, zero disables,
	// and sums the virtual machine steps of its statements.
	@(private, thread_local)
	peer_fault, peer_steps: int
	// Dead letter count queries prepared by this thread.
	@(private, thread_local)
	dead_queries: int
}

@(private)
peer_next :: proc(stmt: rawptr) -> (more: bool, err: Error) {
	when ODIN_TEST {
		if peer_fault > 0 {
			peer_fault -= 1
			if peer_fault == 0 {return false, .IO}
		}
	}
	return next_row(stmt)
}

@(private)
peer_finish :: proc(stmt: rawptr) {
	// SQLITE_STMTSTATUS_VM_STEP
	when ODIN_TEST {peer_steps += int(sqlite3_stmt_status(stmt, 4, 0))}
	_ = sqlite3_finalize(stmt)
}

// The count of one environment, zero without a group. counts stands on a row
// while more is true, and environments are asked in increasing order, so the
// groups passed over name no peer.
@(private)
dead_count :: proc(counts: rawptr, more: ^bool, env: string) -> (n: i64, err: Error) {
	for more^ {
		// Borrowed until counts steps.
		target := col_view(counts, 0) or_return
		if target > env {break}
		if target == env {n = col_int(counts, 1) or_return}
		more^ = peer_next(counts) or_return
	}
	return n, .None
}

// Every peer in binary environment order, with its cache and dead letter count.
read_peers :: proc(root: string, allocator := context.allocator) -> (list: Peer_List, err: Error) {
	rows, aerr := make([dynamic]Peer, allocator)
	if aerr != nil {
		return {}, .Out_Of_Memory
	}
	built := Peer_List{rows = rows, allocator = allocator}
	published := false
	defer if !published {
		peers_destroy(&built)
	}
	c, present := open_conn(root, .Read) or_return
	if !present {
		published = true
		return built, .None
	}
	defer close_conn(&c)
	stmt := prepare(c.db, PEER_ROWS, nil) or_return
	defer peer_finish(stmt)
	// The same transaction: the counts and the peers are one snapshot.
	when ODIN_TEST {dead_queries += 1}
	counts := prepare(c.db, DEAD_COUNTS, nil) or_return
	defer peer_finish(counts)
	counting := peer_next(counts) or_return
	for {
		more := peer_next(stmt) or_return
		if !more {
			break
		}
		peer: Peer
		failed := read_peer(stmt, &peer, allocator)
		if failed == .None {peer.dead_letters, failed = dead_count(counts, &counting, peer.env_id)}
		if failed != .None {
			peer_free(peer, allocator)
			return {}, failed
		}
		if _, e := append(&built.rows, peer); e != nil {
			peer_free(peer, allocator)
			return {}, .Out_Of_Memory
		}
	}
	// A failure in the groups after the last peer still fails the read.
	for counting {
		counting = peer_next(counts) or_return
	}
	published = true
	return built, .None
}

// The environment of the first Main peer in binary order, "" without one. The
// result is owned by allocator. Every peer is checked as read_peers checks it,
// one at a time, and the whole listing must end before anything is returned. No
// dead letter is counted. The read is over when this returns.
read_target :: proc(root: string, allocator := context.allocator) -> (env: string, err: Error) {
	c, present := open_conn(root, .Read) or_return
	if !present {return "", .None}
	defer close_conn(&c)
	stmt := prepare(c.db, PEER_ROWS, nil) or_return
	defer peer_finish(stmt)
	// lifetime: kept is owned here until it is published by the last lines.
	kept: string
	published := false
	defer if !published {delete(kept, allocator)}
	for {
		more := peer_next(stmt) or_return
		if !more {break}
		peer: Peer
		failed := read_peer(stmt, &peer, allocator)
		if failed == .None && kept == "" && peer.role == .Main {
			copied, cerr := strings.clone(peer.env_id, allocator)
			if cerr != nil {failed = .Out_Of_Memory} else {kept = copied}
		}
		peer_free(peer, allocator)
		if failed != .None {return "", failed}
	}
	published = true
	return kept, .None
}

// The ordered tags of one node. A missing policy is an empty list.
read_policy :: proc(root, env: string, allocator := context.allocator) -> (policy: Policy, found: bool, err: Error) {
	if !rules.env_valid(env) {
		return {}, false, .Invalid
	}
	policy.allocator = allocator
	c, present := open_conn(root, .Read) or_return
	if !present {
		return
	}
	defer close_conn(&c)
	stmt := prepare(c.db, "SELECT allow_tags FROM delegate_policy WHERE env=?1", {env}) or_return
	defer sqlite3_finalize(stmt)
	more := next_row(stmt) or_return
	if !more {
		return
	}
	raw := col_view(stmt, 0) or_return
	policy.tags = decode_tags(raw, allocator) or_return
	return policy, true, .None
}

@(private)
read_entry :: proc(db, stmt: rawptr, row: ^Telemetry, allocator: mem.Allocator) -> Error {
	row.node = col_owned(stmt, 0, allocator) or_return
	if !rules.env_valid(row.node) {
		return .Corrupt
	}
	raw := col_view(stmt, 1) or_return
	row.received_at_ms = col_int(stmt, 2) or_return
	row.snapshot = decode_snapshot(raw, allocator) or_return
	if row.snapshot.node_id != row.node {
		return .Corrupt
	}
	peer := prepare(db, "SELECT role FROM peers WHERE env_id=?1", {row.node}) or_return
	defer sqlite3_finalize(peer)
	more := next_row(peer) or_return
	if more {
		role := col_view(peer, 0) or_return
		if role != rules.role_name(row.snapshot.role) {
			return .Corrupt
		}
	}
	return .None
}

@(private)
entry_free :: proc(row: ^Telemetry, allocator: mem.Allocator) {
	delete(row.node, allocator)
	snapshot_free(&row.snapshot, allocator)
}

// Cached snapshots, independent of peers. The filter applies before decoding.
read_telemetry :: proc(root: string, filtered: bool, node: string, allocator := context.allocator) -> (list: Telemetry_List, err: Error) {
	if filtered && !rules.env_valid(node) {
		return {}, .Invalid
	}
	rows, aerr := make([dynamic]Telemetry, allocator)
	if aerr != nil {
		return {}, .Out_Of_Memory
	}
	built := Telemetry_List{rows = rows, allocator = allocator}
	published := false
	defer if !published {
		telemetry_destroy(&built)
	}
	c, present := open_conn(root, .Read) or_return
	if !present {
		published = true
		return built, .None
	}
	defer close_conn(&c)
	sql: cstring = "SELECT env,snapshot,received_at FROM telemetry_cache ORDER BY env COLLATE BINARY"
	args: []Arg
	chosen := [1]Arg{node}
	if filtered {
		sql = "SELECT env,snapshot,received_at FROM telemetry_cache WHERE env=?1"
		args = chosen[:]
	}
	stmt := prepare(c.db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	for {
		more := next_row(stmt) or_return
		if !more {
			break
		}
		row: Telemetry
		if failed := read_entry(c.db, stmt, &row, allocator); failed != .None {
			entry_free(&row, allocator)
			return {}, failed
		}
		if _, e := append(&built.rows, row); e != nil {
			entry_free(&row, allocator)
			return {}, .Out_Of_Memory
		}
	}
	published = true
	return built, .None
}
