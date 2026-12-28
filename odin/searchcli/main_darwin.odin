#+build darwin
package searchcli

// Entry point for `noko search`. Parsing and help never touch a store. Output
// is rendered completely before the first byte is written, so a failure leaves
// stdout empty. A transport failure after bytes are written cannot retract them.

import "core:c"
import "core:mem"

foreign import sc_signal "system:c"

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(default_calling_convention = "c")
foreign sc_signal {
	@(private, link_name = "sigaction")
	sc_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
}

@(private)
SIGPIPE :: 13
@(private)
SIG_IGN :: uintptr(1)

STDOUT :: i32(1)
STDERR :: i32(2)

// Exit statuses: 0 success (possibly no results), 1 operational failure,
// 2 usage. The writes go to the given descriptors so tests can capture them.
run :: proc(tail: []string, out_fd, err_fd: i32, allocator: mem.Allocator, host_hook: ^Host = nil) -> int {
	context.allocator = allocator
	parsed, pf := parse(tail, allocator)
	if pf == .Usage {
		_ = write_all(err_fd, "noko search: error: invalid usage\n")
		_ = write_all(err_fd, USAGE)
		return 2
	}
	if pf != .None {
		_ = write_all(err_fd, "noko search: error: out of memory\n")
		return 1
	}
	defer parsed_release(&parsed)
	if parsed.help {
		if !write_all(out_fd, HELP) {
			_ = write_all(err_fd, "noko search: error: writing the result failed\n")
			return 1
		}
		return 0
	}
	host := Host{bindings = parsed.bindings}
	if host_hook != nil {
		host = host_hook^
		host.bindings = parsed.bindings
	}
	res, f := execute(&host, parsed.request, allocator)
	if f != .None {
		_ = write_all(err_fd, "noko search: error: ")
		_ = write_all(err_fd, failure_message(f))
		_ = write_all(err_fd, "\n")
		if f == .Usage {return 2}
		return 1
	}
	defer results_release(&res)
	text, ok := render(res.rows, parsed.request.output, allocator)
	if !ok {
		_ = write_all(err_fd, "noko search: error: out of memory\n")
		return 1
	}
	defer delete(text, allocator)
	if !write_all(out_fd, string(text)) {
		_ = write_all(err_fd, "noko search: error: writing the result failed\n")
		return 1
	}
	return 0
}

// The explicit index command. Same exit statuses and the same rule that the
// output is complete before the first byte is written.
run_index :: proc(tail: []string, out_fd, err_fd: i32, allocator: mem.Allocator, host_hook: ^Host = nil) -> int {
	context.allocator = allocator
	parsed, pf := parse_index(tail, allocator)
	if pf == .Usage {
		_ = write_all(err_fd, "noko search-index: error: invalid usage\n")
		_ = write_all(err_fd, INDEX_USAGE)
		return 2
	}
	if pf != .None {
		_ = write_all(err_fd, "noko search-index: error: out of memory\n")
		return 1
	}
	defer parsed_release(&parsed)
	if parsed.help {
		if !write_all(out_fd, INDEX_HELP) {
			_ = write_all(err_fd, "noko search-index: error: writing the result failed\n")
			return 1
		}
		return 0
	}
	host := Host{bindings = parsed.bindings}
	if host_hook != nil {
		host = host_hook^
		host.bindings = parsed.bindings
	}
	if parsed.topic_memory.count > 0 {
		f := run_topic_memory_index(&parsed, out_fd, allocator, host_hook)
		if f == .None {return 0}
		_ = write_all(err_fd, "noko search-index: error: ")
		_ = write_all(err_fd, failure_message(f))
		_ = write_all(err_fd, "\n")
		return 1
	}
	res, f := execute_index(&host, parsed.action, parsed.request, parsed.index_dir, allocator)
	if f != .None {
		_ = write_all(err_fd, "noko search-index: error: ")
		_ = write_all(err_fd, failure_message(f))
		_ = write_all(err_fd, "\n")
		if f == .Usage {return 2}
		return 1
	}
	defer index_result_release(&res)
	text, ok := render_index(&res, parsed.request.output, allocator)
	if !ok {
		_ = write_all(err_fd, "noko search-index: error: out of memory\n")
		return 1
	}
	defer delete(text, allocator)
	if !write_all(out_fd, string(text)) {
		_ = write_all(err_fd, "noko search-index: error: writing the result failed\n")
		return 1
	}
	return 0
}

// `tail` is argv after "search-index".
process_index_main :: proc(tail: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	_ = sc_sigaction(SIGPIPE, &ignore, nil)
	return run_index(tail, STDOUT, STDERR, context.allocator)
}

// `tail` is argv after "search". SIGPIPE is ignored so a closed stdout is a
// write error and not a signal death. SIGINT and SIGTERM end the process with
// nothing written, because nothing is written before the result is complete.
process_main :: proc(tail: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	_ = sc_sigaction(SIGPIPE, &ignore, nil)
	return run(tail, STDOUT, STDERR, context.allocator)
}
