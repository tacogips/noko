#+test
package eventsserve

import "core:mem/virtual"
import "core:testing"

@(test)
source_frames_at_every_byte :: proc(t: ^testing.T) {
	row := "{\"t\":-2,\"payload\":{\"text\":\"雪\"}}\r\n"
	for boundary in 0 ..< len(row) {
		first, status := source_frame(transmute([]u8)row[:boundary], 0)
		testing.expect_value(t, status, Source_Frame.Partial)
		last, complete := source_frame(transmute([]u8)row[boundary:], first)
		testing.expect_value(t, complete, Source_Frame.Complete)
		testing.expect_value(t, first + last, len(row))
	}
	_, large := source_frame(transmute([]u8)string("x"), MAX_SOURCE_RECORD)
	testing.expect_value(t, large, Source_Frame.Oversize)
}

@(test)
source_recording_normalizes_before_delivery :: proc(t: ^testing.T) {
	scratch: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) do return
	defer virtual.arena_destroy(&scratch)
	a := virtual.arena_allocator(&scratch)
	b := Source_Binding{id = "hook", adapter = .Webhooky}
	first, ok := recording_page(transmute([]u8)string(`{"t":-3,"payload":{"a":1,"b":"雪"}}`), b, "", 44, a)
	second, again := recording_page(transmute([]u8)string(`{"payload":{"b":"雪","a":1},"t":-3}`), b, "", 45, a)
	if !testing.expect(t, ok && again && len(first.events) == 1 && len(second.events) == 1) do return
	testing.expect_value(t, first.events[0], second.events[0])
	skipped, valid := recording_page(transmute([]u8)string(`{"t":-3,"fetched":true,"payload":null}`), b, "", 0, a)
	testing.expect(t, valid && len(skipped.events) == 0)
	for raw in ([][]u8{
		transmute([]u8)string(`{"t":0,"t":1,"payload":{}}`),
		transmute([]u8)string(`{"t":1.5,"payload":{}}`),
		transmute([]u8)string(`{"t":1,"fetched":null,"payload":{}}`),
		transmute([]u8)string(`{"t":1}`),
	}) {
		_, accepted := recording_page(raw, b, "", 0, a)
		testing.expect(t, !accepted)
	}
}

@(test)
source_grant_path_and_cli :: proc(t: ^testing.T) {
	for path in ([]string{"", "/outside", "a//b", "a/../b", "a/.", "a/", "bad\x00secret"}) {
		testing.expect(t, !source_relative(path), path)
	}
	testing.expect(t, source_relative("private/recording.jsonl"))
	opts, good := parse_args({"--source-grants", "serve", "--help"})
	testing.expect(t, opts.source_grants && opts.help && good.reason == "")
	_, duplicate := parse_args({"serve", "--source-grants", "--source-grants"})
	testing.expect_value(t, duplicate.name, "source-grants")
	_, emit := parse_args({"emit", "source", "--source-grants", "--help"})
	testing.expect(t, emit.reason != "")
}
