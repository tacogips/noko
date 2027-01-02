package loopviews

// The publication kernel of one request. The grant map is fixed at launch. A
// response is publishable only when every demanded run confirmed its granted
// revision, the final fence held and the read settled. Poison is absorbing.
// The Lean model beside this package states the same rules. The gate applies
// its mutants to private copies of this file, so keep the marked lines exact.

#assert(MAX_RUNS <= 16)

Batch :: struct {
	ids, revisions:      [MAX_RUNS]u64,
	n:                   int,
	demanded, confirmed: u16,
	opened:              bool,
	poisoned:            bool,
	fenced:              bool,
	settled:             bool,
	published:           bool,
}

// One to eight distinct positive runs with positive revisions up to 4096.
batch_init :: proc "contextless" (b: ^Batch, ids, revisions: []u64) -> bool {
	b^ = {}
	if len(ids) < 1 || len(ids) > MAX_RUNS || len(ids) != len(revisions) { return false }
	for id, i in ids {
		if id == 0 || revisions[i] < 1 || revisions[i] > 4096 { return false }
		for prior in 0 ..< i {
			if ids[prior] == id { return false }
		}
	}
	for id, i in ids { b.ids[i], b.revisions[i] = id, revisions[i] }
	b.n = len(ids)
	return true
}

batch_slot :: proc "contextless" (b: ^Batch, id: u64) -> (int, bool) {
	for i in 0 ..< b.n {
		if b.ids[i] == id { return i, true }
	}
	return 0, false // membership
}

// Open the one read interval.
batch_open :: proc "contextless" (b: ^Batch) -> bool {
	if b.opened || b.poisoned || b.published { return false }
	b.opened = true
	return true
}

// Demand one granted run inside the live interval. load is true when this is
// the first use, so repeated selections share the confirmed value. A refusal
// poisons the batch.
batch_demand :: proc "contextless" (b: ^Batch, id: u64) -> (slot: int, load: bool, ok: bool) {
	found: bool
	slot, found = batch_slot(b, id)
	if !found || !b.opened || b.poisoned || b.fenced || b.published {
		b.poisoned = true
		return 0, false, false
	}
	bit := u16(1) << uint(slot)
	load = b.confirmed & bit == 0
	b.demanded |= bit
	return slot, load, true
}

batch_confirm :: proc "contextless" (b: ^Batch, slot: int, revision: u64) -> bool {
	if slot < 0 || slot >= b.n || b.poisoned || b.fenced {
		b.poisoned = true
		return false
	}
	bit := u16(1) << uint(slot)
	same := revision == b.revisions[slot] // revision
	if b.demanded & bit == 0 || !same {
		b.poisoned = true
		return false
	}
	b.confirmed |= bit
	return true
}

batch_poison :: proc "contextless" (b: ^Batch) {
	b.poisoned = true
}

// The final ownership and content recheck under the common lease.
batch_fence :: proc "contextless" (b: ^Batch, held: bool) -> bool {
	owned := held // ownership
	if !b.opened || b.poisoned || b.fenced || b.demanded != b.confirmed || !owned {
		b.poisoned = true
		return false
	}
	b.fenced = true
	return true
}

batch_settle :: proc "contextless" (b: ^Batch, accepted: bool) -> bool {
	if !b.fenced || b.poisoned || b.settled || !accepted {
		b.poisoned = true
		return false
	}
	b.settled = true
	return true
}

// An unopened batch demanded nothing and may publish the engine answer once.
batch_publishable :: proc "contextless" (b: ^Batch) -> bool {
	if b.poisoned || b.published { return false }
	if !b.opened { return b.demanded == 0 }
	return b.fenced && b.settled && b.demanded == b.confirmed
}

batch_publish :: proc "contextless" (b: ^Batch) -> bool {
	if !batch_publishable(b) { return false }
	b.published = true
	return true
}
