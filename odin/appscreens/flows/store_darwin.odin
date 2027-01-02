#+build darwin
// The production store: the default workflow catalog and the user scope of the
// package store, through pkgcli and pkgstore_local. Everything runs on the
// worker. Offline: no registry URL is ever opened.
package flows_screen

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:strconv"
import "core:sys/posix"

import appmodel "../../appmodel"
import appservice "../../appservice"
import approot "../../approot"
import catalog "../../catalog"
import ph "../../planhost"
import pkgcli "../../pkgcli"
import store "../../pkgstore"
import pkglocal "../../pkgstore/local"

// The working folder of an install. root_candidate takes cwd/NAME before any
// registry, so with HOME as cwd a folder ~/app would be installed instead of
// the offer. /dev/null is never a folder, so nothing can appear below it.
@(private = "file")
NO_FOLDER :: "/dev/null/noko-app"

@(private = "file")
CALLER :: catalog.Caller{principal = "local", read = true}

@(private = "file")
PAGES :: 41 // 41 * 100 >= the catalog's limit of 4096

@(private = "file")
PAGE :: 100 // the largest page of catalog.read

// An open catalog: the two folders and the owner over them.
@(private)
Catalog :: struct {
	config, store: i32, // descriptors, -1 when closed
	owner:         catalog.Owner,
	open, initialized: bool,
}

// What became of a catalog whose owner refused to close.
@(private)
Held :: enum u8 {
	None,
	Refused, // busy: its connection is as before, so closing is tried again
	Terminal, // kept until the process ends; nothing of it is closed again
}

// The reads that open the catalog. None marks an empty record.
@(private)
Held_Read :: enum u8 {
	None,
	List,
	Definition,
	Desktop,
	Activation,
}

// The catalog's bound of a workflow id, which it does not export. A longer id
// is not recorded.
@(private = "file")
MAX_HELD_ID :: 128

// What a read that failed was told when the owner then refused to close: a retry
// of the same read, blocked by that owner, tells it again. Owned copies only.
@(private)
Refusal :: struct {
	read:   Held_Read,
	id:     [MAX_HELD_ID]u8, // the workflow asked for, none for List
	id_n:   int,
	text:   [MAX_PROBLEM_TEXT]u8,
	text_n: int,
}

// The three reads of an open catalog. A failed rollback quarantines the owner
// after the result was already taken, so a success of any of them counts only
// while the owner is not quarantined.
@(private)
Catalog_Reads :: struct {
	page:   proc(o: ^catalog.Owner, q: catalog.Query, a: mem.Allocator) -> (catalog.Reply, catalog.Error),
	detail: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Detail, catalog.Error),
	head:   proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Registry_Detail, catalog.Error),
}

@(private = "file")
read_page :: proc(o: ^catalog.Owner, q: catalog.Query, a: mem.Allocator) -> (catalog.Reply, catalog.Error) {
	return catalog.read(o, CALLER, q, a)
}

@(private = "file")
read_detail :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Detail, catalog.Error) {
	caller := CALLER
	caller.source = true
	return catalog.detail_inputs(o, caller, id, {}, true, {}, a)
}

@(private = "file")
read_head :: proc(o: ^catalog.Owner, id: string, a: mem.Allocator) -> (catalog.Registry_Detail, catalog.Error) {
	return catalog.registry_detail(o, CALLER, id, false, a)
}

// home is borrowed from Env, which outlives the hub; real and db are owned.
Native :: struct {
	home:        string, // lifetime: borrowed from Env
	real:        string, // realpath of HOME, "" when it cannot be resolved
	db:          string, // the package database path
	allocator:   mem.Allocator,
	// The one catalog that could not be closed. No other is opened while held is
	// not None. It is kept here, not in the reader's scratch, which is reset.
	kept:        Catalog,
	held:        Held,
	refused:     Refusal, // set only while held is Refused
	reads:       Catalog_Reads,
	close_owner: proc(o: ^catalog.Owner) -> (catalog.Close_State, catalog.Error), // catalog.close_checked
	close_folder: proc(fd: i32) -> bool, // once for each folder of a catalog
	probe:       proc(dir: i32, name: cstring) -> posix.Errno, // probe_entry
	opens:       int, // catalogs opened
}

