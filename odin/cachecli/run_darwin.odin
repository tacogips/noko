#+build darwin
package cachecli

// Files, streams, clock and dispatch of `noko cache`.

import cache "../cache"
import policy "../cachepolicy"
import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Borrowed through run and never closed by it.
Streams :: struct {
	in_fd:  i32,
	out_fd: i32,
	err_fd: i32,
}

@(private)
FILE_LIMIT :: 256 * 1024 * 1024

@(private)
Failure :: struct {
	status:  int, // 0 success, 1 runtime, 2 usage
	message: string,
}

@(private)
EXHAUSTED :: Failure{1, "cache ran out of memory"}

@(private)
usage :: proc(message: string) -> Failure {
	return Failure{2, message}
}

@(private)
runtime_failure :: proc(message: string) -> Failure {
	return Failure{1, message}
}

@(private)
cache_failure :: proc(err: cache.Error) -> Failure {
	#partial switch err {
	case .None:
		return {}
	case .Invalid:
		return usage(cache.message(err))
	}
	return runtime_failure(cache.message(err))
}

@(private)
write_all :: proc(fd: i32, data: string) -> bool {
	done := 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 && posix.errno() == .EINTR {
			continue
		}
		if n <= 0 {
			return false
		}
		done += int(n)
	}
	return true
}

// The system read, replaced by tests that interrupt or shorten it.
@(private)
Read :: proc "c" (fd: posix.FD, buffer: [^]byte, count: c.size_t) -> c.ssize_t

@(private)
read_all :: proc(fd: posix.FD, read: Read = posix.read) -> (string, bool) {
	b := strings.builder_make()
	buffer := make([]u8, 65536)
	// A read into no buffer would look like the end of the input.
	if len(buffer) != 65536 {
		return "", false
	}
	for {
		n := int(read(fd, raw_data(buffer), c.size_t(len(buffer))))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return "", false
		}
		if n == 0 {
			return strings.to_string(b), true
		}
		if strings.builder_len(b) + n > FILE_LIMIT {
			return "", false
		}
		strings.write_bytes(&b, buffer[:n])
	}
}

// One JSON document from a file or, for "-", standard input.
@(private)
document :: proc(path: string, streams: Streams) -> (value: policy.Value, failure: Failure) {
	fd := posix.FD(streams.in_fd)
	if path != "-" {
		fd = posix.open(strings.clone_to_cstring(path), {.CLOEXEC})
		if fd < 0 {
			return value, runtime_failure("cache input file is unreadable")
		}
	}
	text, ok := read_all(fd)
	if path != "-" && posix.close(fd) != .OK {
		ok = false
	}
	if !ok {
		return value, runtime_failure("cache input file is unreadable")
	}
	parsed, valid := policy.parse(text)
	if !valid {
		return value, usage("invalid JSON input")
	}
	return parsed, {}
}

@(private)
option_number :: proc(command: Command, name: string, fallback: i64) -> (i64, bool) {
	text, ok := command.options[name]
	if !ok {
		return fallback, true
	}
	return number(text)
}

@(private)
finish :: proc(result: ^cache.Result, err: cache.Error, sorted: bool) -> (string, Failure) {
	if err != .None {
		return "", cache_failure(err)
	}
	defer cache.destroy_result(result)
	if sorted {
		return cache.encode_sorted_stats(result^), {}
	}
	return cache.encode_result(result^), {}
}

@(private)
now_ms :: proc() -> i64 {
	return time.to_unix_nanoseconds(time.now()) / 1_000_000
}

@(private)
maintain :: proc(store: cache.Store, command: Command, streams: Streams, memory: ^policy.Latch) -> (string, Failure) {
	seconds, ok := option_number(command, "max-duration-seconds", 120)
	if !ok || seconds < 1 || seconds > 3600 {
		return "", usage("invalid --max-duration-seconds")
	}
	value, failure := document(command.options["cache-ids-file"], streams)
	if failure.status != 0 {
		return "", failure
	}
	ids, ids_ok := cache.decode_keys(value)
	if !ids_ok {
		return "", usage("cache ids must be an array of strings")
	}
	if memory.failed {
		return "", EXHAUSTED
	}
	report, err := cache.maintain(store, ids, now_ms(), seconds * 1_000_000_000)
	if err != .None {
		return "", cache_failure(err)
	}
	defer cache.destroy_maintenance(&report)
	return cache.encode_maintenance(report), {}
}

