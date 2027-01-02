#+build darwin
package main

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"

import appmodel "../../../odin/appmodel"
import screenprofiles "../../../odin/appscreens/profiles"
import settings "../../../odin/appscreens/settings"
import appshell "../../../odin/appshell"
import lc "../../../odin/localconfig"
import webhost "../../../odin/webhost"
import ww "../../../odin/webworkers"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

Fixture :: struct {
	catalog, scratch: lc.Catalog,
	busy, uncertain: bool,
	calls: int,
}

Rig :: struct {
	fx: ^Fixture,
	reader: ^settings.Reader,
	hub: ^appmodel.Hub,
	shell: ^appshell.Shell,
	action: appmodel.Action,
	outcome: appmodel.Outcome,
	code: string,
}

refuse :: proc(path, message: string) -> ! {
	fmt.eprintfln("replay %s: %s", path, message)
	os.exit(1)
}

expect :: proc(ok: bool, path: string, step: int, field: string) {
	if ok {return}
	fmt.eprintfln("mismatch step=%d field=%s trace=%s", step, field, path)
	os.exit(3)
}

number :: proc(v: json.Value) -> int {
	if direct, ok := v.(json.Integer); ok {return int(direct)}
	obj, object := v.(json.Object)
	if object {
		if text, ok := obj["#bigint"].(json.String); ok {
			if value, parsed := strconv.parse_int(text); parsed {return value}
		}
	}
	refuse("input", "expected integer")
}

text :: proc(v: json.Value) -> string {
	if value, ok := v.(json.String); ok {return value}
	refuse("input", "expected string")
}

boolean :: proc(v: json.Value) -> bool {
	if value, ok := v.(json.Boolean); ok {return value}
	refuse("input", "expected bool")
}

observe :: proc(user: rawptr, home: string, out: ^screenprofiles.Observed) {
	f := (^Fixture)(user)
	out^ = {}
	if f.busy {
		out.state = .Busy
		lc.catalog_initial(&out.catalog)
		return
	}
	out.state = .Absent if f.catalog.revision == 0 else .Ready
	out.catalog = f.catalog
}

create :: proc(user: rawptr, home: string, bootstrap: bool, input: lc.Catalog_Input, a: mem.Allocator) -> settings.Create_Result {
	f := (^Fixture)(user)
	f.calls += 1
	if bootstrap != (f.catalog.revision == 0) {return {code = .Failed}}
	generation := u64(f.catalog.revision + 1)
	if lc.decide_catalog(&f.catalog, input, generation, &f.scratch) != .None {return {code = .Stale}}
	f.catalog = f.scratch
	if f.uncertain {return {code = .Uncertain}}
	return {code = .Done, revision = f.catalog.revision, generation = generation}
}

store :: proc(f: ^Fixture) -> settings.Store {
	return {
		user = f, observe = observe, create = create,
		diagnose = proc(user: rawptr, home: string, seen: ^screenprofiles.Observed, scratch: ^lc.Catalog) -> (lc.Diagnosis, lc.Locator, settings.Diagnosis_Status) {
			return {has_settings = true, settings = lc.initial_settings()}, {}, .Observed
		},
		legacy = proc(user: rawptr, home: string) -> bool {return false},
		workers = proc(user: rawptr, home: string, session: ^webhost.Workers_Session) -> (ww.Snapshot, webhost.Workers_Fault) {
			return {}, .Not_Running
		},
	}
}

read :: proc(r: ^Rig) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !ok {return false}
	problem: appmodel.Problem
	status := settings.reader_read(r.reader, false, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	if 0 in appmodel.model_take(&r.shell.model) {
		view := appshell.View{shell = r.shell, section = 0, theme = &r.shell.theme}
		_ = settings.SCREEN.event(r.shell.states[0], &view, {kind = .Data})
		r.shell.dirty = true
	}
	return status != .Failed && status != .Damaged
}

capture :: proc(r: ^Rig) {
	pixels, err := appshell.shell_capture(r.shell, 1000, 740, 1)
	if err != .None {refuse("capture", "offscreen render failed")}
	paint.release(&pixels)
}

