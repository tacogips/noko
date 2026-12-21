package main

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import ph "../../planhost"
import phcli "../../planhost/cli"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import "core:os"
import "core:fmt"
import "core:sys/posix"

// Shared catalog command and server sizes. A receipt holds at most eight
// snapshot tokens, so the receipt buffer covers its worst-case JSON escaping.
CATALOG_MAX_BATCH_ITEMS :: 8
CATALOG_DEFAULT_PAGE_LIMIT :: 25
CATALOG_RECEIPT_BUF_BYTES :: 2048
CATALOG_PAGE_BUF_BYTES :: 65536
CATALOG_LARGE_BUF_BYTES :: 4 * 1024 * 1024
CATALOG_PATH_MAX :: 4096
CATALOG_MAX_DESCRIPTOR :: i64(max(i32))

// Only the caller may own the final directory. Ancestors may also belong to root.
@(private)
catalog_directory_allowed :: proc(st: posix.stat_t, final: bool) -> bool {
	if !posix.S_ISDIR(st.st_mode) {return false}
	mode := transmute(u16)st.st_mode
	owned := st.st_uid == posix.geteuid()
	if final {return owned && mode & 0o7777 == 0o700}
	return (owned || st.st_uid == 0) && mode & 0o022 == 0
}

// The environment is host configuration, never a catalog request field.
catalog_directory :: proc(path: string) -> i32 {
 if len(path) < 2 || len(path) > CATALOG_PATH_MAX|| path[0] != '/' { return -1 }
 fd := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
 if fd < 0 { return -1 }
 start := 1
 for i in 1..=len(path) {
  if i < len(path) && path[i] != '/' { if path[i] == 0 { _ = posix.close(posix.FD(fd)); return -1 }; continue }
  part := path[start:i]
  if len(part) == 0 || len(part) > 255 || part == "." || part == ".." { _ = posix.close(posix.FD(fd)); return -1 }
  name: [256]u8
  copy(name[:], part)
  next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
  _ = posix.close(posix.FD(fd))
  if next < 0 { return -1 }
  fd = next
  st: posix.stat_t
  if posix.fstat(posix.FD(fd), &st) != .OK || !catalog_directory_allowed(st, i == len(path)) {
   _ = posix.close(posix.FD(fd))
   return -1
  }
  start = i+1
 }
 return fd
}

// Dispatch is by the verb the shared descriptor table selects. Each handler
// parses with exactly that verb's grant, so no verb can reach another's
// rights. An unknown verb or an empty tail is a usage error (2).
catalog_dispatch :: proc(tail: []string) -> int {
 if len(tail) == 0 { return 2 }
 d, found := catalog.cli_descriptor(tail[0])
 if !found { return 2 }
 switch d.verb {
 case .Init: return catalog_init(tail)
 case .Import, .Update, .Restore, .Delete: return catalog_mutate(tail)
 case .List, .Versions: return catalog_pages(tail)
 case .Show: return catalog_detail(tail)
 case .Export: return catalog_source(tail)
 case .Compare: return catalog_compare(tail)
 case .Receipt: return catalog_receipt(tail)
 case .Inspect, .Validate: return catalog_admission(tail)
 case .Run: return catalog_run(tail)
 }
 return 2
}

catalog_init :: proc(args: []string) -> int {
 // The parser rejects every operand and option; init takes none.
 if _, ok := catalog.cli_parse(args, {.Admin}); !ok { return 2 }
 root, valid := catalog_read_root(); if !valid { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Init, context.allocator)
 if err != .None { _ = pdfcli.write_all(.Err, "noko: catalog initialization failed\n"); return 1 }
 if catalog.close(&owner) != .None { _ = pdfcli.write_all(.Err, "noko: catalog close failed\n"); return 1 }
 if !pdfcli.write_all(.Out, "catalog initialized\n") { return 1 }
 return 0
}

