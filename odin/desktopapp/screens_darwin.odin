#+build darwin
package desktopapp

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import app "../appmodel"
import shell "../appshell"
import flows "../appscreens/flows"
import instances "../appscreens/instances"
import dl "../desktoplaunch"
import ms "../modelswitch"
import pv "../providers"

// Set once before constructing the hub and shell. Native and offscreen hosts
// install the same adapters and supply their own Desk.
configure :: proc() {
	flows.catalog_desktop_bind({choose_file = choose_catalog_file, open_run = open_run, agents = catalog_agents})
}

bind :: proc(sh: ^shell.Shell) -> bool {
	return instances.bind_desktop(sh, {
		choose_definition = choose_definition, choose_grant = choose_grant, open_timeline = open_instance,
	})
}

@(private)
choose_catalog_file :: proc(v: ^shell.View, executable: bool, a: mem.Allocator) -> (string, bool) {
	return shell.view_choose_file(v, .Agent_Executable if executable else .Definition, a)
}

@(private)
choose_definition :: proc(_: rawptr, v: ^shell.View, a: mem.Allocator) -> (string, bool) {
	return choose_catalog_file(v, false, a)
}

@(private)
open_run :: proc(v: ^shell.View, run: app.Run_Reference) -> bool {
	return shell.view_open_run(v, shell.view_desktop_stamp(v), run)
}

@(private)
open_instance :: proc(_: rawptr, v: ^shell.View, run: app.Run_Reference) -> bool {
	return open_run(v, run)
}

@(private)
catalog_agents :: proc(home: string, stamp: app.Desktop_Stamp, a: mem.Allocator) -> ([]flows.Catalog_Agent, bool) {
	configured, read := dl.choices_read(home, stamp, a)
	if !read {return nil, false}
	defer dl.choices_release(&configured)
	count := len(configured.rows)
	for r in configured.rows {if r.driver == .Claude_Code {count += 1}}
	result, err := make([]flows.Catalog_Agent, count, a)
	if err != nil {return nil, false}
	n := 0
	for &r in configured.rows {
		spec, known := ms.profile_spec(r.profile)
		if !known {return nil, false}
		row := flows.Catalog_Agent{
			driver = pv.driver_id(r.driver), profile = spec.id,
			effort = "medium" if r.effort == .Medium else "unset",
		}
		row.model, err = strings.clone(pv.text_of(&r.model), a)
		if err != nil {return nil, false}
		row.identity, err = strings.clone(pv.text_of(&r.instance), a)
		if err != nil {return nil, false}
		row.vendor, err = strings.clone(pv.text_of(&r.vendor), a)
		if err != nil {return nil, false}
		row.binding = dl.choice_binding(&configured, &r, .Profile_Set)
		result[n] = row
		n += 1
		if r.driver == .Claude_Code {
			row.legacy_claude, row.profile = true, "legacy Claude"
			row.binding = dl.choice_binding(&configured, &r, .Legacy_Claude)
			result[n] = row
			n += 1
		}
	}
	return result, true
}

@(private)
choose_grant :: proc(_: rawptr, v: ^shell.View, stamp: app.Desktop_Stamp, a: mem.Allocator) -> ([]u8, bool) {
	rows := instances.view_models(v, stamp)
	if len(rows) == 0 {return nil, false}
	configured, copied := make([]dl.Choice, len(rows), a)
	if copied != nil {return nil, false}
	defer delete(configured, a)
	copy(configured, rows)
	builder, err := strings.builder_make(a)
	if err != nil {return nil, false}
	defer strings.builder_destroy(&builder)
	for &row, i in configured {
		line: [768]u8
		text := fmt.bprintf(line[:], "%d  %s / %s · %s\n", i+1, pv.text_of(&row.instance),
			pv.driver_id(row.driver), pv.text_of(&row.model))
		if _, write_err := strings.write_string(&builder, text); write_err != nil {return nil, false}
	}
	list := strings.to_string(builder)
	answer, accepted := shell.view_author_panel(v, {
		title = "Configured agents and models",
		message = "Replace the list with one to three numbers separated by commas. The first is the default. For the single-agent grant, enter legacy followed by one Claude choice.",
		accept = "Choose", text = list, editable = true, limit = len(list)+32,
	}, a)
	if !accepted {return nil, false}
	defer delete(answer, a)
	text := strings.trim_space(answer)
	mode := dl.Grant_Mode.Profile_Set
	if strings.has_prefix(text, "legacy ") {
		mode, text = .Legacy_Claude, text[len("legacy "):]
	}
	selected := dl.Grant_Selection{mode = mode}
	for token in strings.split_iterator(&text, ",") {
		i, valid := strconv.parse_int(strings.trim_space(token), 10)
		if !valid || i < 1 || i > len(configured) || selected.count >= len(selected.members) {return nil, false}
		row := configured[i-1]
		for member in selected.members[:selected.count] {if member.model.profile == row.profile {return nil, false}}
		if mode == .Legacy_Claude && (row.driver != .Claude_Code || selected.count != 0) {return nil, false}
		selected.members[selected.count].model = row
		selected.count += 1
	}
	if selected.count == 0 {return nil, false}
	selected.default = selected.members[0].model.profile
	workspace, picked := choose_folder(v, "Agent workspace", "Choose the shared workspace for this launch.", a)
	if !picked {return nil, false}
	selected.workspace = workspace
	for &member in selected.members[:selected.count] {
		path, chose := shell.view_choose_file(v, .Agent_Executable, a)
		if !chose {return nil, false}
		member.executable, picked = dl.path_make(path)
		delete(path, a)
		if !picked {return nil, false}
		member.private_home, picked = choose_folder(v, "Private agent home", "Choose the private home for this agent profile.", a)
		if !picked {return nil, false}
	}
	if shell.view_desktop_stamp(v) != stamp {return nil, false}
	review := dl.Grant_Review{selected = selected}
	args: [dl.GRANT_TOKENS]string
	n, formed := dl.grant_args(&review, &args)
	if !formed {return nil, false}
	size := 0
	for item in args[:n] {size += len(item)+1}
	payload, alloc_err := make([]u8, size, a)
	if alloc_err != nil {return nil, false}
	at := 0
	for item in args[:n] {
		at += copy(payload[at:], item)
		at += 1
	}
	return payload, true
}

@(private)
choose_folder :: proc(v: ^shell.View, title, message: string, a: mem.Allocator) -> (dl.Path, bool) {
	answer, ok := shell.view_author_panel(v, {title = title, message = message, accept = "Choose folder"}, a)
	delete(answer, a)
	if !ok {return {}, false}
	path, picked := shell.view_author_folder(v, a)
	if !picked {return {}, false}
	defer delete(path, a)
	return dl.path_make(path)
}