click :: proc(r: ^Rig, title: string) -> bool {
	for label in r.shell.frame.labels[:r.shell.frame.label_count] {
		if label.text != title {continue}
		for cmd in ui.window_commands(&r.shell.scene) {
			box := cmd.rect
			x, y := f32(label.baseline.x), f32(label.baseline.y)
			if cmd.kind != .Target || x < box.left || x >= box.left + box.width ||
			   y <= box.top || y > box.top + box.height {continue}
			center := f64(box.left + box.width/2)
			middle := f64(box.top + box.height/2)
			appshell.shell_pointer(r.shell, {kind = .Down, x = center, y = middle})
			appshell.shell_pointer(r.shell, {kind = .Up, x = center, y = middle})
			return true
		}
	}
	return false
}

apply :: proc(r: ^Rig, e: json.Object) -> bool {
	kind := text(e["kind"])
	mode := number(e["mode"])
	switch kind {
	case "init": return read(r)
	case "edit", "write", "review":
		capture(r)
		title := "New" if kind == "edit" else "Review" if kind == "review" else text(e["name"])
		if !click(r, title) {return false}
	case "shown": capture(r)
	case "back": appshell.shell_key(r.shell, {kind = .Down, key_code = window.KEY_ESCAPE})
	case "post":
		if mode == 1 {r.hub.room = 0}
		previous := r.hub.next_ticket
		appshell.shell_key(r.shell, {kind = .Down, key_code = window.KEY_RETURN})
		r.hub.room = appmodel.MAX_ACTIONS
		if r.hub.next_ticket != previous {r.code = ""}
	case "external":
		catalog := &r.fx.catalog
		name := lc.name_string(&catalog.active)
		if lc.decide_catalog(catalog, {.Switch, catalog.revision, name, name}, 0, &r.fx.scratch) != .None {return false}
		catalog^ = r.fx.scratch
	case "dispatch":
		action, ok := appmodel.hub_begin_action(r.hub)
		if !ok || action.verb != settings.VERB_CREATE {return false}
		r.action = action
		r.fx.busy, r.fx.uncertain = mode == 1, mode == 2
		code := settings.reader_act(r.reader, action)
		r.fx.busy, r.fx.uncertain = false, false
		appmodel.hub_finish_action(r.hub, action, code)
		#partial switch settings.Code(code) {
		case .Done: r.code = "Done"
		case .Busy: r.code = "Busy"
		case .Stale: r.code = "Stale"
		case .Uncertain: r.code = "Uncertain"
		case: r.code = "unexpected"
		}
	case "read":
		r.fx.busy = mode == 1
		ok := read(r)
		r.fx.busy = false
		return ok
	case "delivery":
		outcome, ok := appmodel.model_outcome(&r.shell.model)
		if !ok {return false}
		r.outcome = outcome
		view := appshell.View{shell = r.shell, section = 0, theme = &r.shell.theme}
		settings.SCREEN.event(r.shell.states[0], &view, {kind = .Outcome, outcome = outcome})
		r.shell.dirty = true
	case: return false
	}
	return true
}

members_match :: proc(want: json.Object, members: []lc.Catalog_Member) -> bool {
	entries, ok := want["members"].(json.Object)
	if !ok {return false}
	mapping, mapped := entries["#map"].(json.Array)
	if !mapped || len(mapping) != len(members) {return false}
	for item in mapping {
		pair, listed := item.(json.Array)
		if !listed || len(pair) != 2 {return false}
		found := false
		for &member in members {
			if lc.name_string(&member.name) == text(pair[0]) && member.generation == u64(number(pair[1])) {
				found = true
				break
			}
		}
		if !found {return false}
	}
	return true
}

