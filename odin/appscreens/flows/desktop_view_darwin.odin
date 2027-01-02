#+build darwin
package flows_screen

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"

import access "../../agentaccess"
import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import rh "../../runhost"
import jobs "../../desktopjobs"
import reg "../../workflowregister"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
KIND_DESKTOP :: u8(17)

@(private)
Desktop_Control :: enum u8 {
	Open,
	Back,
	Inputs,
	Add_Parameter,
	Set_Empty,
	Add_Dependency,
	Remove_Parameter,
	Remove_Dependency,
	Load_Inputs,
	Preview_File,
	Preview_Revision,
	Preview_Activation,
	Preview_Run,
	Agents,
	Add_Agent,
	Clear_Agents,
	Publish,
	Activate,
	Authorize,
	Discard,
	Recheck,
	Timeline,
	Help,
}

@(private)
Chosen_Agent :: struct {
	binding: [32]u8,
	identity, driver, vendor, profile, model, effort: string,
	executable, home: string,
	legacy: bool,
}

@(private)
Catalog_Controls :: struct {
	open, edit, modal: bool,
	stamp: appmodel.Desktop_Stamp,
	generation, ticket: u64,
	input_ack: u64,
	key: appmodel.Desktop_Key,
	selected: u64,
	selected_revision: i64,
	inputs: Input_Editor,
	input_dirty: bool,
	agents: [3]Chosen_Agent,
	agent_count: int,
	workdir: string,
	origin: string,
	allocator: mem.Allocator,
	local_message: string,
}

@(private)
clear_agents :: proc(c: ^Catalog_Controls) {
	for &m in c.agents[:c.agent_count] {
		for s in ([8]string{m.identity, m.driver, m.vendor, m.profile, m.model, m.effort, m.executable, m.home}) {delete(s, c.allocator)}
		m = {}
	}
	delete(c.workdir, c.allocator)
	c.workdir, c.agent_count = "", 0
}

@(private)
clear_catalog_editor :: proc(c: ^Catalog_Controls) {
	inputs_clear(&c.inputs, c.allocator)
	clear_agents(c)
	delete(c.origin, c.allocator)
	c.origin = ""
}

@(private)
catalog_view_stamp :: proc(v: ^appshell.View) -> appmodel.Desktop_Stamp {
	return appmodel.desktop_observe(v.shell.model.hub.env.desktop)
}

@(private)
catalog_runtime_available :: proc(v: ^appshell.View) -> bool {
	return appservice.desktop_stamp_valid(catalog_view_stamp(v))
}

@(private)
desktop_sync_view :: proc(s: ^Screen_State, v: ^appshell.View) {
	c := &s.catalog
	stamp := catalog_view_stamp(v)
	if c.stamp != stamp {
		clear_catalog_editor(c)
		c.key, c.stamp, c.ticket, c.input_dirty = {}, stamp, 0, false
		c.local_message = ""
		c.generation, c.input_ack = 0, 0
	}
	data, present := data_of(v)
	if present && c.key == data.desktop.key && c.key.verb == u8(Desktop_Verb.Load_Inputs) &&
	   data.desktop.inputs_saved && c.input_ack != c.key.section_generation {
		// A saved draft can be reopened while the same snapshot is still shown.
		c.input_ack = c.key.section_generation
		c.edit, c.input_dirty = false, false
	}
	if present && c.key == data.desktop.key && data.desktop.selected != 0 &&
	   (data.desktop.selected != c.selected || data.desktop.sequence != c.selected_revision) {
		if index := clicked_index(s, v, data, .Workflows, data.desktop.selected); index >= 0 {
			key := data.desktop.selected
			sequence := data.workflows[index].sequence
			if sequence == data.desktop.sequence {
				c.selected, c.selected_revision = key, sequence
				_ = select_workflow(s, v, key, index)
			}
		}
	}
	row: Workflow
	if present {row, _ = desktop_selected(s, data)}
	if c.selected != row.key || c.selected_revision != row.sequence {
		if present {invalidate_catalog_offer(v, &data.desktop)}
		clear_catalog_editor(c)
		c.selected, c.selected_revision, c.key, c.input_dirty = row.key, row.sequence, {}, false
		c.local_message = ""
	}
}

