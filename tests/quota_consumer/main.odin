package main

// External consumer of the public odin/quotacli surface only. It runs the
// synchronous runner with an in-memory host and checks one exact result.

import "core:fmt"
import "core:os"
import "core:strings"
import quota "../../odin/agentquota"
import cli "../../odin/quotacli"

State :: struct {
	input: string,
	done:  bool,
	out:   [dynamic]u8,
	err:   [dynamic]u8,
}

sample :: proc(ctx: rawptr) -> (u64, u64, bool) {
	return 1, 5_000_000, true
}

read :: proc(ctx: rawptr, buf: []u8, wait_ms: u64) -> (int, cli.Io_Status) {
	s := (^State)(ctx)
	if s.done { return 0, .Eof }
	s.done = true
	return copy(buf, s.input), .Ok
}

write :: proc(ctx: rawptr, stream: cli.Stream, data: []u8, wait_ms: u64) -> (int, cli.Io_Status) {
	s := (^State)(ctx)
	if stream == .Out { append(&s.out, ..data) } else { append(&s.err, ..data) }
	return len(data), .Ok
}

main :: proc() {
	s := State{input = "Trial credits: 25/100"}
	defer delete(s.out)
	defer delete(s.err)
	host := cli.Host{ctx = &s, clock = quota.Clock{ctx = &s, sample = sample}, read = read, write = write}
	code := cli.run({"--source", "text", "--route", "kiro"}, host)
	out := string(s.out[:])
	if code != 0 || len(s.err) != 0 || !strings.has_prefix(out, `{"route":"kiro","source":"text","observed_ms":5000000,"received_ms":5000000,`) || !strings.has_suffix(out, "}\n") {
		fmt.eprintfln("quota consumer: exit %d out %q err %q", code, out, string(s.err[:]))
		os.exit(1)
	}
	fmt.println("quota consumer ok")
}
