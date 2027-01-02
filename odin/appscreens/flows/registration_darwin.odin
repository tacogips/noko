#+build darwin
package flows_screen

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:unicode/utf8"

import appmodel "../../appmodel"
import approot "../../approot"
import catalog "../../catalog"
import ph "../../planhost"
import reg "../../workflowregister"
import local "../../workflowregister/local"

@(private)
DESKTOP_READER :: catalog.Caller{principal = "local", read = true, source = true}
@(private)
DESKTOP_REGISTRATION :: "Workflows desktop registration"

@(private)
Catalog_Location :: struct {
	config, store: appmodel.Desktop_Pin,
	authority: [16]u8,
}

@(private)
Registration :: struct {
	location: Catalog_Location,
	target, origin_id: appmodel.Desktop_Text,
	origin_sequence, previous: i64,
	origin_digests, proposed: catalog.Digest_Pair,
	file: catalog.Source_File,
	source_hash: [32]u8,
	path: [1024]u8,
	path_n: int,
	intent: catalog.Intent,
	expected_active, bundled: bool,
	request: catalog.Request_ID,
}

@(private)
fd_pin :: proc(fd: i32) -> (appmodel.Desktop_Pin, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || !posix.S_ISDIR(st.st_mode) {return {}, false}
	return {u64(st.st_dev), u64(st.st_ino)}, true
}

@(private)
catalog_location :: proc(c: ^Catalog) -> Catalog_Location {
	r := c.owner.root
	return {{r.config_device, r.config_inode}, {r.device, r.inode}, r.authority}
}

// The absent-file case also binds directories that already exist.
@(private)
observe_location :: proc(home: string) -> (Catalog_Location, bool) {
	loc: Catalog_Location
	for area in ([2]approot.Area{.Catalog_Config, .Catalog_Store}) {
		fd, status, _ := approot.open_explained(home, area, false)
		if status == .Absent {continue}
		if status != .Ready {return {}, false}
		pin, ok := fd_pin(fd)
		closed := posix.close(posix.FD(fd)) == .OK
		if !ok || !closed {return {}, false}
		if area == .Catalog_Config {loc.config = pin} else {loc.store = pin}
	}
	return loc, true
}

