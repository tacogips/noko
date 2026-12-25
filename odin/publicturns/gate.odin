package publicturns

// The launch gate. The provider transport owns one trust helper slot for the
// whole process and refuses a second launch while it is busy. The gate makes a
// second turn wait instead, in short slices, until the first turn has given the
// slot back: after a successful dial, or after the release of a failed session.
//
// lifetime: the gate is static. A turn holds it by its own nonzero id, so a
// late or repeated release by another turn changes nothing.

import "core:sync"
import "core:time"
import "../httpturns"

GATE_SLICE :: 10 * time.Millisecond

@(private)
Gate :: struct {
	holder: u64, // atomic: 0 is free, else the id of the one holder
	last:   u64, // atomic: the last id handed out
}

@(private)
Wait :: enum u8 {
	Held,
	Cancelled,
	Revoked,
	Expired,
}

@(private)
gate_try :: proc "contextless" (g: ^Gate, id: u64) -> bool {
	if id == 0 {
		return false
	}
	_, won := sync.atomic_compare_exchange_strong(&g.holder, 0, id)
	return won
}

@(private)
gate_release :: proc "contextless" (g: ^Gate, id: u64) -> bool {
	if id == 0 {
		return false
	}
	_, won := sync.atomic_compare_exchange_strong(&g.holder, id, 0)
	return won
}

// Stop sources come before the claim, so a stopped turn never holds the gate.
@(private)
gate_wait :: proc(g: ^Gate, ctl: httpturns.Public_Control) -> (id: u64, w: Wait) {
	id = sync.atomic_add(&g.last, 1) + 1
	for {
		if ctl.cancelled(ctl.ctx) {
			return 0, .Cancelled
		}
		if ctl.now_ms(ctl.ctx) >= ctl.deadline_ms {
			return 0, .Expired
		}
		if ctl.revoked(ctl.ctx) {
			return 0, .Revoked
		}
		if gate_try(g, id) {
			return id, .Held
		}
		time.sleep(GATE_SLICE)
	}
}