@(private)
native_open :: proc(n: ^Native, home: string, a: mem.Allocator) -> bool {
	n^ = {home = home, allocator = a, close_owner = catalog.close_checked, close_folder = close_descriptor, probe = probe_entry}
	n.reads = {page = read_page, detail = read_detail, head = read_head}
	if !strings.has_prefix(home, "/") {return true}
	buf: [posix.PATH_MAX]u8
	typed: [posix.PATH_MAX]u8
	if len(home) >= len(typed) {return true}
	copy(typed[:], home)
	if posix.realpath(cstring(&typed[0]), raw_data(buf[:])) == nil {return true}
	real, err := strings.clone(string(cstring(raw_data(buf[:]))), a)
	if err != nil {return false}
	n.real = real
	db, made := database_path(string(posix.getenv("NOKO_DB_PATH")), real, a)
	if !made {
		native_close(n)
		return false
	}
	n.db = db
	return true
}

@(private)
native_close :: proc(n: ^Native) {
	// A last try. A source close returns nothing, so what failed goes to stderr.
	switch said := release_kept(n); said {
	case "":
	case CLOSE_REFUSED, CLOSE_FAILED: fmt.eprintln("A workflow catalog stays open until the process ends.")
	case: fmt.eprintln(said)
	}
	delete(n.real, n.allocator)
	delete(n.db, n.allocator)
	n.real, n.db = "", ""
}

