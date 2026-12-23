package main

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import ph "../../planhost"
import runhost "../../runhost"
import pdfcli "../../pdfcli"
import "core:sys/posix"

// The durable catalog start adapter. It implements the three runhost host
// callbacks over the catalog owner. The state lives on the caller's stack and
// every borrowed view ends at the first release.
Catalog_Run_State :: struct {
 root: catalog.Verified_Root,
 expected: catalog.Snapshot,
 inputs: ph.Inputs,
 owner: catalog.Owner,
 selection: catalog.Durable_Selection,
 opened: bool,
}

CATALOG_PATH_BUF :: 1024
F_GETPATH :: 50

catalog_run_status :: proc(err: catalog.Error) -> runhost.Catalog_Status {
 #partial switch err {
 case .None: return .Ok
 case .Invalid_Input, .Invalid_Input_File: return .Usage
 case .Unauthorized: return .Unauthorized
 case .Conflict, .Request_Conflict, .Invalid_Target, .Stale_Cursor: return .Conflict
 case .Missing: return .Missing
 case .Busy, .In_Use: return .Busy
 case .Corrupt, .Damaged_Snapshot, .Reserved: return .Corrupt
 case .Unsupported: return .Denied
 case .Full: return .Limit
 case .Out_Of_Memory: return .Out_Of_Memory
 }
 return .Io
}

catalog_run_begin :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
 st := (^Catalog_Run_State)(ctx)
 if st == nil || out == nil || st.opened { return .Usage }
 // Read and Source are both needed because the bytes leave the catalog. The
 // rights are the explicit export mapping, never wider than the caller's.
 export := clispec.rights_of(.Export)
 if !export.read || !export.source { return .Unauthorized }
 owner, oe := catalog.open(st.root, .Existing, context.allocator)
 if oe != .None { return catalog_run_status(oe) }
 st.owner = owner
 st.opened = true
 catalog_run_count("owner_open")
 caller := catalog.Caller{principal = "local", read = true, source = true}
 selection, se := catalog.select_durable(&st.owner, caller, st.expected, nil, st.inputs, context.allocator)
 if se != .None {
  // Nothing was selected, so only the owner is left to close.
  _ = catalog.close(&st.owner)
  st.opened = false
  return catalog_run_status(se)
 }
 st.selection = selection
 catalog_run_count("snapshot_read")
 catalog_run_pause(CATALOG_RUN_BEGIN_SELECTED)
 key := catalog.durable_key(&st.selection)
 out^ = runhost.Catalog_Selected{
  coord = runhost.Catalog_Coord{authority = key.authority, id = key.id, sequence = key.sequence},
  source = st.selection.bytes,
  revision = st.selection.revision,
  instance = st.selection.instance,
 }
 return .Ok
}

catalog_run_revalidate :: proc(ctx: rawptr) -> runhost.Catalog_Status {
 st := (^Catalog_Run_State)(ctx)
 if st == nil || !st.opened { return .Usage }
 status := catalog_run_status(catalog.durable_check(&st.selection))
 if status == .Ok && catalog_run_probe(CATALOG_RUN_REVALIDATE_FAIL) { return .Conflict }
 return status
}

// Reports false when closing failed. A second call changes nothing.
catalog_run_release :: proc(ctx: rawptr) -> bool {
 st := (^Catalog_Run_State)(ctx)
 if st == nil || !st.opened { return true }
 st.opened = false
 catalog_run_count("release")
 // The real release always runs first, so the probe only changes the report.
 released := catalog.durable_release(&st.selection) == .None
 return released && !catalog_run_probe(CATALOG_RUN_RELEASE_FAIL)
}

// Reads the kernel path of an open directory. False on any failure.
catalog_run_fd_path :: proc(fd: i32, buf: ^[CATALOG_PATH_BUF]u8) -> (string, bool) {
 if fd < 0 || posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), buf) != 0 { return "", false }
 n := 0
 for n < len(buf) && buf[n] != 0 { n += 1 }
 if n == 0 || n == len(buf) { return "", false }
 return string(buf[:n]), true
}

// True when a equals b or one contains the other, by whole components.
catalog_run_nested :: proc(a, b: string) -> bool {
 short, long := a, b
 if len(short) > len(long) { short, long = long, short }
 if long[:len(short)] != short { return false }
 return len(long) == len(short) || short == "/" || long[len(short)] == '/'
}

// The runstore root must be a separate tree from both catalog directories.
// An unresolvable store root fails closed.
catalog_run_roots_apart :: proc(root: catalog.Verified_Root, store: string) -> bool {
 if len(store) == 0 || len(store) >= CATALOG_PATH_BUF { return false }
 name: [CATALOG_PATH_BUF]u8
 copy(name[:], store)
 resolved: [posix.PATH_MAX]u8
 if posix.realpath(cstring(raw_data(name[:])), raw_data(resolved[:])) == nil { return false }
 n := 0
 for n < len(resolved) && resolved[n] != 0 { n += 1 }
 real := string(resolved[:n])
 fds := [2]i32{root.store_fd, root.config_fd}
 for fd in fds {
  buf: [CATALOG_PATH_BUF]u8
  path, ok := catalog_run_fd_path(fd, &buf)
  if !ok || catalog_run_nested(real, path) { return false }
 }
 info: posix.stat_t
 if posix.stat(cstring(raw_data(name[:])), &info) != .OK { return false }
 if u64(info.st_dev) == root.device && u64(info.st_ino) == root.inode { return false }
 if u64(info.st_dev) == root.config_device && u64(info.st_ino) == root.config_inode { return false }
 return true
}

// Entry for `noko workflow run --store ROOT --run-id N --catalog-snapshot ...`.
// Parsing happens before any catalog or store access.
catalog_workflow_run :: proc(tail: []string) -> int {
 req, kind := runhost.parse_request("run", tail)
 if kind != .Ok || !req.has_snapshot { return 2 }
 root, valid := catalog_read_root()
 if !valid { _ = pdfcli.write_all(.Err, "noko: catalog root unavailable\n"); return 1 }
 defer catalog_close_root(root)
 if !catalog_run_roots_apart(root, req.root) {
  _ = pdfcli.write_all(.Err, "noko: store root overlaps the catalog or is unavailable\n")
  return 1
 }
 state := Catalog_Run_State{
  root = root,
  expected = catalog.Snapshot{authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence},
  inputs = ph.input_view(&req.inputs),
 }
 host := runhost.Catalog_Host{ctx = &state, begin = catalog_run_begin, revalidate = catalog_run_revalidate, release = catalog_run_release}
 code := runhost.catalog_main(req, &host)
 // The host releases after publication. An early return leaves the abort here.
 if state.opened && !catalog_run_release(&state) && code == 0 { code = 1 }
 return code
}
