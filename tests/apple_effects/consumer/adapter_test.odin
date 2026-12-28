package main

import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import apple "../../../odin/connectors/apple"

Adapter_Observation :: struct {
	calls: int,
	request: apple.Effect_Request,
}

observe :: proc(ctx: rawptr, r: apple.Effect_Request, allocator: mem.Allocator) -> ([]u8, apple.Failure) {
	observation := (^Adapter_Observation)(ctx)
	observation.calls += 1
	observation.request = r
	return transmute([]u8)string("true"), {status = .Ok}
}

@(test)
typed_dispatch :: proc(t: ^testing.T) {
	cases := [?]struct {
		args: []string,
		op: apple.Operation,
		selector, leaf: string,
	}{
		{{"notes", "attachments", "--id", "note"}, .Notes_Attachments, "note", ""},
		{{"attachments", "export", "--handle", "opaque.token", "--to", "local"}, .Attachments_Export, "opaque.token", "local"},
		{{"notifications", "list"}, .Notifications_List, "", ""},
		{{"notifications", "settings"}, .Notifications_Settings, "", ""},
		{{"notifications", "dismiss", "--id", "sample"}, .Notifications_Dismiss, "sample", ""},
		{{"phone", "call", "--uri", "tel:+12025550123"}, .Phone_Call, "tel:+12025550123", ""},
		{{"phone", "end", "--id", "tel:+12025550123"}, .Phone_End, "tel:+12025550123", ""},
		{{"phone", "audio", "--device", "test"}, .Phone_Audio, "test", ""},
	}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	for row in cases {
		observation: Adapter_Observation
		system := apple.System{effects = observe, ctx = &observation}
		testing.expect_value(t, apple.run(&system, row.args, &out), 0)
		testing.expect_value(t, observation.calls, 1)
		testing.expect_value(t, observation.request, apple.Effect_Request{row.op, row.selector, row.leaf})
		strings.builder_reset(&out)
	}
}

@(test)
closed_flags :: proc(t: ^testing.T) {
	cases := [?][]string{
		{"notifications", "settings", "--id", "x"},
		{"notifications", "dismiss", "--id", "x", "--id", "y"},
		{"notes", "attachments", "--id", "nul\x00value"},
		{"notes", "attachments", "--id", "bad\xff"},
		{"attachments", "export", "--handle", "opaque", "--to", "a/b"},
		{"attachments", "export", "--to", "leaf"},
		{"phone", "end", "--id", "tel:++12"},
		{"phone", "call", "--id", "tel:12"},
	}
	observation: Adapter_Observation
	system := apple.System{effects = observe, ctx = &observation}
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	for args in cases {
		testing.expect_value(t, apple.run(&system, args, &out), 2)
		strings.builder_reset(&out)
	}
	testing.expect_value(t, observation.calls, 0)
}

Fail_Allocator :: struct {
	backing: mem.Allocator,
	at, count: int,
}

fail_at :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Fail_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		index := state.count
		state.count += 1
		if index == state.at {return nil, .Out_Of_Memory}
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
policy_allocation_refuses :: proc(t: ^testing.T) {
	when ODIN_OS == .Darwin {
		native := apple.Native{home = os.get_env("HOME", context.temp_allocator)}
		system := apple.native_system(&native, 0, nil, signed_effects = true)
		// This private HOME holds a valid notification grant. Attachment
		// selection must refuse even if any policy allocation failed.
		request := apple.Effect_Request{.Notes_Attachments, "note", ""}
		baseline := 0
		for index in -1 ..< 256 {
			arena: virtual.Arena
			if !testing.expect(t, virtual.arena_init_growing(&arena) == nil) {return}
			state := Fail_Allocator{virtual.arena_allocator(&arena), index, 0}
			bytes, result := system.effects(system.ctx, request, {fail_at, &state})
			testing.expect_value(t, result.status, .Permission)
			testing.expect(t, bytes == nil && result.untouched)
			virtual.arena_destroy(&arena)
			if index == -1 {
				baseline = state.count
				testing.expect(t, baseline > 8 && baseline < 256)
			}
			if index >= baseline {break}
		}
	}
}