// Read-only folders: a failed close is not repeated, the number may be gone.
@(private = "file")
close_descriptor :: proc(fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

// The CLI's rule: NOKO_DB_PATH wins when it is absolute, with its existing
// parent resolved once; else HOME/.noko/noko.db.
@(private)
database_path :: proc(configured, home: string, a: mem.Allocator) -> (string, bool) {
	if configured == "" {
		out, err := strings.concatenate({home, "/", pkglocal.DATABASE_NAME}, a)
		return out, err == nil
	}
	if configured[0] != '/' {return "", true}
	slash := strings.last_index_byte(configured, '/')
	parent := configured[:max(slash, 1)]
	typed: [posix.PATH_MAX]u8
	buf: [posix.PATH_MAX]u8
	if len(parent) < len(typed) {
		copy(typed[:], parent)
		if posix.realpath(cstring(&typed[0]), raw_data(buf[:])) != nil {
			out, err := strings.concatenate({string(cstring(raw_data(buf[:]))), configured[slash:]}, a)
			return out, err == nil
		}
	}
	out, err := strings.clone(configured, a)
	return out, err == nil
}

// The identity of a file: all zero when it is absent or the path too long.
@(private = "file")
file_stamp :: proc(parts: ..string) -> File_Stamp {
	full: [approot.MAX_PATH + 64]u8
	n := 0
	for part in parts {
		if n + len(part) >= len(full) {return {}}
		n += copy(full[n:], part)
	}
	full[n] = 0
	st: posix.stat_t
	if posix.lstat(cstring(&full[0]), &st) != .OK {return {}}
	return {
		device      = u64(st.st_dev),
		inode       = u64(st.st_ino),
		size        = u64(st.st_size),
		seconds     = i64(st.st_mtim.tv_sec),
		nanoseconds = i64(st.st_mtim.tv_nsec),
	}
}

@(private = "file")
stamp :: proc(user: rawptr, part: Part) -> (out: Stamp) {
	n := (^Native)(user)
	switch part {
	case .Workflows:
		buf: [approot.MAX_PATH]u8
		if path, ok := approot.locate(n.home, .Catalog_Store, buf[:]); ok {out[0] = file_stamp(path, "/catalog.sqlite")}
		if path, ok := approot.locate(n.home, .Catalog_Config, buf[:]); ok {out[1] = file_stamp(path, "/catalog.authority")}
	case .Installed:
		if n.real != "" {out = {file_stamp(n.real, "/.noko/noko-lock.json"), file_stamp(n.real, "/.noko/riela-lock.json")}}
	case .Offered:
		if n.real != "" {
			out = {file_stamp(n.real, "/.noko/workflow-packages/registries.json"), file_stamp(n.real, "/.riela/workflow-packages/registries.json")}
		}
	}
	return
}

// ---- the catalog -------------------------------------------------------------

@(private = "file")
refusal_text :: proc(why: approot.Refusal, a: mem.Allocator) -> string {
	text := fmt.aprintf("The workflow catalog cannot be used: %s %s.", why.part, approot.cause_text(why.cause), allocator = a)
	return text if text != "" else NO_MEMORY
}

// Opens one of the two default folders for reading. absent is true when it is
// not there.
@(private = "file")
catalog_area_open :: proc(home: string, area: approot.Area, a: mem.Allocator, create: bool) -> (fd: i32, absent: bool, problem: string) {
	raw, status, why := approot.open_explained(home, area, create)
	switch status {
	case .Ready: return raw, false, ""
	case .Absent: return -1, true, ""
	case .No_Home: return -1, false, "HOME is not set."
	case .Unsafe, .IO: return -1, false, refusal_text(why, a)
	}
	return -1, false, "HOME is not set."
}

// .NONE when name is in dir, else why it was not seen. No link is followed.
@(private)
probe_entry :: proc(dir: i32, name: cstring) -> posix.Errno {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {return .NONE}
	return posix.errno()
}

@(private = "file")
open_text :: proc(e: catalog.Error) -> string {
	if e == .Busy {return "The workflow catalog is in use by another noko command."}
	return "The workflow catalog cannot be read."
}

// A failed read and the failed close after it, both in one bounded text, so that
// the cleanup never hides what failed. The result may be either argument or of a.
// Without memory it is closing, which is static: it is what needs an action.
@(private = "file")
diagnosis :: proc(failure, closing: string, a: mem.Allocator) -> string {
	if closing == "" {return failure}
	if failure == "" {return closing}
	out, err := strings.concatenate({cut(failure, MAX_PROBLEM_TEXT - len(closing) - 1), " ", closing}, a)
	return out if err == nil && out != "" else closing
}

// Records what a failed read was told. Nothing is kept of what does not fit.
@(private = "file")
remember :: proc(r: ^Refusal, read: Held_Read, id, said: string) {
	if len(id) > len(r.id) || len(said) > len(r.text) {return}
	r.read = read
	r.id_n = copy(r.id[:], id)
	r.text_n = copy(r.text[:], said)
}

// What a read blocked by the held owner is told: what it was told before, when it
// is the read that failed, else closing alone. The result is of a or closing.
@(private = "file")
blocked :: proc(r: ^Refusal, read: Held_Read, id, closing: string, a: mem.Allocator) -> string {
	if r.read != read || string(r.id[:r.id_n]) != id {return closing}
	out, err := strings.clone(string(r.text[:r.text_n]), a)
	return out if err == nil && out != "" else closing
}

// Reading creates nothing. exists is false when there is no catalog, which is no
// problem. Never waits for a busy catalog. read and id name the caller.
@(private)
catalog_open :: proc(n: ^Native, c: ^Catalog, read: Held_Read, id: string, a: mem.Allocator, initialize := false, pinned: Catalog_Location = {}) -> (exists: bool, problem: string) {
	c^ = {config = -1, store = -1}
	if kept := release_kept(n); kept != "" {
		// Still refused. A closed or terminal owner has its own thing to say.
		if n.held == .Refused {return false, blocked(&n.refused, read, id, kept, a)}
		return false, kept
	}
	home := n.home
	absent: bool
	c.config, absent, problem = catalog_area_open(home, .Catalog_Config, a, initialize)
	if problem != "" || absent {return false, problem}
	c.store, absent, problem = catalog_area_open(home, .Catalog_Store, a, initialize)
	if problem != "" || absent {
		return false, diagnosis(problem, close_folders(n, c), a)
	}
	authority := n.probe(c.config, "catalog.authority")
	database := n.probe(c.store, "catalog.sqlite")
	// Only ENOENT says that there is no file: any other answer tells nothing,
	// and an empty catalog must not replace the rows that were read.
	if (authority != .NONE && authority != .ENOENT) || (database != .NONE && database != .ENOENT) {
		return false, diagnosis("The workflow catalog cannot be read.", close_folders(n, c), a)
	}
	mode := catalog.Open_Mode.Existing
	if initialize && (authority != .ENOENT || database != .ENOENT) {
		return false, diagnosis("The default catalog appeared after preview.", close_folders(n, c), a)
	}
	if authority == .ENOENT && database == .ENOENT {
		if !initialize {return false, close_folders(n, c)}
		mode = .Init
	}
	cs, ds: posix.stat_t
	if posix.fstat(posix.FD(c.config), &cs) != .OK || posix.fstat(posix.FD(c.store), &ds) != .OK {
		return false, diagnosis("The workflow catalog cannot be read.", close_folders(n, c), a)
	}
	root := catalog.Verified_Root {
		store_fd = c.store, config_fd = c.config, device = u64(ds.st_dev), inode = u64(ds.st_ino),
		config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino),
	}
	if initialize &&
	   (pinned.store != {} && pinned.store != (appmodel.Desktop_Pin{root.device, root.inode}) ||
	    pinned.config != {} && pinned.config != (appmodel.Desktop_Pin{root.config_device, root.config_inode})) {
		return false, diagnosis(CHANGED_UNDER, close_folders(n, c), a)
	}
	owner: catalog.Owner
	err: catalog.Error
	if mode == .Init {owner, err = catalog.init_user(root)} else {owner, err = catalog.open(root, .Existing, a)}
	if err != .None {
		return false, diagnosis(open_text(err), close_folders(n, c), a)
	}
	c.owner, c.open, c.initialized = owner, true, mode == .Init
	n.opens += 1
	return true, ""
}

