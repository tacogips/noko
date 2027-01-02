#+build darwin
package localconfig

import "core:sys/posix"

// Public operations. Every operation takes an explicit Locator; nothing reads
// HOME, XDG, the working directory or the environment.

// inspect admits the stored settings without creating anything.
inspect :: proc(loc: ^Locator) -> (s: Settings, r: Reason) {
	if loc.valid {
		if owner_bypass(loc) {return {}, .Unsafe}
		if root_adopted(locator_root(loc)) {return owner_inspect(loc)}
	}
	p: Profile
	if r = open_profile(loc, &p); r != .None {return {}, r}
	defer profile_close(&p)
	return read_settings(&p)
}

// init creates the private profile directory (or reuses an already private
// one without settings) and publishes revision 1 exclusively.
init :: proc(loc: ^Locator) -> (s: Settings, r: Reason) {
	if !loc.valid {return {}, .Bad_Locator}
	if owner_bypass(loc) {return {}, .Unsafe}
	// An adopted ROOT gains members only through the owner.
	if root_adopted(locator_root(loc)) {
		if _, found := owner_inspect(loc); found == .None {return {}, .Exists}
		return {}, .Invalid
	}
	p := Profile{root = -1, dir = -1}
	rfd, dev, wr := walk_private_dir(locator_root(loc))
	if wr != .None {return {}, wr}
	p.root, p.device = rfd, dev
	defer profile_close(&p)
	full, ok := join_path(p.path_buf[:], locator_root(loc), locator_name(loc), "")
	if !ok {return {}, .Bad_Locator}
	p.path_n = len(full)
	c := cname(locator_name(loc))
	if !c.ok {return {}, .Bad_Profile}
	created := false
	if posix.mkdirat(posix.FD(rfd), cptr(&c), transmute(posix.mode_t)u16(0o700)) == .OK {
		created = true
	} else if lc_errno()^ != EEXIST {
		return {}, .IO
	}
	dfd, dr := open_child_dir(rfd, dev, locator_name(loc), full, created)
	if dr != .None {return {}, dr}
	p.dir = dfd
	if r = lock_profile(&p); r != .None {return {}, r}
	present, pr := settings_present(&p)
	if pr != .None {return {}, pr}
	if present {return {}, .Exists}
	s = initial_settings()
	if r = publish(&p, &s, true); r != .None {
		if r == .Uncertain {return s, r}
		return {}, r
	}
	if created && (posix.fsync(posix.FD(rfd)) != .OK) {return s, .Uncertain}
	return s, .None
}

@(private = "file")
Leaf_Change :: struct {
	key:   Key,
	value: string,
}

// set replaces one allowlisted key if expected is the stored revision.
set :: proc(loc: ^Locator, key: Key, value: string, expected: u64) -> (s: Settings, r: Reason) {
	if key == .None {return {}, .Bad_Key}
	if !valid_leaf(value) {return {}, .Bad_Value}
	if expected == 0 {return {}, .Bad_Revision}
	if loc.valid {
		if owner_bypass(loc) {return {}, .Unsafe}
		if root_adopted(locator_root(loc)) {
			leaf := Leaf_Change{key, value}
			return owner_update(loc, expected, proc(ctx: rawptr, settings: ^Settings) -> Reason {
				edit := cast(^Leaf_Change)ctx
				target := &settings.run_store
				if edit.key == .Artifact_Root {target = &settings.artifact_root}
				if !set_leaf(target, edit.value) || !leaves_distinct(settings) {return .Bad_Value}
				return .None
			}, &leaf)
		}
	}
	p: Profile
	if r = open_profile(loc, &p); r != .None {return {}, r}
	defer profile_close(&p)
	if r = lock_profile(&p); r != .None {return {}, r}
	// A conversion may have finished while this writer waited.
	if owner_bypass(loc) || root_adopted(locator_root(loc)) {return {}, .Busy}
	cur: Settings
	if cur, r = read_settings(&p); r != .None {return {}, r}
	next, dr := decide_set(cur, expected, key, value)
	if dr != .None {return {}, dr}
	if r = publish(&p, &next, false); r != .None {
		if r == .Uncertain {return next, r}
		return {}, r
	}
	return next, .None
}

// set_appearance publishes one color under the same exclusive lock and writer
// as set. expected_profile must equal the bound name. A result other than
// .None and .Uncertain left the settings bytes unchanged.
set_appearance :: proc(loc: ^Locator, expected_profile: string, change: Appearance_Change) -> (s: Settings, r: Reason) {
	if !loc.valid {return {}, .Bad_Locator}
	if !appearance_name_ok(locator_name(loc), expected_profile) {return {}, .Bad_Profile}
	if change.color == .Unset {return {}, .Bad_Value}
	if change.expected == 0 {return {}, .Bad_Revision}
	if owner_bypass(loc) {return {}, .Unsafe}
	if root_adopted(locator_root(loc)) {
		color := change.color
		return owner_update(loc, change.expected, proc(ctx: rawptr, settings: ^Settings) -> Reason {
			settings.color = (cast(^Color)ctx)^
			return .None
		}, &color)
	}
	p: Profile
	if r = open_profile(loc, &p); r != .None {return {}, r}
	defer profile_close(&p)
	if r = lock_profile(&p); r != .None {return {}, r}
	if owner_bypass(loc) || root_adopted(locator_root(loc)) {return {}, .Busy}
	cur: Settings
	if cur, r = read_settings(&p); r != .None {return {}, r}
	next, dr := decide_appearance(cur, locator_name(loc), expected_profile, change)
	if dr != .None {return {}, dr}
	if r = publish(&p, &next, false); r != .None {
		if r == .Uncertain {return next, r}
		return {}, r
	}
	return next, .None
}

