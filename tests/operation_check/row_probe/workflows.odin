#+build darwin
package main

import "core:crypto/sha2"
import "core:fmt"
import "core:time"

import kit "../../app_shell/kit"
import appmodel "../../../odin/appmodel"
import flows_screen "../../../odin/appscreens/flows"
import appshell "../../../odin/appshell"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"

Label_Mode :: enum {Clean, Absent, Changed, Reference}
Flow_Probe :: struct {
	mode: Label_Mode,
	matches, suppressions: int,
	bad: bool,
	mutant_scale: int,
}

Flow_Frame :: struct {
	counts: [3]int,
	matches, suppressions: int,
}

Flow_Diff :: struct {
	ink: Diff,
	outside, exact_inside: int,
	mask: [32]u8,
}

Flow_Result :: struct {
	scale, index: int,
	id: string,
	key: u64,
	sequence: i64,
	clip: [4]int,
	counts: [3]int,
	suppressions: int,
	ink, changed, changed_mask, restored, reference: Flow_Diff,
}

// Only the synchronous builder accesses this pointer. The session's worker
// receives the original source descriptor, which neither reads nor writes it.
active_probe: ^Flow_Probe

workflow_probe :: proc(home: string, mutant_scale: int) -> int {
	state := Flow_Probe{mutant_scale = mutant_scale}
	sources := [?]appmodel.Source{flows_screen.SCREEN.source}
	code, end := kit.session_run(kit.production(), {grace_ms = 5000, visible = true},
		{home = home}, sources[:], workflow_session, &state)
	return code if end == .Stopped else 1
}

workflow_error :: proc(label: string) -> int {
	fmt.eprintln("workflow probe:", label)
	return 1
}

workflow_session :: proc(session: ^kit.Session, user: rawptr) -> int {
	state := (^Flow_Probe)(user)
	active_probe = state // lifetime: workflow_probe owns state through session_run.
	defer active_probe = nil
	screen := flows_screen.SCREEN
	screen.build = workflow_frame
	screens := [?]appshell.Screen{screen}
	desk := appshell.Desk{
		pump = proc(_: rawptr, _: int) -> bool {return true},
		config = {title = "Noko", width = WIDTH, height = HEIGHT},
	}
	shell, made := appshell.shell_create(screens[:], session.hub, desk, context.allocator)
	if !made {return workflow_error("shell allocation")}
	defer appshell.shell_destroy(shell)

	key: u64
	sequence: i64
	start := time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		_ = appshell.shell_turn({phase = .Live}, shell)
		data, held := appmodel.model_data(&shell.model, flows_screen.SCREEN.source.id, flows_screen.Data)
		if held && data.notes[.Workflows].ready {
			for note in data.notes {
				if note.problem != "" {return workflow_error("source problem")}
			}
			if len(data.workflows) != 2 || data.workflows[0].id != "report" ||
			   data.workflows[1].id != "zz" {return workflow_error("listing identity")}
			key, sequence = data.workflows[0].key, data.workflows[0].sequence
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	if key == 0 || sequence != 1 {return workflow_error("catalog identity")}
	unselected, _, captured := flow_capture(shell, state, .Clean, 1)
	if !captured {return workflow_error("unselected capture")}
	defer paint.release(&unselected)
	pick := ui.window_pick(&shell.scene, {210, 80})
	if pick.kind != .Target || u64(pick.id) != (u64(1) << 56 | key) {
		return workflow_error("row target")
	}
	appshell.shell_pointer(shell, {kind = .Down, x = 210, y = 80})
	appshell.shell_pointer(shell, {kind = .Up, x = 210, y = 80})

	start = time.tick_now()
	for time.tick_since(start) < 10 * time.Second {
		_ = appshell.shell_turn({phase = .Live}, shell)
		if flow_held(shell, key, sequence) {
			for scale in 1..=MAX_SCALE {
				if !measure_flow(shell, state, scale, key, sequence, &unselected) {
					return workflow_error("selected capture or invariant")
				}
			}
			return 0
		}
		time.sleep(10 * time.Millisecond)
	}
	return workflow_error("graph identity")
}

flow_held :: proc(shell: ^appshell.Shell, key: u64, sequence: i64) -> bool {
	data, held := appmodel.model_data(&shell.model, flows_screen.SCREEN.source.id, flows_screen.Data)
	return held && data.notes[.Workflows].problem == "" && len(data.workflows) == 2 &&
	       data.workflows[0].id == "report" && data.workflows[0].key == key &&
	       data.workflows[0].sequence == sequence && data.workflows[1].id == "zz" &&
	       data.wanted == key && data.graph.key == key && data.graph.row_sequence == sequence &&
	       data.graph.sequence == sequence && data.graph.problem == "" && data.graph.entry == 0 &&
	       len(data.graph.steps) == 1 && data.graph.steps[0].name == "s" && len(data.graph.edges) == 0
}

workflow_frame :: proc(screen: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	flows_screen.SCREEN.build(screen, v, f)
	state := active_probe
	for &label in f.labels[:f.label_count] {
		if label.text != "report" || label.baseline != {224, 91} {continue}
		if label.clip.left != 200 || label.clip.top != 64 || label.clip.width != 320 ||
		   label.clip.height < 44 {state.bad = true; continue}
		state.matches += 1
		switch state.mode {
		case .Clean:
		case .Absent:
			label.tint = {}
			state.suppressions += 1
		case .Changed:
			label.text = "WWWWWWWW"
		case .Reference:
			label.text = "report"
		}
	}
}

flow_capture :: proc(shell: ^appshell.Shell, state: ^Flow_Probe, mode: Label_Mode, scale: int) -> (paint.Pixels, Flow_Frame, bool) {
	state.mode, state.matches, state.suppressions, state.bad = mode, 0, 0, false
	shell.dirty = true
	pixels, err := appshell.shell_capture(shell, WIDTH, HEIGHT, f64(scale))
	if err != .None {return {}, {}, false}
	if pixels.format != .BGRA8_Unorm || pixels.width != WIDTH * scale || pixels.height != HEIGHT * scale ||
	   pixels.stride < 4 * pixels.width || pixels.stride > len(pixels.data) / pixels.height ||
	   state.bad || state.matches != 1 || shell.frame.dropped != 0 {
		paint.release(&pixels)
		return {}, {}, false
	}
	return pixels, {{shell.frame.label_count, shell.frame.target_count, len(ui.window_commands(&shell.scene))},
	                state.matches, state.suppressions}, true
}

// Count changed RGB pixels inside the glyph box and require exact BGRA
// agreement outside it, including the next row, highlight, version and graph.
flow_diff :: proc(a, b: ^paint.Pixels, scale: int) -> Flow_Diff {
	x0, x1 := 224 * scale, 400 * scale
	y0, y1 := 66 * scale, 106 * scale
	mask: [(400 - 224) * (106 - 66) * MAX_SCALE * MAX_SCALE]u8
	diff: Flow_Diff
	for y in 0..<a.height {
		hit := false
		for x in 0..<a.width {
			p := a.data[y * a.stride + 4 * x:][:4]
			q := b.data[y * b.stride + 4 * x:][:4]
			different := p[0] != q[0] || p[1] != q[1] || p[2] != q[2] || p[3] != q[3]
			if x >= x0 && x < x1 && y >= y0 && y < y1 {
				if different {diff.exact_inside += 1}
				if abs(int(p[0]) - int(q[0])) > 1 || abs(int(p[1]) - int(q[1])) > 1 ||
				   abs(int(p[2]) - int(q[2])) > 1 {
					mask[(y - y0) * (x1 - x0) + x - x0] = 1
					diff.ink.pixels += 1
					hit = true
				}
			} else if different {
				diff.outside += 1
			}
		}
		if hit {diff.ink.scanlines += 1}
	}
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, mask[:(x1-x0)*(y1-y0)])
	sha2.final(&ctx, diff.mask[:])
	return diff
}