// Each folder is tried once, the second also after the first failed. A number
// whose close failed may be gone, so both are forgotten.
@(private = "file")
close_folders :: proc(n: ^Native, c: ^Catalog) -> (problem: string) {
	if c.store >= 0 && !n.close_folder(c.store) {problem = FOLDERS_UNCLOSED}
	if c.config >= 0 && !n.close_folder(c.config) {problem = FOLDERS_UNCLOSED}
	c.config, c.store = -1, -1
	return
}

// The folders of an owner that is consumed, and what did not close: the owner's
// own files, a folder or both. The texts are static: shutdown has no allocator.
@(private = "file")
close_consumed :: proc(n: ^Native, c: ^Catalog, state: catalog.Close_State) -> (problem: string) {
	c.open = false
	folders := close_folders(n, c)
	if state != .Cleanup_Failed {return folders}
	return OWNER_UNCLOSED if folders == "" else BOTH_UNCLOSED
}

@(private)
CLOSE_REFUSED :: "The workflow catalog could not be closed. Noko tries again."

@(private)
CLOSE_FAILED :: "The workflow catalog could not be closed. Restart Noko."

// Nothing is held after these three: the owner is closed.
@(private)
FOLDERS_UNCLOSED :: "A workflow catalog folder could not be closed."

@(private)
OWNER_UNCLOSED :: "A workflow catalog file could not be closed."

@(private)
BOTH_UNCLOSED :: "A workflow catalog file and folder could not be closed."

// Closes the owner, then the folders under it. A retained owner keeps everything
// and moves into n. Only Busy, which leaves the connection open, is tried again;
// after any other refusal nothing is closed a second time. A consumed owner is
// gone also when one of its own descriptors failed to close.
@(private)
catalog_close :: proc(n: ^Native, c: ^Catalog) -> (problem: string) {
	if !c.open {return close_folders(n, c)}
	state, err := n.close_owner(&c.owner)
	if state == .Retained {
		// At most one is held: catalog_open refuses while one is.
		n.kept, n.held = c^, .Refused if err == .Busy else .Terminal
		c^ = {config = -1, store = -1}
		return CLOSE_REFUSED if n.held == .Refused else CLOSE_FAILED
	}
	return close_consumed(n, c, state)
}

// Closes after a read. failure is "" when the read succeeded. What both said is
// remembered when the owner is then held and can be tried again.
@(private)
close_after :: proc(n: ^Native, c: ^Catalog, read: Held_Read, id, failure: string, a: mem.Allocator) -> string {
	said := diagnosis(failure, catalog_close(n, c), a)
	if failure != "" && n.held == .Refused {remember(&n.refused, read, id, said)}
	return said
}

// "" when no catalog is held any more and everything of it closed.
@(private)
release_kept :: proc(n: ^Native) -> (problem: string) {
	switch n.held {
	case .None:
	case .Terminal: return CLOSE_FAILED
	case .Refused:
		state, err := n.close_owner(&n.kept.owner)
		if state == .Retained {
			if err == .Busy {return CLOSE_REFUSED}
			n.held, n.refused = .Terminal, {}
			return CLOSE_FAILED
		}
		n.held, n.refused = .None, {}
		return close_consumed(n, &n.kept, state)
	}
	return ""
}

@(private = "file")
list_pages :: proc(n: ^Native, c: ^Catalog, a: mem.Allocator) -> ([]Found, string) {
	found, err := make([dynamic]Found, 0, 64, a)
	if err != nil {return nil, NO_MEMORY}
	query := catalog.Query{kind = .List, limit = PAGE}
	for _ in 0 ..< PAGES {
		reply, e := n.reads.page(&c.owner, query, a)
		// A quarantined reply was released by the catalog: it is not touched.
		if e != .None || c.owner.quarantined {return nil, open_text(e)}
		for i in 0 ..< reply.count {
			entry := &reply.entries[i]
			id, cerr := strings.clone(string(entry.id[:entry.id_len]), a)
			if cerr != nil {
				catalog.release_reply(&reply)
				return nil, NO_MEMORY
			}
			if _, aerr := append(&found, Found{id = id, sequence = entry.sequence}); aerr != nil {
				catalog.release_reply(&reply)
				return nil, NO_MEMORY
			}
		}
		more := reply.count == PAGE && reply.next.id_len > 0
		query.cursor = reply.next
		catalog.release_reply(&reply)
		if !more {break}
	}
	// safety: allocated in the scratch arena, which the reader resets; never deleted.
	return found[:], ""
}