// memory latches every allocation of the invocation. Nothing reaches the store
// after one failed: a root, an option or a parsed document may be incomplete.
@(private)
dispatch :: proc(command: Command, streams: Streams, app_root: string, memory: ^policy.Latch, reconciles: ^int) -> (string, Failure) {
	root, explicit := command.options["cache-root"]
	if !explicit {
		if app_root == "" {
			return "", runtime_failure("no application root, pass --cache-root")
		}
		root = strings.concatenate({app_root, "/cache"})
	}
	if memory.failed {
		return "", EXHAUSTED
	}
	store := cache.Store{root = root}
	if command.operation == .Maintain {
		return maintain(store, command, streams, memory)
	}
	id := command.id
	scope := command.options["scope"]
	switch command.operation {
	case .None, .Maintain:
	case .Configure:
		ttl, ttl_ok := option_number(command, "ttl-seconds", policy.DEFAULT_TTL_SECONDS)
		capacity, capacity_ok := option_number(command, "max-bytes", policy.DEFAULT_CAPACITY)
		if !ttl_ok || !capacity_ok {
			return "", usage("invalid cache policy")
		}
		result, err := cache.configure(store, id, {ttl, capacity}, now_ms())
		return finish(&result, err, true)
	case .Put:
		entries: []cache.Put
		single: [1]cache.Put
		if path, ok := command.options["entries-file"]; ok {
			value, failure := document(path, streams)
			if failure.status != 0 {
				return "", failure
			}
			decoded, decoded_ok := cache.decode_puts(value)
			if !decoded_ok {
				return "", usage("invalid cache entries")
			}
			entries = decoded
		} else {
			value, failure := document(command.options["payload-file"], streams)
			if failure.status != 0 {
				return "", failure
			}
			single[0] = {key = command.options["key"], fetched_at = command.options["fetched-at"], payload = policy.canonical(value)}
			entries = single[:]
		}
		references: Maybe(string)
		if path, ok := command.options["references-file"]; ok {
			value, failure := document(path, streams)
			if failure.status != 0 {
				return "", failure
			}
			references = policy.canonical(value)
		}
		if memory.failed {
			return "", EXHAUSTED
		}
		result, err := cache.put(store, id, scope, entries, now_ms(), references)
		return finish(&result, err, false)
	case .Get:
		wanted: []string
		single: [1]string
		if path, ok := command.options["keys-file"]; ok {
			value, failure := document(path, streams)
			if failure.status != 0 {
				return "", failure
			}
			decoded, decoded_ok := cache.decode_keys(value)
			if !decoded_ok {
				return "", usage("cache keys must be an array of strings")
			}
			wanted = decoded
		} else {
			single[0] = command.options["key"]
			wanted = single[:]
		}
		limit, limit_ok := option_number(command, "max-output-bytes", cache.MAXIMUM_FRAME_BYTES)
		if !limit_ok {
			return "", usage("invalid --max-output-bytes")
		}
		if memory.failed {
			return "", EXHAUSTED
		}
		result, err := cache.get(store, id, scope, wanted, now_ms(), limit)
		return finish(&result, err, false)
	case .Keys:
		listed, err := cache.keys(store, id, scope)
		if err != .None {
			return "", cache_failure(err)
		}
		defer cache.destroy_keys(&listed)
		return cache.encode_keys(listed), {}
	case .Delete:
		entries: []cache.Reference
		single: [1]cache.Reference
		if path, ok := command.options["entries-file"]; ok {
			value, failure := document(path, streams)
			if failure.status != 0 {
				return "", failure
			}
			decoded, decoded_ok := cache.decode_references(value)
			if !decoded_ok {
				return "", usage("invalid cache references")
			}
			entries = decoded
		} else {
			single[0] = {command.options["key"], command.options["expected-revision"]}
			entries = single[:]
		}
		if memory.failed {
			return "", EXHAUSTED
		}
		result, err := cache.delete_entries(store, id, scope, entries, now_ms())
		return finish(&result, err, false)
	case .Protect:
		entries: []cache.Protection
		single: [1]cache.Protection
		if path, ok := command.options["entries-file"]; ok {
			value, failure := document(path, streams)
			if failure.status != 0 {
				return "", failure
			}
			decoded, decoded_ok := cache.decode_protections(value)
			if !decoded_ok {
				return "", usage("invalid cache protections")
			}
			entries = decoded
		} else {
			single[0] = {command.options["key"], command.options["expected-revision"], true}
			entries = single[:]
		}
		if memory.failed {
			return "", EXHAUSTED
		}
		result, err := cache.protect(store, id, scope, entries, now_ms())
		return finish(&result, err, false)
	case .Reconcile:
		value, failure := document(command.options["references-file"], streams)
		if failure.status != 0 {
			return "", failure
		}
		snapshot := policy.canonical(value)
		if memory.failed {
			return "", EXHAUSTED
		}
		if reconciles != nil {
			reconciles^ += 1
		}
		result, err := cache.reconcile(store, id, scope, snapshot, now_ms())
		return finish(&result, err, false)
	case .Prune:
		result, err := cache.prune(store, id, now_ms())
		return finish(&result, err, true)
	}
	return "", usage("unknown cache operation")
}

