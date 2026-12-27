#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:sys/posix"

import appmodel "../../../odin/appmodel"
import runs_screen "../../../odin/appscreens/runs"
import appshell "../../../odin/appshell"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import kit "../../app_shell/kit"

WIDTH :: 1380
HEIGHT :: 840
ROWS :: 100
TITLE_ROW :: 1
CROP_X :: 312
CROP_Y :: 112
CROP_WIDTH :: 200
CROP_HEIGHT :: 36
ROW_HEIGHT :: 44
MAX_SCALE :: 2

Crop :: [CROP_WIDTH * CROP_HEIGHT * MAX_SCALE * MAX_SCALE][4]u8
Frame :: struct {title, control: Crop}
Diff :: struct {pixels, scanlines: int}
Result :: struct {
	scale: int,
	changed, restored, control_changed, control_restored: Diff,
	repeated, control_repeated, unchanged, blanked, blanked_control: Diff,
}

main :: proc() {
	if len(os.args) != 2 && len(os.args) != 3 {
		fmt.eprintln("usage: row_probe SCRATCH")
		os.exit(1)
	}
	if kit.check_home(string(posix.getenv("HOME")), os.args[1], context.temp_allocator) != .None {
		fmt.eprintln("row probe: HOME refused")
		os.exit(1)
	}
	if len(os.args) == 3 {
		scale := 0
		switch os.args[2] {
		case "clean":
		case "suppress-1": scale = 1
		case "suppress-2": scale = 2
		case: os.exit(1)
		}
		os.exit(workflow_probe(string(posix.getenv("HOME")), scale))
	}
	if !probe() {
		fmt.eprintln("row probe: publication, capture or comparison failed")
		os.exit(1)
	}
}

probe :: proc() -> bool {
	screens := [?]appshell.Screen{runs_screen.SCREEN}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source}
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return false}
	defer appmodel.hub_destroy(hub)

	desk := appshell.Desk{
		pump = proc(_: rawptr, _: int) -> bool {return true},
		config = {title = "Noko", width = WIDTH, height = HEIGHT},
	}
	shell, created := appshell.shell_create(screens[:], hub, desk, context.allocator)
	if !created {return false}
	defer appshell.shell_destroy(shell)

	for scale in 1..=MAX_SCALE {
		original, changed, restored: Frame
		if !capture_title(hub, shell, "iiii", scale, &original) ||
		   !capture_title(hub, shell, "WWWW", scale, &changed) ||
		   !capture_title(hub, shell, "iiii", scale, &restored) {return false}

		result := Result{
			scale = scale,
			changed = compare(&original.title, &changed.title, scale),
			restored = compare(&changed.title, &restored.title, scale),
			control_changed = compare(&original.control, &changed.control, scale),
			control_restored = compare(&changed.control, &restored.control, scale),
			repeated = compare(&original.title, &restored.title, scale, 0),
			control_repeated = compare(&original.control, &restored.control, scale, 0),
			unchanged = compare(&original.title, &original.title, scale),
		}
		// Remove both titles while leaving a difference elsewhere in the compared frame.
		original.title = {}
		changed.title = {}
		changed.control[0][0] = 255 if original.control[0][0] < 128 else 0
		result.blanked = compare(&original.title, &changed.title, scale)
		result.blanked_control = compare(&original.control, &changed.control, scale)
		if !kit.emit(result, context.temp_allocator) {return false}
	}
	return true
}

capture_title :: proc(hub: ^appmodel.Hub, shell: ^appshell.Shell, title: string, scale: int, frame: ^Frame) -> bool {
	if !publish(hub, title) {return false}
	_ = appshell.shell_turn({phase = .Live}, shell)
	{
		data, held := appmodel.model_data(&shell.model, runs_screen.SCREEN.source.id, runs_screen.Data)
		if !held || len(data.rows) != ROWS {return false}
		row := &data.rows[TITLE_ROW]
		if row.workflow_n != len(title) || string(row.workflow[:row.workflow_n]) != title {return false}
	}

	pixels, err := appshell.shell_capture(shell, WIDTH, HEIGHT, f64(scale))
	if err != .None {return false}
	defer paint.release(&pixels)
	if pixels.format != .BGRA8_Unorm || pixels.width != WIDTH * scale || pixels.height != HEIGHT * scale ||
	   pixels.stride < pixels.width * 4 || pixels.stride > len(pixels.data) / pixels.height {return false}
	return crop(&pixels, scale, CROP_Y, &frame.title) &&
	       crop(&pixels, scale, CROP_Y + ROW_HEIGHT, &frame.control)
}

publish :: proc(hub: ^appmodel.Hub, title: string) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	published := false
	defer if !published {appmodel.snapshot_free(snapshot, hub.allocator)}
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	if !made {return false}
	rows, err := make([]runs_screen.Row, ROWS, draft.allocator)
	if err != nil {return false}
	for &row, i in rows {
		row.number = u64(ROWS - i)
		row.state = .Completed
		row.version = 1
		row.workflow_n = copy(row.workflow[:], title if i == TITLE_ROW else "iiii")
		row.cause_n = copy(row.cause[:], "succeeded")
	}
	data^ = {rows = rows, total = ROWS}
	appmodel.hub_publish(hub, 0, snapshot, draft)
	published = true
	return true
}

crop :: proc(pixels: ^paint.Pixels, scale, top: int, dest: ^Crop) -> bool {
	x, y := CROP_X * scale, top * scale
	width, height := CROP_WIDTH * scale, CROP_HEIGHT * scale
	if x < 0 || y < 0 || x + width > pixels.width || y + height > pixels.height ||
	   width * height > len(dest) {return false}
	for row in 0..<height {
		start := (y + row) * pixels.stride + x * 4
		for col in 0..<width {
			at := start + col * 4
			copy(dest[row * width + col][:], pixels.data[at:at + 4])
		}
	}
	return true
}

compare :: proc(before, after: ^Crop, scale: int, threshold := 1) -> Diff {
	diff: Diff
	width := CROP_WIDTH * scale
	channels := 4 if threshold == 0 else 3
	for row in 0..<CROP_HEIGHT * scale {
		changed := false
		for x in 0..<width {
			index := row * width + x
			for channel in 0..<channels {
				if abs(int(before[index][channel]) - int(after[index][channel])) > threshold {
					diff.pixels += 1
					changed = true
					break
				}
			}
		}
		if changed {diff.scanlines += 1}
	}
	return diff
}