@(private = "file")
workflows :: proc(user: rawptr, a: mem.Allocator) -> ([]Found, string) {
	n := (^Native)(user)
	context.allocator = a
	c: Catalog
	exists, problem := catalog_open(n, &c, .List, "", a)
	if problem != "" || !exists {return nil, problem}
	found, failed := list_pages(n, &c, a)
	// A catalog that stays open is reported even after a failed read.
	if said := close_after(n, &c, .List, "", failed, a); said != "" {return nil, said}
	return found, ""
}

@(private = "file")
definition :: proc(user: rawptr, id: string, a: mem.Allocator) -> (Definition, string) {
	n := (^Native)(user)
	context.allocator = a
	c: Catalog
	exists, problem := catalog_open(n, &c, .Definition, id, a)
	if problem != "" {return {}, problem}
	if !exists {return {}, "This workflow is no longer registered."}
	detail, e := n.reads.detail(&c.owner, id, a)
	quarantined := c.owner.quarantined // before the close, which clears the owner
	failure := ""
	#partial switch e {
	case .None:
	case .Missing: failure = "This workflow is no longer registered."
	case .Invalid_Input, .Unauthorized, .Conflict, .Unsupported:
		text := fmt.aprintf("The steps need inputs or permissions. See: noko workflow show %s", id, allocator = a)
		failure = text if text != "" else NO_MEMORY
	case: failure = "The steps of this workflow cannot be read."
	}
	// The source of a quarantined detail was released with the rollback.
	if quarantined && failure == "" {failure = "The steps of this workflow cannot be read."}
	if said := close_after(n, &c, .Definition, id, failure, a); said != "" {return {}, said}
	return Definition{bytes = detail.bytes, sequence = detail.sequence, active = detail.active}, ""
}

// The caller holds the opened catalog while checking the exact projected
// revision and using the source. The owning detail must be released once.
@(private)
catalog_detail_inputs :: proc(c: ^Catalog, key: catalog.Snapshot, inputs: ph.Inputs, a: mem.Allocator) -> (catalog.Detail, catalog.Error) {
	return catalog.detail_inputs(&c.owner, {principal = "local", read = true, source = true}, key.id, key, true, inputs, a)
}

@(private)
definition_inputs :: proc(user: rawptr, id: string, sequence: i64, inputs: ph.Inputs, a: mem.Allocator) -> (Definition, string) {
	n := (^Native)(user)
	c: Catalog
	exists, problem := catalog_open(n, &c, .Desktop, id, a)
	if problem != "" {return {}, problem}
	if !exists {return {}, "This workflow is no longer registered."}
	key := catalog.Snapshot{authority = c.owner.root.authority, id = id, sequence = sequence}
	detail, e := catalog_detail_inputs(&c, key, inputs, a)
	defer catalog.release_detail(&detail)
	failed := e != .None || c.owner.quarantined || !detail.current
	failure := "The exact stored revision needs its original inputs and dependency permissions." if failed else ""
	if said := close_after(n, &c, .Desktop, id, failure, a); said != "" {return {}, said}
	def := Definition{bytes = detail.bytes, sequence = detail.sequence, active = detail.active}
	detail.bytes = nil
	return def, ""
}

// The head alone: no source is read and no plan compiled. Only a workflow of the
// user that is in the catalog has a switch.
@(private = "file")
activation :: proc(user: rawptr, id: string, a: mem.Allocator) -> (now: Activation, problem: string) {
	n := (^Native)(user)
	context.allocator = a
	c: Catalog
	exists, opened := catalog_open(n, &c, .Activation, id, a)
	if opened != "" {return {}, opened}
	if !exists {return {}, ""}
	found, e := n.reads.head(&c.owner, id, a)
	ok := (e == .None || e == .Missing) && !c.owner.quarantined
	failure := "" if ok else "The workflow catalog cannot be read."
	if said := close_after(n, &c, .Activation, id, failure, a); said != "" {return {}, said}
	if e != .None {return {}, ""}
	return {active = found.head.active, known = true, sequence = found.head.sequence}, ""
}

@(private = "file")
owner_waits :: proc(user: rawptr) -> bool {
	return (^Native)(user).held == .Refused
}

