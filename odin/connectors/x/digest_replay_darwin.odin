package x

import "core:mem"
import soc "../soceffects"

// The replay peer observes real I/O checkpoints inside one apply. It may
// stop at a checkpoint to force reopen on the original private backing or
// change its test clock, cancellation or authorization before continuing.
// The observation callback is synchronous and only borrows its user data.
Digest_Replay_Observe :: #type proc(user: rawptr, point: Digest_Cut) -> bool

// Invoke the normal local apply with an offline trace observer. Use
// digest_run for preview and independent read-state, and digest_status
// for reopen. This adapter never accepts model state as a storage result.
digest_replay_apply :: proc(ctx: ^Digest_Context, cmd: Command, raw: string, pin: Digest_Pin,
                            out: []u8, receiver: rawptr, observe: Digest_Replay_Observe,
                            a: mem.Allocator) -> (int, soc.Outcome) {
	if ctx == nil || cmd.verb != .Apply || observe == nil || ctx.fault != nil {
		return 0, {category = .Invalid}
	}
	replay := ctx^
	replay.fault, replay.fault_user = observe, receiver
	return digest_run(&replay, cmd, raw, pin, out, a)
}