flow_pixel :: proc(p: ^paint.Pixels, x, y: int) -> [4]u8 {
	offset := y * p.stride + 4 * x
	return {p.data[offset], p.data[offset+1], p.data[offset+2], p.data[offset+3]}
}

measure_flow :: proc(shell: ^appshell.Shell, state: ^Flow_Probe, scale: int, key: u64,
                    sequence: i64, unselected: ^paint.Pixels) -> bool {
	mode := Label_Mode.Absent if state.mutant_scale == scale else Label_Mode.Clean
	candidate, stats, ok := flow_capture(shell, state, mode, scale)
	if !ok {return false}
	defer paint.release(&candidate)
	if flow_pixel(&candidate, 210*scale, 80*scale) == flow_pixel(unselected, 210, 80) {return false}

	absent, absent_stats, absent_ok := flow_capture(shell, state, .Absent, scale)
	if !absent_ok {return false}
	defer paint.release(&absent)
	if absent_stats.counts != stats.counts || absent_stats.suppressions != 1 {return false}

	result := Flow_Result{
		scale = scale, index = 0, id = "report", key = key, sequence = sequence,
		clip = {224*scale, 66*scale, 400*scale, 106*scale}, counts = stats.counts,
		suppressions = stats.suppressions, ink = flow_diff(&candidate, &absent, scale),
	}
	for variant in ([?]Label_Mode{.Changed, .Reference, .Clean}) {
		paired, paired_stats, paired_ok := flow_capture(shell, state, variant, scale)
		if !paired_ok {return false}
		defer paint.release(&paired)
		if paired_stats.counts != stats.counts || paired_stats.suppressions != 0 ||
		   !flow_held(shell, key, sequence) {return false}
		switch variant {
		case .Changed:
			result.changed = flow_diff(&candidate, &paired, scale)
			result.changed_mask = flow_diff(&paired, &absent, scale)
		case .Reference:
			result.reference = flow_diff(&paired, &absent, scale)
		case .Clean:
			result.restored = flow_diff(&candidate, &paired, scale)
		case .Absent:
			return false
		}
	}
	return kit.emit(result, context.temp_allocator)
}
