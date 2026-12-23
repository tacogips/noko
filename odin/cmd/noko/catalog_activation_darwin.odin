#+build darwin
package main

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import pdfcli "../../pdfcli"
import "core:fmt"

// `noko workflow activate|deactivate`. args[0] is the exact verb. Help and
// usage errors open no storage.
activation_main :: proc(args: []string) -> int {
 parsed, ok := catalog.activation_parse(args)
 if !ok {
  _ = pdfcli.write_all(.Err, "usage: " + clispec.ACTIVATION_USAGE + "\n")
  return 2
 }
 if parsed.help { return 0 if pdfcli.write_all(.Out, clispec.ACTIVATION_HELP) else 1 }
 root, valid_root := catalog_read_root()
 if !valid_root { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 // Exactly the verb's own right.
 caller := catalog.Caller{principal = catalog.ACTIVATION_OWNER, activate = parsed.request.active, deactivate = !parsed.request.active}
 result, set_error := catalog.set_activation(&owner, caller, parsed.request, context.allocator)
 close_error := catalog.close(&owner)
 if set_error != .None { return catalog_exit(set_error) }
 if close_error != .None { return catalog_exit(close_error) }
 buf: [1024]u8
 output: string
 if parsed.json {
  encoded, fits := activation_json(buf[:], result)
  if !fits { return 1 }
  output = encoded
 } else {
  output = fmt.bprintf(buf[:], "%s\n", result.key.id)
 }
 if !pdfcli.write_all(.Out, output) { return 1 }
 return 0
}

// IDs are restricted ASCII, so no JSON escaping is needed.
activation_json :: proc(buf: []u8, result: catalog.Activation_Result) -> (string, bool) {
 token_buf: [192]u8
 token, ok := snapshot_token(token_buf[:], result.key)
 if !ok { return "", false }
 state := "true" if result.active else "false"
 number: [32]u8
 used := 0
 parts := [?]string{
  `{"id":"`, result.key.id, `","workflow_id":"`, result.key.id, `","active":`, state,
  `,"revision":`, fmt.bprintf(number[:], "%d", result.key.sequence),
  `,"snapshot":"`, token, `","originId":"`, token[:32], "/", result.key.id, "\"}\n",
 }
 for part in parts { if !response_append(buf, &used, part) { return "", false } }
 return string(buf[:used]), true
}
