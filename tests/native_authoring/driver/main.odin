#+build darwin
package main

// Logical frames use the shipped Workflows registration, pointer dispatcher,
// hub and source worker. Desk returns only the requested synthetic input.
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import appmodel "../../../odin/appmodel"
import appshell "../../../odin/appshell"
import flows "../../../odin/appscreens/flows"
import we "../../../odin/webeditor"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

Request :: struct {
	x, y: f64,
	text: string,
	refresh, quit, refused: bool,
}

Desk_Input :: struct {
	text: string,
	calls: int,
}

folder :: proc(user: rawptr, a: mem.Allocator) -> (string, bool) {
	input := (^Desk_Input)(user)
	input.calls += 1
	owned, err := strings.clone(input.text, a)
	return owned, err == nil
}

panel :: proc(user: rawptr, request: appshell.Author_Panel, a: mem.Allocator) -> (string, bool) {
	input := (^Desk_Input)(user)
	input.calls += 1
	if !request.editable {return "", true}
	owned, err := strings.clone(input.text, a)
	return owned, err == nil
}

MAIN_BOUNDS :: 10 * time.Second

main :: proc() {
	if len(os.args) != 2 {os.exit(2)}
	home := string(posix.getenv("HOME"))
	if kit.check_home(home, os.args[1], context.allocator) != .None {os.exit(2)}
	code, end := kit.session_run(kit.production(), {grace_ms = 15_000, visible = true},
		{home = home, workflow_authoring = true}, {flows.SCREEN.source}, drive, nil)
	if end != .Stopped {os.exit(3)}
	os.exit(code)
}

read_request :: proc(buf: []u8) -> (Request, bool) {
	for i in 0 ..< len(buf) {
		if posix.read(0, &buf[i], 1) != 1 {return {}, false}
		if buf[i] == '\n' {
			r: Request
			err := json.unmarshal(buf[:i], &r, allocator = context.temp_allocator)
			return r, err == nil
		}
	}
	return {}, false
}

frame :: proc(sh: ^appshell.Shell, v: ^appshell.View) -> (appmodel.Outcome, bool) {
	v^ = appshell.View{
		shell = sh,
		section = 0,
		area = {200, 0, 1180, 840},
		theme = &sh.theme,
		selection = sh.selection,
		generation = sh.generation,
	}
	if appmodel.model_take(&sh.model) != {} {
		_ = flows.SCREEN.event(sh.states[0], v, {kind = .Data})
		sh.dirty = true
	}
	out, answered := appmodel.model_outcome(&sh.model)
	if answered {
		_ = flows.SCREEN.event(sh.states[0], v, {kind = .Outcome, outcome = out})
		sh.dirty = true
	}
	if sh.dirty {
		pixels, err := appshell.shell_capture(sh, 1380, 840, 1)
		if err != .None {
			fmt.eprintln("authoring test: offscreen frame failed")
			return {}, false
		}
		paint.release(&pixels)
	}
	return out, answered
}

drive :: proc(s: ^kit.Session, user: rawptr) -> int {
	input: Desk_Input
	desk := appshell.Desk{user = &input, author_folder = folder, author_panel = panel, config = {width = 1380, height = 840}}
	shell, opened := appshell.shell_create({flows.SCREEN}, s.hub, desk, context.allocator)
	if !opened {return 2}
	defer appshell.shell_destroy(shell)
	view: appshell.View
	bytes, err := make([]u8, 6 * 524_288 + 1024)
	if err != nil {return 2}
	defer delete(bytes)
	start := time.tick_now()
	for appmodel.model_revision(&shell.model, "flows") == 0 {
		_, _ = frame(shell, &view)
		if time.tick_since(start) >= MAIN_BOUNDS {return 3}
		time.sleep(5 * time.Millisecond)
	}
	if !kit.emit(struct{ready: bool}{true}, context.temp_allocator) {return 4}
	for _ in 0 ..< 250 {
		free_all(context.temp_allocator)
		r, ok := read_request(bytes)
		if !ok {return 5}
		if r.quit {return 0}
		input.text, input.calls = r.text, 0
		_, _ = frame(shell, &view)
		before := appmodel.model_revision(&shell.model, "flows")
		if r.refresh {appmodel.hub_refresh(s.hub)}
		if r.x > 0 && r.y > 0 {
			appshell.shell_pointer(shell, window.Pointer{kind = .Down, x = r.x, y = r.y})
			appshell.shell_pointer(shell, window.Pointer{kind = .Up, x = r.x, y = r.y})
		}
		code := -1
		ticket: u64
		started := time.tick_now()
		for {
			out, got := frame(shell, &view)
			if got {code, ticket = int(out.code), out.ticket}
			if code >= 0 && appshell.view_acted(&view) >= ticket && appmodel.model_revision(&shell.model, "flows") > before {break}
			if r.x == 0 || r.refresh || r.refused { // observation or a click that must not post
				if time.tick_since(started) > 200 * time.Millisecond {break}
			} else if time.tick_since(started) > MAIN_BOUNDS {
				fmt.eprintln("authoring test: no bounded action result")
				return 6
			}
			time.sleep(5 * time.Millisecond)
		}
		data, have := appmodel.model_data(&shell.model, "flows", flows.Data)
		if !have {return 7}
		d := &data.author
		labels, label_err := make([]string, shell.frame.label_count, context.temp_allocator)
		if label_err != nil {return 8}
		for label, i in shell.frame.labels[:shell.frame.label_count] {
			labels[i] = label.text
		}
		result := struct {
			code, panels, models, selected: int,
			state, problem: string,
			open, approved, loaded, copy_missing, inspected, uncertain: bool,
			counter: u64,
			labels: []string,
		}{code, input.calls, d.model_count, d.model, we.draft_state_text(d.proposal.state), d.problem,
			d.open, d.approved, d.loaded, d.copy_missing, d.copy_inspected if d.copy_uncertain else d.document_inspected,
			d.proposal.uncertain || d.copy_uncertain, d.head.counter, labels}
		if !kit.emit(result, context.temp_allocator) {return 8}
	}
	return 9
}
