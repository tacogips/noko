package catalog

import "core:strings"
import "core:unicode/utf8"
import clispec "clispec"

// The returned strings borrow argv. No file or catalog is opened here.
// The verbs, grants and their descriptors live once in the pure clispec
// package, which the root discovery registry also reads.
CLI_Verb :: clispec.Verb
CLI_Grant :: clispec.Grant
CLI_Descriptor :: clispec.Descriptor
cli_descriptors := clispec.TABLE

cli_descriptor :: proc(name: string) -> (CLI_Descriptor, bool) {
 for d in cli_descriptors { if d.name == name { return d, true } }
 return {}, false
}

// Request keys are exactly 16 nonzero bytes encoded as 32 hexadecimal digits.
cli_key :: proc(s: string) -> (Request_ID, bool) {
 result: Request_ID
 if len(s) != 32 { return {}, false }
 for i in 0..<16 {
  hi, ok1 := cli_hex(s[2*i]); lo, ok2 := cli_hex(s[2*i+1])
  if !ok1 || !ok2 { return {}, false }
  result[i] = hi*16+lo
 }
 return result, result != (Request_ID{})
}
@(private)
cli_hex :: proc(c: u8) -> (u8, bool) {
 if c >= '0' && c <= '9' { return c-'0', true }
 if c >= 'a' && c <= 'f' { return c-'a'+10, true }
 if c >= 'A' && c <= 'F' { return c-'A'+10, true }
 return 0, false
}
cli_snapshot :: proc(s: string) -> (Snapshot, bool) {
 if len(s) < 35 || s[32] != '/' { return {}, false }
 authority, ok := cli_key(s[:32]); if !ok { return {}, false }
 rest := s[33:]
 slash := -1
 for c, i in rest { if c == '/' { slash = i; break } }
 if slash <= 0 || !valid_id(rest[:slash]) || slash+1 == len(rest) { return {}, false }
 seq: i64
 for c in rest[slash+1:] {
  if c < '0' || c > '9' || seq > (max(i64) - i64(c-'0'))/10 { return {}, false }
  seq = seq*10+i64(c-'0')
 }
 if seq <= 0 { return {}, false }
 return Snapshot{authority = authority, id = rest[:slash], sequence = seq}, true
}

// Parsed arguments borrow the original argument vector.
CLI_Arguments :: struct {
 descriptor: CLI_Descriptor,
 positional: [16]string,
 positional_count: int,
 expected: Snapshot,
 has_expected: bool,
 request: Request_ID,
 has_request: bool,
 reason: string,
 limit: int,
 after: string,
 before: Snapshot,
 has_before: bool,
}

// Authorization is checked before inspecting any argument after the verb.
cli_parse :: proc(args: []string, grants: bit_set[CLI_Grant]) -> (CLI_Arguments, bool) {
 if len(args) == 0 { return {}, false }
 d, found := cli_descriptor(args[0])
 if !found || !(d.grant in grants) { return {}, false }
 result := CLI_Arguments{descriptor = d}
 i := 1
 for i < len(args) {
  arg := args[i]
  if len(arg) >= 2 && arg[:2] == "--" {
   if i+1 >= len(args) { return {}, false }
   value := args[i+1]
   switch arg {
   case "--expected":
    if result.has_expected || !(d.verb in bit_set[CLI_Verb]{.Update, .Restore, .Delete, .Run}) { return {}, false }
    s, ok := cli_snapshot(value); if !ok { return {}, false }; result.expected = s; result.has_expected = true
   case "--request":
    if result.has_request || !(d.verb in bit_set[CLI_Verb]{.Import, .Update, .Restore, .Delete}) { return {}, false }
    k, ok := cli_key(value); if !ok { return {}, false }; result.request = k; result.has_request = true
   case "--reason":
    if result.reason != "" || !(d.verb in bit_set[CLI_Verb]{.Import, .Update, .Restore, .Delete}) || len(value) == 0 || len(value) > MAX_REASON_BYTES || !utf8.valid_string(value) || len(strings.trim_space(value)) == 0 { return {}, false }
    for c in value { if c < 32 || (c >= 127 && c <= 159) { return {}, false } }
    result.reason = value
   case "--limit":
    if result.limit != 0 || !(d.verb in bit_set[CLI_Verb]{.List, .Versions}) { return {}, false }
    for c in value { if c < '0' || c > '9' || result.limit > MAX_PAGE_LIMIT { return {}, false }; result.limit = result.limit*10 + int(c-'0') }
    if result.limit < 1 || result.limit > MAX_PAGE_LIMIT { return {}, false }
   case "--after":
    if d.verb != .List || result.after != "" || value == "" { return {}, false }; result.after = value
   case "--before-snapshot":
    if d.verb != .Versions || result.has_before { return {}, false }
    s, ok := cli_snapshot(value); if !ok { return {}, false }; result.before = s; result.has_before = true
   case: return {}, false
   }
   i += 2
  } else {
   if result.positional_count == len(result.positional) { return {}, false }
   result.positional[result.positional_count] = arg; result.positional_count += 1; i += 1
  }
 }
 n := result.positional_count
 switch d.verb {
 case .Init, .List: if n != 0 { return {}, false }
 case .Import: if n < 2 || n % 2 != 0 { return {}, false }
 case .Update, .Restore: if n != 2 { return {}, false }
 case .Delete, .Versions, .Receipt, .Run: if n != 1 { return {}, false }
 case .Show, .Export, .Inspect, .Validate: if n < 1 || n > 2 { return {}, false }
 case .Compare: if n != 3 { return {}, false }
 }
 if d.verb == .Import {
  for j := 0; j < n; j += 2 {
   if !valid_id(result.positional[j]) || result.positional[j+1] == "" { return {}, false }
   for k := 0; k < j; k += 2 { if result.positional[k] == result.positional[j] { return {}, false } }
  }
 } else if d.verb != .Init && d.verb != .List && d.verb != .Receipt {
  if !valid_id(result.positional[0]) { return {}, false }
 }
 if d.verb == .Update && result.positional[1] == "" { return {}, false }
 if d.verb == .Receipt { _, ok := cli_key(result.positional[0]); if !ok { return {}, false } }
 if d.verb == .Restore || (d.verb in bit_set[CLI_Verb]{.Show, .Export, .Inspect, .Validate} && n == 2) {
  snap, ok := cli_snapshot(result.positional[1]); if !ok || snap.id != result.positional[0] { return {}, false }
 }
 if d.verb == .Compare {
  for j := 1; j < 3; j += 1 { snap, ok := cli_snapshot(result.positional[j]); if !ok || snap.id != result.positional[0] { return {}, false } }
 }
 if result.has_expected && result.expected.id != result.positional[0] { return {}, false }
 if result.has_before && result.before.id != result.positional[0] { return {}, false }
 if (d.verb in bit_set[CLI_Verb]{.Import, .Update, .Restore, .Delete}) && (!result.has_request || result.reason == "") { return {}, false }
 if (d.verb in bit_set[CLI_Verb]{.Update, .Restore, .Delete, .Run}) && !result.has_expected { return {}, false }
 return result, true
}