@(private)
desktop_selected :: proc(s: ^Screen_State, data: ^Data) -> (Workflow, bool) {
	index, ok := selected_index(s, data, .Workflows)
	if !ok {return {}, false}
	row := data.workflows[index]
	return row, row.key != 0 && row.sequence > 0
}

@(private)
desktop_control :: proc(v: ^appshell.View, f: ^appshell.Frame, a: Areas, slot: int, title: string, op: Desktop_Control, enabled: bool) {
	width := min(max(a.detail.width - 36, 0) / 2, 220)
	if width <= 0 {return}
	x := a.detail.left + 16 + f32(slot % 2)*(width+4)
	y := a.detail.top + 52 + f32(slot / 2)*36
	rect := ui.Rect{x, y, width, 30}
	if y+30 > v.area.top+v.area.height {return}
	if enabled {
		button(f, rect, {KIND_DESKTOP, u64(op)}, title, v.theme.subtle, v.theme.ink)
	} else {
		appshell.frame_label(f, title, .Small, x+8, y+20, width-16, v.theme.ink_secondary)
	}
}

@(private)
desktop_controls_build :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, a: Areas) {
	c := &s.catalog
	d := &data.desktop
	row, selected := desktop_selected(s, data)
	current := c.key == d.key && c.stamp == catalog_view_stamp(v) && c.key.stamp == c.stamp
	free := c.ticket == 0 && !c.modal
	available := free && !d.unresolved
	launch_ready := appmodel.desktop_launch_ready(v.shell.model.hub.env.desktop)
	heading := "Choose a workflow or preview a file."
	if selected {
		buf: [180]u8
		heading = fmt.bprintf(buf[:], "%s  ·  revision %d", row.id, row.sequence)
		appshell.frame_label(f, heading, .Body, a.detail.left+16, a.detail.top+25, a.detail.width-32, v.theme.ink)
	} else {
		appshell.frame_label(f, heading, .Body, a.detail.left+16, a.detail.top+25, a.detail.width-32, v.theme.ink)
	}
	desktop_control(v, f, a, 0, "Back to graph", .Back, free)
	if d.unresolved {
		desktop_control(v, f, a, 1, "Check catalog receipt", .Recheck, free)
	} else if c.edit {
		desktop_control(v, f, a, 1, "Review and load inputs", .Load_Inputs, available)
		desktop_control(v, f, a, 2, "Add parameter", .Add_Parameter, available)
		desktop_control(v, f, a, 3, "Set empty", .Set_Empty, available)
		desktop_control(v, f, a, 4, "Add allowed dependency", .Add_Dependency, available)
		desktop_control(v, f, a, 5, "Remove parameter", .Remove_Parameter, available && c.inputs.set.n_pairs > 0)
		desktop_control(v, f, a, 6, "Remove dependency", .Remove_Dependency, available && c.inputs.set.n_dependencies > 0)
	} else if current && d.kind != .None {
		#partial switch d.kind {
		case .Registration:
			desktop_control(v, f, a, 1, "Replace" if d.replace else "Import", .Publish, available)
		case .Activation:
			desktop_control(v, f, a, 1, "Activate revision", .Activate, available)
		case .Run:
			desktop_control(v, f, a, 1, "Authorize launch once", .Authorize, available && !c.input_dirty && launch_ready)
		}
		desktop_control(v, f, a, 2, "Discard preview", .Discard, available)
	} else {
		desktop_control(v, f, a, 1, "Edit inputs", .Inputs, available)
		desktop_control(v, f, a, 2, "Preview file", .Preview_File, available && catalog_adapters.choose_file != nil && !c.input_dirty)
		desktop_control(v, f, a, 3, "Preview catalog revision", .Preview_Revision, available && selected && !c.input_dirty)
		desktop_control(v, f, a, 4, "Activate", .Preview_Activation, available && selected)
		desktop_control(v, f, a, 5, "Run", .Preview_Run, available && selected && !c.input_dirty && launch_ready)
		desktop_control(v, f, a, 6, "Configured agents", .Agents, available && selected && catalog_adapters.agents != nil)
		desktop_control(v, f, a, 7, "Add default agent" if c.agent_count == 0 else "Add agent profile",
			.Add_Agent, available && current && len(d.agents) > 0 && c.agent_count < 3 &&
			(c.agent_count == 0 || !c.agents[0].legacy))
		desktop_control(v, f, a, 8, "Clear agents", .Clear_Agents, available && c.agent_count > 0)
		desktop_control(v, f, a, 9, "Open Timeline", .Timeline, available && d.run_stamp == c.stamp &&
			appmodel.run_reference_valid(d.timeline) && catalog_adapters.open_run != nil)
		desktop_control(v, f, a, 10, "Workflows help", .Help, free)
	}
	y := a.detail.top+252
	message := c.local_message
	if message == "" && (current || d.unresolved) {message = d.message}
	if message != "" {pane_line(f, a.detail.left+16, a.detail.width-32, &y, message, .Small, v.theme.ink_secondary)}
	if c.input_dirty {
		pane_line(f, a.detail.left+16, a.detail.width-32, &y, "Review and load your edited inputs before continuing.", .Small, v.theme.ink)
	}
	if current && d.kind == .Run {
		buf: [200]u8
		text := fmt.bprintf(buf[:], "Local run · %d steps · at most %d issues · deadline %d ms", d.steps, d.max_issues, d.deadline_ms)
		pane_line(f, a.detail.left+16, a.detail.width-32, &y, text, .Small, v.theme.ink)
		for i in 0..<d.access_n {
			row := &d.access[i]
			if y+24 > v.area.top+v.area.height {break}
			line: [220]u8
			access_text := fmt.bprintf(line[:], "%s · %s (%s)", appmodel.desktop_string(&row.id), access.name(row.level), access.source_name(row.source))
			ink := v.theme.coral if row.level == .Danger_Full_Access else v.theme.ink
			pane_line(f, a.detail.left+16, a.detail.width-32, &y, access_text, .Small, ink)
		}
	}
	if d.run_stamp == c.stamp && d.launch != .None && y+24 <= v.area.top+v.area.height {
		buf: [100]u8
		text := fmt.bprintf(buf[:], "Run state · %v", d.launch)
		pane_line(f, a.detail.left+16, a.detail.width-32, &y, text, .Small, v.theme.ink)
	}
}

