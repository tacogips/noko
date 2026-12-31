#+build darwin
package owner

import "core:testing"

@(test)
deskproof_owner_public_mailbox :: proc(t: ^testing.T) {
	initial := Projection{stamp = {lock = 1}, accepting = true}
	elected := initial
	elected.stamp = {owner = 1, epoch = 1, lock = 1, generation = 1, profile = 1, challenge = 1}
	attached := elected
	attached.host_attached = true
	ready := attached
	ready.ready = elected.stamp
	frozen := ready
	req := Request{stamp = elected.stamp, nonce = 1, chain = true, materialized = true, live = true}
	frozen.frozen = req
	submitted := frozen
	submitted.wire, submitted.submitted_at = req, 1
	claimed := submitted
	claimed.wire, claimed.claimed = {}, req
	pending := claimed
	pending.stamp.challenge, pending.ready.challenge = 2, 2
	pending.claimed, pending.pending = {}, req
	rejected := pending
	rejected.pending = {}
	states := [?]State{
		{{.init, 0}, {.None, {}, {}, false}, initial},
		{{.lock, 1}, {.Elected, {}, {}, false}, elected},
		{{.ready, 1}, {.Refused, {}, {}, false}, elected},
		{{.hostAttach, 1}, {.HostAttached, {}, {}, false}, attached},
		{{.ready, 1}, {.Ready, {}, {}, false}, ready},
		{{.freeze, 0}, {.Frozen, {}, {}, false}, frozen},
		{{.submit, 0}, {.Submitted, req, {}, false}, submitted},
		{{.consume, 1}, {.Claimed, req, {}, false}, claimed},
		{{.rotate, 1}, {.Pending, req, {}, false}, pending},
		{{.deliver, 0}, {.Refused, req, {}, true}, rejected},
		{{.deliver, 1}, {.Refused, {}, {}, false}, rejected},
	}
	testing.expect(t, replay("deskproof_owner_public_mailbox", states[:], context.allocator))
}
