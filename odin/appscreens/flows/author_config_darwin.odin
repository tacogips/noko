#+build darwin
package flows_screen

import "core:crypto/sha2"
import "core:mem"
import "core:mem/virtual"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import approot "../../approot"
import ca "../../configadmin"
import delegate "../../delegate"
import agent "../../delegate/agent"
import adapter "../../adapter"
import lc "../../localconfig"
import profiles "../profiles"
import mc "../../modelconfig"
import mstore "../../modelconfig/store"
import catalog "../../modelcatalog"
import pv "../../providers"
import store "../../providers/store"
import wh "../../webhost"
import da "../../webhost/draftagent"
import we "../../webeditor"

@(private)
AUTHOR_ACTOR :: "local"
@(private)
AUTHOR_CONFIG :: "workflow-authoring.conf"
@(private)
AUTHOR_VENDOR_NAMES :: catalog.Vendor_Names{ca.VENDOR_ANTHROPIC, ca.VENDOR_OPENAI, ca.VENDOR_GOOGLE, ca.CUSTOM_VENDOR_PREFIX}

@(private)
Author_Profile :: struct {
	name: we.Small,
	revision: i64,
	generation: u64,
}

@(private)
Author_Route :: struct {
	agent: delegate.Agent,
	route: mc.Route,
	driver: pv.Driver,
	instance: pv.Text,
	executable: [posix.PATH_MAX]u8,
	executable_n: int,
	identity: da.Executable_Identity,
	deadline: u64,
	config_digest: [32]u8,
	config_file: da.Executable_Identity,
}

@(private)
Author_Choice :: struct {
	vendor, model: pv.Text,
}

@(private)
Author_Providers :: struct {
	route: Author_Route,
	revision, model_revision: u64,
	choices: [pv.MAX_VIEW_MODELS]Author_Choice,
	count: int,
}

@(private)
author_profile :: proc(home: string, a: mem.Allocator) -> (Author_Profile, bool) {
	p, err := new(profiles.Observed, a)
	if err != nil {return {}, false}
	defer free(p, a)
	profiles.observe(home, p)
	if p.state != .Ready {return {}, false}
	name := profiles.active_name(p)
	i, present := lc.catalog_find(&p.catalog, name)
	if !present {return {}, false}
	return {we.small(name), p.catalog.revision, p.catalog.members[i].generation}, true
}