@(private)
catalog_post :: proc(s: ^Screen_State, v: ^appshell.View, row: Workflow, verb: Desktop_Verb, bytes: []u8 = nil, preserve := false) -> bool {
	c := &s.catalog
	stamp := catalog_view_stamp(v)
	if !appservice.desktop_stamp_valid(stamp) || stamp != c.stamp || c.ticket != 0 || c.generation == max(u64) {return false}
	generation := c.generation if preserve else c.generation+1
	key := appmodel.Desktop_Key{stamp, generation, u8(verb), row.key, u64(row.sequence)}
	ticket, ok := appmodel.hub_post_desktop(v.shell.model.hub, v.section, key, input = bytes)
	if !ok {
		c.local_message = "The action queue is busy. Try again."
		return true
	}
	c.generation, c.ticket, c.key, c.local_message = generation, ticket, key, ""
	return true
}

@(private)
panel_text :: proc(v: ^appshell.View, title, message, accept, initial: string, limit: int, a: mem.Allocator) -> (string, bool) {
	return appshell.view_author_panel(v, {title, message, accept, initial, limit, true}, a)
}

@(private)
catalog_input_review :: proc(c: ^Catalog_Controls, dst: ^strings.Builder) -> bool {
	for p in c.inputs.set.pairs[:c.inputs.set.n_pairs] {
		if _, e := strings.write_string(dst, p.name); e != nil {return false}
		if _, e := strings.write_string(dst, " = "); e != nil {return false}
		// Quote each exact value, with an explicit representation of empty.
		buf: [6*CATALOG_VALUE_MAX+16]u8
		line := fmt.bprintf(buf[:], "%q\n", p.value)
		if len(line) == 0 {return false}
		if _, e := strings.write_string(dst, line); e != nil {return false}
	}
	for id in c.inputs.set.dependencies[:c.inputs.set.n_dependencies] {
		line: [160]u8
		text := fmt.bprintf(line[:], "Allow dependency %s\n", id)
		if _, e := strings.write_string(dst, text); e != nil {return false}
	}
	return true
}

