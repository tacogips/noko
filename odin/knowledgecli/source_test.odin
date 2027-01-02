#+test
package knowledgecli

import kn "../knowledge"
import "core:strings"
import "core:testing"

@(test)
source_parser_and_exact_consent :: proc(t: ^testing.T) {
	argv := []string{"source", "create", "alpha", "--store", "/s", "--generation", "0",
		"--library", "lib", "--notebook", "book", "--topic", "east", "--actor", "user",
		"--confirm", "create", "user", "alpha", "0", "lib", "book", "topic", "east"}
	oversized: [MAX_SOURCE_ARGS + 1]string
	copy(oversized[:], argv)
	_, excess := parse_source(oversized[:])
	testing.expect_value(t, excess, Usage.Oversized)
	too_many: [MAX_KNOWLEDGE_ARGS + 1]string
	copy(too_many[:], []string{"list", "--source", "alpha", "--generation", "1"})
	_, excess = parse(too_many[:])
	testing.expect_value(t, excess, Usage.Oversized)
	cmd, usage := parse_source(argv)
	testing.expect(t, usage == .None && cmd.consent)
	for i in 14 ..< len(argv) {
		if i == 15 {continue} // flag spelling
		before := argv[i]
		argv[i] = "mismatch"
		if i == 22 { // a valid mismatching topic-presence token
			cmd, usage = parse_source(argv[:23])
		} else {
			cmd, usage = parse_source(argv)
		}
		testing.expectf(t, usage == .None && !cmd.consent, "consent field %d", i)
		argv[i] = before
	}
	for name in ([]string{"", "Alpha", "東", "a/b", "a\x00", "a*", "1a", "aabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijkl"}) {
		testing.expectf(t, !source_name_valid(name), "invalid source name %q", name)
	}
	testing.expect(t, source_name_valid("aabcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyzabcdefghijk"))
	testing.expect(t, source_name_valid("a-8_z"))
	for bad in ([][]string{
		{"source", "list"}, {"source", "list", "alpha", "--store", "/s"},
		{"source", "inspect", "alpha", "--store", "/s", "--store", "/s"},
		{"source", "test", "alpha", "--store", "relative", "--generation", "1"},
		{"source", "test", "alpha", "--store", "/s", "--generation", "0"},
		{"source", "test", "alpha", "--store", "/s", "--generation", "01"},
		{"source", "test", "alpha", "--store", "/s", "--generation", "18446744073709551616"},
		{"source", "test", "alpha", "--store", "/s", "--generation", "1", "--topicless"},
		{"source", "inspect", "alpha", "--store", "/s\x00"},
	}) {
		_, usage = parse_source(bad)
		testing.expectf(t, usage != .None, "accepted %v", bad)
	}
}

@(test)
source_transition_limits_and_tombstones :: proc(t: ^testing.T) {
	catalogue: Source_Catalogue
	command := Source_Command{action = .Create, name = "alpha", consent = true, req = Request{library = "lib", notebook = "book"}}
	row, index, insert, why := source_transition(&catalogue, &command)
	testing.expect(t, why == .None && index == 0 && insert && row.generation == 1)
	catalogue.count = SOURCE_COUNT
	_, _, _, why = source_transition(&catalogue, &command)
	testing.expect_value(t, why, Source_Error.Capacity)
	catalogue.count, catalogue.rows[0] = 1, row
	command.action = .Rotate
	_, _, _, why = source_transition(&catalogue, &command)
	testing.expect_value(t, why, Source_Error.Stale)
	catalogue.rows[0].generation = max(u64)
	command.req.generation = max(u64)
	_, _, _, why = source_transition(&catalogue, &command)
	testing.expect_value(t, why, Source_Error.Exhausted)
	command.action, command.req.generation = .Revoke, max(u64) - 1
	catalogue.rows[0].generation = command.req.generation
	tombstone, _, _, reason := source_transition(&catalogue, &command)
	testing.expect(t, reason == .None && tombstone.revoked && tombstone.scope == (kn.Scope{}) && tombstone.generation == max(u64))
	catalogue.rows[0] = tombstone
	command.action, command.req.generation = .Create, 0
	_, _, _, why = source_transition(&catalogue, &command)
	testing.expect_value(t, why, Source_Error.Revoked)
}

@(private)
source_rehash_test :: proc(data: []u8) {
	at := len(data) - SOURCE_DIGEST
	digest := kn.content_id_of(data[:at])
	copy(data[at:], digest[:])
}

@(test)
source_codec_rejects_corrupt_and_noncanonical_images :: proc(t: ^testing.T) {
	binding := Source_Binding{505, 3, 5}
	catalogue := Source_Catalogue{count = 2}
	catalogue.rows[0] = Source_Row{"alpha", 1, false, kn.Scope{"lib", "book", "east"}}
	catalogue.rows[1] = Source_Row{name = "beta", generation = 2, revoked = true}
	data, why := source_encode(&catalogue, binding, context.allocator)
	testing.expect_value(t, why, Source_Error.None)
	if why != .None {return}
	defer delete(data)
	reopened: Source_Catalogue
	testing.expect_value(t, source_decode(data, binding, &reopened), Source_Error.None)
	testing.expect(t, reopened == catalogue)
	testing.expect_value(t, source_decode(data, Source_Binding{505, 3, 6}, &reopened), Source_Error.Foreign)
	testing.expect_value(t, source_decode(data[:len(data) - 1], binding, &reopened), Source_Error.Corrupt)
	last := len(data) - 1
	data[last] ~= 1
	testing.expect_value(t, source_decode(data, binding, &reopened), Source_Error.Corrupt)
	data[last] ~= 1
	for sample in ([][2]int{[2]int{SOURCE_HEADER, 255}, {SOURCE_HEADER + 7, 0},
		{SOURCE_HEADER + 15, 3}, {SOURCE_HEADER + 27, 4}}) {
		index, replacement := sample[0], u8(sample[1])
		before := data[index]
		data[index] = replacement
		source_rehash_test(data)
		testing.expect_value(t, source_decode(data, binding, &reopened), Source_Error.Corrupt)
		data[index] = before
		source_rehash_test(data)
	}
	testing.expect(t, strings.has_prefix(string(data), SOURCE_MAGIC))
}
