#+build darwin
#+vet explicit-allocators

package main

import "core:mem"
import "core:os"
import "core:sys/posix"

@(private = "file")
NOKO_APPROVAL_CONSUMER_REVISION :: #config(NOKO_APPROVAL_CONSUMER_REVISION, "")

@(private)
inventory :: proc(args: []string, manifest_parent, corpus_parent: posix.FD, allocator: mem.Allocator) -> Result {
	order: [APPROVAL_DIRECTED_COUNT]Expected
	result, _ := inventory_with_pin(args, manifest_parent, corpus_parent, order[:], allocator)
	return result
}

// On exact request agreement, the returned pin borrows order until the
// caller changes or releases that storage. Agreement transfers custody of
// both parent descriptor numbers, except for reserved standard streams.
@(private = "file")
inventory_with_pin :: proc(
	args: []string, manifest_parent, corpus_parent: posix.FD, order: []Expected, allocator: mem.Allocator,
) -> (Result, Pin) {
	request, pin, issue := inventory_request(args, order)
	if issue.err != .None do return {first = issue}, {}

	manifest_reserved := 0 <= manifest_parent && manifest_parent <= 2
	corpus_reserved := 0 <= corpus_parent && corpus_parent <= 2
	result: Result
	switch {
	case manifest_reserved:
		result.first = manifest_issue(.Identity, "Manifest_Parent", "fd")
	case corpus_reserved:
		result.first = manifest_issue(.Identity, "Corpus_Parent", "fd")
	case manifest_parent == corpus_parent:
		result.first = manifest_issue(.Identity, "Corpus_Parent", "identity")
	case:
		result = inventory_observe(manifest_parent, corpus_parent, request.manifest, request.directory, &pin, allocator)
	}
	if !corpus_reserved {
		retained_close(&result, corpus_parent, "Close_Corpus_Parent")
	}
	if !manifest_reserved && manifest_parent != corpus_parent {
		retained_close(&result, manifest_parent, "Close_Manifest_Parent")
	}
	result.matched = result.matched && result.first.err == .None && result.cleanup.err == .None
	return result, pin
}

// The executable provides the revision at compile time. This helper borrows
// stdout and requires the process entry point to suppress SIGPIPE.
@(private)
inventory_command :: proc(
	args: []string, manifest_parent, corpus_parent, output: posix.FD, allocator: mem.Allocator,
	$revision: string,
) -> int {
	order: [APPROVAL_DIRECTED_COUNT]Expected
	result: Result
	pin: Pin
	if inventory_commit_hex(revision) {
		result, pin = inventory_with_pin(args, manifest_parent, corpus_parent, order[:], allocator)
	} else {
		result.first = manifest_issue(.Authority, "Consumer_Revision", "revision")
	}
	if !inventory_finish_report(output, &pin if pin.order != nil else nil, result, revision) {
		return 3
	}
	return inventory_exit(result)
}

@(private = "file")
inventory_finish_report :: proc(output: posix.FD, pin: ^Pin, result: Result, revision: string) -> bool {
	flags := posix.fcntl(output, .GETFL)
	if flags < 0 do return false

	// The report writer bounds bytes and EINTR retries. Nonblocking output
	// also makes pipe backpressure a report failure. Restore inherited flags.
	nonblocking := flags | posix.O_NONBLOCK
	changed := flags != nonblocking
	if changed && posix.fcntl(output, .SETFL, nonblocking) < 0 do return false
	written := inventory_write_report(output, pin, result, revision)
	if changed && posix.fcntl(output, .SETFL, flags) < 0 do return false
	return written
}

main :: proc() {
	if posix.signal(.SIGPIPE, auto_cast posix.SIG_IGN) == auto_cast posix.SIG_ERR do os.exit(3)
	args := os.args[1:] if len(os.args) > 0 else nil
	os.exit(inventory_command(args, 3, 4, posix.STDOUT_FILENO, context.allocator, NOKO_APPROVAL_CONSUMER_REVISION))
}