@(private)
catalog_review_text :: proc(c: ^Catalog_Controls, d: ^Catalog_Desktop_View, out: ^strings.Builder) -> bool {
	if d != nil {
		id := appmodel.desktop_string(&d.target)
		chunk: [2048]u8
		variant := "Run selected catalog revision" if d.kind == .Run else "Change local catalog"
		revision, instance: [64]u8
		head := fmt.bprintf(chunk[:], "%s\nWorkflow %s\nRevision %d\nDefinition %s\nResolved plan %s\n",
			variant, id, d.sequence, reg.hex_text(revision[:], d.pair.revision[:]), reg.hex_text(instance[:], d.pair.instance[:]))
		if _, e := strings.write_string(out, head); e != nil {return false}
		if c.origin != "" && d.kind == .Registration {
			if _, e := strings.write_string(out, fmt.bprintf(chunk[:], "Origin %s\nPrevious revision %d\n", c.origin, d.previous)); e != nil {return false}
		}
		if _, e := strings.write_string(out, fmt.bprintf(chunk[:], "%d steps · %d parameters · maximum %d issues\n", d.steps, d.parameters, d.max_issues)); e != nil {return false}
		if d.kind == .Registration {
			line := fmt.bprintf(chunk[:], "%d agent steps · %d command steps · %d plugin steps · %d native steps\n",
				d.agents_needed, d.command_count, d.plugin_count, d.native_count)
			if _, e := strings.write_string(out, line); e != nil {return false}
			if d.inbound {
				if _, e := strings.write_string(out, "Inbound chat reply worker · requires a live event and reply grant\n"); e != nil {return false}
			}
			if d.bundle {
				if _, e := strings.write_string(out, "Complete bundle copy · includes stored assets\n"); e != nil {return false}
			}
			for i in 0..<d.declaration_count {
				param := &d.declarations[i]
				text := fmt.bprintf(chunk[:], "Parameter %s · %s\n", string(param.text[:param.n]), "required" if param.required else "default supplied by workflow")
				if _, e := strings.write_string(out, text); e != nil {return false}
			}
		}
		if d.kind == .Run {
			if _, e := strings.write_string(out, fmt.bprintf(chunk[:], "Width %d · deadline %d ms\n", d.max_width, d.deadline_ms)); e != nil {return false}
			for i in 0..<d.access_n {
				row := &d.access[i]
				line := fmt.bprintf(chunk[:], "%s · %s (%s)\n", appmodel.desktop_string(&row.id), access.name(row.level), access.source_name(row.source))
				if _, e := strings.write_string(out, line); e != nil {return false}
			}
			for &m, i in c.agents[:c.agent_count] {
				line := fmt.bprintf(chunk[:], "%s%s / %s / %s\nModel %s · effort %s\n",
					"Default " if i == 0 else "", m.identity, m.driver, m.vendor, m.model, m.effort)
				if _, e := strings.write_string(out, line); e != nil {return false}
				digest: [64]u8
				if _, e := strings.write_string(out, fmt.bprintf(chunk[:], "Executable %s\nSHA-256 %s\n", m.executable, reg.hex_text(digest[:], d.executables[i][:]))); e != nil {return false}
				if _, e := strings.write_string(out, fmt.bprintf(chunk[:], "Private home %s\n", m.home)); e != nil {return false}
			}
			if c.agent_count != 0 {
				if _, e := strings.write_string(out, fmt.bprintf(chunk[:], "Workspace %s\n", c.workdir)); e != nil {return false}
			}
		}
	}
	return catalog_input_review(c, out)
}