catalog_mutate :: proc(args: []string) -> int {
 if len(args) == 0 { return 2 }
 selected, found := catalog.cli_descriptor(args[0])
 if !found { return 2 }
 parsed, ok := catalog.cli_parse(args, {selected.grant})
 if !ok { return 2 }
 if !(parsed.descriptor.verb in bit_set[catalog.CLI_Verb]{.Import, .Update, .Delete, .Restore}) { return 2 }
 // Exactly the verb's own right: Author for import, update and restore;
 // Delete alone for delete. Neither implies the other.
 rights := clispec.rights_of(parsed.descriptor.verb)
 caller := catalog.Caller{principal = "local", author = rights.author, delete = rights.delete}
 items: [CATALOG_MAX_BATCH_ITEMS]catalog.Change_Item
 count := 1
 intent: catalog.Intent
 #partial switch parsed.descriptor.verb {
 case .Import: intent = .Import; count = parsed.positional_count / 2
 case .Update: intent = .Update
 case .Delete: intent = .Delete
 case .Restore: intent = .Restore
 case: return 2
 }
 // Inputs borrow argv and these sets, which outlive the apply call.
 sets: [catalog.CLI_MAX_ITEMS]ph.Input_Set
 if !catalog.cli_inputs(args, sets[:]) { return 2 }
 for i in 0..<count { items[i].inputs = ph.input_view(&sets[i]) }
 batch: catalog.Input_Batch
 defer catalog.free_input_batch(&batch, context.allocator)
 if intent == .Import || intent == .Update {
  cwd := catalog_project_directory(); if cwd < 0 { return 1 }
  defer _ = posix.close(posix.FD(cwd))
  total := 0
  for i in 0..<count {
   index := 0
   if intent == .Import { index = i*2 }
   items[i].id = parsed.positional[index]
   bytes, err := catalog.read_input_file(cwd, parsed.positional[index+1], nil, context.allocator)
   if err != .None { return catalog_exit(err) }
   batch.items[batch.count] = bytes; batch.count += 1
   total += len(bytes)
   if total > catalog.default_limits().max_total_bytes { return 1 }
   items[i].bytes = bytes
  }
 } else { items[0].id = parsed.positional[0] }
 if intent != .Import { items[0].expected = parsed.expected }
 if intent == .Restore { items[0].target, _ = catalog.cli_snapshot(parsed.positional[1]) }
 root, valid_root := catalog_read_root(); if !valid_root { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 defer _ = catalog.close(&owner)
 receipt, apply_err := catalog.apply(&owner, caller, parsed.request, catalog.Change{intent = intent, items = items[:count], reason = parsed.reason}, context.allocator)
 if apply_err != .None { return catalog_exit(apply_err) }
 defer release_receipt(&receipt)
 output: [CATALOG_RECEIPT_BUF_BYTES]u8
 response, valid := receipt_json(output[:], receipt)
 if !valid || !pdfcli.write_all(.Out, response) { return 1 }
 return 0
}

release_receipt :: proc(receipt: ^catalog.Receipt) {
 for item in receipt.items { if len(item.key.id) > 0 { delete(transmute([]u8)item.key.id, receipt.allocator) } }
 if receipt.items != nil { delete(receipt.items, receipt.allocator) }
 receipt^ = {}
}

catalog_receipt :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Read})
 if !ok || parsed.descriptor.verb != .Receipt { return 2 }
 request, valid := catalog.cli_key(parsed.positional[0]); if !valid { return 2 }
 root, valid_root := catalog_read_root()
 if !valid_root { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 defer _ = catalog.close(&owner)
 reply, read_err := catalog.read(&owner, catalog.Caller{principal = "local", read = true}, catalog.Query{kind = .Lookup, request = request}, context.allocator)
 if read_err != .None { return catalog_exit(read_err) }
 defer catalog.release_reply(&reply)
 output: [CATALOG_RECEIPT_BUF_BYTES]u8
 response, encoded := receipt_json(output[:], reply.receipt)
 if !encoded || !pdfcli.write_all(.Out, response) { return 1 }
 return 0
}