// ---- the package store -------------------------------------------------------

// A refusal of a package command without its prefix, cut, and cloned into a.
// When a refuses the clone, or nothing is left of the text, the result is a
// static literal that is not of a: only an arena reset may release a reason.
@(private = "file")
reason :: proc(text: string, a: mem.Allocator) -> string {
	trimmed := cut(strings.trim_suffix(strings.trim_prefix(text, "package: "), "\n"), 300)
	out, err := strings.clone(trimmed, a)
	return out if err == nil && out != "" else "The package command failed."
}

@(private = "file")
NO_REGISTRIES :: "no local registry roots found"

@(private = "file")
packages :: proc(user: rawptr, listing: Listing, a: mem.Allocator) -> (string, string) {
	n := (^Native)(user)
	if n.real == "" {return "", "HOME is not set."}
	installed := [5]string{"list", "--scope", "user", "--output", "json"}
	limit: [20]u8
	offered := [7]string{"search", "--scope", "user", "--output", "json", "--limit",
		strconv.write_int(limit[:], i64(MAX_ROWS_PER_LISTING), 10)}
	args := offered[:] if listing == .Offered else installed[:]
	// pkgcli sets its own allocators for the call.
	result := pkgcli.run(args, n.real, n.real, a)
	defer pkgcli.outcome_destroy(&result, a)
	return listing_of(&result, listing, a)
}

// What a list or search command answered. Its streams are of a: a successful
// stdout is moved out of the outcome, not copied, and lives as long as a. A
// refusal is told by reason, which may not be of a.
@(private)
listing_of :: proc(result: ^pkgcli.Outcome, listing: Listing, a: mem.Allocator) -> (text: string, problem: string) {
	if result.code != 0 {
		if listing == .Offered && strings.contains(result.err, NO_REGISTRIES) {return `{"packages":[]}`, ""}
		return "", reason(result.err, a)
	}
	text = result.out
	result.out = {}
	return text, ""
}

// What one install was asked for: both services get it.
@(private = "file")
Request :: struct {
	native:        ^Native, // lifetime: outlives the call of install_package
	name, version: string, // lifetime: borrowed from the caller of install_package
}

// The validation service of pkgstore_local, as in odin/cmd/noko. Returned
// strings are cloned with the allocator of the call, the arena of the run.
@(private = "file")
validate_service :: proc(ctx: rawptr, path: string) -> (v: pkglocal.Validated, err: string) {
	request := (^Request)(ctx)
	n := request.native
	result := pkgcli.run({"validate", path, "--output", "json"}, n.real, n.real)
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return v, refused(result.err)}
	parsed, problem := json.parse(transmute([]u8)result.out, .JSON, true)
	object, is_object := parsed.(json.Object)
	if problem != nil || !is_object {return v, "unreadable package validation"}
	name, named := object["name"].(json.String)
	version, versioned := object["version"].(json.String)
	digest, digested := object["digest"].(json.String)
	if !named || !versioned || !digested {return v, "unreadable package validation"}
	// Before anything is committed: the registry's index names the version the
	// screen showed, the tree has its own.
	if !offer_matches(request.name, request.version, string(name), string(version)) {
		return v, refused("package version differs from the one offered")
	}
	cloned_name, e1 := strings.clone(string(name))
	cloned_version, e2 := strings.clone(string(version))
	cloned_digest, e3 := strings.clone(string(digest))
	if e1 != nil || e2 != nil || e3 != nil {return v, "package verification failed"}
	return pkglocal.Validated{cloned_name, cloned_version, cloned_digest}, ""
}

// The definitions of one verified package, of the arena of the run.
@(private = "file")
owned_definitions :: proc(taken: []pkgcli.Snapshot_Workflow) -> ([]pkglocal.Workflow, bool) {
	definitions, failed := make([]pkglocal.Workflow, len(taken))
	if failed != nil {return nil, false}
	for w, i in taken {definitions[i] = {w.id, w.path, w.bytes}}
	return definitions, true
}

// The validated facts and definition bytes of one directory, from one sample, as
// in odin/cmd/noko. Everything is of the arena of the run.
@(private = "file")
snapshot_service :: proc(ctx: rawptr, path: string) -> (v: pkglocal.Package_Snapshot, err: string) {
	request := (^Request)(ctx)
	taken, problem := pkgcli.snapshot(path, request.native.real)
	if problem != "" {return {}, refused(problem)}
	// The check of validate_service, on the sample that is admitted.
	if !offer_matches(request.name, request.version, taken.name, taken.version) {
		return {}, refused("package version differs from the one offered")
	}
	definitions, ok := owned_definitions(taken.workflows)
	if !ok {return {}, refused("out of memory")}
	v.validated = {taken.name, taken.version, taken.digest}
	v.dependencies, v.workflows = taken.dependencies, definitions
	return v, ""
}