@(private)
catalog_review_panel :: proc(c: ^Catalog_Controls, v: ^appshell.View, d: ^Catalog_Desktop_View, title, accept: string, a: mem.Allocator) -> bool {
	builder, err := strings.builder_make(a)
	if err != nil {return false}
	defer {
		text := strings.to_string(builder)
		if len(text) > 0 {mem.zero_explicit(raw_data(text), len(text))}
		strings.builder_destroy(&builder)
	}
	if !catalog_review_text(c, d, &builder) {return false}
	text := strings.to_string(builder)
	message := "Parameter values are public process arguments. Use nonsecret values only."
	if d != nil && d.kind == .Run {
		for row in d.access[:d.access_n] {
			if row.level != .Danger_Full_Access {continue}
			message = "At least one agent can act with the permissions of your account. Use nonsecret parameter values."
			break
		}
	}
	answer, accepted := appshell.view_author_panel(v, {
		title = title, message = message, accept = accept, text = text, limit = max(1, len(text)),
	}, a)
	delete(answer, a)
	return accepted
}

@(private)
catalog_grant_payload :: proc(c: ^Catalog_Controls, a: mem.Allocator) -> ([]u8, bool) {
	if c.agent_count == 0 {return nil, true}
	args: [CATALOG_GRANT_MAX]string
	n := 0
	if c.agents[0].legacy {
		m := &c.agents[0]
		n = copy(args[:], []string{"--authorize-launch", "--claude", m.executable, "--workdir", c.workdir,
			"--home", m.home, "--model", m.model})
	} else {
		n = copy(args[:], []string{"--authorize-launch", "--workdir", c.workdir, "--default-profile", c.agents[0].profile})
		for &m in c.agents[:c.agent_count] {
			n += copy(args[n:], []string{"--profile", m.profile, m.executable, m.home, "--grant-model", m.model})
		}
	}
	if n > CATALOG_GRANT_MAX {return nil, false}
	size := 1+32*c.agent_count
	for arg in args[:n] {
		if len(arg) == 0 || len(arg) > 1024 || strings.index_byte(arg, 0) >= 0 {return nil, false}
		size += len(arg)+1
	}
	buf, err := make([]u8, size, a)
	if err != nil {return nil, false}
	buf[0] = u8(c.agent_count)
	at := 1
	for &m in c.agents[:c.agent_count] {at += copy(buf[at:], m.binding[:])}
	for arg in args[:n] {
		at += copy(buf[at:], arg)
		buf[at] = 0
		at += 1
	}
	return buf, true
}