// Run one command and return its process status. A committed mutation whose
// output cannot be written is reported and never retried.
run :: proc(args: []string, streams: Streams, app_root: string, allocator := context.allocator) -> int {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	return run_in(args, streams, app_root, mem.dynamic_arena_allocator(&arena))
}

// run over the allocator of one invocation, which releases everything at once.
// reconciles, nil outside tests, counts the calls of cache.reconcile, which takes
// no sequence, so a repeated one would leave no other trace. The caller owns it
// until the call returns.
@(private)
run_in :: proc(args: []string, streams: Streams, app_root: string, allocator: mem.Allocator, reconciles: ^int = nil) -> int {
	// lifetime: the latch outlives every use of context.allocator below.
	memory := policy.Latch{backing = allocator}
	context.allocator = policy.latch_allocator(&memory)

	command, message := parse(args)
	output: string
	failure: Failure
	switch {
	case memory.failed:
		failure = EXHAUSTED
	case message != "":
		failure = usage(message)
	case command.help:
		if command.operation == .None {
			output = GROUP_HELP
		} else {
			output = strings.concatenate({"Usage: noko cache ", NAMES[command.operation], " [arguments]\nOptions: ", OPTIONS[command.operation], "\n"})
		}
	case:
		line: string
		line, failure = dispatch(command, streams, app_root, &memory, reconciles)
		if failure.status == 0 {
			output = strings.concatenate({line, "\n"})
		}
	}
	// Also decides over a diagnosis drawn from a shortened document, and over a
	// result that could not be encoded in full after its mutation committed.
	if memory.failed {
		failure = EXHAUSTED
	}
	if failure.status != 0 {
		// Three writes: the diagnosis needs no allocation.
		_ = write_all(streams.err_fd, "noko: error: ") && write_all(streams.err_fd, failure.message) && write_all(streams.err_fd, "\n")
		return failure.status
	}
	if !write_all(streams.out_fd, output) {
		_ = write_all(streams.err_fd, "noko: error: writing the result failed\n")
		return 1
	}
	return 0
}

// The process entry: standard streams and the application root under HOME.
process_main :: proc(args: []string) -> int {
	app_root := ""
	if home := posix.getenv("HOME"); home != nil && len(string(home)) > 0 {
		app_root = strings.concatenate({string(home), "/.noko/nokoapp"})
	}
	return run(args, Streams{0, 1, 2}, app_root)
}