compare :: proc(r: ^Rig, s: json.Object, path: string, step: int) {
	want, _ := s["catalog"].(json.Object)
	c := &r.fx.catalog
	expect(c.revision == i64(number(want["revision"])) && lc.name_string(&c.active) == text(want["active"]) &&
		members_match(want, c.members[:c.count]), path, step, "catalog")
	expect(r.fx.calls == number(s["calls"]), path, step, "calls")
	expect(r.hub.next_ticket == u64(number(s["posts"])), path, step, "posts")
	expect(r.code == text(s["code"]), path, step, "code")

	phase := text(s["phase"])
	expect(r.hub.queued == (1 if phase == "queued" else 0), path, step, "queued")
	if phase == "queued" || phase == "await" {
		action := r.action
		if phase == "queued" {action = r.hub.queue[r.hub.queue_first]}
		expect(action.ticket == u64(number(s["ticket"])) && action.section == 0 && action.verb == settings.VERB_CREATE &&
			action.key == u64(number(s["pin"])) * 4096 &&
			string(action.value[:action.value_n]) == text(s["sent"]), path, step, "action")
	}
	if phase == "await" && boolean(s["delivered"]) {
		expect(r.outcome.ticket == u64(number(s["ticket"])), path, step, "delivery")
	}
	data, ok := appmodel.model_data(&r.shell.model, settings.SCREEN.source.id, settings.Data)
	expect(ok && data.stamp == u64(number(s["stamp"])), path, step, "stamp")
	expect(data.creation.ticket == u64(number(s["marker"])) && data.creation.match == boolean(s["matched"]), path, step, "marker")
	expect(r.shell.model.health[0].acted == u64(number(s["acted"])), path, step, "acted")
	visible, _ := s["visible"].(json.Object)
	part := &data.profiles
	expect(part.catalog_revision == i64(number(visible["revision"])) &&
		lc.name_string(&part.names[part.active]) == text(visible["active"]), path, step, "visible")
	listed, _ := visible["members"].(json.Object)
	entries, _ := listed["#map"].(json.Array)
	expect(part.count == len(entries), path, step, "count")
	for item in entries {
		pair, _ := item.(json.Array)
		found := false
		for i in 0 ..< part.count {
			if lc.name_string(&part.names[i]) == text(pair[0]) && part.generations[i] == u64(number(pair[1])) {found = true}
		}
		expect(found, path, step, "member")
	}
	// Capture the settled/blocked screen only outside a draft or prompt. A
	// capture of a pending prompt would itself be a Shown input.
	if phase == "idle" || phase == "await" || phase == "queued" {
		capture(r)
		success := false
		new_button := false
		for label in r.shell.frame.labels[:r.shell.frame.label_count] {
			if label.text == "New" {new_button = true}
			if len(label.text) >= len("Created profile ") && label.text[:len("Created profile ")] == "Created profile " {success = true}
		}
		expect(new_button == (phase == "idle"), path, step, "pending")
		expect(success == boolean(s["success"]), path, step, "success")
	}
}

replay :: proc(path: string) -> int {
	bytes, err := os.read_entire_file(path, context.allocator)
	if err != nil {refuse(path, "could not read trace")}
	defer delete(bytes)
	trace, parsed := json.parse(bytes, .JSON, true)
	if parsed != .None {refuse(path, "could not parse trace")}
	defer json.destroy_value(trace)
	root, _ := trace.(json.Object)
	states, ok := root["states"].(json.Array)
	if !ok || len(states) == 0 {refuse(path, "empty trace")}

	f, f_err := new(Fixture)
	if f_err != nil {refuse(path, "no fixture memory")}
	defer free(f)
	lc.catalog_initial(&f.catalog)
	reader, opened := settings.reader_open(store(f), "", context.allocator)
	if !opened {refuse(path, "no reader")}
	defer settings.reader_close(reader)
	hub, made := appmodel.hub_create({}, []appmodel.Source{settings.SCREEN.source}, context.allocator)
	if !made {refuse(path, "no hub")}
	defer appmodel.hub_destroy(hub)
	sh, created := appshell.shell_create([]appshell.Screen{settings.SCREEN}, hub, {}, context.allocator)
	if !created {refuse(path, "no shell")}
	defer appshell.shell_destroy(sh)
	r := Rig{fx = f, reader = reader, hub = hub, shell = sh}
	for item, i in states {
		record, _ := item.(json.Object)
		e, _ := record["ev"].(json.Object)
		s, _ := record["s"].(json.Object)
		expect(apply(&r, e), path, i, "operation")
		compare(&r, s, path, i)
	}
	return len(states) - 1
}

main :: proc() {
	if len(os.args) < 2 {refuse("usage", "create-replay TRACE...")}
	steps := 0
	for path in os.args[1:] {steps += replay(path)}
	fmt.printfln("replayed %d traces, %d steps", len(os.args) - 1, steps)
}