// set_observed_appearance publishes one color only while ROOT still selects what the
// client saw. The selection and the settings revision are checked under the ROOT lock
// and then the active member's writer lock, or inside one transaction on an adopted
// ROOT. A stale selection is .Stale. A result other than .None and .Uncertain left
// every settings file unchanged.
set_observed_appearance :: proc(root: string, seen: Observed_Selection, color: Color) -> (s: Settings, r: Reason) {
	if color == .Unset {return {}, .Bad_Value}
	if seen.settings_revision == 0 {return {}, .Bad_Revision}
	if !valid_name(seen.active) {return {}, .Bad_Profile}
	loc: Locator
	if loc, r = resolve(root, seen.active); r != .None {return {}, r}
	if owner_bypass(&loc) {return {}, .Unsafe}
	if root_adopted(root) {return owner_observed_appearance(root, seen, color)}
	store: Root_Store
	#partial switch root_open(root, &store) {
	case .None:
	case .Busy: return {}, .Busy
	case: return {}, .IO
	}
	defer root_close(&store)
	// A conversion may have finished while this writer waited.
	if root_adopted(root) {return {}, .Busy}
	catalog: Catalog
	if catalog_read_index(&store, &catalog) != .None {return {}, .IO}
	if !selection_current(&catalog, seen) {return {}, .Stale}
	index, _ := catalog_find(&catalog, seen.active)
	p: Profile
	#partial switch member_open_locked(&store, &catalog.members[index], &p) {
	case .None:
	case .Busy: return {}, .Busy
	case: return {}, .IO
	}
	defer profile_close(&p)
	cur: Settings
	if cur, r = read_settings(&p); r != .None {return {}, r}
	change := Appearance_Change{color = color, expected = seen.settings_revision}
	next, dr := decide_appearance(cur, seen.active, seen.active, change)
	if dr != .None {return {}, dr}
	if r = publish(&p, &next, false); r != .None {
		if r == .Uncertain {return next, r}
		return {}, r
	}
	return next, .None
}

// open_state binds an empty State to one locator. Nothing is read.
open_state :: proc(loc: Locator) -> State {
	return State{locator = loc}
}

// reload rereads the settings. A failed or rejected admission keeps every
// previous field (or the initial absence); only a complete snapshot publishes.
reload :: proc(st: ^State) -> Reason {
	s, r := inspect(&st.locator)
	if r != .None {return r}
	if dr := decide_reload(st.admitted, st.snapshot.settings, s); dr != .None {return dr}
	st.snapshot = Snapshot{settings = s}
	st.admitted = true
	return .None
}

// current returns a copy of the last admitted snapshot.
current :: proc(st: ^State) -> (Snapshot, bool) {
	if !st.admitted {return {}, false}
	return st.snapshot, true
}

Check_Id :: enum u8 {
	Root,
	Profile,
	Settings,
	Run_Store,
	Artifact_Root,
	Platform,
	Sandbox_Tool,
	Container_Tool,
}

Check_Status :: enum u8 {
	Ready,
	Missing,
	Unsafe,
	Invalid,
	Unchecked,
	Unsupported,
	Present, // advisory tool found by metadata only
	Absent, // advisory tool not found
}

CHECKS :: len(Check_Id)

Diagnosis :: struct {
	status:   [Check_Id]Check_Status,
	settings: Settings,
	has_settings: bool,
	// Required checks passed: root, profile, settings, run store and
	// platform are ready and the artifact root is ready or merely missing.
	ready:    bool,
}

check_name :: proc(id: Check_Id) -> string {
	switch id {
	case .Root: return "profile_root"
	case .Profile: return "profile"
	case .Settings: return "settings"
	case .Run_Store: return "run_store"
	case .Artifact_Root: return "artifact_root"
	case .Platform: return "platform"
	case .Sandbox_Tool: return "sandbox_tool"
	case .Container_Tool: return "container_tool"
	}
	return ""
}

status_name :: proc(s: Check_Status) -> string {
	switch s {
	case .Ready: return "ready"
	case .Missing: return "missing"
	case .Unsafe: return "unsafe"
	case .Invalid: return "invalid"
	case .Unchecked: return "unchecked"
	case .Unsupported: return "unsupported"
	case .Present: return "present"
	case .Absent: return "absent"
	}
	return ""
}

