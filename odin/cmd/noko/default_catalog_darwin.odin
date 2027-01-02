#+build darwin
package main

// The default catalog, used when none of the four catalog variables is set
// (docs/migration/noko-run-defaults.md). Composition only: odin/approot walks
// and creates the folders, odin/catalog opens them.

import approot "../../approot"
import catalog "../../catalog"
import pdfcli "../../pdfcli"
import "core:sys/posix"
import "core:time"

Catalog_Need :: enum u8 {
	Read,
	Write,
}

Catalog_Found :: enum u8 {
	Ready,
	Absent,
	Refused,
}

// fallback marks the default location. A refusal of it has already been
// explained, so a caller prints nothing more.
Catalog_Access :: struct {
	root:     catalog.Verified_Root,
	fallback: bool,
}

DEFAULT_CATALOG_WAIT :: 10 * time.Second

NO_WORKFLOW_TEXT :: "no workflow is registered yet; add one with: noko workflow register FILE"
CATALOG_BUSY_TEXT :: "the workflow catalog is in use by another noko command"

catalog_root_explicit :: proc() -> bool {
	for name in ([?]cstring{"NOKO_CATALOG_CONFIG", "NOKO_CATALOG_CONFIG_FD", "NOKO_CATALOG_STORE", "NOKO_CATALOG_STORE_FD"}) {
		if posix.getenv(name) != nil {return true}
	}
	return false
}

// One diagnostic line with the command's own prefix.
default_say :: proc(prefix: string, parts: ..string) {
	_ = pdfcli.write_all(.Err, prefix)
	for part in parts {_ = pdfcli.write_all(.Err, part)}
	_ = pdfcli.write_all(.Err, "\n")
}

// The folder a refusal names, below HOME. Never the value of HOME.
default_folder_text :: proc "contextless" (area: approot.Area, part: string) -> string {
	switch part {
	case "HOME": return "HOME"
	case ".noko": return "~/.noko"
	case "nokoapp": return "~/.noko/nokoapp"
	case "catalog": return "~/.noko/nokoapp/catalog"
	case "config": return "~/.noko/nokoapp/catalog/config"
	case "store": return "~/.noko/nokoapp/catalog/store"
	case "runs": return "~/.noko/nokoapp/runs"
	}
	return "~/.noko/nokoapp"
}

default_refusal_say :: proc(prefix: string, area: approot.Area, why: approot.Refusal) {
	if why.part == "HOME" && why.cause == .Mode {
		default_say(prefix, "HOME can be written by other users")
		return
	}
	default_say(prefix, default_folder_text(area, why.part), " ", approot.cause_text(why.cause))
}

default_no_home_say :: proc(prefix: string) {
	default_say(prefix, "HOME is not set; set it or use --store, --run-id and --catalog-snapshot")
}

@(private = "file")
default_area :: proc(home: string, area: approot.Area, create: bool, prefix: string) -> (fd: i32, found: Catalog_Found) {
	raw, status, why := approot.open_explained(home, area, create)
	switch status {
	case .Ready: return raw, .Ready
	case .Absent: return -1, .Absent
	case .No_Home: if prefix != "" {default_no_home_say(prefix)}
	case .Unsafe, .IO: if prefix != "" {default_refusal_say(prefix, area, why)}
	}
	return -1, .Refused
}

// The explicit root exactly as before and without any output, else the default
// folders. A read creates nothing.
catalog_cli_root :: proc(need: Catalog_Need, prefix := "noko: workflow: ") -> (Catalog_Access, Catalog_Found) {
	if catalog_root_explicit() {
		root, ok := catalog_read_root()
		if !ok {return {}, .Refused}
		return {root = root}, .Ready
	}
	return default_catalog_root(need, prefix)
}

@(private)
default_catalog_root :: proc(need: Catalog_Need, prefix: string) -> (Catalog_Access, Catalog_Found) {
	refused := Catalog_Access{fallback = true}
	home := process_home()
	config, found := default_area(home, .Catalog_Config, need == .Write, prefix)
	if found != .Ready {return refused, found}
	store: i32
	store, found = default_area(home, .Catalog_Store, need == .Write, prefix)
	if found != .Ready {
		_ = posix.close(posix.FD(config))
		return refused, found
	}
	cs, ds: posix.stat_t
	if posix.fstat(posix.FD(config), &cs) != .OK || posix.fstat(posix.FD(store), &ds) != .OK {
		_ = posix.close(posix.FD(config))
		_ = posix.close(posix.FD(store))
		if prefix != "" {default_say(prefix, "~/.noko/nokoapp/catalog cannot be opened")}
		return refused, .Refused
	}
	root := catalog.Verified_Root{store_fd = store, config_fd = config, device = u64(ds.st_dev), inode = u64(ds.st_ino),
	                              config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino)}
	return {root = root, fallback = true}, .Ready
}

@(private = "file")
default_present :: proc(dir: i32, name: cstring) -> bool {
	st: posix.stat_t
	return posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK
}

// Sleeps with doubling delay until the deadline. False when the time is used.
default_catalog_wait :: proc(start: time.Tick, delay: ^time.Duration) -> bool {
	if time.tick_since(start) >= DEFAULT_CATALOG_WAIT {return false}
	time.sleep(delay^)
	delay^ = min(delay^ * 2, 200 * time.Millisecond)
	return true
}

