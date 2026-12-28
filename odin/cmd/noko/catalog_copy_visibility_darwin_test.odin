#+test
#+build darwin
package main

import catalog "../../catalog"
import pdfcli "../../pdfcli"
import publisher "../../workflowcopy/local"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
FENCE_SOURCE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"one"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`
@(private = "file")
FENCE_UPDATE :: `{"format":"noko-local-v1","id":"demo","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"two"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}`

@(private = "file")
Fence_Host :: struct {
 t: ^testing.T,
 watch: bool,
 point: publisher.Point,
 hits: int,
 reservation: string,
 closes, released, output: int,
 diagnostics: [512]u8,
 error_bytes: int,
 user_inode: u64,
 close_order, release_order: [4]u64,
 fail_release, keep_user: bool,
 retained: catalog.Owner,
}

@(private = "file")
fence_host :: proc(state: ^Fence_Host) -> Copy_Host {
 return {
  data = state, // lifetime: state is owned by the synchronous test caller
  observe = proc(data: rawptr, point: publisher.Point) -> bool {
   state := (^Fence_Host)(data)
   if state.watch && state.point == point {
    state.hits += 1
    return testing.expect(state.t, os.rename(state.reservation, fmt.tprintf("%s%s", state.reservation, ".saved")) == nil)
   }
   return true
  },
  close = proc(data: rawptr, owner: ^catalog.Owner) -> catalog.Close_State {
   state := (^Fence_Host)(data)
   state.close_order[state.closes] = owner.root.config_inode
   state.closes += 1
   if state.keep_user && owner.root.config_inode == state.user_inode {
    state.retained = owner^
    owner^ = {}
    return .Retained
   }
   closed, _ := catalog.close_checked(owner)
   return closed
  },
  release = proc(fd: i32, data: rawptr) -> bool {
   state := (^Fence_Host)(data)
   identity, valid := copy_folder_identity(fd)
   testing.expect(state.t, valid)
   state.release_order[state.released] = identity.inode
   state.released += 1
   closed := posix.close(posix.FD(fd)) == .OK
   return closed && !(state.fail_release && state.released == 1)
  },
  say = proc(data: rawptr, stream: pdfcli.Stream, message: string) -> bool {
   state := (^Fence_Host)(data)
   if stream == .Out {state.output += len(message)}
   else {state.error_bytes += copy(state.diagnostics[state.error_bytes:], message)}
   return true
  },
 }
}

@(private = "file")
fence_seed :: proc(t: ^testing.T, owner: ^catalog.Owner, update: bool) -> bool {
 item := [1]catalog.Change_Item{{id = "demo", bytes = transmute([]u8)string(FENCE_SOURCE)}}
 intent := catalog.Intent.Import
 key := catalog.Request_ID{0 = 1}
 if update {
  intent = .Update
  key[0] = 2
  item[0].expected = {authority = owner.root.authority, id = "demo", sequence = 1}
  item[0].bytes = transmute([]u8)string(FENCE_UPDATE)
 }
 reply, err := catalog.apply(owner, {principal = "local", author = true}, key,
                            {intent = intent, items = item[:], reason = "fixture"}, context.allocator)
 if err == .None {catalog.release_receipt(&reply)}
 return testing.expect_value(t, err, catalog.Error.None)
}

@(private = "file")
fence_reopens :: proc(t: ^testing.T, root: catalog.Verified_Root) -> bool {
 owner, err := catalog.open_copy(root)
 if !testing.expect_value(t, err, catalog.Error.None) {return false}
 closed, _ := catalog.close_checked(&owner)
 return testing.expect_value(t, closed, catalog.Close_State.Closed)
}

@(private = "file")
fence_c :: proc(value: string) -> cstring {
 result, err := strings.clone_to_cstring(value, context.temp_allocator)
 return result if err == nil else nil
}

@(test)
catalog_copy_visibility_fence :: proc(t: ^testing.T) {
 scratch := posix.getenv("TMPDIR")
 if !testing.expect(t, scratch != nil && private_base(string(scratch))) {return}
 home, err := os.make_directory_temp(string(scratch), "copy-fence-*", context.temp_allocator)
 if !testing.expect(t, err == nil) {return}
 defer testing.expect(t, os.remove_all(home) == nil)
 home_c := fence_c(home)
 if !testing.expect(t, home_c != nil && posix.chmod(home_c, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
 keys := [9]string{"HOME", "NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE",
  "NOKO_CATALOG_STORE_FD", "NOKO_CATALOG_PROJECT", "NOKO_CATALOG_PROJECT_FD", COPY_USER_CONFIG, COPY_USER_STORE}
 previous: [9]Maybe(string)
 for key, i in keys {
  value, set := os.lookup_env_alloc(key, context.temp_allocator)
  if set {previous[i] = value}
 }
 defer for key, i in keys {
  if value, set := previous[i].?; set {testing.expect(t, os.set_env(key, value) == nil)}
  else {_ = os.unset_env(key)}
 }
 for key in keys[1:] {_ = os.unset_env(key)}
 if !testing.expect(t, os.set_env("HOME", home) == nil) {return}
 access, found := default_catalog_root(.Write, "")
 if !testing.expect_value(t, found, Catalog_Found.Ready) {return}
 defer testing.expect(t, catalog_close_root_checked(access.root))
 owner, init := catalog.init_user(access.root)
 if !testing.expect_value(t, init, catalog.Error.None) {return}
 seeded := fence_seed(t, &owner, false)
 closed, _ := catalog.close_checked(&owner)
 if !testing.expect(t, seeded && closed == .Closed) {return}
 path := fmt.tprintf("%s%s", home, "/.noko/nokoapp/catalog/config/catalog.authority")
 for point in ([2]publisher.Point{.Before_Publish, .Before_Commit}) {
  state := Fence_Host{t = t, watch = true, point = point, reservation = path}
  leaf := fmt.tprintf("%s%s", home, "/withdraw")
  code := workflow_copy_run("checkout", {"demo", "--destination", leaf}, fence_host(&state))
  testing.expectf(t, code == 1 && state.hits == 1 && state.output == 0 && state.closes == 1 && state.released == 2,
                  "%v: exit=%d hits=%d stdout bytes=%d closes=%d releases=%d stderr=%q",
                  point, code, state.hits, state.output, state.closes, state.released,
                  string(state.diagnostics[:state.error_bytes]))
  testing.expect(t, !os.exists(leaf))
  if !testing.expect(t, os.rename(fmt.tprintf("%s%s", path, ".saved"), path) == nil) || !fence_reopens(t, access.root) {return}
 }

 // An exchange must put the former revision back when the user fence is lost.
 destination := fmt.tprintf("%s%s", home, "/exchange")
 clean := Fence_Host{t = t}
 if !testing.expect_value(t, workflow_copy_run("checkout", {"demo", "--dest", destination}, fence_host(&clean)), 0) {return}
 owner, init = catalog.open(access.root, .Existing, context.allocator)
 if !testing.expect_value(t, init, catalog.Error.None) {return}
 updated := fence_seed(t, &owner, true)
 closed, _ = catalog.close_checked(&owner)
 if !testing.expect(t, updated && closed == .Closed) {return}
 exchanged := Fence_Host{t = t, watch = true, point = .Before_Commit, reservation = path}
 code := workflow_copy_run("checkout", {"demo", "--dest", destination, "-f"}, fence_host(&exchanged))
 testing.expect(t, code == 1 && exchanged.hits == 1 && exchanged.output == 0)
 old, old_error := os.read_entire_file(fmt.tprintf("%s%s", destination, "/workflow.json"), context.temp_allocator)
 testing.expect(t, old_error == nil && string(old) == FENCE_SOURCE)
 if !testing.expect(t, os.rename(fmt.tprintf("%s%s", path, ".saved"), path) == nil) || !fence_reopens(t, access.root) {return}

 // Pass a second authority and exercise release order, including a busy
 // second open and a refused SQLite close that retains only the user slot.
 for folder in ([2]string{"/config", "/store"}) {
  directory := fence_c(fmt.tprintf("%s%s", home, folder))
  if !testing.expect(t, directory != nil && posix.mkdir(directory, {.IRUSR, .IWUSR, .IXUSR}) == .OK) {return}
 }
 project_config := posix.open(fence_c(fmt.tprintf("%s%s", home, "/config")), {.DIRECTORY, .CLOEXEC})
 if !testing.expect(t, i32(project_config) >= 0) {return}
 defer testing.expect(t, posix.close(project_config) == .OK)
 project_store := posix.open(fence_c(fmt.tprintf("%s%s", home, "/store")), {.DIRECTORY, .CLOEXEC})
 if !testing.expect(t, i32(project_store) >= 0) {return}
 defer testing.expect(t, posix.close(project_store) == .OK)
 for fd, i in ([4]i32{i32(project_config), i32(project_store), access.root.config_fd, access.root.store_fd}) {
  name := keys[2 + 2*i] if i < 2 else keys[5+i]
  if !testing.expect(t, os.set_env(name, fmt.tprintf("%d", fd)) == nil) {return}
 }
 project, ok := catalog_read_root()
 if !testing.expect(t, ok) {return}
 defer testing.expect(t, catalog_close_root_checked(project))
 empty, init_error := catalog.open(project, .Init, context.allocator)
 if !testing.expect_value(t, init_error, catalog.Error.None) {return}
 closed, _ = catalog.close_checked(&empty)
 if !testing.expect_value(t, closed, catalog.Close_State.Closed) {return}
 release_order := [4]u64{access.root.inode, access.root.config_inode, project.inode, project.config_inode}

 busy, busy_error := catalog.open_copy(access.root)
 if !testing.expect_value(t, busy_error, catalog.Error.None) {return}
 partial := Fence_Host{t = t}
 code = workflow_copy_run("checkout", {"demo", "--dest", fmt.tprintf("%s%s", home, "/busy")}, fence_host(&partial))
 closed, _ = catalog.close_checked(&busy)
 testing.expect(t, closed == .Closed && code != 0 && partial.output == 0 && partial.closes == 1 &&
                partial.close_order[0] == project.config_inode && partial.released == 4 && partial.release_order == release_order)

 for retained in ([2]bool{false, true}) {
  // The other slot must still prove absence in auto, even though the user
  // selected the only live source.
  revoked := fmt.tprintf("%s/config/catalog.authority", home) if retained else path
  state := Fence_Host{t = t, watch = true, point = .Before_Commit, reservation = revoked,
                     user_inode = access.root.config_inode, keep_user = retained, fail_release = true}
  leaf := fmt.tprintf("%s%s", home, "/dual")
  code = workflow_copy_run("checkout", {"demo", "--dest", leaf}, fence_host(&state))
  testing.expect(t, code == 1 && state.hits == 1 && state.output == 0 && !os.exists(leaf))
  testing.expect(t, state.closes == 2 && state.close_order[0] == access.root.config_inode &&
                 state.close_order[1] == project.config_inode)
  if retained {
   testing.expect(t, state.released == 2 && state.release_order[0] == release_order[2] && state.release_order[1] == release_order[3])
   if !testing.expect(t, state.retained.db != nil) {return}
   root := state.retained.root
   closed, _ = catalog.close_checked(&state.retained)
   testing.expect(t, closed == .Closed && catalog_close_root_checked(root))
  } else {
   testing.expect(t, state.released == 4 && state.release_order == release_order)
  }
  if !testing.expect(t, os.rename(fmt.tprintf("%s.saved", revoked), revoked) == nil) ||
     !fence_reopens(t, access.root) || !fence_reopens(t, project) {return}
 }
}
