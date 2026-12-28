#+build darwin
package main

import catalog "../../catalog"
import wc "../../workflowcopy"
import "core:sys/posix"

// Slots are stored and acquired in project, user order.
@(private)
Copy_Slot :: struct {
 root: catalog.Verified_Root,
 owner: catalog.Owner,
 configured, opened, retained: bool,
}

@(private)
Copy_Bindings :: struct {
 slots: [2]Copy_Slot,
 project: catalog.File_Identity,
}

@(private)
COPY_USER_CONFIG :: "NOKO_CATALOG_USER_CONFIG_FD"
@(private)
COPY_USER_STORE :: "NOKO_CATALOG_USER_STORE_FD"
@(private)
COPY_UNBOUND_PROJECT :: "scope 'project' requires a catalog project binding"
@(private)
COPY_UNSUPPORTED_USER :: "unsupported scope 'user': the catalog has no durable user visibility"
@(private)
COPY_UNAVAILABLE :: "catalog configuration is unavailable"

@(private)
copy_folder_identity :: proc(fd: i32) -> (catalog.File_Identity, bool) {
 st: posix.stat_t
 if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK || !catalog_directory_allowed(st, true) {
  return {}, false
 }
 return {u64(st.st_dev), u64(st.st_ino)}, true
}

@(private)
copy_root_identities :: proc(root: catalog.Verified_Root) -> [2]catalog.File_Identity {
 return {{root.config_device, root.config_inode}, {root.device, root.inode}}
}

@(private)
copy_distinct_folders :: proc(b: ^Copy_Bindings) -> bool {
 seen: [5]catalog.File_Identity
 count := 0
 if b.project != (catalog.File_Identity{}) {
  seen[0] = b.project
  count = 1
 }
 for &slot in b.slots {
  if !slot.configured {continue}
  for id in copy_root_identities(slot.root) {
   for prior in seen[:count] {
    if id == prior {return false}
   }
   seen[count] = id
   count += 1
  }
 }
 return true
}

// Acquired folders are recorded immediately, including those from a partial
// user pair, so the caller can release them on all exit paths.
@(private)
copy_user_root :: proc(slot: ^Copy_Slot) -> bool {
 config_value, store_value := posix.getenv(COPY_USER_CONFIG), posix.getenv(COPY_USER_STORE)
 if config_value == nil || store_value == nil {return false}
 c := catalog_descriptor(string(config_value))
 if c < 0 {return false}
 slot.configured = true
 slot.root.config_fd, slot.root.store_fd = c, -1
 d := catalog_descriptor(string(store_value))
 if d < 0 {return false}
 slot.root.store_fd = d
 config, c_ok := copy_folder_identity(c)
 store, d_ok := copy_folder_identity(d)
 slot.root.config_device, slot.root.config_inode = config.device, config.inode
 slot.root.device, slot.root.inode = store.device, store.inode
 return c_ok && d_ok
}

@(private)
copy_project_input :: proc(b: ^Copy_Bindings) -> bool {
 fd := catalog_project_directory()
 if fd < 0 {return false}
 id, ok := copy_folder_identity(fd)
 closed := posix.close(posix.FD(fd)) == .OK
 if !ok || !closed {return false}
 b.project = id
 return true
}

@(private)
copy_bindings :: proc(b: ^Copy_Bindings, scope: wc.Scope) -> string {
 has_project := catalog_root_explicit()
 has_input := posix.getenv("NOKO_CATALOG_PROJECT") != nil || posix.getenv("NOKO_CATALOG_PROJECT_FD") != nil
 user_config := posix.getenv(COPY_USER_CONFIG) != nil
 user_store := posix.getenv(COPY_USER_STORE) != nil
 if user_config != user_store {return COPY_UNAVAILABLE}
 if user_config && (posix.getenv("NOKO_CATALOG_CONFIG") != nil || posix.getenv("NOKO_CATALOG_STORE") != nil ||
                    posix.getenv("NOKO_CATALOG_PROJECT") != nil) {return COPY_UNAVAILABLE}

 if has_project {
  if has_input && !copy_project_input(b) {
   return COPY_UNBOUND_PROJECT if scope == .Project else COPY_UNAVAILABLE
  }
  root, ok := catalog_read_root()
  if !ok {return COPY_UNAVAILABLE}
  b.slots[0] = {root = root, configured = true}
 } else if has_input {
  return COPY_UNBOUND_PROJECT if scope == .Project else COPY_UNAVAILABLE
 }
 if user_config {
  if !copy_user_root(&b.slots[1]) {return COPY_UNAVAILABLE}
 } else if !has_project && scope != .Project {
  access, found := default_catalog_root(.Read, "")
  if found != .Ready {
   return COPY_UNSUPPORTED_USER if scope == .User && found == .Absent else COPY_UNAVAILABLE
  }
  b.slots[1] = {root = access.root, configured = true}
 }
 if !copy_distinct_folders(b) {return COPY_UNAVAILABLE}
 if !b.slots[1].configured {
  switch wc.admit_scope(scope, b.project != (catalog.File_Identity{})) {
  case .Unsupported_User: return COPY_UNSUPPORTED_USER
  case .Unbound_Project: return COPY_UNBOUND_PROJECT
  case .Ok:
  }
 }
 if scope == .Project && b.project == (catalog.File_Identity{}) {return COPY_UNBOUND_PROJECT}
 return ""
}

@(private)
copy_release_folders :: proc(slot: ^Copy_Slot, release: proc(fd: i32, data: rawptr) -> bool, data: rawptr) -> bool {
 if !slot.configured || slot.retained {return true}
 store := slot.root.store_fd < 0 || release(slot.root.store_fd, data)
 config := slot.root.config_fd < 0 || slot.root.config_fd == slot.root.store_fd || release(slot.root.config_fd, data)
 slot.configured = false
 return store && config
}

// Reopen only the checked folder bindings. SQLite and both writer fences
// continue to belong to the original slots.
@(private)
copy_bindings_hold :: proc(b: ^Copy_Bindings, scope: wc.Scope) -> bool {
 fresh: Copy_Bindings
 ok := copy_bindings(&fresh, scope) == "" && fresh.project == b.project
 for i := len(fresh.slots)-1; i >= 0; i -= 1 {
  before, after := &b.slots[i], &fresh.slots[i]
  same := before.configured == after.configured
  if same && before.configured {same = copy_root_identities(before.root) == copy_root_identities(after.root)}
  closed := copy_release_folders(after, catalog_release_folder, nil)
  ok = ok && same && closed
 }
 return ok
}