@(private)
catalog_agent_pick :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Catalog_Desktop_View, a: mem.Allocator) -> bool {
	c := &s.catalog
	if c.agent_count >= len(c.agents) || len(data.agents) == 0 || catalog_adapters.choose_file == nil {return false}
	builder, err := strings.builder_make(a)
	if err != nil {return false}
	defer strings.builder_destroy(&builder)
	for row, i in data.agents {
		buf: [768]u8
		if _, e := strings.write_string(&builder, fmt.bprintf(buf[:], "%d  %s / %s · %s · %s\n", i+1, row.identity, row.driver, row.model, row.profile)); e != nil {return false}
	}
	choice, accepted := panel_text(v, "Configured agent and model", "Enter the number of the exact configured choice.", "Choose",
		strings.to_string(builder), len(strings.to_string(builder))+12, a)
	defer wipe_text(choice, a)
	if !accepted {return false}
	i, ok := strconv.parse_int(strings.trim_space(choice), 10)
	if !ok || i <= 0 || i > len(data.agents) {return false}
	row := data.agents[i-1]
	for &m in c.agents[:c.agent_count] {if m.legacy || row.legacy_claude || row.profile == m.profile {return false}}
	executable, exe_ok := catalog_adapters.choose_file(v, true, a)
	defer wipe_text(executable, a)
	if !exe_ok || executable == "" || len(executable) > 1024 {return false}
	first := c.agent_count == 0
	workdir := c.workdir
	if first {
		_, proceed := appshell.view_author_panel(v, {
			title = "Agent workspace", message = "Choose the shared workspace for this launch.", accept = "Choose workspace",
		}, a)
		if !proceed {return false}
		workdir, ok = appshell.view_author_folder(v, a)
		if !ok || workdir == "" || len(workdir) > 1024 {
			wipe_text(workdir, a)
			return false
		}
	}
	defer if first {wipe_text(workdir, a)}
	_, proceed := appshell.view_author_panel(v, {
		title = "Private agent home", message = "Choose the private home for this agent profile.", accept = "Choose private home",
	}, a)
	if !proceed {return false}
	home, home_ok := appshell.view_author_folder(v, a)
	defer wipe_text(home, a)
	if !home_ok || home == "" || len(home) > 1024 || catalog_view_stamp(v) != c.stamp {return false}
	member := Chosen_Agent{binding = row.binding, legacy = row.legacy_claude}
	from := [?]string{row.identity,row.driver,row.vendor,row.profile,row.model,row.effort,executable,home}
	to := [?]^string{&member.identity,&member.driver,&member.vendor,&member.profile,&member.model,&member.effort,&member.executable,&member.home}
	for text, index in from {
		copied, ce := strings.clone(text, c.allocator)
		if ce != nil {
			for p in to[:index] {delete(p^, c.allocator)}
			return false
		}
		to[index]^ = copied
	}
	if first {
		owned, we := strings.clone(workdir, c.allocator)
		if we != nil {
			for p in to {delete(p^, c.allocator)}
			return false
		}
		c.workdir = owned
	}
	c.agents[c.agent_count] = member
	c.agent_count += 1
	return true
}

@(private)
catalog_edit_input :: proc(c: ^Catalog_Controls, v: ^appshell.View, op: Desktop_Control, a: mem.Allocator) -> bool {
	#partial switch op {
	case .Add_Parameter, .Set_Empty:
		name, ok := panel_text(v, "Parameter name", "", "Use name", "", CATALOG_ID_MAX, a)
		defer wipe_text(name, a)
		if !ok {return false}
		value := ""
		if op == .Add_Parameter {
			value, ok = panel_text(v, "Public parameter value", "Use Set empty to supply a zero-length value.", "Add parameter", "", CATALOG_VALUE_MAX, a)
		}
		defer wipe_text(value, a)
		if !ok || !input_pair(&c.inputs, name, value, c.allocator) {return false}
	case .Add_Dependency:
		id, ok := panel_text(v, "Allow dependency", "Approve this dependency ID for this invocation.", "Allow dependency", "", CATALOG_ID_MAX, a)
		defer wipe_text(id, a)
		if !ok || !input_dependency(&c.inputs, id, c.allocator) {return false}
	case .Remove_Parameter, .Remove_Dependency:
		name, ok := panel_text(v, "Remove input", "Enter the exact parameter or dependency name.", "Remove", "", CATALOG_ID_MAX, a)
		defer wipe_text(name, a)
		if !ok {return false}
		i := -1
		if op == .Remove_Dependency {
			for id, index in c.inputs.set.dependencies[:c.inputs.set.n_dependencies] {if id == name {i = index; break}}
		} else {
			for pair, index in c.inputs.set.pairs[:c.inputs.set.n_pairs] {if pair.name == name {i = index; break}}
		}
		if !input_remove(&c.inputs, i, op == .Remove_Dependency, c.allocator) {return false}
	case:
		return false
	}
	c.input_dirty = true
	// An edit accepted after the outcome can precede its snapshot. Keep that
	// earlier load from settling this newer draft.
	if c.key.verb == u8(Desktop_Verb.Load_Inputs) {c.input_ack = c.key.section_generation}
	return true
}

