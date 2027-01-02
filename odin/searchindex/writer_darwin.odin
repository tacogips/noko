#+build darwin
package searchindex

// Rebuild and sync through the generation engine with retrieval's literal
// encoding, so `noko search` queries and the persisted files agree.

import engine "engine"
import rt "../retrieval"

HEAD_NAME :: engine.HEAD_NAME
HEAD_TMP :: engine.HEAD_TMP
MANIFEST_NAME :: engine.MANIFEST_NAME
WRITER_LOCK :: engine.WRITER_LOCK

// Rebuild writes a complete new generation from the target alone.
rebuild :: proc(dir: Dir, t: ^Target, hooks: ^Hooks = nil, allocator := context.allocator) -> (Report, Failure) {
	bound := t^
	bound.encode = rt.encode_literal_limit
	return engine.rebuild(dir, &bound, hooks, allocator)
}

// Sync applies the exact difference to the validated published base.
sync :: proc(dir: Dir, t: ^Target, hooks: ^Hooks = nil, allocator := context.allocator) -> (Report, Failure) {
	bound := t^
	bound.encode = rt.encode_literal_limit
	return engine.sync(dir, &bound, hooks, allocator)
}
