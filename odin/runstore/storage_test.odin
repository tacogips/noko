#+build darwin
#+test
package runstore

import "core:testing"

// What the fake call answers, and how often it was asked.
@(private = "file")
Volume :: struct {
 at_64, at_80: u32,
 result:       i32,
 calls:        int,
}

@(private = "file", thread_local) volume: Volume

// Writes little-endian words at the offsets of the two layouts.
@(private = "file")
volume_query :: proc "c" (fd: i32, buf: rawptr) -> i32 {
 volume.calls += 1
 bytes := ([^]u8)(buf)
 for i in 0 ..< 4 {
  bytes[64+i] = u8(volume.at_64 >> uint(8*i))
  bytes[80+i] = u8(volume.at_80 >> uint(8*i))
 }
 return volume.result
}

// MNT_LOCAL is 0x1000, read from byte 64 alone. A failed call is no answer.
@(test)
a_volume_is_local_by_the_flags_at_byte_64 :: proc(t: ^testing.T) {
 Row :: struct {at_64, at_80: u32, result: i32, local, ok: bool}
 rows := [?]Row{
  {at_64 = 0x1000, local = true, ok = true},
  {at_64 = 0xffffffff, local = true, ok = true},
  {at_64 = 0x0001, at_80 = 0x1000, ok = true},
  {at_64 = 0xffffefff, at_80 = 0x1000, ok = true},
  {at_64 = 0x1000, result = -1},
 }
 for row, i in rows {
  volume = {at_64 = row.at_64, at_80 = row.at_80, result = row.result}
  local, ok := statfs_local(3, volume_query)
  testing.expectf(t, local == row.local && ok == row.ok, "row %d: %v %v", i, local, ok)
  testing.expect_value(t, volume.calls, 1)
 }
 volume = {at_64 = 0x1000}
 local, ok := statfs_local(-1, volume_query)
 testing.expect(t, !local && !ok && volume.calls == 0)
}
