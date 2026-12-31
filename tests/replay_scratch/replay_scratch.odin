// Linked beside the scoped replay entry points. Mutation drivers that copy
// only replay sources get the same implementation without a new import.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"

RAVEN_SCRATCH :: #config(NOKO_RAVEN_SCRATCH, false)

replay_base :: proc() -> cstring {
	when RAVEN_SCRATCH {
		return cstring(context.user_ptr)
	} else {
		return posix.getenv("RAVEN_RUN_DIR")
	}
}

// The replay borrows the path through the implicit context until run returns.
// A nil path keeps each replay's existing missing-root failure behavior.
run_replay :: proc(run: proc() -> int) -> int {
	when RAVEN_SCRATCH {
		return run_in_replay_scratch(string(posix.getenv("TMPDIR")), run)
	} else {
		return run()
	}
}

@(private = "file")
create_replay_scratch :: proc(parent: string, allocator := context.allocator) -> (cstring, bool) {
	if !strings.has_prefix(parent, "/") {return nil, false}
	suffix :: "/noko-raven-replay.XXXXXX"
	if len(parent) > max(int) - len(suffix) - 1 {return nil, false}
	template, err := make([]byte, len(parent) + len(suffix) + 1, allocator)
	if err != nil {return nil, false}
	n := copy(template, parent)
	copy(template[n:], suffix)
	path := posix.mkdtemp(raw_data(template))
	if path == nil {
		delete(template, allocator)
		return nil, false
	}
	return path, true
}

run_in_replay_scratch :: proc(parent: string, run: proc() -> int) -> int {
	allocator := context.allocator
	path, made := create_replay_scratch(parent, allocator)
	if !made {
		context.user_ptr = nil
		return run()
	}
	defer delete(path, allocator)
	// lifetime: this call owns the C string through the synchronous replay.
	context.user_ptr = rawptr(path)

	cleanup_err: os.Error
	code: int
	{
		defer cleanup_err = os.remove_all(string(path))
		code = run()
	}
	if cleanup_err != nil {
		fmt.eprintfln("replay scratch cleanup failed: %v", cleanup_err)
		if code == 0 {return 1}
	}
	return code
}
