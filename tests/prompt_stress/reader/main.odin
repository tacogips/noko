// Phase 6 native reader: a fresh process that verifies one prompt run through the
// public host and prints its view as one JSON object. It opens, views and
// closes. A leak or a bad free fails the process.
//
//   reader STORE_ROOT
#+build darwin
package main

import host "../../../odin/runhost"
import "core:fmt"
import "core:mem"
import "core:os"

RUN_ID :: 7
EXIT_REFUSED :: 1
EXIT_USAGE :: 2
EXIT_MEMORY :: 3

number :: proc(name: string, value: u64) {
	fmt.printf("\"%s\":%d,", name, value)
}

word :: proc(name: string, value: any) {
	fmt.printf("\"%s\":\"%v\",", name, value)
}

hex :: proc(name: string, bytes: []u8) {
	fmt.printf("\"%s\":\"", name)
	for b in bytes {fmt.printf("%02x", b)}
	fmt.print("\",")
}

read :: proc(root: string) -> int {
	h, reason := host.prompt_host_open(root, RUN_ID, context.allocator)
	if h == nil {
		fmt.eprintfln("reader refused: %v", reason)
		return EXIT_REFUSED
	}
	defer host.prompt_host_close(h)
	v := host.prompt_host_view(h)
	fmt.print("{")
	number("revision", v.revision)
	hex("digest", v.digest[:])
	word("phase", v.phase)
	word("rejection", v.rejection)
	number("parent_step", u64(v.parent.ticket.step))
	number("parent_serial", u64(v.parent.ticket.serial))
	number("parent_attempt", v.parent.attempt)
	number("successor_step", u64(v.successor.ticket.step))
	number("successor_serial", u64(v.successor.ticket.serial))
	number("successor_attempt", v.successor.attempt)
	number("parked_revision", v.parked_revision)
	number("retried_revision", v.retried_revision)
	number("parent_frame", v.parent_frame_bytes)
	number("successor_frame", v.successor_frame_bytes)
	number("retry_id", v.retry_id)
	number("retry_head", v.retry_head)
	hex("intent", v.intent[:])
	hex("image", v.image[:])
	number("image_size", u64(v.image_size))
	number("effective_limit", u64(v.effective_limit))
	number("scheduler_used", u64(v.scheduler_used))
	number("charged", v.charged)
	number("launches", u64(v.launches))
	number("allowance_used", u64(v.allowance_used))
	word("terminal", v.terminal)
	word("blocked", v.blocked)
	fmt.printfln("\"unknown\":\"%v\"}}", v.unknown)
	return 0
}

main :: proc() {
	if len(os.args) != 2 {
		fmt.eprintln("usage: reader STORE_ROOT")
		os.exit(EXIT_USAGE)
	}
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	context.allocator = mem.tracking_allocator(&track)
	code := read(os.args[1])
	if len(track.allocation_map) != 0 || len(track.bad_free_array) != 0 {
		fmt.eprintln("reader: leak or bad free")
		os.exit(EXIT_MEMORY)
	}
	os.exit(code)
}
