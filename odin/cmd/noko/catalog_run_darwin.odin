package main

import catalog "../../catalog"
import clispec "../../catalog/clispec"
import ph "../../planhost"
import runhost "../../runhost"
import fr "../../flowrun"
import pdfcli "../../pdfcli"
import "core:sys/posix"
import "core:mem"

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
 caller: catalog.Caller,
 retained, cleanup_failed: bool,
 bound: proc(ctx: rawptr) -> bool,
 bound_ctx: rawptr,
 pair: Maybe(catalog.Digest_Pair),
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

// Shared current-head check. A live key can be made inactive in place.
catalog_run_current_head :: proc(o: ^catalog.Owner, caller: catalog.Caller, key: catalog.Snapshot, a: mem.Allocator) -> runhost.Catalog_Status {
 if !caller.read || !caller.source { return .Unauthorized }
 if key.authority != o.root.authority || !catalog.valid_id(key.id) || key.sequence <= 0 { return .Usage }
 detail, err := catalog.registry_detail(o, caller, key.id, false, a)
 if err != .None { return catalog_run_status(err) }
 defer catalog.release_registry_detail(&detail, a)
 if detail.head.id != key.id || detail.head.sequence != key.sequence { return .Conflict }
 if !detail.head.active { return .Denied }
 return .Ok
}

catalog_run_begin :: proc(ctx: rawptr, out: ^runhost.Catalog_Selected) -> runhost.Catalog_Status {
 export := clispec.rights_of(.Export)
 caller := catalog.Caller{principal = runhost.NATIVE_CATALOG_OWNER, read = export.read, source = export.source}
 st := (^Catalog_Run_State)(ctx)
 if st == nil { return .Usage }
 return catalog_run_begin_as(st, out, caller, st.pair, st.bound, st.bound_ctx, context.allocator)
}

catalog_run_begin_as :: proc(
 st: ^Catalog_Run_State, out: ^runhost.Catalog_Selected, caller: catalog.Caller,
 pair: Maybe(catalog.Digest_Pair), bound: proc(ctx: rawptr) -> bool, ctx: rawptr, a: mem.Allocator,
) -> runhost.Catalog_Status {
 if st == nil || out == nil || st.opened || st.retained { return .Usage }
 if !caller.read || !caller.source || caller.principal == "" { return .Unauthorized }
 owner, oe := catalog.open(st.root, .Existing, a)
 if oe != .None { return catalog_run_status(oe) }
 st.owner = owner
 owner = {}
 st.caller = caller
 catalog_run_count("owner_open")
 status := runhost.Catalog_Status.Conflict
 if bound == nil || bound(ctx) {
  status = catalog_run_current_head(&st.owner, caller, st.expected, a)
 }
 if status == .Ok {
  selection, se := catalog.select_durable(&st.owner, caller, st.expected, pair, st.inputs, a)
  // The coordinate was checked under this owner. Invalid_Input here is a
  // refusal of the supplied plan inputs, after the request passed grammar.
  status = .Denied if se == .Invalid_Input else catalog_run_status(se)
  if status == .Ok {
   st.selection = selection
   selection = {}
   st.opened = true
   st.bound, st.bound_ctx = bound, ctx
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
 }
 if !catalog_run_close_owner(st) { return .Io }
 return status
}

catalog_run_close_owner :: proc(
 st: ^Catalog_Run_State, close: proc(o: ^catalog.Owner) -> (catalog.Close_State, catalog.Error) = catalog.close_checked,
) -> bool {
 state, err := close(&st.owner)
 st.retained = state == .Retained
 if st.retained { st.owner.quarantined = true }
 st.cleanup_failed = st.cleanup_failed || err != .None
 return err == .None
}

catalog_run_validate_held :: proc(st: ^Catalog_Run_State, a: mem.Allocator) -> runhost.Catalog_Status {
 if st == nil || !st.opened { return .Usage }
 if err := catalog.durable_check(&st.selection); err != .None { return catalog_run_status(err) }
 status := catalog_run_current_head(&st.owner, st.caller, st.expected, a)
 if status == .Ok && st.bound != nil && !st.bound(st.bound_ctx) { return .Conflict }
 return status
}

catalog_run_revalidate :: proc(ctx: rawptr) -> runhost.Catalog_Status {
 status := catalog_run_validate_held((^Catalog_Run_State)(ctx), context.allocator)
 if status == .Ok && catalog_run_probe(CATALOG_RUN_REVALIDATE_FAIL) { return .Conflict }
 return status
}

// Consumes the selection once. A retained SQLite owner still needs its roots.
catalog_run_release :: proc(ctx: rawptr) -> bool {
 st := (^Catalog_Run_State)(ctx)
 if st == nil || !st.opened { return true }
 st.opened = false
 catalog_run_count("release")
 state, err := catalog.durable_release_checked(&st.selection)
 st.retained = state == .Retained
 released := err == .None && !catalog_run_probe(CATALOG_RUN_RELEASE_FAIL)
 st.cleanup_failed = st.cleanup_failed || !released
 return released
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
catalog_workflow_run :: proc(tail: []string, completed: ^bool = nil) -> int {
 if len(tail) == 3 && tail[0] == "--store" && tail[1] == runhost.CATALOG_OPTION && tail[2] == "--help" {
  fr.native_ignore_sigpipe()
  return 0 if pdfcli.write_all(.Out, runhost.HELP_RUN_CATALOG) else 1
 }
 req, kind := runhost.parse_request("run", tail)
 if kind != .Ok || !req.has_snapshot { return 2 }
 return catalog_workflow_run_checked(req, completed = completed)
}

// Entry for the private child after checking the inherited descriptors and
// admission envelope. This call acquires and releases the catalog roots.
catalog_workflow_run_checked :: proc(req: runhost.Request, pair: Maybe(catalog.Digest_Pair) = nil,
 bound: proc(ctx: rawptr) -> bool = nil, ctx: rawptr = nil, completed: ^bool = nil) -> int {
 req := req
 if !req.has_snapshot || (bound == nil) != (pair == nil) { return 2 }
 root, valid := catalog_read_root()
 if !valid { _ = pdfcli.write_all(.Err, "noko: catalog root unavailable\n"); return 1 }
 if !catalog_run_roots_apart(root, req.root) {
  catalog_close_root(root)
  _ = pdfcli.write_all(.Err, "noko: store root overlaps the catalog or is unavailable\n")
  return 1
 }
 state := Catalog_Run_State{
  root = root,
  expected = catalog.Snapshot{authority = req.snapshot.authority, id = req.snapshot.id, sequence = req.snapshot.sequence},
  inputs = ph.input_view(&req.inputs),
  pair = pair, bound = bound, bound_ctx = ctx,
 }
 host := runhost.Catalog_Host{ctx = &state, begin = catalog_run_begin, revalidate = catalog_run_revalidate, release = catalog_run_release}
 // lifetime: cfg outlives the catalog host and its worker pool.
 cfg: Public_Workflow_Config
 adapter := public_workflow_adapter(&cfg)
 defer public_workflow_config_release(&cfg)
 code := runhost.catalog_main(req, &host, adapter, completed)
 // The host releases after publication. An early return leaves the abort here.
 if state.opened { _ = catalog_run_release(&state) }
 if state.retained { _ = catalog_run_close_owner(&state) }
 if !state.retained && !catalog_close_root_checked(root) { state.cleanup_failed = true }
 if state.cleanup_failed && code == 0 { code = 1 }
 return code
}
