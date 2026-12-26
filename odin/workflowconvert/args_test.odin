#+test
package workflowconvert

import "core:mem"
import "core:strings"
import "core:testing"

// Fails the one request a usage diagnostic is built with.
@(private = "file")
Diagnostic_Fault :: struct {
	backing: mem.Allocator,
	fired:   int,
}

@(private = "file")
diagnostic_fault_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	f := (^Diagnostic_Fault)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed:
		if loc.procedure == "usage_error" && strings.has_suffix(loc.file_path, "args.odin") {
			f.fired += 1
			return nil, .Out_Of_Memory
		}
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old, old_size, loc)
}

@(test)
a_usage_failure_without_memory_is_still_a_failure :: proc(t: ^testing.T) {
	Case :: struct {
		args: []string,
		said: string,
	}
	cases := []Case{
		{{"a", "--nope"}, "workflow convert: unsupported option --nope"},
		{{"a", "--dir"}, "workflow convert: --dir needs a value"},
		{{"a", "--base", "--dir"}, "workflow convert: --base needs a value"},
		{{"a", "--output="}, "workflow convert: --output needs a value"},
	}
	for c in cases {
		_, ordinary := parse_args(c.args, context.temp_allocator)
		testing.expect_value(t, ordinary, c.said)

		fault := Diagnostic_Fault{backing = context.temp_allocator}
		command, diagnostic := parse_args(c.args, {diagnostic_fault_proc, &fault})
		testing.expect_value(t, fault.fired, 1)
		testing.expect_value(t, diagnostic, USAGE_REFUSED)
		testing.expect(t, len(command.paths) == 0 && len(command.bases) == 0 && command.dir == "")
		testing.expect(t, !command.json && !command.help)
	}
}

@(test)
arguments :: proc(t: ^testing.T) {
	a := context.temp_allocator
	full, diagnostic := parse_args({"a", "--base", "b", "--base=c", "--dir", "d", "--output", "json", "e"}, a)
	testing.expect_value(t, diagnostic, "")
	testing.expect(t, len(full.paths) == 2 && full.paths[0] == "a" && full.paths[1] == "e")
	testing.expect(t, len(full.bases) == 2 && full.bases[0] == "b" && full.bases[1] == "c")
	testing.expect_value(t, full.dir, "d")
	testing.expect(t, full.json && !full.help)

	dashed, after := parse_args({"--output=text", "--", "--dir"}, a)
	testing.expect_value(t, after, "")
	testing.expect(t, len(dashed.paths) == 1 && dashed.paths[0] == "--dir" && dashed.dir == "" && !dashed.json)

	help, help_diagnostic := parse_args({"--help"}, a)
	testing.expect_value(t, help_diagnostic, "")
	testing.expect(t, help.help)

	for args in ([][]string{
		{},
		{"--dir", "d"},
		{"a", "--dir", "d", "--dir", "e"},
		{"a", "--output", "json", "--output", "text"},
		{"a", "--output", "yaml"},
		{"a", "--dir"},
		{"a", "--dir="},
		{"a", "--base", "--dir"},
		{"a", "--nope"},
		{"a", "--help"},
	}) {
		_, refused := parse_args(args, a)
		testing.expect(t, strings.has_prefix(refused, "workflow convert: "))
	}
}