@(private)
status_of :: proc(r: Reason) -> Check_Status {
	switch r {
	case .None: return .Ready
	case .Missing: return .Missing
	case .Invalid: return .Invalid
	case .Bad_Locator, .Bad_Profile: return .Invalid
	case .Unsafe, .IO, .Busy, .Exists, .Stale, .Exhausted, .Rollback, .Uncertain, .Bad_Key, .Bad_Value, .Bad_Revision: return .Unsafe
	}
	return .Unsafe
}

// Check one configured data directory (existing, private, same device, exact
// spelling). Missing is distinct from unsafe.
@(private)
check_data :: proc(p: ^Profile, leaf: string) -> Check_Status {
	path: [MAX_PATH_BYTES + 1]u8
	n := copy(path[:], string(p.path_buf[:p.path_n]))
	if n + 1 + len(leaf) > MAX_PATH_BYTES {return .Unsafe}
	path[n] = '/'
	n += 1
	n += copy(path[n:], leaf)
	fd, r := open_child_dir(p.dir, p.device, leaf, string(path[:n]), false)
	if r != .None {return status_of(r)}
	close_fd(fd)
	return .Ready
}

@(private)
TOOL_SANDBOX := [?]cstring{"/usr/bin/sandbox-exec"}
@(private)
TOOL_CONTAINER := [?]cstring{"/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/usr/local/bin/podman", "/opt/homebrew/bin/podman", "/usr/bin/container", "/usr/local/bin/container"}

// Metadata only: a regular file (through links) with an execute bit. The
// program is never executed and PATH is never consulted.
@(private)
tool_present :: proc(paths: []cstring) -> bool {
	for path in paths {
		s: posix.stat_t
		if posix.stat(path, &s) != .OK {continue}
		mode := u32(transmute(posix._mode_t)s.st_mode)
		if mode & 0o170000 == 0o100000 && mode & 0o111 != 0 {return true}
	}
	return false
}

// diagnose reports independent checks in fixed order without creating or
// executing anything. Checks that depend on an inadmissible earlier one are
// Unchecked, never guessed.
diagnose :: proc(loc: ^Locator) -> Diagnosis {
	d: Diagnosis
	for id in Check_Id {d.status[id] = .Unchecked}
	d.status[.Platform] = .Unsupported
	when ODIN_OS == .Darwin {
		d.status[.Platform] = .Ready
	}
	d.status[.Sandbox_Tool] = .Absent
	if tool_present(TOOL_SANDBOX[:]) {d.status[.Sandbox_Tool] = .Present}
	d.status[.Container_Tool] = .Absent
	if tool_present(TOOL_CONTAINER[:]) {d.status[.Container_Tool] = .Present}
	finish :: proc(diag: ^Diagnosis) {
		extra := diag.status[.Artifact_Root]
		diag.ready = diag.status[.Root] == .Ready && diag.status[.Profile] == .Ready &&
			diag.status[.Settings] == .Ready && diag.status[.Run_Store] == .Ready &&
			diag.status[.Platform] == .Ready && (extra == .Ready || extra == .Missing)
	}
	p := Profile{root = -1, dir = -1}
	if !loc.valid {
		d.status[Check_Id.Root] = .Invalid
		finish(&d)
		return d
	}
	// An adopted member's settings come from the owner and its data
	// directories may live in a generation.
	shared_settings: Settings
	shared_reason := Reason.None
	adopted := root_adopted(locator_root(loc))
	base_buf: [MAX_PATH_BYTES]u8
	base := locator_root(loc)
	if adopted {
		shared_settings, shared_reason = owner_inspect(loc)
		if moved, ok := data_root(loc, base_buf[:]); ok {base = moved}
	}
	rfd, dev, rr := walk_private_dir(base)
	d.status[Check_Id.Root] = status_of(rr)
	if rr != .None {
		finish(&d)
		return d
	}
	p.root, p.device = rfd, dev
	defer profile_close(&p)
	full, ok := join_path(p.path_buf[:], base, locator_name(loc), "")
	if !ok {
		d.status[Check_Id.Profile] = .Invalid
		finish(&d)
		return d
	}
	p.path_n = len(full)
	dfd, dr := open_child_dir(rfd, dev, locator_name(loc), full, false)
	d.status[Check_Id.Profile] = status_of(dr)
	if dr != .None {
		finish(&d)
		return d
	}
	p.dir = dfd
	s, sr := shared_settings, shared_reason
	if !adopted {s, sr = read_settings(&p)}
	d.status[Check_Id.Settings] = status_of(sr)
	if sr == .None {
		d.settings, d.has_settings = s, true
		run, _ := effective(&d.settings, .Run_Store)
		d.status[Check_Id.Run_Store] = check_data(&p, run)
		art, _ := effective(&d.settings, .Artifact_Root)
		d.status[Check_Id.Artifact_Root] = check_data(&p, art)
	}
	finish(&d)
	return d
}
