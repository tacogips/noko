package main

import "core:crypto/hmac"
import "core:encoding/hex"
import "core:encoding/json"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import journal "../../../../odin/connectors/intentstore"
import soc "../../../../odin/connectors/soceffects"

_ :: hmac
_ :: hex
_ :: json
_ :: mem
_ :: strings
_ :: posix
_ :: testing
_ :: soc

when journal.RACE_AUDIT {
	@(private = "file")
	INSPECT_TEST_NONCE :: soc.Digest{0 = 1}
	INSPECT_TEST_RECORD_SIZE :: 951
	INSPECT_TEST_PARENT_START :: 268
	INSPECT_TEST_TAG_START :: INSPECT_TEST_RECORD_SIZE - size_of(soc.Digest)

	@(private = "file")
	race_inspect_test_digest :: proc(domain: u8, data: []u8) -> soc.Digest {
		message: [1 + INSPECT_TEST_RECORD_SIZE]u8
		assert(len(data) <= len(message) - 1)
		message[0] = domain
		copy(message[1:], data)
		out: soc.Digest
		nonce := INSPECT_TEST_NONCE
		hmac.sum(.SHA256, out[:], message[:1+len(data)], nonce[:])
		return out
	}

	@(test)
	x_race_inspector_binds_production_preview_and_claim :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			approval := fixture.apply.approval
			nonce := INSPECT_TEST_NONCE
			nonce_hex, encoded_nonce := hex.encode(nonce[:], a)
			confirm, encoded := hex.encode(approval.confirm[:], a)
			if !testing.expect(t, encoded_nonce == nil && encoded == nil) {return}
			args := []string{fixture.intent, string(confirm)}
			before, valid := race_inspect_fixture(fixture.dir, args, string(nonce_hex), "")
			_, bad_nonce := race_inspect_fixture(fixture.dir, args, "00", "")
			_, bad_partial := race_inspect_fixture(fixture.dir, args, string(nonce_hex), "Preview")
			testing.expect(t, !bad_nonce && !bad_partial)
			if !testing.expect(t, valid) {return}
			testing.expect(t, before.entries[.Preview].state == .Verified && before.entries[.Clock].state == .Verified)
			testing.expect(t, before.entries[.Consumed].state == .Missing && before.entries[.Submission].state == .Missing)
			testing.expect(t, before.issued == now(nil) && before.expires - before.issued == soc.APPROVAL_SECONDS)
			testing.expect_value(t, before.intent, race_inspect_test_digest(2, approval.id[:]))
			testing.expect_value(t, before.confirmation, race_inspect_test_digest(4, approval.confirm[:]))
			clock_name, err := strings.concatenate({"x-time-", fixture.intent}, a)
			if !testing.expect(t, err == nil) {return}
			testing.expect_value(t, before.entries[.Clock].leaf,
				race_inspect_test_digest(1, transmute([]u8)clock_name))
			other, other_valid := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, {0 = 2}, nil)
			testing.expect(t, other_valid && other.intent != before.intent &&
				other.entries[.Clock].leaf != before.entries[.Clock].leaf &&
				other.entries[.Preview].fingerprint == before.entries[.Preview].fingerprint)

			fixture.host.effects.fault = proc(_: rawptr, point: soc.Fault, _: u32) -> bool {
				return point != .Before_Wire
			}
			call := Race_Test_Call{fixture = fixture, a = a}
			race_apply(&call)
			if !testing.expect(t, call.code == 1 && call.result.category == .Unknown && call.result.phase == 1) {return}
			after, read := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, nil)
			if !testing.expect(t, read) {return}
			e := &after.entries
			testing.expect_value(t, e[.Preview], before.entries[.Preview])
			for target in soc.X_Race_Inspect_Leaf.Consumed ..= .Claim {
				testing.expect_value(t, e[target].state, .Verified)
				testing.expect(t, e[target].commitments[0] == before.intent && e[target].fingerprint != {})
			}
			testing.expect(t, e[.Consumed].parent_as_tag == e[.Preview].commitments[2] &&
				e[.Action].parent_as_tag == e[.Consumed].commitments[2] &&
				e[.Claim].parent_as_tag == e[.Consumed].commitments[2] && e[.Claim].fields.ordinal == 1)
			testing.expect(t, e[.Receipt].state == .Missing && e[.Resolution].state == .Missing &&
				e[.Submission].state == .Verified && e[.Resource].state == .Verified)

			out := strings.builder_make(a)
			defer strings.builder_destroy(&out)
			if !testing.expect(t, race_inspect_json(&after, &out, a) == nil) {return}
			line := strings.to_string(out)
			testing.expect(t, !strings.contains(line, fixture.intent) && !strings.contains(line, string(confirm)))
			wire: struct {
				version: int,
				records: struct {Preview, Claim, Receipt: string},
				entries: struct {Claim, Receipt: struct {fingerprint: string, commitments: []string}},
			}
			if !testing.expect(t, json.unmarshal_string(line, &wire, allocator = a) == nil) {return}
			testing.expect(t, wire.version == 1 && wire.records.Preview == "Verified" &&
				wire.records.Claim == "Verified" && wire.records.Receipt == "Missing")
			testing.expect(t, len(wire.entries.Claim.fingerprint) == 64 && len(wire.entries.Claim.commitments) == 11 &&
				wire.entries.Receipt.fingerprint == "" && len(wire.entries.Receipt.commitments) == 0)
		})
	}

	@(test)
	x_race_inspector_distinguishes_partial_and_rejects_bad_mac :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			approval := fixture.apply.approval
			leaf_text, joined := strings.concatenate({"social-v1-", fixture.intent, "-2"}, a)
			if !testing.expect(t, joined == nil) {return}
			leaf, allocated := strings.clone_to_cstring(leaf_text, a)
			if !testing.expect(t, allocated == nil) {return}
			fd := posix.openat(fixture.dir, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
			if !testing.expect(t, fd >= 0) {return}
			defer testing.expect(t, posix.close(fd) == .OK)
			before, ordinary := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, nil)
			partial, held := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, soc.X_Race_Inspect_Leaf.Consumed)
			if !testing.expect(t, ordinary && held) {return}
			seen := partial.entries[.Consumed]
			testing.expect(t, before.entries[.Consumed].state == .Invalid && seen.state == .Partial &&
				seen.has_metadata && seen.metadata.size == 0 && seen.fingerprint == {} && seen.commitments == {})

			// Form the real Consumed coordinates from the production Preview.
			// The unchanged Preview tag cannot authenticate the changed bytes.
			raw_preview, joined_preview := strings.concatenate({"social-v1-", fixture.intent, "-1"}, a)
			if !testing.expect(t, joined_preview == nil) {return}
			preview_name, preview_allocated := strings.clone_to_cstring(raw_preview, a)
			if !testing.expect(t, preview_allocated == nil) {return}
			bytes: [INSPECT_TEST_RECORD_SIZE]u8
			if !testing.expect(t, journal.read(fixture.dir, preview_name, bytes[:])) {return}
			bytes[8] = 2
			copy(bytes[INSPECT_TEST_PARENT_START:], bytes[INSPECT_TEST_TAG_START:])
			if !testing.expect(t, journal.write_all(fd, bytes[:])) {return}
			bad, inspected := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, nil)
			testing.expect(t, inspected && bad.entries[.Consumed].state == .Invalid &&
				bad.entries[.Consumed].metadata.size == len(bytes) && bad.entries[.Consumed].commitments == {})
			_, false_hold := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, soc.X_Race_Inspect_Leaf.Consumed)
			testing.expect(t, !false_hold)

			wrong := approval.confirm
			wrong[0] ~= 1
			_, authorized := soc.x_race_inspect(fixture.dir, approval.id, wrong, INSPECT_TEST_NONCE, nil)
			testing.expect(t, !authorized)
		})
	}
	@(test)
	x_race_inspector_requires_parent_and_authenticated_clock :: proc(t: ^testing.T) {
		race_test_fixture(t, proc(t: ^testing.T, fixture: ^Race_Test_Fixture, a: mem.Allocator) {
			fixture.host.effects.fault = proc(_: rawptr, point: soc.Fault, _: u32) -> bool {
				return point != .Before_Wire
			}
			call := Race_Test_Call{fixture = fixture, a = a}
			race_apply(&call)
			if !testing.expect(t, call.code == 1 && call.result.phase == 1) {return}
			approval := fixture.apply.approval
			original, read := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, nil)
			if !testing.expect(t, read && original.entries[.Claim].state == .Verified) {return}

			text, joined := strings.concatenate({"social-v1-", fixture.intent, "-2"}, a)
			if !testing.expect(t, joined == nil) {return}
			leaf, allocated := strings.clone_to_cstring(text, a)
			if !testing.expect(t, allocated == nil) {return}
			record: [INSPECT_TEST_RECORD_SIZE]u8
			if !testing.expect(t, journal.read(fixture.dir, leaf, record[:])) {return}
			testing.expect_value(t, original.entries[.Consumed].fields.prefix,
				race_inspect_test_digest(17, record[:INSPECT_TEST_TAG_START]))
			record[INSPECT_TEST_PARENT_START] ~= 1
			// Authentication still succeeds, but an unrelated parent cannot
			// establish a verified Consumed or any descendant.
			hmac.sum(.SHA256, record[INSPECT_TEST_TAG_START:], record[:INSPECT_TEST_TAG_START], fixture.host.effects.key[:])
			fd := posix.openat(fixture.dir, leaf, {.WRONLY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, fd >= 0) {return}
			written := journal.write_all(fd, record[:])
			closed := posix.close(fd) == .OK
			if !testing.expect(t, written && closed) {return}
			broken, inspected := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, nil)
			if !testing.expect(t, inspected) {return}
			for target in soc.X_Race_Inspect_Leaf.Consumed ..= .Claim {
				testing.expect(t, broken.entries[target].state == .Invalid && broken.entries[target].commitments == {})
			}

			clock_text, clock_joined := strings.concatenate({"x-time-", fixture.intent}, a)
			if !testing.expect(t, clock_joined == nil) {return}
			clock_leaf, clock_allocated := strings.clone_to_cstring(clock_text, a)
			if !testing.expect(t, clock_allocated == nil) {return}
			fd = posix.openat(fixture.dir, clock_leaf, {.WRONLY, .NOFOLLOW, .CLOEXEC})
			if !testing.expect(t, fd >= 0) {return}
			clock := [2]i64le{i64le(original.issued + 1), i64le(original.expires + 1)}
			written = journal.write_all(fd, (cast(^[16]u8)&clock)[:])
			closed = posix.close(fd) == .OK
			if !testing.expect(t, written && closed) {return}
			_, clock_matches := soc.x_race_inspect(fixture.dir, approval.id, approval.confirm, INSPECT_TEST_NONCE, nil)
			testing.expect(t, !clock_matches)
		})
	}
}
