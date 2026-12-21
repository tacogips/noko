package catalog

import "core:strings"
import "core:unicode/utf8"
import clispec "clispec"
import host "../planhost"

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

// Verbs that accept explicit inputs. Compare, delete, list, versions, receipt
// and init take none.
CLI_INPUT_VERBS :: bit_set[CLI_Verb]{.Import, .Update, .Restore, .Show, .Export, .Inspect, .Validate, .Run}
CLI_MAX_ITEMS :: 8

// Collect every --param K=V and --allow-dependency ID into one set per item.
// A pair after an import ID FILE pair belongs to that item. Options before the
// first pair belong to item zero, which the parser allows only for one item.
// Names, values and IDs borrow args. Capacity is checked before each store and
// content stays with flowplan's own diagnostics. Other verbs use set zero.
cli_inputs :: proc(args: []string, sets: []host.Input_Set) -> bool {
 if len(args) == 0 { return false }
 positional := 0
 for i := 1; i < len(args); {
  arg := args[i]
  if len(arg) < 2 || arg[:2] != "--" { positional += 1; i += 1; continue }
  if i+1 >= len(args) { return false }
  value := args[i+1]
  i += 2
  if arg != "--param" && arg != "--allow-dependency" { continue }
  index := 0
  if args[0] == "import" {
   if positional % 2 == 1 { return false }
   index = max(positional/2 - 1, 0)
  }
  if index >= len(sets) { return false }
  if arg == "--allow-dependency" {
   if host.input_add_dependency(&sets[index], value) != .None { return false }
   continue
  }
  eq := strings.index_byte(value, '=')
  if eq <= 0 || host.input_add_binding(&sets[index], value[:eq], value[eq+1:]) != .None { return false }
 }
 return true
}

// Compare takes independent inputs for each side. Left and right sets never
// share a pair or a permission. Values borrow args and capacity is checked
// before each store. Other verbs reject these options in cli_parse.
cli_compare_inputs :: proc(args: []string, left, right: ^host.Input_Set) -> bool {
 if len(args) == 0 || args[0] != "compare" { return false }
 for i := 1; i < len(args); {
  arg := args[i]
  if len(arg) < 2 || arg[:2] != "--" { i += 1; continue }
  if i+1 >= len(args) { return false }
  value := args[i+1]
  i += 2
  set: ^host.Input_Set
  param := false
  switch arg {
  case "--left-param": set = left; param = true
  case "--right-param": set = right; param = true
  case "--left-allow-dependency": set = left
  case "--right-allow-dependency": set = right
  case: continue
  }
  if !param {
   if host.input_add_dependency(set, value) != .None { return false }
   continue
  }
  eq := strings.index_byte(value, '=')
  if eq <= 0 || host.input_add_binding(set, value[:eq], value[eq+1:]) != .None { return false }
 }
 return true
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
 leading_inputs: bool, // inputs before the first import pair
}

// Authorization is checked before inspecting any argument after the verb.
cli_parse :: proc(args: []string, grants: bit_set[CLI_Grant]) -> (CLI_Arguments, bool) {
 if len(args) == 0 { return {}, false }
 d, found := cli_descriptor(args[0])
 if !found || !(d.grant in grants) { return {}, false }
 result := CLI_Arguments{descriptor = d}
 has_inputs := false
 has_compare_inputs := false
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
   case "--param", "--allow-dependency":
    // Shape only. cli_inputs stores the values and checks capacity below.
    if !(d.verb in CLI_INPUT_VERBS) || (d.verb == .Import && result.positional_count % 2 == 1) { return {}, false }
    if d.verb == .Import && result.positional_count == 0 { result.leading_inputs = true }
    if arg == "--param" && strings.index_byte(value, '=') <= 0 { return {}, false }
    has_inputs = true
   case "--left-param", "--right-param", "--left-allow-dependency", "--right-allow-dependency":
    if d.verb != .Compare { return {}, false }
    if (arg == "--left-param" || arg == "--right-param") && strings.index_byte(value, '=') <= 0 { return {}, false }
    has_compare_inputs = true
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
 if result.leading_inputs && n != 2 { return {}, false }
 if has_inputs {
  scratch: [CLI_MAX_ITEMS]host.Input_Set
  if !cli_inputs(args, scratch[:]) { return {}, false }
 }
 if has_compare_inputs {
  left, right: host.Input_Set
  if !cli_compare_inputs(args, &left, &right) { return {}, false }
 }
 return result, true
}