catalog_admission :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Read})
 if !ok || !(parsed.descriptor.verb in bit_set[catalog.CLI_Verb]{.Inspect, .Validate}) { return 2 }
 key: catalog.Snapshot
 if parsed.positional_count == 2 { key, _ = catalog.cli_snapshot(parsed.positional[1]) }
 inputs: [1]ph.Input_Set
 if !catalog.cli_inputs(args, inputs[:]) { return 2 }
 root, valid_root := catalog_read_root(); if !valid_root { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 defer _ = catalog.close(&owner)
 view, read_err := catalog.inspect_inputs(&owner, catalog.Caller{principal = "local", read = true}, parsed.positional[0], key, ph.input_view(&inputs[0]), context.allocator)
 if read_err != .None { return catalog_exit(read_err) }
 if parsed.descriptor.verb == .Validate {
  if !pdfcli.write_all(.Out, "valid\n") { return 1 }
 } else {
  output := fmt.tprintf("nodes=%d steps=%d edges=%d entry=%d\n", view.node_count, view.step_count, view.edge_count, view.entry)
  if !pdfcli.write_all(.Out, output) { return 1 }
 }
 return 0
}


catalog_run :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Run})
 if !ok || parsed.descriptor.verb != .Run { return 2 }
 // The permissions come only from this command line and live until return.
 sets: [1]ph.Input_Set
 if !catalog.cli_inputs(args, sets[:]) { return 2 }
 inputs := ph.input_view(&sets[0])
 root, valid_root := catalog_read_root(); if !valid_root { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 selection, se := catalog.select_head_plan_inputs(&owner, catalog.Caller{principal = "local", read = true}, parsed.expected, inputs, context.allocator)
 close_err := catalog.close(&owner)
 if se != .None { return catalog_exit(se) }
 defer _ = catalog.finish(&selection)
 if close_err != .None { return catalog_exit(close_err) }
 // Independent runtime admission before any issue. A denial starts nothing.
 // Registration admitted the definition, so agent syntax is refused here
 // unless the build carries a grant and driver.
 runtime := ph.runtime_caps(false, inputs)
 when #config(NOKO_CATALOG_PROBE, false) {
  driver_probe := os.get_env_alloc("NOKO_CATALOG_TEST_DRIVER", context.allocator)
  defer delete(driver_probe)
  runtime = ph.runtime_caps(driver_probe == "private-fanout-v1", inputs)
 }
 if d := catalog.admit_selection(&selection, inputs, runtime); d.code != .None {
  _ = pdfcli.write_all(.Err, "noko: catalog run denied\n")
  return 1
 }
 cfg := fr.Run_Config{run_id = 1, max_steps = fr.MAX_BUDGET, deadline_ms = fr.DEFAULT_DEADLINE_MS}
 when #config(NOKO_CATALOG_PROBE, false) {
  driver_name := os.get_env_alloc("NOKO_CATALOG_TEST_DRIVER", context.allocator)
  defer delete(driver_name)
  if driver_name == "private-fanout-v1" {
   probe := Catalog_Probe{granted = true, signal_fd = 2, release_fd = 0}
   grant := fr.Grant{executable = "/usr/bin/true", working_dir = "/", home = "/"}
   cfg.grant = &grant
   h1, h2: [64]u8
   admission_buf: [256]u8
   admission := fmt.bprintf(admission_buf[:], "A %d %s %s\n", selection.key.sequence, hex_digest(h1[:], selection.revision), hex_digest(h2[:], selection.instance))
   if !catalog_probe_signal(&probe, admission) { return 1 }
   host := phcli.Host{ctx = &probe, driver = catalog_probe_host_driver, arm = catalog_probe_host_arm, disarm = catalog_probe_host_disarm, write = catalog_probe_host_write}
   result := phcli.execute_admitted(host, &selection.plan, runtime, cfg, false, context.allocator)
   if probe.failed { return 1 }
   return result
  }
 }
 return phcli.run_admitted_main(&selection.plan, runtime, cfg)
}

