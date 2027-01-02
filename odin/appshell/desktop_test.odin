#+test
#+build darwin
package appshell

import "core:mem"
import "core:strings"
import "core:testing"

import appmodel "../appmodel"
import appservice "../appservice"
import sc "../serviceclient"
import window "../../vendor/emaki/odin/gekko/window"

@(private)
Desktop_Test :: struct {
	stamp: appmodel.Desktop_Stamp,
	cancelled, delivered, picked: int,
}

@(test)
selection_change_retires_picker_and_async_passkey :: proc(t: ^testing.T) {
	probe := Desktop_Test{
		stamp = {owner = {0 = 1}, root = {1, 2}, profile = {0 = 'a'}, profile_n = 1, selection_generation = 1},
	}
	runtime := appmodel.Desktop_Runtime{
		owner = &probe,
		observe = proc(p: rawptr) -> appmodel.Desktop_Stamp {return (^Desktop_Test)(p).stamp},
	}
	desk := Desk{
		user = &probe,
		choose_file = proc(p: rawptr, purpose: File_Purpose, a: mem.Allocator) -> (string, bool) {
			d := (^Desktop_Test)(p)
			if purpose != .Definition {return "", false}
			d.picked += 1
			d.stamp.selection_generation += 1
			path, err := strings.clone("/fixture/definition.json", a)
			return path, err == nil
		},
		passkey = {
			start = proc(rawptr, ^window.Window, ^sc.Passkey_Request) -> u64 {return 37},
			ready = proc(rawptr, u64) -> bool {return true},
			take = proc(rawptr, u64, ^sc.Assertion) -> (sc.Error, bool) {return .None, true},
			cancel = proc(p: rawptr, ticket: u64) {
				if ticket == 37 {(^Desktop_Test)(p).cancelled += 1}
			},
		},
		pump = proc(rawptr, int) -> bool {return true},
	}
	screen := Screen{
		title = "Fixture",
		source = {
			id = "fixture",
			open = proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true},
			read = proc(p: rawptr, full: bool, stop: ^appservice.Signal, d: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {return .Unchanged},
			close = proc(p: rawptr) {},
			visible_ms = 100, hidden_ms = 100,
		},
		create = proc(a: mem.Allocator) -> (rawptr, bool) {return nil, true},
		destroy = proc(p: rawptr, a: mem.Allocator) {},
		build = proc(p: rawptr, v: ^View, frame: ^Frame) {},
		event = proc(p: rawptr, v: ^View, e: Event) -> bool {return false},
		passkey_ready = proc(p: rawptr, v: ^View, ticket: u64) -> bool {
			(^Desktop_Test)(v.shell.desk.user).delivered += 1
			return false
		},
	}
	hub, created := appmodel.hub_create({desktop = &runtime}, {screen.source}, context.allocator)
	if !testing.expect(t, created) {return}
	defer appmodel.hub_destroy(hub)
	sh, made := shell_create({screen}, hub, desk, context.allocator)
	if !testing.expect(t, made) {return}
	defer shell_destroy(sh)
	_ = shell_turn({phase = .Live}, sh)
	sh.content_valid, sh.dirty, sh.shown_pending = true, false, false
	view := view_of(sh, 0)
	request: sc.Passkey_Request
	testing.expect_value(t, passkey_start(&view, &request), 37)
	path, chosen := view_choose_file(&view, .Definition, context.allocator)
	testing.expect(t, !chosen && path == "")
	_ = shell_turn({phase = .Live}, sh)
	testing.expect_value(t, probe.picked, 1)
	testing.expect_value(t, probe.cancelled, 1)
	testing.expect_value(t, probe.delivered, 0)
}
