#+test
package runstore

import "core:mem"
import "core:sys/posix"
import "core:testing"
import rs "../runstate"

@(test)
selected_validation_checks_image_and_checkpoint :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','s','e','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 bytes, valid := encode_header(h)
 if !testing.expect(t, valid) {return}
 digest: Digest
 copy(digest[:], bytes[112:])
 seal, _ := encode_seal(1, digest)
 _, written := transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 testing.expect(t, written)
 _, written = transfer_all(i32(file), seal[:], HEADER_BYTES, true, native_transfer)
 testing.expect(t, written)
 got, summary, reason := validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .None && got == h && summary.revision == 1 && summary.digest == digest)
 digest[0] ~= 1
 _, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Corrupt && summary.revision == 0)
}

// A damaged selected image must not publish metadata, and restoring the bytes
// must permit the same pinned descriptor to validate again.
@(test)
selected_validation_rejects_corruption_and_removed_name :: proc(t: ^testing.T) {
 path := [18]u8{'.','r','a','v','e','n','/','s','e','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, file >= 0) {return}
 defer posix.close(file)
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 bytes, valid := encode_header(h)
 if !testing.expect(t, valid) {return}
 digest: Digest
 copy(digest[:], bytes[112:])
 seal, _ := encode_seal(1, digest)
 _, written := transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 _, written = transfer_all(i32(file), seal[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, written) {return}
 bytes[0] ~= 1
 _, written = transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 got, summary, reason := validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Corrupt && got == (rs.Header{}) && summary == (Summary{}))
 bytes[0] ~= 1
 _, written = transfer_all(i32(file), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .None && got == h && summary.revision == 1 && summary.digest == digest)
 // A valid-looking replacement must not authorize the original pinned file.
 if !testing.expect(t, posix.renameat(dir, "journal", dir, "held") == .OK) {return}
 defer posix.unlinkat(dir, "held", {})
 replacement := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
 if !testing.expect(t, replacement >= 0) {return}
 defer posix.close(replacement)
 _, written = transfer_all(i32(replacement), bytes[:], 0, true, native_transfer)
 if !testing.expect(t, written) {return}
 _, written = transfer_all(i32(replacement), seal[:], HEADER_BYTES, true, native_transfer)
 if !testing.expect(t, written) {return}
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Ownership_Lost && got == (rs.Header{}) && summary == (Summary{}))
 if !testing.expect(t, posix.unlinkat(dir, "journal", {}) == .OK) {return}
 if !testing.expect(t, posix.renameat(dir, "held", dir, "journal") == .OK) {return}
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .None && got == h && summary.revision == 1 && summary.digest == digest)
 testing.expect(t, posix.unlinkat(dir, "journal", {}) == {})
 got, summary, reason = validate_selected(i32(dir), i32(file), meta.device, meta.uid, 1, digest)
 testing.expect(t, reason == .Ownership_Lost && got == (rs.Header{}) && summary == (Summary{}))
}

// What one validation observed: frames with a decoded record and all verified
// frames. Revision one is the header, not a frame.
@(private = "file")
Seen_Frames :: struct {decoded, verified: int}

@(private = "file")
see_frame :: proc(ctx: rawptr, revision: u64, digest: Digest, record: ^rs.Record) {
 seen := (^Seen_Frames)(ctx)
 if revision < 2 {return}
 seen.verified += 1
 if record != nil {seen.decoded += 1}
}

// Acts once, from the cancel check numbered `at`. The first pass over r frames
// asks r+2 times, so call r+2 is its last and call r+3 is the first after the
// barrier.
@(private = "file")
Across :: struct {
 calls, at:  int,
 cancel:     bool,
 dir, file:  posix.FD,
 patch:      []u8, // lifetime: the test's image, written over the file at `at`
 rename:     bool,
}

@(private = "file")
across_sync :: proc "contextless" (ctx: rawptr) -> bool {
 a := (^Across)(ctx)
 a.calls += 1
 if a.calls != a.at {return false}
 if a.patch != nil {posix.pwrite(a.file, raw_data(a.patch), uint(len(a.patch)), 0)}
 if a.rename {posix.renameat(a.dir, "journal", a.dir, "held")}
 return a.cancel
}

@(private = "file", thread_local) header_reads: int
@(private = "file", thread_local) interrupt_at: int

// Fails the header read of the chosen pass with an I/O error.
@(private = "file")
broken_header_read :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if offset == 0 && !write {
  header_reads += 1
  if header_reads == interrupt_at {return -1, false}
 }
 return native_transfer(fd, data, offset, write)
}

// A window image of `frames` records, the last one terminal if asked for. `salt`
// changes the body of the first record, so the whole chain is another one. The
// caller owns the image; false leaves nothing behind.
@(private = "file")
window_of :: proc(
 frames: int, terminal: bool, salt: u64, a := context.allocator,
) -> (h: rs.Header, image: []u8, ok: bool) {
 h = win_header()
 records, err := make([]rs.Record, frames, a)
 if err != nil {return h, nil, false}
 defer delete(records, a)
 versions, verr := make([]u16, frames, a)
 if verr != nil {return h, nil, false}
 defer delete(versions, a)
 for i in 0 ..< frames {
  key := win_key(h, 1, WIN_SOURCE, 0, 0, 1+salt)
  records[i] = win_dispatch(h, u64(i+2), key)
  versions[i] = IMAGE_VERSION_WINDOW
 }
 if terminal && frames > 0 {
  key := win_key(h, 1, WIN_SOURCE, 0, 0, 1+salt)
  records[frames-1].terminal = rs.Terminal{identity = h.identity, revision = u64(frames+1), cause = .Cancelled, used = 1, highest_attempt = 1+salt, decisive = key}
 }
 image, ok = win_image(h, IMAGE_VERSION_WINDOW, versions, records, a)
 return
}