catalog_descriptor :: proc(value: string) -> i32 {
 if len(value) == 0 { return -1 }
 n: i64
 for c in value {
  if c < '0' || c > '9' { return -1 }
  n = n * 10 + i64(c - '0')
  if n > CATALOG_MAX_DESCRIPTOR { return -1 }
 }
 if n < 3 { return -1 }
 before, after: posix.stat_t
 if posix.fstat(posix.FD(n), &before) != .OK { return -1 }
 if !catalog_directory_allowed(before, true) { return -1 }
 fd := i32(posix.openat(posix.FD(n), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
 if fd < 0 { return -1 }
 if posix.fstat(posix.FD(fd), &after) != .OK || before.st_dev != after.st_dev || before.st_ino != after.st_ino || !catalog_directory_allowed(after, true) {
  _ = posix.close(posix.FD(fd))
  return -1
 }
 return fd
}

catalog_env_directory :: proc(path_key, fd_key: string) -> (i32, bool, bool) {
 path, has_path := os.lookup_env_alloc(path_key, context.allocator); defer delete(path)
 value, has_fd := os.lookup_env_alloc(fd_key, context.allocator); defer delete(value)
 if has_path && has_fd { return -1, has_fd, false }
 if has_fd { fd := catalog_descriptor(value); return fd, true, fd >= 0 }
 if has_path { fd := catalog_directory(path); return fd, false, fd >= 0 }
 return -1, false, false
}

catalog_project_directory :: proc() -> i32 {
 fd, mode, ok := catalog_env_directory("NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD")
 if !ok { return -1 }
 config_value, config_mode := os.lookup_env_alloc("NOKO_CATALOG_CONFIG_FD", context.allocator); defer delete(config_value)
 if mode != config_mode { _ = posix.close(posix.FD(fd)); return -1 }
 return fd
}

catalog_read_root :: proc() -> (catalog.Verified_Root, bool) {
 c, cm, ok := catalog_env_directory("NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD")
 if !ok { return {}, false }
 d, dm, valid := catalog_env_directory("NOKO_CATALOG_STORE", "NOKO_CATALOG_STORE_FD")
 if !valid || cm != dm {
  _ = posix.close(posix.FD(c))
  if d >= 0 { _ = posix.close(posix.FD(d)) }
  return {}, false
 }
 project, has_project := os.lookup_env_alloc("NOKO_CATALOG_PROJECT", context.allocator)
 defer delete(project)
 project_fd, has_project_fd := os.lookup_env_alloc("NOKO_CATALOG_PROJECT_FD", context.allocator)
 defer delete(project_fd)
 if (has_project && has_project_fd) || (has_project && cm) || (has_project_fd && !cm) {
  _ = posix.close(posix.FD(c))
  _ = posix.close(posix.FD(d))
  return {}, false
 }
 cs, ds: posix.stat_t
 if posix.fstat(posix.FD(c), &cs) != {} || posix.fstat(posix.FD(d), &ds) != {} {
  _ = posix.close(posix.FD(c))
  _ = posix.close(posix.FD(d))
  return {}, false
 }
 return catalog.Verified_Root{store_fd=d, config_fd=c, device=u64(ds.st_dev), inode=u64(ds.st_ino), config_device=u64(cs.st_dev), config_inode=u64(cs.st_ino)}, true
}
catalog_close_root :: proc(root: catalog.Verified_Root) {
 _ = posix.close(posix.FD(root.store_fd))
 _ = posix.close(posix.FD(root.config_fd))
}

catalog_source :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Source})
 if !ok || parsed.descriptor.verb != .Export { return 2 }
 key: catalog.Snapshot
 if parsed.positional_count == 2 { key, _ = catalog.cli_snapshot(parsed.positional[1]) }
 inputs: [1]ph.Input_Set
 if !catalog.cli_inputs(args, inputs[:]) { return 2 }
 root, valid := catalog_read_root()
 if !valid { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 caller := catalog.Caller{principal = "local", read = true, source = true}
 detail, read_err := catalog.detail_inputs(&owner, caller, parsed.positional[0], key, true, ph.input_view(&inputs[0]), context.allocator)
 close_err := catalog.close(&owner)
 if read_err != .None { return catalog_exit(read_err) }
 defer catalog.release_detail(&detail)
 if close_err != .None || detail.kind == .Delete { return 1 }
 if !pdfcli.write_all(.Out, string(detail.bytes)) { return 1 }
 return 0
}
catalog_pages :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Read})
 if !ok || !(parsed.descriptor.verb in bit_set[catalog.CLI_Verb]{.List, .Versions}) { return 2 }
 q := catalog.Query{kind = .List, limit = parsed.limit}
 if q.limit == 0 { q.limit = CATALOG_DEFAULT_PAGE_LIMIT }
 if parsed.descriptor.verb == .Versions { q.kind = .Versions; q.id = parsed.positional[0] }
 snap := parsed.before
 if parsed.after != "" {
  snap, ok = catalog.cli_snapshot(parsed.after)
  if !ok { return 2 }
 }
 if parsed.has_before || parsed.after != "" {
  q.cursor.authority = snap.authority
  q.cursor.id_len = len(snap.id)
  copy(q.cursor.id[:], snap.id)
  if q.kind == .Versions {
   q.cursor.sequence = snap.sequence
  } else {
   q.cursor.commit = snap.sequence
  }
 }
 root, valid := catalog_read_root()
 if !valid { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 defer _ = catalog.close(&owner)
 reply, re := catalog.read(&owner, catalog.Caller{principal="local", read=true}, q, context.allocator)
 if re != .None { return catalog_exit(re) }
 defer catalog.release_reply(&reply)
 output: [CATALOG_PAGE_BUF_BYTES]u8
 response, encoded := pages_json(output[:], reply, q.kind)
 if !encoded || !pdfcli.write_all(.Out, response) { return 1 }
 return 0
}

