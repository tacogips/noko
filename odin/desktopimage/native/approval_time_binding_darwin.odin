#+build darwin
package imagenative

import dd "../../desktopdelivery"

@(private)
Channel_Epoch :: distinct [16]u8

@(private)
Channel_Time :: struct { epoch: Channel_Epoch, high: u64 }

@(private)
Channel_Bracket :: struct { prior, before, owner, after: Channel_Time }

// Compare the supplied clock evidence for one occurrence. The live owner
// retains the clock history and freshness checks.
@(private)
compare_bracket2 :: proc(epoch: Channel_Epoch, b: Channel_Bracket,
                         sample, deadline, overall: u64) -> dd.Error {
	if epoch == {} || b.prior.epoch != epoch || b.before.epoch != epoch ||
	   b.owner.epoch != epoch || b.after.epoch != epoch {
		return .Authority
	}
	if sample != b.owner.high || b.prior.high == 0 || b.prior.high > b.before.high ||
	   b.before.high > b.owner.high || b.owner.high > b.after.high {
		return .Authority
	}
	if b.after.high >= deadline || b.after.high >= overall do return .Timeout
	if deadline > overall do return .Authority
	return .None
}