@(private)
catalog_source_payload :: proc(c: ^Catalog_Controls, v: ^appshell.View, row: Workflow, op: Desktop_Control, a: mem.Allocator) -> ([]u8, bool) {
	source, target, origin: string
	defer wipe_text(source, a)
	ok: bool
	#partial switch op {
	case .Preview_File:
		if catalog_adapters.choose_file == nil {return nil, false}
		source, ok = catalog_adapters.choose_file(v, false, a)
		if !ok || source == "" || len(source) > 1024 {return nil, false}
		target, ok = panel_text(v, "Workflow ID", "Choose a new ID, or enter the selected workflow ID to preview a replacement.", "Preview file", row.id, CATALOG_ID_MAX, a)
		origin, _ = strings.clone(source, a)
	case .Preview_Revision:
		if row.key == 0 {return nil, false}
		buf: [32]u8
		source, ok = panel_text(v, "Catalog revision", "Choose an exact sequence of the selected workflow.", "Use revision",
			fmt.bprintf(buf[:], "%d", row.sequence), 20, a)
		if !ok {return nil, false}
		target, ok = panel_text(v, "New copy ID", "The copy needs a new workflow ID.", "Preview copy", "", CATALOG_ID_MAX, a)
		origin = fmt.aprintf("%s / %s", row.id, source, allocator = a)
	case: return nil, false
	}
	defer wipe_text(target, a)
	defer wipe_text(origin, a)
	if !ok || !rh.catalog_id_valid(target) || origin == "" || strings.index_byte(source, 0) >= 0 {return nil, false}
	data, e := make([]u8, len(source)+1+len(target), a)
	if e != nil {return nil, false}
	p := copy(data, source)
	data[p] = 0
	copy(data[p+1:], target)
	owned, ce := strings.clone(origin, c.allocator)
	if ce != nil {
		mem.zero_slice(data)
		delete(data, a)
		return nil, false
	}
	delete(c.origin, c.allocator)
	c.origin = owned
	return data, true
}

