// The model rules through their public API (docs/migration/noko-custom-models.md
// section 9: T1, T2, T12, T13). Every expected value is a literal of this file.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import pm "../../../odin/profilemodels"
import pt "../../../odin/providertransport"

// "v/" and every byte 0x21 to 0x7e.
ALL :: "v/!\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~"
ALL_SEGMENT :: "v%2F%21%22%23%24%25%26%27%28%29%2A%2B%2C-.%2F0123456789%3A%3B%3C%3D%3E%3F%40ABCDEFGHIJKLMNOPQRSTUVWXYZ%5B%5C%5D%5E_%60abcdefghijklmnopqrstuvwxyz%7B%7C%7D~"
PREFIX :: "/v1beta/models/"
SUFFIX :: ":streamGenerateContent?alt=sse"

failures: int

expect :: proc(ok: bool, id: string, what: string, args: ..any) {
	if ok {return}
	failures += 1
	fmt.printf("FAIL: %s ", id)
	fmt.printfln(what, ..args)
}

// T12: the transport's copy of the Segment rule agrees with the owner.
same_segment :: proc(s: string) {
	expect(pt.model_valid(s) == pm.valid(s, .Segment), "T12", "rules differ on %q", s)
}

bytes_first_and_later :: proc() {
	first, later := 0, 0
	for v in 0 ..= 255 {
		head := [2]u8{u8(v), 'a'}
		tail := [2]u8{'a', u8(v)}
		visible := v >= 0x21 && v <= 0x7e
		a := pm.valid(string(head[:]), .Open)
		b := pm.valid(string(tail[:]), .Open)
		expect(a == (visible && v != '-'), "T1", "first byte %d", v)
		expect(b == visible, "T1", "later byte %d", v)
		if a {first += 1}
		if b {later += 1}
		same_segment(string(head[:]))
		same_segment(string(tail[:]))
		single := [1]u8{u8(v)}
		same_segment(string(single[:]))
	}
	expect(first == 93 && later == 94, "T1", "accepted %d first and %d later", first, later)
}

lengths_and_tables :: proc() {
	long := strings.concatenate({"v/", strings.repeat("m", 255)})
	for rule in pm.Rule {
		expect(!pm.valid("", rule), "T2", "empty %v", rule)
		expect(pm.valid(long[:256], rule), "T2", "256 bytes %v", rule)
		expect(!pm.valid(long[:257], rule), "T2", "257 bytes %v", rule)
	}
	expect(pm.valid("a", .Open) && pm.valid("m", .Segment), "T2", "one byte")
	for s in ([]string{"a/b", "a/b/c", "a//b"}) {expect(pm.valid(s, .Pi), "T2", "pi accepts %q", s)}
	for s in ([]string{"a", "/a", "a/"}) {expect(!pm.valid(s, .Pi), "T2", "pi refuses %q", s)}
	for s in ([]string{".", ".."}) {expect(!pm.valid(s, .Segment), "T2", "segment refuses %q", s)}
	for s in ([]string{"...", "a/.."}) {expect(pm.valid(s, .Segment), "T2", "segment accepts %q", s)}
	for s in ([]string{"", "a", ".", "..", "...", "a/..", "a/b", "/a", "a/", "a//b", "a b", "-a", long[:256], long[:257]}) {
		same_segment(s)
	}
}

allowed :: proc(segment: string, model: string) -> bool {
	return pt.origin_allowed(.Gemini, strings.concatenate({PREFIX, segment, SUFFIX}), model)
}

// T13: only the literal encoded segment passes.
encoded_segment :: proc() {
	expect(len(ALL) == 96, "T13", "ALL is %d bytes", len(ALL))
	expect(allowed(ALL_SEGMENT, ALL), "T13", "the literal segment")
	expect(!allowed(ALL, ALL), "T13", "raw")
	lower, _ := strings.replace_all(ALL_SEGMENT, "%2F", "%2f")
	expect(!allowed(lower, ALL), "T13", "lower-case hex")
	twice, _ := strings.replace_all(ALL_SEGMENT, "%", "%25")
	expect(!allowed(twice, ALL), "T13", "encoded twice")
	expect(!allowed(ALL_SEGMENT[:len(ALL_SEGMENT) - 1], ALL), "T13", "one byte short")
	expect(!allowed(strings.concatenate({ALL_SEGMENT, "a"}), ALL), "T13", "one byte long")
	expect(!allowed("a/b", "a/b"), "T13", "a raw slash")
	expect(allowed("a%2Fb", "a/b"), "T13", "an encoded slash")
	expect(!allowed("..", ".."), "T13", "a dot segment")
}

main :: proc() {
	bytes_first_and_later()
	lengths_and_tables()
	encoded_segment()
	if failures > 0 {os.exit(1)}
	fmt.println("custom_models consumer: T1 T2 T12 T13 passed")
}
