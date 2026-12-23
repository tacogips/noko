package main

import catalog "../../catalog"
import pdfcli "../../pdfcli"
import "core:fmt"
import "core:mem"
import "core:sys/posix"

// `noko workflow consolidate`. Usage errors exit 2 before any file or store.
consolidate_main :: proc(tail: []string) -> int {
 if len(tail) == 1 && tail[0] == "--help" {
  return 0 if pdfcli.write_all(.Out, CONSOLIDATE_USAGE) else 1
 }
 opts, ok := consolidate_parse(tail)
 if !ok {
  _ = pdfcli.write_all(.Err, CONSOLIDATE_USAGE)
  return 2
 }
 sources: [catalog.CONSOLIDATE_MAX_SOURCES]catalog.Consolidate_Source
 for i in 0..<opts.count {
  expected, valid := consolidation_witness(opts.origins[i], opts.ids[i])
  if !valid {
   _ = pdfcli.write_all(.Err, CONSOLIDATE_USAGE)
   return 2
  }
  sources[i] = {id = opts.ids[i], expected = expected}
 }
 bytes, read_err := consolidate_read_replacement(opts.replacement)
 if read_err != .None { return catalog_exit(read_err) }
 defer consolidate_wipe(bytes)
 root, valid_root := catalog_read_root()
 if !valid_root { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 defer _ = catalog.close(&owner)
 caller := catalog.Caller{principal = "local", read = true, author = true, consolidate = true}
 receipt, apply_err := catalog.consolidate(&owner, caller, opts.request, {sources = sources[:opts.count], bytes = bytes, activate = true}, context.allocator)
 if apply_err != .None { return catalog_exit(apply_err) }
 defer release_receipt(&receipt)
 if len(receipt.items) != opts.count+1 { return 1 }
 if !opts.json {
  if !pdfcli.write_all(.Out, receipt.items[0].key.id) || !pdfcli.write_all(.Out, "\n") { return 1 }
  return 0
 }
 facts, facts_err := catalog.revision_facts(&owner, caller, receipt.items[0].key)
 if facts_err != .None { return catalog_exit(facts_err) }
 output: [CATALOG_RECEIPT_BUF_BYTES*3]u8
 response, encoded := consolidate_json(output[:], opts.request, receipt, facts.revision)
 if !encoded || !pdfcli.write_all(.Out, response) { return 1 }
 return 0
}

// A stable origin AUTHORITY/ID carries sequence zero and binds under lock. A
// snapshot AUTHORITY/ID/N keeps its fence.
consolidation_witness :: proc(token, id: string) -> (catalog.Snapshot, bool) {
 if key, ok := catalog.cli_snapshot(token); ok { return key, key.id == id }
 key, ok := catalog.cli_origin(token)
 return key, ok && key.id == id
}

// The replacement is read relative to the host project directory.
consolidate_read_replacement :: proc(path: string) -> ([]u8, catalog.Error) {
 cwd := catalog_project_directory()
 if cwd < 0 { return nil, .Invalid_Input_File }
 defer _ = posix.close(posix.FD(cwd))
 return catalog.read_input_file(cwd, path, nil, context.allocator)
}

consolidate_wipe :: proc(bytes: []u8) {
 mem.zero_slice(bytes)
 delete(bytes)
}

// Keys are sorted. revision is the catalog sequence of the replacement and
// digest is its content digest.
consolidate_json :: proc(buf: []u8, request: catalog.Request_ID, receipt: catalog.Receipt, digest: catalog.Digest) -> (string, bool) {
 if len(receipt.items) < 2 || len(receipt.items) > CATALOG_MAX_BATCH_ITEMS { return "", false }
 used := 0
 hex: [64]u8
 num: [32]u8
 key := request
 request_hex: [32]u8
 digits := "0123456789abcdef"
 for b, i in key { request_hex[2*i] = digits[int(b>>4)]; request_hex[2*i+1] = digits[int(b&15)] }
 replacement := receipt.items[0].key
 parts := [7]string{`{"digest":"`, hex_digest(hex[:], digest), `","id":"`, replacement.id, `","request":"`, string(request_hex[:]), `","retireMode":"deactivate","retired":[`}
 for part in parts { if !response_append(buf, &used, part) { return "", false } }
 for item, i in receipt.items[1:] {
  if i > 0 && !response_append(buf, &used, ",") { return "", false }
  if !response_append(buf, &used, `"`) || !response_append(buf, &used, item.key.id) || !response_append(buf, &used, `"`) { return "", false }
 }
 if !response_append(buf, &used, `],"revision":"`) || !response_append(buf, &used, fmt.bprintf(num[:], "%d", replacement.sequence)) || !response_append(buf, &used, `","snapshots":[`) { return "", false }
 for item, i in receipt.items {
  token_buf: [192]u8
  token, ok := snapshot_token(token_buf[:], item.key)
  if !ok || (i > 0 && !response_append(buf, &used, ",")) { return "", false }
  if !response_append(buf, &used, `"`) || !response_append(buf, &used, token) || !response_append(buf, &used, `"`) { return "", false }
 }
 if !response_append(buf, &used, `],"workflow_id":"`) || !response_append(buf, &used, replacement.id) || !response_append(buf, &used, "\"}\n") { return "", false }
 return string(buf[:used]), true
}
