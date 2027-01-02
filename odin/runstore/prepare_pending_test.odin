#+test
package runstore

import rs "../runstate"
import "core:sys/posix"
import "core:testing"

@(test)
pending_candidate_must_match_complete_image :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','p','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 testing.expect(t, staged == .None)
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
 wrong := summary
 wrong.digest[0] ~= 1
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, wrong), Reason.Corrupt)
 // A valid expected summary must not authorize a damaged staged image.
 // Restore the original byte and require the same candidate to pass again.
 original: [1]u8
 if !testing.expect(t, io_pread(fd, &original[0], 1, 0) == 1) {return}
 damaged := original
 damaged[0] ~= 1
 if !testing.expect(t, io_pwrite(fd, &damaged[0], 1, 0) == 1) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Corrupt)
 if !testing.expect(t, io_pwrite(fd, &original[0], 1, 0) == 1) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
 extra := [1]u8{1}
 testing.expect(t, io_pwrite(fd, &extra[0], 1, HEADER_BYTES+SEAL_BYTES) == 1)
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Corrupt)
}

@(test)
pending_preparation_rejects_replaced_name :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','n','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 meta, ok := fd_metadata(i32(dir))
 if !ok {testing.expect(t, false); return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
 if !testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK) {return}
 if !testing.expect(t, posix.symlinkat("missing", dir, "pending") == .OK) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Ownership_Lost)
 // Refusal must leave the pinned candidate intact.
 header, actual, valid := validate_stream_envelope(fd, HEADER_BYTES+SEAL_BYTES, 0, {}, native_transfer)
 testing.expect(t, valid && header == h && actual == summary)
}

@(test)
pending_preparation_rejects_distinct_regular_replacement :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','r','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if dir < 0 {testing.expect(t, false); return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "pending", {})
 defer posix.unlinkat(dir, "held", {})
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 fd, reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, reason == .None) {return}
 defer posix.close(posix.FD(fd))
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 summary, staged := stage_initial(fd, h, native_transfer)
 if !testing.expect(t, staged == .None) {return}
 if !testing.expect(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary) == .None) {return}
 if !testing.expect(t, posix.renameat(dir, "pending", dir, "held") == .OK) {return}
 replacement, replacement_reason := create_pending(i32(dir), meta.device, meta.uid)
 if !testing.expect(t, replacement_reason == .None) {return}
 defer posix.close(posix.FD(replacement))
 other_summary, other_staged := stage_initial(replacement, h, native_transfer)
 if !testing.expect(t, other_staged == .None && other_summary == summary) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.Ownership_Lost)
 header, actual, valid := validate_stream_envelope(fd, HEADER_BYTES+SEAL_BYTES, 0, {}, native_transfer)
 testing.expect(t, valid && header == h && actual == summary)
 if !testing.expect(t, posix.unlinkat(dir, "pending", {}) == .OK) {return}
 if !testing.expect(t, posix.renameat(dir, "held", dir, "pending") == .OK) {return}
 testing.expect_value(t, prepare_pending(i32(dir), fd, meta.device, meta.uid, h, summary), Reason.None)
}

// A window image of the route that pins the wave, `old-1` polls and `last`,
// with the facts an append would have verified for all but `last`. `mark`
// changes the route's time, which gives another sound prefix of the same length.
// The caller owns `image` and deletes it.
@(private = "file")
window_successor :: proc(h: rs.Header, old: int, last: rs.Record, mark: u64 = 0) -> (image: []u8, prior: Verified_Tail, expected: Summary, ok: bool) {
 size, sized := image_size(u64(old)+2)
 head, encoded := encode_window_header(h)
 if !sized || !encoded {return}
 bytes, failed := make([]u8, int(size))
 if failed != nil {return}
 copy(bytes, head[:])
 digest: Digest
 copy(digest[:], head[112:144])
 pin := window_pin_start(.Window)
 for rev in 2 ..= old+2 {
  record := last
  if rev == 2 {
   record = win_route(h, 2, 9, 2)
   record.now_ms = mark
   advanced: bool
   pin, advanced = window_pin_advance(pin, record)
   if !advanced {delete(bytes); return}
  } else if rev < old+2 {
   record = successor_poll(h, u64(rev))
  }
  if rev == old+2 {
   prior = {live = true, header = h, summary = {identity = h.identity, revision = u64(old)+1, digest = digest, mode = .Window, contract = .V1}, pin = pin}
  }
  body := write_record_body(record)
  frame, next, framed := encode_frame_version(body[:], digest, IMAGE_VERSION_WINDOW)
  if !framed {delete(bytes); return}
  copy(bytes[HEADER_BYTES+(rev-2)*FRAME_BYTES:], frame[:])
  digest = next
 }
 seal, sealed := encode_seal(u64(old)+2, digest)
 if !sealed {delete(bytes); return}
 copy(bytes[len(bytes)-SEAL_BYTES:], seal[:])
 expected = {identity = h.identity, revision = u64(old)+2, digest = digest, terminal = last.terminal, mode = .Window, contract = .V1}
 return bytes, prior, expected, true
}

