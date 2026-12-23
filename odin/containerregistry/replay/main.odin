package main

// ITF replay of odin/containerregistry/model.qnt. Changes go through the
// production store (locked reload, pure decision, atomic publish), every
// comparison rereads the file, and resolution runs the production precedence
// and availability check against recording doubles below CR_FIXTURE. Build
// with -define:CONTAINERREGISTRY_FAULTS=true.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import cli "../../containercli"
import reg ".."
import store "../store"

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"a", "b", "c", "filled", "kind", "dname", "dtarget", "status", "rt", "img", "custom", "probes"}
INP_FIELDS := [?]string{"op", "name", "target", "replace", "force", "named", "ovp", "ovr", "ovi", "available"}
NAMES := [?]string{"a", "b", "c"}
FILLERS :: 254

Action :: struct {
	op, name, ovp, ovr:             string,
	target, ovi:                    i64,
	replace, force, named, available: bool,
}

Expected :: struct {
	a, b, c, dtarget, img, probes: i64,
	filled, custom:                bool,
	kind, dname, status, rt:       string,
}

State :: struct {
	initialized:      bool,
	root:             [1024]u8,
	root_n:           int,
	fixture:          string,
	status:           string,
	rt:               string,
	img:              i64,
	custom:           bool,
	probes:           i64,
	launched:         bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.name = q.expect_string(q.field_value(inp, "name")) or_return
	act.ovp = q.expect_string(q.field_value(inp, "ovp")) or_return
	act.ovr = q.expect_string(q.field_value(inp, "ovr")) or_return
	act.target = q.expect_int(q.field_value(inp, "target"), i64) or_return
	act.ovi = q.expect_int(q.field_value(inp, "ovi"), i64) or_return
	act.replace = q.expect_bool(q.field_value(inp, "replace")) or_return
	act.force = q.expect_bool(q.field_value(inp, "force")) or_return
	act.named = q.expect_bool(q.field_value(inp, "named")) or_return
	act.available = q.expect_bool(q.field_value(inp, "available")) or_return
	switch act.op {
	case "start", "remove", "select_profile", "clear", "fill", "reopen", "resolve":
	case "register", "commit_failure", "select_target":
		if act.target < 1 || (act.target > 4 && act.target != 9) {return act, fault("target outside the model alphabet")}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	e.a = q.expect_int(q.field_value(s, "a"), i64) or_return
	e.b = q.expect_int(q.field_value(s, "b"), i64) or_return
	e.c = q.expect_int(q.field_value(s, "c"), i64) or_return
	e.dtarget = q.expect_int(q.field_value(s, "dtarget"), i64) or_return
	e.img = q.expect_int(q.field_value(s, "img"), i64) or_return
	e.probes = q.expect_int(q.field_value(s, "probes"), i64) or_return
	e.filled = q.expect_bool(q.field_value(s, "filled")) or_return
	e.custom = q.expect_bool(q.field_value(s, "custom")) or_return
	e.kind = q.expect_string(q.field_value(s, "kind")) or_return
	e.dname = q.expect_string(q.field_value(s, "dname")) or_return
	e.status = q.expect_string(q.field_value(s, "status")) or_return
	e.rt = q.expect_string(q.field_value(s, "rt")) or_return
	return
}

root_of :: proc(s: ^State) -> string {
	return string(s.root[:s.root_n])
}

in_fixture :: proc(s: ^State, rest: string) -> string {
	return strings.concatenate({s.fixture, rest}, context.temp_allocator)
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	s^ = State{status = "ok"}
	fixture := posix.getenv("CR_FIXTURE")
	if fixture == nil {return false}
	s.fixture = string(fixture)
	template: [1024]u8
	n := copy(template[:], s.fixture)
	n += copy(template[n:], "/state-XXXXXX")
	if n >= len(template) - 8 || posix.mkdtemp(raw_data(template[:])) == nil {return false}
	s.root_n = copy(s.root[:], template[:n])
	s.root_n += copy(s.root[s.root_n:], "/.noko")
	s.initialized = true
	return true
}

image_of :: proc(id: i64) -> string {
	switch id {
	case 1: return "img-one:1"
	case 2: return "img-two:2"
	case 3: return "img-three:3"
	case 4: return "img-four:4"
	case 5: return "img-over:5"
	}
	return "-bad"
}

image_id :: proc(image: string) -> i64 {
	for id in i64(1) ..= 5 {
		if image_of(id) == image {return id}
	}
	return -1
}

target_of :: proc(s: ^State, id: i64) -> reg.Target {
	t := reg.Target{runtime = .Podman, image = image_of(id)}
	if id == 2 {t.runtime = .Docker}
	if id == 3 {t.runtime = .Apple_Container}
	if id == 4 {t.runner_path = in_fixture(s, "/custom/podman")}
	return t
}

// The model id of a stored target, or -1 when any field differs.
target_id :: proc(s: ^State, t: reg.Target) -> i64 {
	id := image_id(t.image)
	if id < 1 || id > 4 || t != target_of(s, id) {return -1}
	return id
}

status_name :: proc(status: reg.Status) -> string {
	switch status {
	case .Ok: return "ok"
	case .Invalid_Name: return "invalid_name"
	case .Invalid_Image: return "invalid_image"
	case .Invalid_Path: return "invalid_path"
	case .Invalid_Cgroup: return "invalid_cgroup"
	case .Exists: return "exists"
	case .Capacity: return "capacity"
	case .Unavailable: return "unavailable"
	case .Selected: return "selected"
	case .Out_Of_Memory: return "out_of_memory"
	}
	return "unknown"
}

resolution_name :: proc(r: reg.Resolution) -> string {
	switch r {
	case .Ok: return "ok"
	case .No_Default: return "no_default"
	case .Profile_Unavailable: return "profile_unavailable"
	case .Invalid_Profile: return "invalid_profile"
	case .Invalid_Runtime: return "invalid_runtime"
	case .Invalid_Image: return "invalid_image"
	case .Runtime_Mismatch: return "runtime_mismatch"
	case .Missing_Runtime: return "missing_runtime"
	case .Missing_Image: return "missing_image"
	case .Apple_Not_Admitted: return "apple_not_admitted"
	}
	return "unknown"
}

change :: proc(s: ^State, c: reg.Change) -> bool {
	status, err := store.commit(root_of(s), c)
	if err != .None {return false}
	s.status = status_name(status)
	return true
}

probe_lines :: proc(s: ^State) -> (count: i64, last_is: string) {
	data, err := os.read_entire_file_from_path(in_fixture(s, "/probe.log"), context.temp_allocator)
	if err != nil {return 0, ""}
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		count += 1
		last_is = line
	}
	return
}

