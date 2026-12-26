#+test
#+build darwin
package runhost
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import fr "../flowrun"
import rs "../runstate"
import st "../runstore"

@(private = "file")
Literal_Source :: struct {
 text: string,
}

@(private = "file")
literal_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> fr.Snapshot {
 source := (^Literal_Source)(ctx).text
 copied, err := make([]u8, len(source), a)
 if err != nil {return {status = .Out_Of_Memory}}
 copy(copied, source)
 return {status = .Ok, bytes = copied, backing = copied}
}

@(private = "file")
Emitted :: struct {
 calls: int,
 buf:   [64]u8,
 n:     int,
}

@(private = "file")
emitted_write :: proc(ctx: rawptr, data: []u8) -> bool {
 e := (^Emitted)(ctx)
 e.calls += 1
 e.n = copy(e.buf[:], data)
 return true
}

// One finished literal run with id 77 in a store of its own.
@(private = "file")
literal_store :: proc(t: ^testing.T, tmpl: ^[posix.PATH_MAX + 1]u8, word: string) -> (root: string, ok: bool) {
 root = fixture_store(t, tmpl, "/rh-bound-XXXXXX")
 doc, err := strings.concatenate({`{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"`,
  word, `"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`})
 if !testing.expect(t, err == nil) {return root, false}
 defer delete(doc)
 source := Literal_Source{doc}
 platform := Platform{
  ctx = &source, snapshot = literal_snapshot, arm = fake_arm, disarm = fake_disarm,
  signalled = fake_signalled, wait_ms = fake_wait, now_ms = fake_now, boot_uuid = fake_boot,
 }
 req, kind := parse_request("run", {"--store", root, "--run-id", "77", "wf.json"})
 if !testing.expect(t, kind == .Ok) {return root, false}
 out: Report
 return root, testing.expect(t, execute(req, platform, context.allocator, &out) == 0)
}

@(private = "file")
move_dir :: proc(t: ^testing.T, from, to: cstring) -> bool {
 return testing.expect_value(t, posix.renameat(posix.AT_FDCWD, from, posix.AT_FDCWD, to), posix.result.OK)
}

// A second valid store with the same id, revision and cause must not supply the
// output of the confirmed one.
@(test)
a_confirmed_export_refuses_another_valid_store :: proc(t: ^testing.T) {
 first_tmpl, second_tmpl: [posix.PATH_MAX + 1]u8
 first, first_ok := literal_store(t, &first_tmpl, "one")
 second, second_ok := literal_store(t, &second_tmpl, "two")
 if !first_ok || !second_ok {return}
 confirmed, reason := session_read(first, 77)
 other, other_reason := session_read(second, 77)
 if !testing.expect(t, reason == st.Reason.None && other_reason == st.Reason.None) {return}
 testing.expect(t, other.revision == confirmed.revision && other.terminal.cause == confirmed.terminal.cause)
 testing.expect(t, other != confirmed)

 emitted: Emitted
 testing.expect_value(t, root_result_export_confirmed(first, 77, confirmed, emitted_write, &emitted, context.allocator), Result_Outcome.Written)
 testing.expect(t, emitted.calls == 1 && string(emitted.buf[:emitted.n]) == "one")

 aside: [posix.PATH_MAX + 8]u8
 copy(aside[:], first)
 copy(aside[len(first):], ".aside")
 a, b, c := cstring(&first_tmpl[0]), cstring(&second_tmpl[0]), cstring(&aside[0])
 if !move_dir(t, a, c) || !move_dir(t, b, a) {return}
 emitted = {}
 testing.expect_value(t, root_result_export_confirmed(first, 77, confirmed, emitted_write, &emitted, context.allocator), Result_Outcome.Unavailable)
 testing.expect_value(t, emitted.calls, 0)
 // The general export still reads whatever valid run the store now holds.
 testing.expect_value(t, root_result_export(first, 77, emitted_write, &emitted, context.allocator), Result_Outcome.Written)
 testing.expect_value(t, string(emitted.buf[:emitted.n]), "two")

 // Swapped back, the confirmed run is exported again, exactly once.
 if !move_dir(t, a, b) || !move_dir(t, c, a) {return}
 emitted = {}
 testing.expect_value(t, root_result_export_confirmed(first, 77, confirmed, emitted_write, &emitted, context.allocator), Result_Outcome.Written)
 testing.expect(t, emitted.calls == 1 && string(emitted.buf[:emitted.n]) == "one")
}
receipt_test_array :: proc(first: u8) -> [32]u8 {
 result: [32]u8
 result[0] = first
 return result
}
@(test)
receipt_codec_roundtrip :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7, definition = receipt_test_array(1), policy = receipt_test_array(2)}, limit = 10, start_ms = 100, deadline_ms = 1000}
 binding, valid := build_binding(h, {}, {})
 testing.expect(t, valid)
 v := Receipt_Data{binding = binding, revision = 1, run_id = 7, chain = receipt_test_array(3)}
 v.terminal = {identity = h.identity, revision = 1, cause = .Succeeded}
 bytes, ok := encode_receipt(v)
 testing.expect(t, ok)
 decoded: Receipt_Data
 decoded, ok = decode_receipt(bytes[:])
 testing.expect(t, ok && decoded == v)
 for i in 0 ..< len(bytes) {
  bad := bytes
  bad[i] ~= 1
  _, accepted := decode_receipt(bad[:])
  testing.expect(t, !accepted)
 }
 _, ok = decode_receipt(bytes[:len(bytes)-1])
 testing.expect(t, !ok)
 v.terminal = {}
 bytes, ok = encode_receipt(v)
 testing.expect(t, ok)
 decoded, ok = decode_receipt(bytes[:])
 testing.expect(t, ok && decoded == v)
}
