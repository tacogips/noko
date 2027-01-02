package httpturns

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import policy "../agentpolicy"
import wire "../../vendor/miko/wire"

@(private)
has_decision_credential :: proc(value: wire.Json, token: string) -> bool {
 if value.kind == .String && strings.contains(value.text, token) { return true }
 for key in value.keys {
  if strings.contains(key, token) { return true }
 }
 for item in value.items {
  if has_decision_credential(item, token) { return true }
 }
 return false
}

// Decode the captured JSON even when a credential is escaped or appears in
// metadata Miko omits. The JSON parser bounds recursion and rejects duplicate
// decoded keys. All backing storage belongs to the wiping scratch arena.
@(private)
validate_public_decision_response :: proc(x: ^Decision_Exchange, a: mem.Allocator) -> policy.Verdict {
 if x.credential_len == 0 { return .Invalid_Result }
 raw := string(x.response[:x.used])
 if !utf8.valid_string(raw) { return .Invalid_Result }
 root, err := wire.json_parse(raw, a)
 if err == .Memory { return .Out_Of_Memory }
 if err != .None || root.kind != .Object { return .Invalid_Result }
 if _, present := wire.json_get(root, "error"); present { return .Invalid_Result }
 if has_decision_credential(root, string(x.credential[:x.credential_len])) ||
    has_decision_credential(root, LOOPBACK_TOKEN) { return .Invalid_Result }
 return .None
}