// The verified installations of one scope with their definition bytes.
@(private = "file")
verified_service :: proc(ctx: rawptr, scope: string) -> (v: pkglocal.Scope_Evidence, err: string) {
	n := (^Request)(ctx).native
	taken, problem := pkgcli.verified_scope(scope, n.real, n.real)
	if problem != "" {return {}, refused(problem)}
	verified, failed := make([]pkglocal.Verified_Package, len(taken.packages))
	if failed != nil {return {}, refused("out of memory")}
	for p, i in taken.packages {
		definitions, ok := owned_definitions(p.workflows)
		if !ok {return {}, refused("out of memory")}
		verified[i] = {p.name, p.version, definitions}
	}
	return {taken.lock_name, taken.lock_bytes, verified}, ""
}

// An empty refusal text would mean "accepted", so a failure always has one.
@(private = "file")
refused :: proc(text: string) -> string {
	out, err := strings.clone(strings.trim_suffix(strings.trim_prefix(text, "package: "), "\n"))
	return out if err == nil && out != "" else "package verification failed"
}

// The installed join of one scope: lockfile, receipts, digests and
// dependencies. pkgstore asks it before it writes the database.
@(private = "file")
verify_service :: proc(ctx: rawptr, scope: string) -> string {
	n := (^Request)(ctx).native
	result := pkgcli.run({"list", "--scope", scope}, n.real, n.real)
	defer pkgcli.outcome_destroy(&result)
	if result.code != 0 {return refused(result.err)}
	return ""
}

// The rows of `package search` with their sources: the same roots and the same
// limit, read twice. Without a registry there is none.
@(private = "file")
offered_rows :: proc(user: rawptr, a: mem.Allocator) -> ([]pkgcli.Listed_Offer, string) {
	n := (^Native)(user)
	if n.real == "" {return nil, "HOME is not set."}
	found, status := pkgcli.find_listing({user_scope = true}, n.real, n.real, a, u64(MAX_ROWS_PER_LISTING))
	switch status {
	case .Found: return found, ""
	case .Missing: return nil, ""
	case .Memory: return nil, NO_MEMORY
	case .Unreadable, .Ambiguous:
	}
	return nil, CANNOT_READ_PACKAGES
}

@(private = "file")
install_package :: proc(user: rawptr, offer: pkgcli.Offer, a: mem.Allocator) -> (out, warning, problem: string, unknown: bool) {
	n := (^Native)(user)
	if n.real == "" {return "", "", "HOME is not set.", false}
	options := pkglocal.Options{verb = store.Verb.Install, target = offer.name, scope = pkglocal.SCOPE_USER, json = true}
	env := pkglocal.Env{cwd = NO_FOLDER, home = n.real, db_path = n.db}
	// lifetime: run is synchronous, so request outlives every use of ctx.
	request := Request{native = n, name = offer.name, version = offer.version}
	// The screen installs from the local registries only, so no GitHub fetcher.
	services := pkglocal.Services {
		ctx          = &request,
		validate     = validate_service,
		snapshot     = snapshot_service,
		verified     = verified_service,
		verify_scope = verify_service,
	}
	// lifetime: the six texts are borrowed from the caller for this call.
	observed := pkglocal.Observed_Offer{offer.registry, offer.root, offer.directory, offer.kind, offer.name, offer.version}
	result := pkglocal.install_observed(options, observed, env, services, a)
	defer pkglocal.outcome_destroy(&result, a)
	return install_reply(&result, a)
}

// What one install command answered, as Store.install tells it. Its streams are
// of a, or static text when the outcome says that they were lost.
@(private)
install_reply :: proc(result: ^pkglocal.Outcome, a: mem.Allocator) -> (out, warning, problem: string, unknown: bool) {
	if result.code != 0 {
		// An empty failure says nothing: neither a refusal nor an install is known.
		if result.out == "" && result.err == "" {return "", "", "", true}
		return "", "", refusal_of(result, a), false
	}
	out, warning = installed_of(result, a)
	return out, warning, "", false
}

// A diagnosis of the package store without its prefix, cut. Borrows text.
@(private = "file")
told :: proc(text: string) -> string {
	return cut(strings.trim_suffix(strings.trim_prefix(text, "package: "), "\n"), 300)
}