@(private)
catalog_click :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	c := &s.catalog
	if s.tab != .Workflows || c.modal || c.ticket != 0 || !appshell.view_presented(v) ||
	   !catalog_runtime_available(v) || e.target.key > u64(Desktop_Control.Help) {return false}
	desktop_sync_view(s, v)
	data, present := data_of(v)
	if !present {return false}
	d := &data.desktop
	row, _ := desktop_selected(s, data)
	op := Desktop_Control(e.target.key)
	if op != .Open && !c.open {return false}
	c.modal = true
	defer c.modal = false
	// lifetime: all panel-produced bytes are still owned locally until the
	// bounded hub slot copies them. The modal may have changed presentation.
	a := context.allocator
	revision := appshell.view_revision(v, ID)
	bytes: []u8
	defer if len(bytes) > 0 {mem.zero_slice(bytes); delete(bytes, a)}
	verb: Desktop_Verb
	guarded := false
	current := c.key == d.key && c.stamp == d.key.stamp
	if d.unresolved && op != .Back && op != .Recheck {return false}
	switch op {
	case .Open: c.open = true; return true
	case .Back: invalidate_catalog_offer(v, d); c.open, c.edit = false, false; return true
	case .Inputs: invalidate_catalog_offer(v, d); c.edit = true; return true
	case .Add_Parameter, .Set_Empty, .Add_Dependency, .Remove_Parameter, .Remove_Dependency:
		if !c.edit {return false}
		return catalog_edit_input(c, v, op, a)
	case .Load_Inputs:
		if !c.edit || !catalog_review_panel(c, v, nil, "Review inputs", "Load inputs", a) {return false}
		ok: bool
		bytes, ok = encode_inputs(&c.inputs, a)
		if !ok {return false}
		verb = .Load_Inputs
	case .Preview_File, .Preview_Revision:
		if c.input_dirty {return false}
		ok: bool
		bytes, ok = catalog_source_payload(c, v, row, op, a)
		if !ok {return false}
		verb = .Preview_File if op == .Preview_File else .Preview_Revision
	case .Preview_Activation:
		if row.key == 0 {return false}
		verb = .Preview_Activation
	case .Preview_Run:
		if row.key == 0 || c.input_dirty || !appmodel.desktop_launch_ready(v.shell.model.hub.env.desktop) {return false}
		ok: bool
		bytes, ok = catalog_grant_payload(c, a)
		if !ok {return false}
		verb = .Preview_Run
	case .Agents:
		if row.key == 0 {return false}
		verb = .Agent_Choices
	case .Add_Agent:
		return current && catalog_agent_pick(s, v, d, a)
	case .Clear_Agents:
		invalidate_catalog_offer(v, d)
		clear_agents(c)
		return true
	case .Publish, .Activate, .Authorize:
		if !current || c.input_dirty {return false}
		guarded = true
		#partial switch op {
		case .Publish:
			if d.kind != .Registration || !catalog_review_panel(c, v, d, "Review catalog edit", "Replace" if d.replace else "Import", a) {return false}
			verb = .Publish
		case .Activate:
			if d.kind != .Activation {return false}
			_, accepted := appshell.view_author_panel(v, {title = "Activate workflow", message = fmt.tprintf("%s, revision %d", row.id, row.sequence), accept = "Activate"}, a)
			if !accepted {return false}
			verb = .Activate
		case .Authorize:
			if d.kind != .Run || !appmodel.desktop_launch_ready(v.shell.model.hub.env.desktop) {return false}
			if !review_catalog_offer(s, v, {d.key.stamp, d.key.section_generation, u8(Desktop_Verb.Authorize), d.key.target, d.key.expected_revision}) {
				verb = .Discard
				guarded = false
				break
			}
			verb = .Authorize
		case:
		}
	case .Discard:
		verb = .Discard
	case .Recheck:
		verb = .Recheck
	case .Help:
		_, _ = appshell.view_author_panel(v, {
			title = "Workflows help", accept = "Close", limit = 850,
			text = "Preview a local definition or an exact catalog revision. Review the resulting ID and revision before choosing Import or Replace. Activate an inactive revision separately.\n\n" +
				"Edit inputs from the selected row. Review and load the exact public parameters and dependencies that were used to store the revision.\n\n" +
				"Use Run to review an active revision and its agent access before approving one launch. Configure an agent only when the workflow needs it. The local companion owns the run. After the journal is committed, Open Timeline reopens it by run number. Runs can request cancellation.",
		}, a)
		return false
	case .Timeline:
		return d.run_stamp == c.stamp && catalog_adapters.open_run != nil &&
			appmodel.run_reference_valid(d.timeline) && catalog_adapters.open_run(v, d.timeline)
	}
	if revision != appshell.view_revision(v, ID) || catalog_view_stamp(v) != c.stamp || !appshell.view_presented(v) {return false}
	return catalog_post(s, v, row, verb, bytes, guarded)
}

@(private)
invalidate_catalog_offer :: proc(v: ^appshell.View, d: ^Catalog_Desktop_View) {
	runtime := appmodel.hub_env(v.shell.model.hub).desktop
	if runtime == nil {return}
	j := (^jobs.Jobs)(runtime.jobs)
	offer := jobs.offer_snapshot(j, d.key.stamp)
	if offer.source == ID && same_desktop_selection(d.key, offer.key) {jobs.offer_invalidate(j, offer.serial, offer.key)}
}

@(private)
review_catalog_offer :: proc(state: rawptr, v: ^appshell.View, key: appmodel.Desktop_Key) -> bool {
	s := (^Screen_State)(state)
	data, ready := data_of(v)
	if !ready || !s.catalog.open || s.catalog.input_dirty || s.catalog.key != data.desktop.key ||
	   data.desktop.kind != .Run || !same_desktop_selection(key, data.desktop.key) ||
	   !appmodel.desktop_launch_ready(v.shell.model.hub.env.desktop) {return false}
	accepted := catalog_review_panel(&s.catalog, v, &data.desktop, "Review local workflow launch",
		"Authorize launch once", v.shell.allocator)
	if !accepted {invalidate_catalog_offer(v, &data.desktop)}
	return accepted
}
