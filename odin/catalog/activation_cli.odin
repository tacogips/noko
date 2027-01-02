package catalog

// Parser of `noko workflow activate|deactivate`. No file or catalog is opened.

// Parsed strings borrow argv.
Activation_Arguments :: struct {
 request: Activation_Request,
 help: bool,
 json: bool,
}

// An origin token is the snapshot prefix AUTHORITY/ID without a sequence.
cli_origin :: proc(s: string) -> (Snapshot, bool) {
 if len(s) < 34 || s[32] != '/' { return {}, false }
 authority, ok := cli_key(s[:32])
 if !ok || !valid_id(s[33:]) { return {}, false }
 return Snapshot{authority = authority, id = s[33:]}, true
}

// args[0] is the verb. `VERB --help` is the only help form.
activation_parse :: proc(args: []string) -> (Activation_Arguments, bool) {
 if len(args) < 2 || (args[0] != "activate" && args[0] != "deactivate") { return {}, false }
 result := Activation_Arguments{request = {active = args[0] == "activate"}}
 if len(args) == 2 && args[1] == "--help" { result.help = true; return result, true }
 has_scope, has_output, has_id := false, false, false
 i := 1
 for i < len(args) {
  arg := args[i]
  if len(arg) < 2 || arg[:2] != "--" {
   if has_id || !valid_id(arg) { return {}, false }
   has_id = true
   result.request.id = arg
   i += 1
   continue
  }
  if i+1 >= len(args) { return {}, false }
  value := args[i+1]
  switch arg {
  case "--scope":
   if has_scope || (value != "auto" && value != "user") { return {}, false }
   has_scope = true
  case "--origin-id":
   if result.request.has_origin { return {}, false }
   origin, ok := cli_origin(value); if !ok { return {}, false }
   result.request.origin = origin
   result.request.has_origin = true
  case "--output":
   if has_output || (value != "text" && value != "json") { return {}, false }
   has_output = true
   result.json = value == "json"
  case "--expected":
   if result.request.has_expected { return {}, false }
   snapshot, ok := cli_snapshot(value); if !ok { return {}, false }
   result.request.expected = snapshot
   result.request.has_expected = true
  case "--expected-active":
   if result.request.has_expected_active || (value != "true" && value != "false") { return {}, false }
   result.request.expected_active = value == "true"
   result.request.has_expected_active = true
  case: return {}, false
  }
  i += 2
 }
 if !has_id || (result.request.has_expected && result.request.expected.id != result.request.id) { return {}, false }
 return result, true
}
