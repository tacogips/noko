package soc_effects

import "core:fmt"
import "core:mem"
import "core:sys/posix"
import store "../intentstore"

// The offline driver is the only caller. A default build has no inspection
// entry point. The diagnostic emits observations and never emits the key.
when #config(NOKO_X_ATTACHED_JOURNAL_FIXTURE, false) {
	x_attached_fixture_inspect :: proc(dir: posix.FD, id: Intent_ID) -> bool {
		return inspect_attached_fixture(dir, id)
	}
}

@(private)
inspect_attached_fixture :: proc(dir: posix.FD, id: Intent_ID) -> bool {
	key: Digest
	defer mem.zero_explicit(&key, size_of(key))
	if !store.private_directory(dir) || !store.read(dir, "x-journal-key", key[:]) {
		return false
	}
	ctx := Context{dir = dir, key = &key}
	preview, found := x_attached_fixture_read(&ctx, record_leaf(id, .Preview), .Preview, 0)
	if !found || preview.id != id || preview.family != .X || preview.operation != 18 ||
	   preview.phases != 5 || !processing_chain(&preview) {
		return false
	}
	x_attached_fixture_read(&ctx, record_leaf(id, .Consumed), .Consumed, 0)
	x_attached_fixture_read(&ctx, action_leaf(&preview), .Action, 0)
	prefix: Outcome
	for ordinal in u32(1) ..= 5 {
		x_attached_fixture_read(&ctx, record_leaf(id, .Claim, ordinal), .Claim, ordinal)
		receipt, received := x_attached_fixture_read(&ctx, record_leaf(id, .Receipt, ordinal), .Receipt, ordinal)
		resolution, resolved := x_attached_fixture_read(&ctx, record_leaf(id, .Resolution, ordinal), .Resolution, ordinal)
		if received && ordinal <= 4 {
			prefix = receipt_progress(&receipt, prefix)
		}
		if ordinal == 4 {
			for attempt in u8(1) ..= 10 {
				// The name is fixed even when the receipt is invalid or missing.
				row := Record{id = id, ordinal = 4}
				x_attached_fixture_read(&ctx, poll_leaf(&row, attempt), .Processing_Poll, ordinal, attempt)
			}
			if received && resolved {
				intermediate := receipt_progress(&resolution, prefix)
				fmt.println("Resolution_Progress", intermediate.category, intermediate.phase,
					intermediate.confirmed, intermediate.acknowledged, intermediate.durable)
			}
		}
	}
	return true
}

@(private)
x_attached_fixture_read :: proc(ctx: ^Context, leaf: Leaf, kind: Kind,
                              ordinal: u32, attempt: u8 = 0) -> (Record, bool) {
	record, state := record_read(ctx, leaf, kind)
	if state != .Verified {
		fmt.println(kind, ordinal, attempt, state)
		return {}, false
	}
	encoded: [2 * size_of(Record)]u8
	hex_write(encoded[:], (cast(^[size_of(Record)]u8)&record)[:])
	fmt.println(kind, ordinal, attempt, state, string(encoded[:]))
	return record, true
}
