#+test
package catalog
import "core:testing"

@(test)
authority_codec_roundtrip_and_bounds :: proc(t: ^testing.T) {
 r := Authority_Record{project_len = 1, store_len = 1, identity = {42, 99}}
 r.project[0] = 'p'; r.store[0] = 's'; r.authority[15] = 7
 buf: [AUTHORITY_MAX+1]u8
 n, ok := encode_authority(r, buf[:])
 testing.expect(t, ok)
 decoded, valid := decode_authority(buf[:n])
 testing.expect(t, valid && decoded == r)
 _, short := decode_authority(buf[:n-1])
 _, extra := decode_authority(buf[:n+1])
 testing.expect(t, !short && !extra)
 buf[0] = 2
 _, version := decode_authority(buf[:n])
 testing.expect(t, !version)
 r.project_len = 257
 _, oversized := encode_authority(r, buf[:])
 testing.expect(t, !oversized)
}

import "core:sys/posix"

foreign import publish_test_system "system:System"
foreign publish_test_system {
 mkdtemp :: proc "c" (template: [^]u8) -> cstring ---
}

@(test)
authority_publication_does_not_replace :: proc(t: ^testing.T) {
 tmp := getenv("TMPDIR")
 if tmp == nil { testing.expect(t, false); return }
 dir := string(tmp)
 path: [4096]u8
 suffix := "catalog-publish.XXXXXX"
 if len(dir)+len(suffix)+2 >= len(path) { testing.expect(t, false); return }
 copy(path[:], transmute([]u8)dir)
 path[len(dir)] = '/'
 copy(path[len(dir)+1:], transmute([]u8)suffix)
 if mkdtemp(&path[0]) == nil { testing.expect(t, false); return }
 parent := i32(posix.open(cstring(&path[0]), {}))
 if parent < 0 { testing.expect(t, false); return }
 defer _ = test_close(parent)
 r := Authority_Record{project_len = 1, store_len = 1, identity = {42, 99}}
 r.project[0] = 'p'; r.store[0] = 's'
 published, err := publish_authority(parent, "binding", r)
 testing.expect(t, err == .None)
 read, read_err := read_authority(parent, "binding")
 testing.expect(t, read_err == .None && read == published)
 _, retry := publish_authority(parent, "binding", r)
 testing.expect(t, retry != .None)
 again, again_err := read_authority(parent, "binding")
 testing.expect(t, again_err == .None && again == published)
}

@(test)
user_authority_codec_requires_canonical_reservation :: proc(t: ^testing.T) {
 r := Authority_Record{project_len = 16, store_len = 16, identity = {42, 99},
                       role = .User, uid = u64(posix.geteuid()), authority = {15 = 7}}
 r.project[7], r.project[15], r.store[7], r.store[15] = 1, 2, 3, 4
 buf: [AUTHORITY_MAX+1]u8
 n, ok := encode_authority(r, buf[:])
 if !testing.expect(t, ok && n == 83 && buf[0] == 2 && buf[n-14] == 1 &&
                   string(buf[n-5:n]) == "local") { return }
 decoded, valid := decode_authority(buf[:n])
 testing.expect(t, valid && decoded == r)
 for size in 0..<n { _, valid = decode_authority(buf[:size]); testing.expect(t, !valid) }
 _, valid = decode_authority(buf[:n+1])
 testing.expect(t, !valid)
 for offset in ([5]int{0, 2, n-14, n-6, n-1}) {
  damaged := buf
  damaged[offset] ~= 1
  _, valid = decode_authority(damaged[:n])
  testing.expectf(t, !valid, "accepted changed byte %d", offset)
 }
 for offset in ([5]int{5+7, 5+15, 5+16+7, 5+16+15, 5+32+31}) {
  damaged := buf
  damaged[offset] = 0
  _, valid = decode_authority(damaged[:n])
  testing.expectf(t, !valid, "accepted zero identity byte %d", offset)
 }
}
