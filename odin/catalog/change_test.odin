#+test
package catalog
import "core:testing"

@(test)
fingerprint_admission :: proc(t: ^testing.T) {
 authority: [16]u8; authority[0] = 1
 request: Request_ID; request[0] = 1
 caller := Caller{principal = "p", author = true}
 items := [2]Change_Item{{id = "a", bytes = transmute([]u8)string("one")}, {id = "b", bytes = transmute([]u8)string("two")}}
 change := Change{intent = .Import, items = items[:], reason = "edit"}
 first, err := change_fingerprint(authority, caller, request, change)
 testing.expect(t, err == .None)
 copy_items := items
 change.items = copy_items[:]
 same, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, same == first)
 copy_items[0], copy_items[1] = copy_items[1], copy_items[0]
 reordered, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, reordered != first)
 change.items = items[:]; change.reason = "other"
 changed, _ := change_fingerprint(authority, caller, request, change)
 testing.expect(t, changed != first)
 caller.author = false
 _, denied := change_fingerprint(authority, caller, request, change)
 testing.expect(t, denied == .Unauthorized)
}