@(private = "file")
successor_poll :: proc(h: rs.Header, revision: u64) -> rs.Record {
 return {identity = h.identity, expected = revision-1, revision = revision, event = {op = .Poll}}
}

// lifetime: the test's frame.
@(private = "file")
Candidate_Dir :: struct {dir, fd: posix.FD, device: u64, uid: u32}

// A fresh pending file holding `image`.
@(private = "file")
write_candidate :: proc(t: ^testing.T, c: ^Candidate_Dir, image: []u8) -> bool {
 if c.fd >= 0 {posix.close(c.fd); c.fd = -1}
 posix.unlinkat(c.dir, "pending", {})
 fd, reason := create_pending(i32(c.dir), c.device, c.uid)
 if !testing.expect_value(t, reason, Reason.None) {return false}
 c.fd = posix.FD(fd)
 return testing.expect(t, io_pwrite(fd, raw_data(image), len(image), 0) == len(image))
}

// One preparation of the written candidate and its decode and check counts.
@(private = "file")
prepared :: proc(c: ^Candidate_Dir, h: rs.Header, expected: Summary, prior: Maybe(Verified_Tail), cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, sync: Sync_Fn = nil) -> (reason: Reason, pin: Window_Pin, decodes, checks: int) {
 record_decodes, frame_checks = 0, 0
 reason = prepare_pending(i32(c.dir), i32(c.fd), c.device, c.uid, h, expected, cancel, cancel_ctx, sync, &pin, prior)
 return reason, pin, record_decodes, frame_checks
}

@(test)
a_verified_predecessor_leaves_one_record_to_decode :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','v','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 c := Candidate_Dir{dir = posix.open(cstring(&path[0]), {.DIRECTORY}), fd = -1}
 if !testing.expect(t, c.dir >= 0) {return}
 defer posix.close(c.dir)
 defer posix.unlinkat(c.dir, "pending", {})
 defer if c.fd >= 0 {posix.close(c.fd)}
 meta, ok := fd_metadata(i32(c.dir))
 if !testing.expect(t, ok) {return}
 c.device, c.uid = meta.device, meta.uid
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 256, deadline_ms = 100}

 for old in ([?]int{1, FRAME_BLOCK, FRAME_BLOCK+1}) {
  last := successor_poll(h, u64(old)+2)
  image, prior, expected, built := window_successor(h, old, last)
  if !testing.expect(t, built) {return}
  defer delete(image)
  if !write_candidate(t, &c, image) {return}

  reason, pin, decodes, checks := prepared(&c, h, expected, prior)
  testing.expectf(t, reason == .None && decodes == 1 && checks == old+1, "%d old: %v, %d decodes, %d checks", old, reason, decodes, checks)
  testing.expect(t, pin == prior.pin && pin.pinned)
  reason, pin, decodes, checks = prepared(&c, h, expected, nil)
  testing.expectf(t, reason == .None && decodes == old+1 && checks == old+1 && pin == prior.pin, "%d old cold: %v, %d decodes, %d checks", old, reason, decodes, checks)

  // A callback, or facts of another revision, take the full validation.
  never := Cancel_Fixture{}
  reason, _, decodes, _ = prepared(&c, h, expected, prior, cancel_fixture, &never)
  testing.expect(t, reason == .None && decodes == old+1 && never.calls > 0)
  other := prior
  other.summary.revision += 1
  reason, _, decodes, _ = prepared(&c, h, expected, other)
  testing.expect(t, reason == .None && decodes == old+1)

  // A failed barrier publishes no pin.
  reason, pin, decodes, _ = prepared(&c, h, expected, prior, sync = fault_sync_io)
  testing.expect(t, reason == .IO && pin == (Window_Pin{}) && decodes == 0)

  // One changed byte of an old frame.
  image[HEADER_BYTES+200] ~= 1
  if !write_candidate(t, &c, image) {return}
  for facts in ([2]Maybe(Verified_Tail){prior, nil}) {
   reason, pin, _, _ = prepared(&c, h, expected, facts)
   testing.expect(t, reason == .Corrupt && pin == (Window_Pin{}))
  }

  // Another sound prefix under the same names. It never has the expected
  // digest, and resealed to its own summary it still misses the checkpoint.
  resealed, _, other_expected, rebuilt := window_successor(h, old, last, 1)
  if !testing.expect(t, rebuilt && other_expected.digest != expected.digest) {return}
  defer delete(resealed)
  if !write_candidate(t, &c, resealed) {return}
  for facts in ([2]Maybe(Verified_Tail){prior, nil}) {
   reason, pin, _, _ = prepared(&c, h, expected, facts)
   testing.expect(t, reason == .Corrupt && pin == (Window_Pin{}))
  }
  reason, pin, decodes, _ = prepared(&c, h, other_expected, prior)
  testing.expect(t, reason == .Corrupt && pin == (Window_Pin{}) && decodes == 0)
  reason, _, _, _ = prepared(&c, h, other_expected, nil)
  testing.expect_value(t, reason, Reason.None) // control: only the checkpoint refuses it
 }
}

