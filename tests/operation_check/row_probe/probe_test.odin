#+build darwin
package main

import "core:mem"
import "core:testing"

import appmodel "../../../odin/appmodel"
import runs_screen "../../../odin/appscreens/runs"
import appshell "../../../odin/appshell"
import kit "../../app_shell/kit"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"

Acquisition :: enum {Ok, Hub, Shell, Publish, Paint, Content}

// Each trial owns a fresh hub and shell and uses the probe's acquisition order.
exercise_acquisitions :: proc(a: mem.Allocator) -> Acquisition {
	screens := [?]appshell.Screen{runs_screen.SCREEN}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source}
	hub, created := appmodel.hub_create({}, sources[:], a)
	if !created {return .Hub}
	defer appmodel.hub_destroy(hub)
	desk := appshell.Desk{
		pump = proc(_: rawptr, _: int) -> bool {return true},
		config = {width = WIDTH, height = HEIGHT},
	}
	shell, made := appshell.shell_create(screens[:], hub, desk, a)
	if !made {return .Shell}
	defer appshell.shell_destroy(shell)
	if !publish(hub, "iiii") {return .Publish}
	_ = appshell.shell_turn({phase = .Live}, shell)
	pixels, captured := appshell.shell_capture(shell, WIDTH, HEIGHT, 1)
	if captured != .None {return .Paint}
	defer paint.release(&pixels)
	return .Ok if shell.content_valid && shell.frame.label_count > 0 && pixels.width == WIDTH else .Content
}

@(test)
row_probe_refuses_failed_acquisitions :: proc(t: ^testing.T) {
	limit :: 4096
	full := kit.Refusing{left = limit, backing = context.allocator}
	clean := exercise_acquisitions(kit.refusing(&full))
	testing.expect_value(t, clean, Acquisition.Ok)
	if clean != .Ok {return}
	used := limit - full.left
	testing.expect(t, used > 3)
	refusals := 0
	for budget in 0..<used {
		refuser := kit.Refusing{left = budget, backing = context.allocator}
		if exercise_acquisitions(kit.refusing(&refuser)) != .Ok {refusals += 1}
	}
	testing.expect(t, refusals > 3)
	testing.expect_value(t, exercise_acquisitions(context.allocator), Acquisition.Ok)
}