// The config is owned by the local operator and cannot be supplied by a
// document, process answer, or registration. Only symbolic metadata are read.
@(private)
author_config :: proc(home: string, profile: ^Author_Profile) -> (Author_Route, bool) {
	root, ready := approot.open(home, .App, false)
	if ready != .Ready {return {}, false}
	fd := posix.openat(posix.FD(root), AUTHOR_CONFIG, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		_ = posix.close(posix.FD(root))
		return {}, false
	}
	data: [8193]u8
	st, after: posix.stat_t
	admitted := wh.author_private_descriptor(root) && wh.author_private_descriptor(i32(fd)) &&
		posix.fstat(fd, &st) == .OK &&
		u32(transmute(posix._mode_t)st.st_mode) == 0o100600 &&
		st.st_uid == posix.geteuid() && st.st_nlink == 1 && st.st_size > 0 && st.st_size < len(data)
	total := 0
	for _ in 0 ..< len(data) {
		if !admitted || total == int(st.st_size) {break}
		n := posix.read(fd, raw_data(data[total:]), uint(int(st.st_size) - total))
		if n > 0 {total += int(n)}
		else if n == 0 || posix.errno() != .EINTR {break}
	}
	stable := posix.fstat(fd, &after) == .OK && after.st_size == st.st_size &&
		after.st_mtim == st.st_mtim && after.st_ctim == st.st_ctim
	named: posix.stat_t
	bound := posix.fstatat(posix.FD(root), AUTHOR_CONFIG, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		named.st_dev == st.st_dev && named.st_ino == st.st_ino &&
		named.st_ctim == st.st_ctim && named.st_mtim == st.st_mtim
	closed := posix.close(fd) == .OK
	root_closed := posix.close(posix.FD(root)) == .OK
	if !admitted || !stable || !bound || !closed || !root_closed || total != int(st.st_size) {return {}, false}
	route, configured := author_config_parse(string(data[:total]), we.text(&profile.name))
	if !configured {return {}, false}
	route.config_file = {u64(st.st_dev), u64(st.st_ino), i64(st.st_size), st.st_mtim, st.st_ctim,
		u32(transmute(posix._mode_t)st.st_mode), u32(st.st_uid)}
	return route, true
}

@(private)
author_config_parse :: proc(image, profile: string) -> (Author_Route, bool) {
	line := image
	values: [8]string
	for key, i in ([8]string{"format=", "profile=", "actor=", "agent=", "instance=", "executable=", "access=", "deadline-ms="}) {
		part, found, rest := strings.partition(line, "\n")
		if found == "" || !strings.has_prefix(part, key) {return {}, false}
		values[i], line = part[len(key):], rest
	}
	if line != "" || values[0] != "1" || values[1] != profile || values[2] != AUTHOR_ACTOR || values[6] != "read-only" {return {}, false}
	delegated, known := delegate.agent_parse(values[3])
	route, routed := mc.route_parse(values[3])
	driver, driver_known := pv.driver_parse(values[3])
	if !known || !routed || !driver_known || !pv.valid_id(values[4]) {return {}, false}
	path := values[5]
	if len(path) < 2 || len(path) >= posix.PATH_MAX || !we.document_text_ok(path) ||
	   strings.contains_any(path, "\r\t") || !adapter.access_supported(agent.route_of(delegated), .ReadOnly) {return {}, false}
	deadline, parsed := strconv.parse_u64(values[7])
	if !parsed || deadline < 1_000 || deadline > 86_399_000 {return {}, false}
	identity, executable := da.executable_identity(path)
	if !executable {return {}, false}
	instance, _ := pv.text_make(values[4])
	result := Author_Route{agent = delegated, route = route, driver = driver, instance = instance,
		deadline = deadline, identity = identity}
	result.executable_n = copy(result.executable[:], path)
	digest: sha2.Context_256
	sha2.init_256(&digest)
	sha2.update(&digest, transmute([]u8)image)
	sha2.final(&digest, result.config_digest[:])
	return result, true
}

@(private)
author_providers :: proc(home: string, profile: ^Author_Profile, a: mem.Allocator) -> (Author_Providers, bool) {
	r, configured := author_config(home, profile)
	if !configured {return {}, false}
	root_buf: [lc.MAX_PATH_BYTES]u8
	root, located := profiles.root(home, root_buf[:])
	if !located {return {}, false}
	loc, located_reason := lc.catalog_locator(root, we.text(&profile.name))
	if located_reason != .None {return {}, false}
	snap, err := new(pv.Snapshot, a)
	if err != nil {return {}, false}
	defer free(snap, a)
	if store.load(&loc, AUTHOR_ACTOR, snap) != .None {return {}, false}
	instance, listed := pv.find_view(snap, pv.text_of(&r.instance))
	if !listed || instance.driver != r.driver || !catalog.observation_selectable(instance) {return {}, false}

	// Configured defaults are optional. A damaged model store refuses the
	// catalog. No credential variables or provider response files are read.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return {}, false}
	defer virtual.arena_destroy(&arena)
	cfg, status := mstore.load(home, virtual.arena_allocator(&arena))
	if status != .Ready && status != .Absent {return {}, false}
	default_model := mc.resolve(&cfg, r.route, "").model
	if mc.model_ok(r.route, default_model) {
		snap.defaults[r.driver], _ = pv.text_make(default_model)
	}
	c, alloc_err := new(catalog.Runtime_Catalog, a)
	if alloc_err != nil {return {}, false}
	defer free(c, a)
	catalog.runtime_catalog(snap, AUTHOR_VENDOR_NAMES, c)
	out := Author_Providers{route = r, revision = snap.revision, model_revision = cfg.revision}
	current, stable := author_profile(home, a)
	if !stable || current != profile^ {return {}, false}
	for i in 0 ..< c.count {
		g := &c.groups[i]
		if g.instance != pv.text_of(&r.instance) || g.driver != r.driver {continue}
		vendor := catalog.runtime_vendor(g)
		for model in g.models[:g.model_count] {
			if !mc.model_ok(r.route, model) || !we.model_text_ok(model) {continue}
			index, found := catalog.runtime_lookup(c, vendor, model)
			if !found || index != i {return {}, false}
			v, vok := pv.text_make(vendor)
			m, mok := pv.text_make(model)
			if !vok || !mok {return {}, false}
			out.choices[out.count] = {v, m}
			out.count += 1
		}
	}
	return out, out.count > 0
}