arm_rename_fault :: proc() -> bool {
	when store.FAULTS {
		store.inject_fault(.Rename)
		return true
	} else {
		return false
	}
}

resolve_step :: proc(s: ^State, act: Action) -> bool {
	flag := strings.clone_to_cstring(in_fixture(s, "/available"), context.temp_allocator)
	_ = posix.unlink(flag)
	if act.available {
		fd := posix.open(flag, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
		if fd < 0 {return false}
		posix.close(fd)
	}
	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot)
	defer reg.snapshot_destroy(&snapshot)
	if store.load(root_of(s), &snapshot) != .None {return false}
	overrides := reg.Overrides {
		profile = act.ovp,
		has_profile = act.ovp != "",
		runtime = act.ovr,
		has_runtime = act.ovr != "",
	}
	if act.ovi != 0 {overrides.image, overrides.has_image = image_of(act.ovi), true}
	selected, decision := reg.resolve(&snapshot, act.name, act.named, overrides)
	if decision != .Ok {
		s.status = resolution_name(decision)
		return true
	}
	before, _ := probe_lines(s)
	resolved, message := cli.check_availability(selected)
	after, launched := probe_lines(s)
	s.probes = after - before
	if message != "" {
		s.status = "image_unavailable" if message == cli.UNAVAILABLE_IMAGE else message
		return true
	}
	s.status = "ok"
	s.rt = reg.runtime_name(resolved.runtime)
	s.img = image_id(resolved.image)
	s.custom = resolved.runner_path == in_fixture(s, "/custom/podman")
	s.launched = launched == resolved.runner_path
	return true
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	s.rt, s.img, s.custom, s.probes, s.launched = "", 0, false, 0, false
	switch act.op {
	case "register":
		return change(s, reg.Register{act.name, target_of(s, act.target), act.replace})
	case "commit_failure":
		if !arm_rename_fault() {return false}
		_, err := store.commit(root_of(s), reg.Register{act.name, target_of(s, act.target), true})
		if err != .IO {return false}
		s.status = "commit_failed"
	case "remove":
		return change(s, reg.Remove{act.name, act.force})
	case "select_profile":
		return change(s, reg.Select_Profile{act.name})
	case "select_target":
		return change(s, reg.Select_Target{target_of(s, act.target)})
	case "clear":
		return change(s, reg.Clear_Default{})
	case "fill":
		for i in 0 ..< FILLERS {
			buf: [8]u8
			name := fmt.bprintf(buf[:], "f%03d", i)
			if !change(s, reg.Register{name, target_of(s, 1), false}) || s.status != "ok" {return false}
		}
	case "reopen":
		s.status = "ok"
	case "resolve":
		return resolve_step(s, act)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot)
	defer reg.snapshot_destroy(&snapshot)
	if !q.check_field(diffs, "load", store.Error.None, store.load(root_of(s), &snapshot)) {return false}
	slots: [3]i64
	fillers := 0
	sorted := true
	for profile, i in snapshot.profiles {
		if i > 0 && !(snapshot.profiles[i - 1].name < profile.name) {sorted = false}
		known := false
		for name, at in NAMES {
			if profile.name == name {
				slots[at] = target_id(s, profile.target)
				known = true
			}
		}
		if !known {fillers += 1}
	}
	kind, dname := "none", ""
	dtarget := i64(0)
	switch snapshot.selected.kind {
	case .None:
	case .Named: kind, dname = "named", snapshot.selected.name
	case .Concrete: kind, dtarget = "concrete", target_id(s, snapshot.selected.target)
	}
	ok := q.check_field(diffs, "a", e.a, slots[0])
	ok = q.check_field(diffs, "b", e.b, slots[1]) && ok
	ok = q.check_field(diffs, "c", e.c, slots[2]) && ok
	ok = q.check_field(diffs, "filled", e.filled, fillers == FILLERS) && ok
	ok = q.check_field(diffs, "fillers", FILLERS if e.filled else 0, fillers) && ok
	ok = q.check_field(diffs, "sorted", true, sorted) && ok
	ok = q.check_field(diffs, "kind", e.kind, kind) && ok
	ok = q.check_field(diffs, "dname", e.dname, dname) && ok
	ok = q.check_field(diffs, "dtarget", e.dtarget, dtarget) && ok
	ok = q.check_field(diffs, "status", e.status, s.status) && ok
	ok = q.check_field(diffs, "rt", e.rt, s.rt) && ok
	ok = q.check_field(diffs, "img", e.img, s.img) && ok
	ok = q.check_field(diffs, "custom", e.custom, s.custom) && ok
	ok = q.check_field(diffs, "probes", e.probes, s.probes) && ok
	ok = q.check_field(diffs, "launched", s.rt != "", s.launched) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "containerregistry",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