@(test)
an_unchanged_window_is_decoded_once_and_verified_twice :: proc(t: ^testing.T) {
 // The records, the versions and the image, refused one at a time.
 for at in 1 ..= 3 {
  state := Refuse_Nth{at = at, backing = context.allocator}
  _, image, built := window_of(3, false, 0, mem.Allocator{refuse_nth, &state})
  testing.expectf(t, !built && image == nil && state.seen == at && state.live == 0, "allocation %d", at)
 }
 path := [18]u8{'.','r','a','v','e','n','/','s','e','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 Row :: struct {frames: int, terminal: bool}
 for row in ([?]Row{{0, false}, {1, false}, {FRAME_BLOCK, false}, {FRAME_BLOCK+1, false}, {3, true}}) {
  posix.unlinkat(dir, "journal", {})
  file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
  if !testing.expect(t, file >= 0) {return}
  defer posix.close(file)
  h, image, built := window_of(row.frames, row.terminal, 0)
  if !testing.expect(t, built) {return}
  defer delete(image)
  _, written := transfer_all(i32(file), image, 0, true, native_transfer)
  if !testing.expect(t, written) {return}
  seen: Seen_Frames
  got, summary, reason := validate_selected(i32(dir), i32(file), meta.device, meta.uid, 0, {}, observe = see_frame, observe_ctx = &seen)
  if !testing.expectf(t, reason == .None && got == h && summary.revision == u64(row.frames+1) && summary.mode == .Window, "%d frames: %v", row.frames, reason) {return}
  testing.expect_value(t, summary.terminal.cause, rs.Cause.Cancelled if row.terminal else rs.Cause.None)
  testing.expect_value(t, seen.decoded, row.frames)
  testing.expect_value(t, seen.verified, 2*row.frames)
 }
}

// Every change across the barrier publishes nothing.
@(test)
a_change_across_the_barrier_publishes_no_summary :: proc(t: ^testing.T) {
 frames :: FRAME_BLOCK+1
 path := [18]u8{'.','r','a','v','e','n','/','s','e','l','-','X','X','X','X','X','X',0}
 if posix.mkdtemp(&path[0]) == nil {testing.expect(t, false); return}
 defer posix.rmdir(cstring(&path[0]))
 dir := posix.open(cstring(&path[0]), {.DIRECTORY})
 if !testing.expect(t, dir >= 0) {return}
 defer posix.close(dir)
 defer posix.unlinkat(dir, "journal", {})
 defer posix.unlinkat(dir, "held", {})
 meta, ok := fd_metadata(i32(dir))
 if !testing.expect(t, ok) {return}
 _, image, built := window_of(frames, false, 0)
 if !testing.expect(t, built) {return}
 defer delete(image)
 _, resealed, resealed_built := window_of(frames, false, 1)
 if !testing.expect(t, resealed_built) {return}
 defer delete(resealed)
 win_buffer_refused(t, len(image), image)
 damaged, copied := win_buffer(len(image), image)
 if !testing.expect(t, copied) {return}
 defer delete(damaged)
 damaged[HEADER_BYTES+8*FRAME_BYTES+200] ~= 1
 Row :: struct {name: string, at: int, cancel, rename: bool, patch: []u8, broken: int, want: Reason}
 first_after :: frames+3
 rows := [?]Row{
  {name = "interior byte", at = first_after, patch = damaged, want = .Corrupt},
  {name = "another sealed chain", at = first_after, patch = resealed, want = .Corrupt},
  {name = "name replaced", at = frames+2, rename = true, want = .Ownership_Lost},
  {name = "cancel before the barrier", at = frames+2, cancel = true, want = .Cancelled},
  {name = "cancel after the barrier", at = first_after, cancel = true, want = .Cancelled},
  {name = "cancel inside the recheck", at = first_after+frames/2, cancel = true, want = .Cancelled},
  {name = "read failure after the barrier", broken = 2, want = .IO},
 }
 for row in rows {
  posix.unlinkat(dir, "journal", {})
  posix.unlinkat(dir, "held", {})
  file := posix.openat(dir, "journal", {.CREAT, .EXCL, .RDWR}, transmute(posix.mode_t)u16(0o600))
  if !testing.expect(t, file >= 0) {return}
  defer posix.close(file)
  _, written := transfer_all(i32(file), image, 0, true, native_transfer)
  if !testing.expect(t, written) {return}
  act := Across{at = row.at, cancel = row.cancel, rename = row.rename, patch = row.patch, dir = dir, file = file}
  header_reads, interrupt_at = 0, row.broken
  got, summary, reason := validate_selected(i32(dir), i32(file), meta.device, meta.uid, 0, {}, across_sync, &act, transfer = broken_header_read)
  testing.expectf(t, reason == row.want, "%s: %v", row.name, reason)
  testing.expectf(t, got == (rs.Header{}) && summary == (Summary{}), "%s: published", row.name)
 }
}
