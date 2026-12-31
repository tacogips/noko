#+build darwin
package gmail

import "core:mem"
import "core:time"

// collect runs a workflow read through the same page engine as the direct
// CLI. The host supplies a private folder, the job and lease fences, and an
// absolute deadline. Only Collect may prepare gmail.db on first use.
// Resume opens the existing database and checks its exact head
// before the first lease; a complete head needs no bearer.
collect :: proc(env: ^Env, req: Request) -> (Collection_Report, Status) {
	if !collection_request_valid(req) {return {}, .Invalid}
	if env == nil || env.live == nil || env.lease_valid == nil || env.renew == nil ||
	   env.cancel == nil || env.deadline == {} || !env.bind_mailbox {return {}, .Denied}
	if st := admit(env.ctx, req, transport_present(env)); st != .Ok {return {}, st}
	scratch: mem.Dynamic_Arena
	scratch_init(env, &scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	context.temp_allocator = mem.dynamic_arena_allocator(&scratch)
	return collect_run(env, req)
}

@(private)
collect_run :: proc(env: ^Env, req: Request) -> (Collection_Report, Status) {
	if env.live != nil && !collection_live(env) {return {}, .Cancelled}
	deadline: time.Duration
	if env.live != nil {
		deadline = monotonic(env) + invocation_limit(env)
		if env.deadline != {} {deadline = min(deadline, time.tick_diff(time.Tick{}, env.deadline))}
	}
	store, sst := store_open_collection(env, req.op == .Collect, deadline)
	if sst != .Ok {return {}, sst}
	defer store_close(&store)
	key := collection_key(env.ctx.principal, req, context.temp_allocator)
	if key == "" {return {}, .Storage}
	if req.op == .Collect {
		if st := collection_create(&store, key, env, deadline); st != .Ok {
			if st == .Invalid {env.reason = .Already_Collected}
			return {}, st
		}
	}
	c, found, lst := store_load(&store, key, context.allocator)
	if lst != .Ok {return {}, lst}
	if !found {
		env.reason = .Not_Collected
		return {}, .Invalid
	}
	defer collection_destroy(&c)
	// Checked here and not by the load, so that replay can still load the history
	// that a seeded cycle defect leaves. Nothing is charged or read before it.
	if !history_sound(&c) {return {}, .Storage}
	// A call count that cannot grow is refused before recovery charges anything.
	// page_admit is asked about a copy, so that nothing is counted, and every
	// other answer of it is left to the loop.
	probe := c
	if c.gen < MAX_PAGES && page_admit(&probe, authority_of(env.ctx, req), cancelled_at(env, 0)) == .Storage {return {}, .Storage}
	// Budgets are durable. Recovery charges a reservation that a crash left.
	// The ledger borrows store and key, so it lives and ends in this frame.
	ledger: Ledger
	if bst := ledger_begin(&ledger, &store, key, c.gen, env, deadline); bst != .Ok {return {}, bst}
	defer ledger = {}
	if env.live == nil {deadline = monotonic(env) + invocation_limit(env)}
	rs := Run_State{env = env, store = &store, ledger = &ledger, req = req, deadline = deadline, bound = -1}
	// page holds what one page stages, read holds one answer and its parse.
	// Neither holds the key, the ledger or the committed collection.
	page, read: mem.Dynamic_Arena
	scratch_init(env, &page)
	defer mem.dynamic_arena_destroy(&page)
	scratch_init(env, &read)
	defer mem.dynamic_arena_destroy(&read)
	committed := 0
	for !c.done {
		// Committed pages of the whole collection, so a restart cannot reset it.
		if c.gen >= MAX_PAGES {return {}, .Limit}
		if expired(env, rs.deadline) {return {}, .Timeout}
		if env.live != nil && !collection_live(env) {return {}, .Cancelled}
		if st := page_admit(&c, authority_of(env.ctx, req), cancelled_at(env, committed)); st != .Ok {return {}, st}
		if pst := collect_page(&rs, &c, key, &page, &read, committed); pst != .Ok {return {}, pst}
		committed += 1
	}
	if !store_close_checked(&store) {return {}, .Storage}
	if env.live != nil && !collection_live(env) {return {}, .Cancelled}
	return {committed, len(c.rows), true}, .Ok
}

@(private)
collection_live :: proc(env: ^Env) -> bool {
	return !is_cancelled(env) && (env.live == nil || env.live(env))
}

@(private)
collection_lease_live :: proc(env: ^Env) -> bool {
	if env.lease_valid != nil {return env.lease_valid(env)}
	return true
}