// Why an install failed. A lost diagnosis is static and is told as it is, so
// nothing is allocated for it. Without memory for another one the outcome still
// says whether the change may need recovery or happened in part.
@(private = "file")
refusal_of :: proc(result: ^pkglocal.Outcome, a: mem.Allocator) -> string {
	trimmed := told(result.err)
	if result.lost && trimmed != "" {return trimmed}
	copied, err := strings.clone(trimmed, a)
	if err == nil && copied != "" {return copied}
	switch {
	case result.recovery:
		when MUTANT == "lost_priority" {
			if result.committed {return told(pkglocal.LOST_PARTIAL)}
		}
		when MUTANT != "lost_recovery" {return told(pkglocal.LOST_RECOVERY)}
	case result.committed:
		when MUTANT != "lost_partial" {return told(pkglocal.LOST_PARTIAL)}
	}
	return "The package command failed."
}

// The warning of a committed install whose database reconcile failed, when it
// cannot be cloned. Static: it says that the database lacks the package without
// any memory.
@(private)
UNSYNCED :: "store committed; database not synced"

// What an install that committed answered, its streams of a. Installed by now,
// so nothing here fails: stdout is moved out of the outcome, not copied, and
// lives as long as a. warning is "" without stderr, and else a copy of a or a
// static text, which is not of a. Only an unsynced commit says that the sync
// failed.
@(private)
installed_of :: proc(result: ^pkglocal.Outcome, a: mem.Allocator) -> (out, warning: string) {
	if result.err != "" {
		trimmed := told(result.err)
		if result.lost && trimmed != "" {
			warning = trimmed
		} else {
			copied, err := strings.clone(trimmed, a)
			switch {
			case err == nil && copied != "": warning = copied
			case result.unsynced: warning = UNSYNCED
			case: warning = told(pkglocal.LOST_COMMITTED)
			}
		}
	}
	out = result.out
	result.out = {}
	return
}

native_store :: proc(n: ^Native) -> Store {
	return Store{user = n, stamp = stamp, workflows = workflows, definition = definition, definition_inputs = definition_inputs, activation = activation, held = owner_waits, packages = packages, offered = offered_rows, install = install_package}
}

// ---- the source --------------------------------------------------------------

@(private)
Source_State :: struct {
	native:    Native,
	reader:    ^Reader,
	author:    Author,
	desktop:   Catalog_Desktop,
	env:       appmodel.Env,
	allocator: mem.Allocator,
}

@(private)
source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Source_State, a)
	if err != nil {return nil, false}
	s.allocator, s.env = a, env
	if !native_open(&s.native, env.home, a) {
		free(s, a)
		return nil, false
	}
	reader, ok := reader_open(native_store(&s.native), a)
	if !ok {
		native_close(&s.native)
		free(s, a)
		return nil, false
	}
	s.reader = reader
	s.author = {hub = env.authoring_hub, home = env.home, a = a, view = {stamp = 1, model = -1}}
	return s, true
}

@(private)
source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	s := (^Source_State)(state)
	desktop_read(s)
	if author_tick(&s.author) {s.reader.dirty = true}
	result := reader_read(s.reader, full, stop, draft, problem)
	if result == .Published || result == .More {
		data := (^Data)(draft.data)
		v, ok := author_snapshot(&s.author, draft.allocator)
		if !ok {
			s.reader.dirty = true
			set_problem(problem, NO_MEMORY)
			return .Failed
		}
		data.author = v
		desktop, cloned := catalog_desktop_snapshot(s, draft.allocator)
		if !cloned {
			s.reader.dirty = true
			set_problem(problem, NO_MEMORY)
			return .Failed
		}
		data.desktop = desktop
	}
	return result
}

@(private)
source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	s := (^Source_State)(state)
	if action.verb == VERB_AUTHOR {
		code := author_act(&s.author, action)
		s.reader.dirty = true
		return code
	}
	code := reader_act(s.reader, action)
	if action.verb == VERB_SHOW && code == u8(Act_Code.Done) && !s.desktop.unresolved &&
	   s.reader.desktop_inputs != nil && s.reader.desktop_target != 0 {
		row := wanted_row(s.reader)
		if row != nil && (row.key != s.reader.desktop_target || u64(row.sequence) != s.reader.desktop_sequence) {
			desktop_forget_inputs(s)
		}
	}
	return code
}

@(private)
source_close :: proc(state: rawptr) {
	s := (^Source_State)(state)
	author_reset(&s.author)
	desktop_destroy(s)
	reader_close(s.reader)
	native_close(&s.native)
	free(s, s.allocator)
}