// An explicit root is opened once. The default root is created by a write, is
// waited for while busy and reports .Missing to a read before any catalog.
catalog_cli_open :: proc(access: Catalog_Access, need: Catalog_Need, prefix := "noko: workflow: ") -> (catalog.Owner, catalog.Error) {
	if !access.fallback {return catalog.open(access.root, .Existing, context.allocator)}
	start := time.tick_now()
	delay := 20 * time.Millisecond
	for {
		authority := default_present(access.root.config_fd, "catalog.authority")
		database := default_present(access.root.store_fd, "catalog.sqlite")
		if need == .Read && !authority && !database {return {}, .Missing}
		mode := catalog.Open_Mode.Init if need == .Write && !authority && !database else .Existing
		owner: catalog.Owner
		err: catalog.Error
		if mode == .Init {owner, err = catalog.init_user(access.root)}
		else {owner, err = catalog.open(access.root, .Existing, context.allocator)}
		// Another process created it between the look and the open.
		if mode == .Init && err == .Invalid_Input {owner, err = catalog.open(access.root, .Existing, context.allocator)}
		if err == .Busy {
			if default_catalog_wait(start, &delay) {continue}
			default_say(prefix, CATALOG_BUSY_TEXT)
		} else if err != .None && !default_present(access.root.config_fd, "catalog.authority") &&
		   default_present(access.root.store_fd, "catalog.sqlite") {
			default_say(prefix, "the workflow catalog was not finished being created; see ", "~/.noko/nokoapp/catalog")
		}
		return owner, err
	}
}

// The catalog of one command, root and owner, or the exit status. unavailable
// is the caller's present message for a refused explicit root.
catalog_cli_acquire :: proc(need: Catalog_Need, unavailable := "") -> (access: Catalog_Access, owner: catalog.Owner, code: int) {
	found: Catalog_Found
	access, found = catalog_cli_root(need)
	switch found {
	case .Ready:
	case .Absent:
		default_say("noko: workflow: ", NO_WORKFLOW_TEXT)
		return access, {}, 1
	case .Refused:
		if !access.fallback && unavailable != "" {_ = pdfcli.write_all(.Err, unavailable)}
		return access, {}, 1
	}
	err: catalog.Error
	owner, err = catalog_cli_open(access, need)
	if err == .None {return access, owner, 0}
	catalog_close_root(access.root)
	if access.fallback && err == .Missing {
		default_say("noko: workflow: ", NO_WORKFLOW_TEXT)
		return access, {}, 1
	}
	return access, {}, catalog_exit(err)
}

// The directory that relative input files of noko run, register and catalog
// import are read below. Without any catalog or project variable it is the
// working directory.
catalog_input_directory :: proc() -> i32 {
	if catalog_root_explicit() || posix.getenv("NOKO_CATALOG_PROJECT") != nil || posix.getenv("NOKO_CATALOG_PROJECT_FD") != nil {
		return catalog_project_directory()
	}
	return i32(posix.open(".", {.DIRECTORY, .CLOEXEC}, {}))
}

// The visible join accepts an empty default catalog. A surviving authority or
// database from a partial catalog still has to pass the normal catalog open.
@(private = "file")
catalog_file_absent :: proc(fd: i32, name: cstring) -> bool {
	s: posix.stat_t
	return posix.fstatat(posix.FD(fd), name, &s, {.SYMLINK_NOFOLLOW}) != .OK && posix.get_errno() == .ENOENT
}

visible_catalog_root :: proc(prefix := "noko: workflow: ") -> (Catalog_Access, Catalog_Found) {
	access, found := catalog_cli_root(.Read, prefix)
	if found != .Absent {return access, found}
	// Check both sides because the default probe stops at the first missing
	// directory. Both checks are existing-only.
	areas := [2]approot.Area{.Catalog_Config, .Catalog_Store}
	names := [2]cstring{"catalog.authority", "catalog.sqlite"}
	for area, i in areas {
		fd, status := default_area(process_home(), area, false, prefix)
		if status == .Absent {continue}
		if status == .Refused {return access, .Refused}
		absent := catalog_file_absent(fd, names[i])
		if posix.close(posix.FD(fd)) != .OK || !absent {
			if prefix != "" {default_say(prefix, "the workflow catalog is incomplete")}
			return access, .Refused
		}
	}
	return access, .Absent
}

visible_catalog_open :: proc(access: Catalog_Access, prefix := "noko: workflow: ", inspection := false) -> (catalog.Owner, catalog.Error) {
	owner: catalog.Owner
	err: catalog.Error
	if inspection {
		owner, err = catalog.open_reader(access.root, definition_layout = true)
	} else {
		owner, err = catalog_cli_open(access, .Read, prefix)
	}
	if err == .Missing && access.fallback &&
	   (!catalog_file_absent(access.root.config_fd, "catalog.authority") ||
	    !catalog_file_absent(access.root.store_fd, "catalog.sqlite")) {
		return {}, .Corrupt
	}
	return owner, err
}
