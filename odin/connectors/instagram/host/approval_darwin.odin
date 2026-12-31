package instagram_host

import "core:sys/posix"
import store "../../intentstore"
import soc "../../soceffects"
import writer "../writer"

// The social effect journal authenticates the times against the actual preview.
// This private index supplies those exact times for the ID-and-confirm CLI and
// saved grant without opening the approval record's private format.
Approval_Times :: struct {issued, expires: i64le}

@(private)
approval_leaf :: proc(id: soc.Intent_ID) -> [52]u8 {
 name: [52]u8
 prefix :: "instagram-approval-"
 copy(name[:], prefix)
 digits := "0123456789abcdef"
 for c, i in id {
  name[len(prefix)+2*i] = digits[c>>4]
  name[len(prefix)+2*i+1] = digits[c&15]
 }
 return name
}

@(private)
save_times :: proc(ctx: ^soc.Context, value: soc.Approval) -> bool {
 if ctx == nil || !store.private_directory(ctx.dir) {return false}
 leaf := approval_leaf(value.id)
 times := Approval_Times{i64le(value.issued), i64le(value.expires)}
 return store.create_once(ctx.dir, cstring(&leaf[0]), ([^]u8)(&times)[:size_of(times)]) == .Durable
}

approval_times :: proc(dir: posix.FD, intent: string) -> (i64, i64, bool) {
 id: soc.Intent_ID
 if !writer.decode_hex(id[:], intent) || id == {} || !store.private_directory(dir) {return 0, 0, false}
 leaf := approval_leaf(id)
 times: Approval_Times
 if !store.read(dir, cstring(&leaf[0]), ([^]u8)(&times)[:size_of(times)]) {return 0, 0, false}
 issued, expires := i64(times.issued), i64(times.expires)
 if issued <= 0 || expires <= issued || expires-issued != soc.APPROVAL_SECONDS {return 0, 0, false}
 return issued, expires, true
}