catalog_detail :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Read})
 if !ok || parsed.descriptor.verb != .Show { return 2 }
 key: catalog.Snapshot
 if parsed.positional_count == 2 { key, _ = catalog.cli_snapshot(parsed.positional[1]) }
 inputs: [1]ph.Input_Set
 if !catalog.cli_inputs(args, inputs[:]) { return 2 }
 root, valid := catalog_read_root()
 if !valid { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 d, e := catalog.detail_inputs(&owner, catalog.Caller{principal="local", read=true}, parsed.positional[0], key, false, ph.input_view(&inputs[0]), context.allocator)
 ce := catalog.close(&owner)
 if e != .None { return catalog_exit(e) }
 defer catalog.release_detail(&d)
 if ce != .None { return catalog_exit(ce) }
 buf: [CATALOG_PAGE_BUF_BYTES]u8
 result, encoded := detail_json(buf[:], d)
 if !encoded || !pdfcli.write_all(.Out, result) { return 1 }
 return 0
}

catalog_compare :: proc(args: []string) -> int {
 parsed, ok := catalog.cli_parse(args, {.Source})
 if !ok || parsed.descriptor.verb != .Compare { return 2 }
 left, _ := catalog.cli_snapshot(parsed.positional[1])
 right, _ := catalog.cli_snapshot(parsed.positional[2])
 // Each side has its own borrowed inputs that outlive the compare call.
 left_set, right_set: ph.Input_Set
 if !catalog.cli_compare_inputs(args, &left_set, &right_set) { return 2 }
 root, valid := catalog_read_root()
 if !valid { return 1 }
 defer catalog_close_root(root)
 owner, err := catalog.open(root, .Existing, context.allocator)
 if err != .None { return catalog_exit(err) }
 c, e := catalog.compare_snapshots_inputs(&owner, catalog.Caller{principal="local", read=true, source=true}, left, right, ph.input_view(&left_set), ph.input_view(&right_set), context.allocator)
 ce := catalog.close(&owner)
 if e != .None { return catalog_exit(e) }
 defer catalog.release_comparison(&c)
 if ce != .None { return catalog_exit(ce) }
 buf := make([]u8, CATALOG_LARGE_BUF_BYTES, context.allocator)
 defer delete(buf)
 result, encoded := comparison_json(buf, c)
 if !encoded || !pdfcli.write_all(.Out, result) { return 1 }
 return 0
}
