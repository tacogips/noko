package main

import "core:crypto"
import "core:sys/posix"
import ig "../../connectors/instagram"
import store "../../connectors/intentstore"
import soc "../../connectors/soceffects"

@(private)
Instagram_Pin :: enum {Credential, Features, Progress}

@(private)
Instagram_Pins :: struct {
 chain: [5]posix.stat_t,
 keys: [Instagram_Pin]posix.stat_t,
 values: [Instagram_Pin]soc.Digest,
}

@(private)
instagram_trust_snapshot :: proc(kind: Instagram_Pin, chain: ^[5]posix.stat_t,
                                key_entry: ^posix.stat_t, key: ^soc.Digest) -> bool {
 names := [5]cstring{"/", "Library", "Application Support", "Noko", "instagram"}
 dir: posix.FD = -1
 for name, index in names {
  next := posix.open(name, {.NOFOLLOW, .DIRECTORY, .CLOEXEC}) if index == 0 else
          posix.openat(dir, name, {.NOFOLLOW, .DIRECTORY, .CLOEXEC})
  closed := dir < 0 || posix.close(dir) == .OK
  if next < 0 {return false}
  info: posix.stat_t
  valid := closed && posix.fstat(next, &info) == .OK && info.st_uid == 0 &&
           (u32(transmute(posix._mode_t)info.st_mode) & 0o022) == 0 && store.no_extended_acl(next)
  if !valid {
   _ = posix.close(next)
   return false
  }
  chain[index] = info
  dir = next
 }
 leaves := [Instagram_Pin]cstring{.Credential = "credential.pub", .Features = "features.pub", .Progress = "progress.pub"}
 leaf := leaves[kind]
 fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if fd < 0 {
  _ = posix.close(dir)
  return false
 }
 before, after, named: posix.stat_t
 ok := posix.fstat(fd, &before) == .OK && before.st_uid == 0 && before.st_nlink == 1 &&
       before.st_size == len(key) && posix.S_ISREG(before.st_mode) &&
       (u32(transmute(posix._mode_t)before.st_mode) & 0o022) == 0 && store.no_extended_acl(fd)
 at := 0
 for ok && at < len(key) {
  read := posix.read(fd, &key[at], uint(len(key)-at))
  if read < 0 && posix.errno() == .EINTR {continue}
  if read <= 0 || read > len(key)-at {ok = false; break}
  at += int(read)
 }
 ok = ok && key^ != {} && posix.fstat(fd, &after) == .OK && ig.same_entry(before, after) &&
      store.no_extended_acl(fd) && posix.fstatat(dir, leaf, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
      ig.same_entry(after, named)
 file_closed := posix.close(fd) == .OK
 dir_closed := posix.close(dir) == .OK
 if !ok || !file_closed || !dir_closed {return false}
 key_entry^ = after
 return true
}

@(private)
instagram_trust_read :: proc(h: ^Instagram_Local, kind: Instagram_Pin, key: ^soc.Digest) -> bool {
 first, second: [5]posix.stat_t
 entry, confirmed: posix.stat_t
 bytes, again: soc.Digest
 if !instagram_trust_snapshot(kind, &first, &entry, &bytes) ||
    !instagram_trust_snapshot(kind, &second, &confirmed, &again) ||
    !ig.same_entry(entry, confirmed) || bytes != again {return false}
 for i in 0..<len(first) {
  if !ig.same_entry(first[i], second[i]) {return false}
  old := h.pins.chain[i]
  if old.st_ino != 0 && (old.st_dev != first[i].st_dev || old.st_ino != first[i].st_ino ||
     old.st_mode != first[i].st_mode || old.st_uid != first[i].st_uid) {return false}
 }
 previous := h.pins.values[kind]
 if previous != {} && (previous != bytes || !ig.same_entry(h.pins.keys[kind], entry)) {return false}
 for other in Instagram_Pin {
  if other != kind && h.pins.values[other] == bytes {return false}
 }
 h.pins.chain, h.pins.keys[kind], h.pins.values[kind] = first, entry, bytes
 key^ = bytes
 return true
}

@(private)
instagram_signed :: proc(h: ^Instagram_Local, kind: Instagram_Pin, bytes: []u8) -> ([]u8, bool) {
 key: soc.Digest
 if h.read_pin == nil || !instagram_local_live(h) || !h.read_pin(h, kind, &key) {return nil, false}
 return ig.signed_payload(bytes, key[:])
}

@(private)
instagram_digest_matches :: proc(a, b: soc.Digest) -> bool {
 a, b := a, b
 return crypto.compare_constant_time(a[:], b[:]) == 1
}