@(private)
registration_file :: proc(path: string, a: mem.Allocator) -> (catalog.Change_Source, catalog.Error) {
	if len(path) < 2 || len(path) > 1024 || path[0] != '/' || !utf8.valid_string(path) ||
	   strings.index_byte(path, 0) >= 0 {return {}, .Invalid_Input_File}
	root := posix.open("/", {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if root < 0 {return {}, .Invalid_Input_File}
	src, e := catalog.read_change_source(i32(root), path[1:], nil, a)
	closed := posix.close(root) == .OK
	if !closed || src.bundle_body != nil || (e == .None && (src.file.uid != u32(posix.geteuid()) || src.file.mode & 0o022 != 0)) {
		catalog.release_change_source(&src)
		return {}, .Invalid_Input_File
	}
	return src, e
}

@(private)
candidate :: proc(src: ^catalog.Change_Source, target: string, a: mem.Allocator) -> (catalog.Change_Source, string, catalog.Error) {
	context.allocator = a
	bytes, id, ok := local.register_candidate(src.bytes, target)
	if !ok {return {}, "", .Invalid_Input}
	out := catalog.Change_Source{bytes = bytes, allocator = a}
	if src.bundle_body != nil {
		e: catalog.Error
		out.bundle_body, e = catalog.replace_bundle_root(id, src.bundle_body, bytes, a)
		if e != .None {
			delete(id, a)
			catalog.release_change_source(&out)
			return {}, "", e
		}
	}
	return out, id, .None
}

@(private)
registration_preview :: proc(s: ^Source_State, path, target, origin: string, origin_sequence: i64, replace: bool, a: mem.Allocator) -> (Registration, catalog.Registration_Preview, catalog.Error) {
	c: Catalog
	exists, problem := catalog_open(&s.native, &c, .Desktop, origin, a)
	if problem != "" {return {}, {}, .Busy}
	loc: Catalog_Location
	if exists {
		loc = catalog_location(&c)
	} else {
		ok: bool
		loc, ok = observe_location(s.native.home)
		if !ok {return {}, {}, .Conflict}
	}
	prepared, review, e := registration_preview_open(s, &c, loc, path, target, origin, origin_sequence, replace, a)
	closed := catalog_close(&s.native, &c)
	if closed != "" {return {}, {}, .Busy}
	return prepared, review, e
}

@(private)
registration_preview_open :: proc(s: ^Source_State, c: ^Catalog, loc: Catalog_Location, path, target, origin: string, origin_sequence: i64, replace: bool, a: mem.Allocator) -> (Registration, catalog.Registration_Preview, catalog.Error) {
	src: catalog.Change_Source
	origin_digests: catalog.Digest_Pair
	e: catalog.Error
	if origin != "" {
		// A catalog revision always has an explicitly named new destination.
		if !c.open || target == "" || origin == target || replace {return {}, {}, .Invalid_Target}
		src, origin_digests, e = catalog.registration_source(&c.owner, DESKTOP_READER, {loc.authority, origin, origin_sequence}, a)
	} else {
		src, e = registration_file(path, a)
	}
	defer catalog.release_change_source(&src)
	if e != .None {return {}, {}, e}
	inputs := ph.input_view(&s.desktop.inputs.set)
	if origin != "" {
		// Verify the stored instance against the actual resupplied inputs,
		// including bundles whose complete bytes were obtained above.
		old, _, oe := catalog.preview_registration({id = origin, bytes = src.bytes, bundle_body = src.bundle_body, inputs = inputs}, a)
		if oe != .None || old.digests != origin_digests {return {}, {}, .Conflict}
	}
	body, id, ce := candidate(&src, target, a)
	defer catalog.release_change_source(&body)
	defer delete(id, a)
	if ce != .None {return {}, {}, ce}
	head: catalog.Head
	old_bundle: bool
	facts := reg.Register_Facts{overwrite = replace}
	if c.open {
		head, facts.exists, old_bundle, e = catalog.registration_head(&c.owner, DESKTOP_READER, id, a)
		if e != .None {return {}, {}, e}
		facts.live, facts.user_owned = head.live, head.user_owned && !head.claimed
	}
	result := Registration{location = loc, proposed = {}, file = src.file, source_hash = reg.sha256(src.bytes),
		origin_sequence = origin_sequence, origin_digests = origin_digests, bundled = body.bundle_body != nil}
	switch reg.decide_register(facts) {
	case .Create: result.intent = .Import
	case .Overwrite:
		if old_bundle && body.bundle_body == nil {return {}, {}, .Unsupported}
		if head.key.sequence == max(i64) {return {}, {}, .Full}
		result.intent, result.previous, result.expected_active = .Update, head.key.sequence, !head.inactive
	case .Duplicate_Refused, .Deleted_Refused, .Ownership_Conflict: return {}, {}, .Conflict
	}
	result.target, _ = appmodel.desktop_text(id)
	result.origin_id, _ = appmodel.desktop_text(origin)
	result.path_n = copy(result.path[:], path)
	review, _, re := catalog.preview_registration({id = id, bytes = body.bytes, bundle_body = body.bundle_body, inputs = inputs}, a)
	if re != .None {return {}, {}, re}
	if c.owner.quarantined {return {}, {}, .Unknown}
	result.proposed = review.digests
	return result, review, .None
}

@(private)
registration_matches :: proc(p: ^Registration, c: ^Catalog) -> bool {
	loc := catalog_location(c)
	if p.location.authority != {} {return loc == p.location}
	return (p.location.config == {} || p.location.config == loc.config) &&
		(p.location.store == {} || p.location.store == loc.store)
}

@(private)
registration_publish :: proc(s: ^Source_State, p: ^Registration, a: mem.Allocator) -> (i64, catalog.Error) {
	id := appmodel.desktop_string(&p.target)
	origin := appmodel.desktop_string(&p.origin_id)
	loc, ok := observe_location(s.native.home)
	if !ok || loc.config != p.location.config || loc.store != p.location.store {return 0, .Conflict}

	// Capture the current source before any authorized initialization.
	src: catalog.Change_Source
	e: catalog.Error
	if origin == "" {
		src, e = registration_file(string(p.path[:p.path_n]), a)
		if e != .None {return 0, e}
		if src.file != p.file || reg.sha256(src.bytes) != p.source_hash {
			catalog.release_change_source(&src)
			return 0, .Conflict
		}
	}
	defer catalog.release_change_source(&src)
	c: Catalog
	opened, problem := catalog_open(&s.native, &c, .Desktop, id, a, p.location.authority == {}, p.location)
	if problem != "" || !opened {return 0, .Busy}
	sequence, err := registration_publish_open(s, p, &c, &src, a)
	closed := catalog_close(&s.native, &c)
	if closed != "" && p.request != {} {return 0, .Unknown}
	if closed != "" {return 0, .Busy}
	return sequence, err
}

@(private)
registration_publish_open :: proc(s: ^Source_State, p: ^Registration, c: ^Catalog, src: ^catalog.Change_Source, a: mem.Allocator) -> (i64, catalog.Error) {
	id := appmodel.desktop_string(&p.target)
	origin := appmodel.desktop_string(&p.origin_id)
	if !registration_matches(p, c) {return 0, .Conflict}
	if p.location.authority == {} && !c.initialized {return 0, .Conflict}
	if origin != "" {
		digests: catalog.Digest_Pair
		e: catalog.Error
		src^, digests, e = catalog.registration_source(&c.owner, DESKTOP_READER, {p.location.authority, origin, p.origin_sequence}, a)
		if e != .None {return 0, e}
		if digests != p.origin_digests || reg.sha256(src.bytes) != p.source_hash {return 0, .Conflict}
	}
	body, owned_id, ce := candidate(src, id, a)
	defer catalog.release_change_source(&body)
	defer delete(owned_id, a)
	if ce != .None {return 0, ce}
	inputs := ph.input_view(&s.desktop.inputs.set)
	item := catalog.Change_Item{id = id, bytes = body.bytes, bundle_body = body.bundle_body, inputs = inputs}
	review, _, re := catalog.preview_registration(item, a)
	if re != .None || review.digests != p.proposed {return 0, .Conflict}
	now := catalog_location(c)
	expect_active: Maybe(bool)
	if p.intent == .Update {
		item.expected = {now.authority, id, p.previous}
		expect_active = p.expected_active
	}
	p.location = now
	p.request = catalog.Request_ID(reg.register_request_id(now.authority, id, p.previous, p.proposed.revision, p.intent == .Update))
	items := [1]catalog.Change_Item{item}
	receipt, e := catalog.apply_expected_active(&c.owner, {principal = "local", author = true}, p.request,
		{intent = p.intent, items = items[:], reason = DESKTOP_REGISTRATION}, expect_active, a)
	defer catalog.release_receipt(&receipt)
	if c.owner.quarantined {return 0, .Unknown}
	if e != .None {
		if e != .Unknown {p.request = {}}
		return 0, e
	}
	if !registration_receipt(c, p, &receipt, inputs, a) {return 0, .Unknown}
	return receipt.items[0].key.sequence, .None
}

@(private)
registration_receipt :: proc(c: ^Catalog, p: ^Registration, r: ^catalog.Receipt, inputs: ph.Inputs, a: mem.Allocator) -> bool {
	if r.key != p.request || r.action != p.intent || len(r.items) != 1 || !r.items[0].live {return false}
	key := r.items[0].key
	if key.authority != p.location.authority || key.id != appmodel.desktop_string(&p.target) || key.sequence != p.previous+1 {return false}
	detail, e := catalog.detail_inputs(&c.owner, DESKTOP_READER, key.id, key, false, inputs, a)
	defer catalog.release_detail(&detail)
	return e == .None && !c.owner.quarantined && detail.revision == p.proposed.revision && detail.instance == p.proposed.instance
}

@(private)
registration_recover :: proc(s: ^Source_State, a: mem.Allocator) -> (i64, bool) {
	p := &s.desktop.register
	id := appmodel.desktop_string(&p.target)
	c: Catalog
	opened, problem := catalog_open(&s.native, &c, .Desktop, id, a)
	if !opened || problem != "" {return 0, false}
	verified := false
	if registration_matches(p, &c) {
		r, e := catalog.read(&c.owner, DESKTOP_READER, {kind = .Lookup, request = p.request}, a)
		if e == .None {verified = registration_receipt(&c, p, &r.receipt, ph.input_view(&s.desktop.inputs.set), a)}
		catalog.release_reply(&r)
	}
	failed := catalog_close(&s.native, &c)
	return p.previous+1, verified && failed == ""
}