// Sealed successors whose new record breaks a record rule end alike with and
// without the facts of the predecessor.
@(test)
a_verified_predecessor_admits_no_invalid_record :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','p','r','i','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 c := Candidate_Dir{dir = posix.open(cstring(&path[0]), {.DIRECTORY}), fd = -1}
 if !testing.expect(t, c.dir >= 0) {return}
 defer posix.close(c.dir)
 defer posix.unlinkat(c.dir, "pending", {})
 defer if c.fd >= 0 {posix.close(c.fd)}
 meta, ok := fd_metadata(i32(c.dir))
 if !testing.expect(t, ok) {return}
 c.device, c.uid = meta.device, meta.uid
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 256, deadline_ms = 100}
 OLD :: 3
 REVISION :: u64(OLD)+2

 wrong_revision := successor_poll(h, REVISION)
 wrong_revision.expected -= 1
 keyed_poll := successor_poll(h, REVISION)
 keyed_poll.event.key = win_key(h, 1, WIN_SOURCE, 0, 0, 1)
 second_route := win_route(h, REVISION, 9, 2)
 for last in ([?]rs.Record{wrong_revision, keyed_poll, second_route}) {
  image, prior, expected, built := window_successor(h, OLD, last)
  if !testing.expect(t, built) {return}
  defer delete(image)
  if !write_candidate(t, &c, image) {return}
  for facts in ([2]Maybe(Verified_Tail){prior, nil}) {
   reason, pin, _, _ := prepared(&c, h, expected, facts)
   testing.expect(t, reason == .Corrupt && pin == (Window_Pin{}))
  }
 }

 image, prior, expected, built := window_successor(h, OLD, successor_poll(h, REVISION))
 if !testing.expect(t, built) {return}
 defer delete(image)
 if !write_candidate(t, &c, image) {return}
 // A summary that claims a terminal the record does not carry.
 claimed := expected
 claimed.terminal.cause = .Failed
 for facts in ([2]Maybe(Verified_Tail){prior, nil}) {
  reason, pin, _, _ := prepared(&c, h, claimed, facts)
  testing.expect(t, reason == .Corrupt && pin == (Window_Pin{}))
 }
 // A replaced name is lost ownership before any byte is judged.
 if !testing.expect(t, posix.unlinkat(c.dir, "pending", {}) == .OK) {return}
 replacement, created := create_pending(i32(c.dir), c.device, c.uid)
 if !testing.expect_value(t, created, Reason.None) {return}
 defer posix.close(posix.FD(replacement))
 reason, pin, decodes, checks := prepared(&c, h, expected, prior)
 testing.expect(t, reason == .Ownership_Lost && pin == (Window_Pin{}) && decodes == 0 && checks == 0)
}
