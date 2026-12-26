#+test
#+build darwin
package main

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import catalog "../../catalog"
import cg "../../cataloggraphql"

@(test)
catalog_run_store_binding_test :: proc(t: ^testing.T) {
 words: [8]string
 rest, root, ok := catalog_run_store_split([]string{"--catalog", "--read"}, words[:])
 testing.expect(t, ok && root == "" && len(rest) == 2)
 rest, root, ok = catalog_run_store_split([]string{"--catalog", "--run-store", "/private/runs", "--read", "--allow-run-read"}, words[:])
 testing.expect(t, ok && root == "/private/runs" && len(rest) == 2 && rest[0] == "--catalog" && rest[1] == "--read")
 invalid := [?][]string{
  {"--catalog", "--run-store", "/private/runs"}, {"--catalog", "--allow-run-read"},
  {"--catalog", "--run-store", "relative", "--allow-run-read"}, {"--catalog", "--allow-run-read", "--run-store"},
  {"--catalog", "--allow-run-read", "--allow-run-read", "--run-store", "/r"},
  {"--catalog", "--run-store", "/r", "--run-store", "/r", "--allow-run-read"},
 }
 for form in invalid {
  _, _, valid := catalog_run_store_split(form, words[:])
  testing.expect(t, !valid)
 }
}

@(test)
catalog_registry_grants_follow_the_caller_test :: proc(t: ^testing.T) {
 caller := catalog.Caller{principal = "local", source = true}
 server := Catalog_Server{caller = &caller}
 testing.expect(t, catalog_registry_grants(&server) == cg.Grants{})
 caller.read = true
 testing.expect(t, catalog_registry_grants(&server) == cg.Grants{.Read, .Source})
 caller.delete = true
 server.run_store = "/private/runs"
 testing.expect(t, catalog_registry_grants(&server) == cg.Grants{.Read, .Source, .Delete, .Execution})
}

// Long enough that no other allocation of a mutation has the same size.
@(private="file")
ACTIVE_ID :: "active-workflow-with-a-uniquely-long-identifier-abcdefghijklmnopqrstu"

// Refuses the second allocation of one size once armed.
@(private="file")
Clone_Fault :: struct {
 backing: mem.Allocator,
 size, seen, hits: int,
}

@(private="file")
clone_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := cast(^Clone_Fault)data
 if (mode == .Alloc || mode == .Alloc_Non_Zeroed) && size == f.size {
  f.seen += 1
  if f.seen == 2 { f.hits += 1; return nil, .Out_Of_Memory }
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private="file")
catalog_document :: proc(text: string, a: mem.Allocator) -> []u8 {
 joined := strings.concatenate({`{"format":"noko-local-v1","id":"`, ACTIVE_ID, `","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"`, text, `"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`}, a)
 return transmute([]u8)joined
}

// The stored sequence and activation, read with a fresh owner.
@(private="file")
stored_state :: proc(t: ^testing.T, root: catalog.Verified_Root, a: mem.Allocator) -> (i64, bool) {
 owner, err := catalog.open(root, .Existing, a)
 testing.expect_value(t, err, catalog.Error.None)
 if err != .None { return 0, false }
 defer _ = catalog.close(&owner)
 detail, read := catalog.registry_detail(&owner, {principal = "local", read = true}, ACTIVE_ID, false, a)
 testing.expect_value(t, read, catalog.Error.None)
 return detail.head.sequence, detail.head.active
}

@(test)
catalog_update_reports_only_a_read_activation_test :: proc(t: ^testing.T) {
 arena: virtual.Arena
 if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) { return }
 defer virtual.arena_destroy(&arena)
 a := virtual.arena_allocator(&arena)
 for active in ([2]bool{true, false}) {
  tmp := os.get_env_alloc("TMPDIR", a)
  if !testing.expect(t, tmp != "") { return }
  joined := strings.concatenate({tmp, "/noko-mutation.XXXXXX"}, a)
  template := make([]u8, len(joined)+1, a)
  copy(template, joined)
  if !testing.expect(t, posix.mkdtemp(raw_data(template)) != nil) { return }
  fd := i32(posix.open(cstring(raw_data(template)), {}))
  if !testing.expect(t, fd >= 0) { return }
  defer posix.close(posix.FD(fd))
  st: posix.stat_t
  testing.expect(t, posix.fstat(posix.FD(fd), &st) == .OK)
  root := catalog.Verified_Root{store_fd = fd, config_fd = fd, device = u64(st.st_dev), inode = u64(st.st_ino), config_device = u64(st.st_dev), config_inode = u64(st.st_ino)}
  owner, created := catalog.open(root, .Init, a)
  testing.expect_value(t, created, catalog.Error.None)
  if created != .None { return }
  authority := owner.root.authority
  testing.expect_value(t, catalog.close(&owner), catalog.Error.None)

  caller := catalog.Caller{principal = "local", read = true, source = true, author = true, delete = true}
  server := Catalog_Server{root = &root, caller = &caller}
  host := catalog_registry_host(&server)
  made, code := host.register(host.data, {workflow_id = ACTIVE_ID, definition = catalog_document("one", a), active = active}, false, a)
  testing.expect_value(t, code, cg.Code.None)
  testing.expect_value(t, made.active, active)
  buf: [256]u8
  token, ok := snapshot_token(buf[:], {authority = authority, id = ACTIVE_ID, sequence = 1})
  testing.expect(t, ok)
  target := cg.Target{workflow_id = ACTIVE_ID, origin_id = token[:32+1+len(ACTIVE_ID)]}
  update := cg.Update_Request{target = target, revision = token, workflow_id = ACTIVE_ID, definition = catalog_document("two", a)}

  // The second clone of the id is the one the activation lookup makes.
  fault := Clone_Fault{backing = a, size = len(ACTIVE_ID)}
  _, code = host.update(host.data, update, false, {clone_fault_proc, &fault})
  testing.expect_value(t, fault.hits, 1)
  testing.expect_value(t, code, cg.Code.Registry_Io_Failure)
  testing.expect(t, !server.uncertain)
  sequence, stored := stored_state(t, root, a)
  testing.expect_value(t, sequence, i64(1))
  testing.expect_value(t, stored, active)

  changed: cg.Entry
  changed, code = host.update(host.data, update, false, a)
  testing.expect_value(t, code, cg.Code.None)
  testing.expect_value(t, changed.active, active)
  sequence, stored = stored_state(t, root, a)
  testing.expect_value(t, sequence, i64(2))
  testing.expect_value(t, stored, active)

  _, code = host.update(host.data, update, false, a)
  testing.expect_value(t, code, cg.Code.Registry_Conflict)
 }
}
