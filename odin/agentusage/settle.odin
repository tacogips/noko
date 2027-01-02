package agentusage

import agent "../../vendor/miko/agent"

// Single accepted sample settlement shared by every consumer.

Position :: struct {
	serial: u32,
	step:   u32,
	wave:   u32,
	item:   u32,
}

// Checked key for one issued attempt, generation one. ok=false gives a zero key.
bind :: proc(v: agent.Vendor, run, route_id: u64, at: Position) -> (Key, bool) {
	provider, known := vendor_provider(v)
	d, described := describe(provider)
	if !known || !described || run == 0 || !serial_ok(at.serial) {
		return {}, false
	}
	key := Key {
		run        = run,
		generation = 1,
		route_id   = route_id,
		serial     = at.serial,
		step       = at.step,
		wave       = at.wave,
		item       = at.item,
		provider   = provider,
		transport  = d.transport,
	}
	if !key_dims_valid(key) {
		return {}, false
	}
	return key, true
}

// Reserve and seal one accepted success. An invalid sample is refused before
// the reservation, so it leaves the ledger unchanged.
settle_success :: proc(l: ^Ledger, key: Key, usage: agent.Usage) -> Status {
	if _, st := canonical_sample(usage); st != .Applied {
		return st
	}
	if st := reserve(l, key); st != .Applied {
		return st
	}
	return finish(l, key, Receipt{sequence = 1, epoch = 1, disposition = .Success, mode = .Replace, usage = usage})
}
