#+build darwin
package desktopjobs

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import app "../appmodel"
import rh "../runhost"
import dl "../desktoplaunch"
import fr "../flowrun"
import runhome "../runhome"
import wh "../workerhost"

MAX_LIFETIME_MS :: u64(fr.MAX_DEADLINE_MS) + 2000

desktop_operation :: wh.desktop_arg_digest

@(private)
binding_of :: proc(ad: ^app.Desktop_Admission, home: string, reviewed: Reviewed) -> (wh.Desktop_Binding, u64, bool) {
	c := &ad.choice
	stamp := &ad.key.stamp
	b := wh.Desktop_Binding{
		mode = u8(c.mode), app = {stamp.root.device, stamp.root.inode},
		selection_generation = stamp.selection_generation, catalog_revision = stamp.catalog_revision,
		member_generation = stamp.member_generation, operation = c.operation,
	}
	copy(b.profile[:], stamp.profile[:stamp.profile_n])
	if c.mode == .Catalog_Run {
		if len(ad.args) < 2 || ad.args[0] != "workflow" || ad.args[1] != "run" {return {}, 0, false}
		req, kind := rh.parse_request("run", ad.args[2:])
		if kind != .Ok || !rh.catalog_launch_request_valid(req) || req.snapshot.authority != c.catalog.authority ||
		   req.snapshot.sequence != c.catalog.sequence || req.snapshot.id != app.desktop_string(&c.catalog.id) {return {}, 0, false}
		grant, grant_ok := dl.catalog_grant(home, ad.key.stamp, req, context.temp_allocator)
		if !grant_ok || grant.digest != c.grant {return {}, 0, false}
		store, online := wh.desktop_dir_pin(ad.catalog_store_fd)
		cfg, configured := wh.desktop_dir_pin(ad.catalog_config_fd)
		if !online || store.device != c.catalog.root.device || store.inode != c.catalog.root.inode ||
		   !configured || cfg.device != c.catalog.config.device || cfg.inode != c.catalog.config.inode {return {}, 0, false}
		buf: [4096]u8
		path, present := runhome.root(home, req.run_id, buf[:])
		if !present || path != req.root {return {}, 0, false}
		fd := wh.open_root(path)
		if fd < 0 {return {}, 0, false}
		run_pin, pinned := wh.desktop_dir_pin(fd)
		closed := posix.close(posix.FD(fd)) == .OK
		if !pinned || !closed || ad.default_root != (app.Desktop_Pin{run_pin.device, run_pin.inode}) || c.catalog.digests.revision == {} || c.catalog.digests.instance == {} {return {}, 0, false}
		b.store, b.config, b.catalog_store, b.number = run_pin, cfg, store, req.run_id
		b.authority, b.revision = c.catalog.authority, u64(c.catalog.sequence)
		b.plan_revision, b.plan_instance = c.catalog.digests.revision, c.catalog.digests.instance
		copy(b.id[:], app.desktop_string(&c.catalog.id))
		return b, req.deadline_ms, true
	}
	if c.mode != .Instance_Run && c.mode != .Instance_Concurrent && c.mode != .Instance_Reload {return {}, 0, false}
	reload := c.mode == .Instance_Reload
	i := &c.instance
	structural := ad.args
	dir: [4096]u8
	expected := instance_root(home, dir[:])
	verb := "reload" if reload else "run"
	scope := "user" if i.scope == .User else "project"
	if len(structural) < 12 || structural[0] != "instance" || structural[1] != verb ||
	   structural[2] != "--store" || structural[3] != expected || expected == "" ||
	   structural[4] != "--profile" || structural[5] != app.desktop_string(&i.profile) ||
	   structural[6] != "--scope" || structural[7] != scope ||
	   structural[8] != "--identity" || structural[9] != app.desktop_string(&i.identity) ||
	   structural[10] != "--if-revision" {return {}, 0, false}
	revision, exact := rh.canonical_run_id(structural[11])
	if !exact || revision != i.revision {return {}, 0, false}
	if i.revision == 0 || i.root.inode == 0 || i.birth.revision == {} || i.birth.instance == {} ||
	   i.scope > .Project || c.active_count > len(c.active_sessions) ||
	   app.desktop_string(&i.profile) != string(stamp.profile[:stamp.profile_n]) ||
	   app.desktop_string(&i.identity) == "" {return {}, 0, false}
	// Reload freezes the active cohort and publishes a selection without
	// reserving a session. Only a run carries a proposed next session.
	if reload && c.next_session != 0 {return {}, 0, false}
	if !reload && !app.run_reference_valid(app.Instance_Run{binding = i^, session = c.next_session}) {
		return {}, 0, false
	}
	for n, j in c.active_sessions {
		if j >= int(c.active_count) {
			if n != 0 {return {}, 0, false}
		} else if n == 0 || n > u64(max(i64)) || (!reload && n >= c.next_session) ||
		          (j > 0 && c.active_sessions[j-1] >= n) {return {}, 0, false}
	}
	b.number, b.active_count, b.active = c.next_session, c.active_count, c.active_sessions
	b.store, b.scope = {i.root.device, i.root.inode}, u8(i.scope)
	b.selected, b.revision, b.selection = u8(i.selected), i.revision, i.selection_revision
	b.plan_revision, b.plan_instance = i.digests.revision, i.digests.instance
	b.birth_revision, b.birth_instance = i.birth.revision, i.birth.instance
	copy(b.id[:], app.desktop_string(&i.identity))
	if reload {
		if reviewed.replacement.revision == {} || reviewed.replacement.instance == {} {return {}, 0, false}
		b.replacement_revision, b.replacement_instance = reviewed.replacement.revision, reviewed.replacement.instance
		return b, 2000, true
	}
	return b, reviewed.deadline_ms, reviewed.deadline_ms > 0
}

wire_text :: proc(buf: []u8) -> string {
	n := 0
	for n < len(buf) && buf[n] != 0 {n += 1}
	return string(buf[:n])
}

instance_root :: proc(home: string, buf: []u8) -> string {
	if len(home) == 0 || len(home) + len("/.noko/nokoapp/instances") >= len(buf) {return ""}
	return fmt.bprintf(buf, "%s/.noko/nokoapp/instances", home)
}

@(private)
Arguments :: struct {
	args: []string,
	bytes: []u8,
}

@(private)
arguments_copy :: proc(src: []string, a: mem.Allocator) -> (Arguments, bool) {
	if _, valid := wh.desktop_arg_digest(src); !valid {return {}, false}
	total := 0
	for arg in src {total += len(arg) + 1}
	args, err := make([]string, len(src), a)
	if err != nil {return {}, false}
	bytes, byte_err := make([]u8, total, a)
	if byte_err != nil {delete(args, a); return {}, false}
	n := 0
	for arg, i in src {
		copy(bytes[n:], arg)
		args[i] = string(bytes[n:n+len(arg)])
		n += len(arg) + 1
	}
	return {args, bytes}, true
}

@(private)
arguments_free :: proc(args: ^Arguments, a: mem.Allocator) {
	if len(args.bytes) != 0 {mem.zero_explicit(raw_data(args.bytes), len(args.bytes))}
	delete(args.bytes, a)
	delete(args.args, a)
	args^ = {}
}

@(private)
home_env :: proc(home: string, a: mem.Allocator) -> (cstring, bool) {
	text, err := strings.concatenate({"HOME=", home}, a)
	if err != nil {return nil, false}
	defer delete(text, a)
	result, cloned := strings.clone_to_cstring(text, a)
	return result, cloned == nil
}
