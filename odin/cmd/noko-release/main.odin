// noko-release is the maintainer tool that turns built programs into a release
// archive, its checksum file and the Homebrew formulas. It publishes nothing,
// signs nothing and uses no network. See docs/migration/noko-cli-package.md.
package main

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "../../packaging"

USAGE :: `usage:
  noko-release check   --catalog FILE
  noko-release archive --catalog FILE --unit NAME --version V --bin-dir DIR --out-dir DIR
  noko-release formula --catalog FILE --formula NAME --version V --dist DIR --out-dir DIR [--pinned]
`

EXIT_OK :: 0
EXIT_FAILED :: 1
EXIT_USAGE :: 2

MAX_CHECKSUM_BYTES :: 4096
DIGEST_DIGITS :: 64

Command :: enum u8 {
	Check,
	Archive,
	Formula,
}

Flag :: enum u8 {
	Catalog,
	Unit,
	Formula,
	Version,
	Bin_Dir,
	Dist,
	Out_Dir,
}

Flags :: bit_set[Flag;u8]

Args :: struct {
	command:   Command,
	values:    [Flag]string, // borrowed from argv
	pinned:    bool,
	workspace: string, // the private parent of the archive stage, from TMPDIR
}

flag_name :: proc(f: Flag) -> string {
	switch f {
	case .Catalog: return "--catalog"
	case .Unit: return "--unit"
	case .Formula: return "--formula"
	case .Version: return "--version"
	case .Bin_Dir: return "--bin-dir"
	case .Dist: return "--dist"
	case .Out_Dir: return "--out-dir"
	}
	return ""
}

command_flags :: proc(c: Command) -> Flags {
	switch c {
	case .Check: return {.Catalog}
	case .Archive: return {.Catalog, .Unit, .Version, .Bin_Dir, .Out_Dir}
	case .Formula: return {.Catalog, .Formula, .Version, .Dist, .Out_Dir}
	}
	return {}
}

// Every flag of the command once, in any order, as two words. `subject` names
// the first offending word.
parse_args :: proc(argv: []string) -> (args: Args, subject: string, ok: bool) {
	if len(argv) == 0 {
		return args, "command", false
	}
	switch argv[0] {
	case "check": args.command = .Check
	case "archive": args.command = .Archive
	case "formula": args.command = .Formula
	case: return args, argv[0], false
	}
	allowed := command_flags(args.command)
	seen: Flags
	for i := 1; i < len(argv); i += 1 {
		word := argv[i]
		if word == "--pinned" && args.command == .Formula {
			if args.pinned {
				return args, word, false
			}
			args.pinned = true
			continue
		}
		found := false
		for f in Flag {
			if f not_in allowed || flag_name(f) != word {
				continue
			}
			if f in seen || i + 1 >= len(argv) || argv[i + 1] == "" || strings.has_prefix(argv[i + 1], "--") {
				return args, word, false
			}
			args.values[f] = argv[i + 1]
			seen += {f}
			i += 1
			found = true
			break
		}
		if !found {
			return args, word, false
		}
	}
	for f in Flag {
		if f in allowed && f not_in seen {
			return args, flag_name(f), false
		}
	}
	return args, "", true
}

@(private)
fail :: proc(name, subject: string) -> int {
	fmt.eprintf("noko-release: error: %s: %s\n", name, subject)
	return EXIT_FAILED
}

@(private)
refuse :: proc(err: packaging.Error, subject: string) -> int {
	return fail(packaging.error_name(err), subject)
}

@(private)
load_catalog :: proc(path: string, allocator: mem.Allocator) -> (c: packaging.Catalog, code: int) {
	text, fault := read_bounded(path, packaging.MAX_CATALOG_BYTES, false, allocator)
	if fault != .None {
		return {}, fail(fault_name(fault), path)
	}
	catalog, err := packaging.parse_catalog(string(text), allocator)
	if err != .None {
		return {}, refuse(err, path)
	}
	return catalog, EXIT_OK
}

@(private)
host_target :: proc() -> packaging.Target {
	when ODIN_ARCH == .arm64 {
		return .Darwin_Arm64
	} else {
		return .Darwin_X64
	}
}

@(private)
run_check :: proc(args: Args, allocator: mem.Allocator) -> int {
	c, code := load_catalog(args.values[.Catalog], allocator)
	if code != EXIT_OK {
		return code
	}
	binaries, companions, formulas := 0, 0, 0
	for u in c.units {
		binaries += len(u.binaries)
		companions += len(u.companions)
		formulas += len(u.formulas)
	}
	fmt.printf("catalog\tunits=%d\tbinaries=%d\tcompanions=%d\tformulas=%d\n", len(c.units), binaries, companions, formulas)
	return EXIT_OK
}

// Publishes one file and returns its outcome word and its checksum line, which
// begins with the 64 digit digest.
@(private)
publish_reported :: proc(dir, name: string, data: []u8, replace: bool, allocator: mem.Allocator) -> (word, sum: string, code: int) {
	line, sum_err := packaging.checksum_text(data, name, allocator)
	if sum_err != .None {
		return "", "", refuse(sum_err, name)
	}
	outcome, fault := publish(dir, name, data, replace, allocator)
	if fault != .None {
		return "", "", fail(fault_name(fault), name)
	}
	return outcome == .Written ? "written" : "unchanged", line, EXIT_OK
}

@(private)
run_archive :: proc(args: Args, allocator: mem.Allocator, captured := Capture_Hook{}, budget := packaging.MAX_ARCHIVE_BYTES) -> int {
	c, code := load_catalog(args.values[.Catalog], allocator)
	if code != EXIT_OK {
		return code
	}
	u, unit_err := packaging.find_unit(&c, args.values[.Unit])
	if unit_err != .None {
		return refuse(unit_err, args.values[.Unit])
	}
	target := host_target()
	if target not_in u.targets {
		return refuse(.Unsupported_Target, packaging.target_name(target))
	}
	version := args.values[.Version]
	expected, version_err := packaging.version_output(u, version, allocator)
	if version_err != .None {
		return refuse(version_err, "--version")
	}
	name, name_err := packaging.archive_name(u, version, target, allocator)
	if name_err != .None {
		return refuse(name_err, "--version")
	}

	members := make([dynamic]packaging.Member, allocator)
	// What the programs still to be read may hold together. A program over it is
	// refused before it is allocated.
	remaining := budget
	for list in ([2][]string{u.binaries, u.companions}) {
		for program in list {
			path, path_err := join_path({args.values[.Bin_Dir], "/", program}, allocator)
			if path_err != .None {
				return fail(fault_name(path_err), program)
			}
			data, fault := read_bounded(path, min(remaining, packaging.MAX_IMAGE_BYTES), true, allocator)
			if fault != .None {
				return fail(fault_name(fault), program)
			}
			if _, image_err := packaging.inspect_image(data, target); image_err != .None {
				return refuse(image_err, program)
			}
			remaining -= len(data)
			if _, append_err := append(&members, packaging.Member{name = program, data = data}); append_err != nil {
				return refuse(.Out_Of_Memory, program)
			}
		}
	}
	if captured.call != nil {
		captured.call(captured.data)
	}

	// Every program passed the image check before any of them is started. What is
	// started and what is archived are the captured bytes, so the input directory
	// is not read again. The stage is private to this user and apart from both.
	guarded := [2]string{args.values[.Bin_Dir], args.values[.Out_Dir]}
	stage, stage_fault := stage_open(args.workspace, guarded[:], members[:], allocator, captured)
	if stage_fault != .None {
		return fail(fault_name(stage_fault), args.workspace if args.workspace != "" else "TMPDIR")
	}
	if captured.staged != nil {
		captured.staged(captured.data, stage.path)
	}
	probe_fault := Fault.None
	probed := ""
	for program in u.binaries {
		launched, path_err := join_path({"./", program}, allocator)
		if path_err != .None {
			probe_fault, probed = path_err, program
			break
		}
		fault := run_version(&stage, launched, u.version_command, expected, allocator, captured)
		if fault != .None {
			probe_fault, probed = fault, program
			break
		}
	}
	// The stage is gone before anything is published, and the first failure wins.
	clean := stage_close(&stage)
	if probe_fault != .None {
		return fail(fault_name(probe_fault), probed)
	}
	if !clean {
		return fail(fault_name(.Cleanup), args.workspace)
	}

	data, archive_err := packaging.write_archive(u, target, members[:], allocator)
	if archive_err != .None {
		return refuse(archive_err, name)
	}
	// The archive first: a repeat after a crash finds it unchanged and adds the checksum.
	word, sum, published := publish_reported(args.values[.Out_Dir], name, data, false, allocator)
	if published != EXIT_OK {
		return published
	}
	sum_name, sum_name_err := join_path({name, ".sha256"}, allocator)
	if sum_name_err != .None {
		return fail(fault_name(sum_name_err), name)
	}
	if _, fault := publish(args.values[.Out_Dir], sum_name, transmute([]u8)sum, false, allocator); fault != .None {
		return fail(fault_name(fault), sum_name)
	}
	fmt.printf("archive\t%s\t%s\t%d\t%s\n", name, sum[:DIGEST_DIGITS], len(data), word)
	return EXIT_OK
}

@(private)
run_formula :: proc(args: Args, allocator: mem.Allocator) -> int {
	c, code := load_catalog(args.values[.Catalog], allocator)
	if code != EXIT_OK {
		return code
	}
	formula := args.values[.Formula]
	u, unit_err := packaging.formula_unit(&c, formula)
	if unit_err != .None {
		return refuse(unit_err, formula)
	}
	version := args.values[.Version]
	file, file_err := packaging.formula_file(formula, version, args.pinned, allocator)
	if file_err != .None {
		return refuse(file_err, "--version")
	}

	// Checksum, target and oldest macOS all come from the archive file itself.
	pins: [len(packaging.Target)]packaging.Pin
	count := 0
	for target in packaging.Target {
		if target not_in u.targets {
			continue
		}
		name, name_err := packaging.archive_name(u, version, target, allocator)
		if name_err != .None {
			return refuse(name_err, "--version")
		}
		path, path_err := join_path({args.values[.Dist], "/", name}, allocator)
		if path_err != .None {
			return fail(fault_name(path_err), name)
		}
		sum_path, sum_path_err := join_path({path, ".sha256"}, allocator)
		if sum_path_err != .None {
			return fail(fault_name(sum_path_err), name)
		}
		sum, sum_fault := read_bounded(sum_path, MAX_CHECKSUM_BYTES, false, allocator)
		if sum_fault != .None {
			return fail(fault_name(sum_fault), sum_path)
		}
		data, fault := read_bounded(path, packaging.MAX_ARCHIVE_BYTES, false, allocator)
		if fault != .None {
			return fail(fault_name(fault), path)
		}
		digest, sum_err := packaging.check_checksum(string(sum), name, data)
		if sum_err != .None {
			return refuse(sum_err, name)
		}
		min_os, archive_err := packaging.read_archive(u, target, data, allocator)
		if archive_err != .None {
			return refuse(archive_err, name)
		}
		pins[count] = {target = target, sha256 = digest, min_os = min_os}
		count += 1
	}

	text, render_err := packaging.render_formula(&c, formula, version, pins[:count], args.pinned, allocator)
	if render_err != .None {
		return refuse(render_err, file)
	}
	// Only the stable formula is ever replaced.
	word, sum, published := publish_reported(args.values[.Out_Dir], file, transmute([]u8)text, !args.pinned, allocator)
	if published != EXIT_OK {
		return published
	}
	fmt.printf("formula\t%s\t%s\t%d\t%s\n", file, sum[:DIGEST_DIGITS], len(text), word)
	return EXIT_OK
}

// Returns the exit status. Nothing here ends the process, so every temporary
// file and child is released before main exits.
run :: proc(argv: []string, allocator: mem.Allocator) -> int {
	args, subject, ok := parse_args(argv)
	if !ok {
		fmt.eprintf("noko-release: error: usage: %s\n%s", subject, USAGE)
		return EXIT_USAGE
	}
	if args.command == .Archive {
		args.workspace = os.get_env("TMPDIR", allocator)
	}
	switch args.command {
	case .Check: return run_check(args, allocator)
	case .Archive: return run_archive(args, allocator)
	case .Formula: return run_formula(args, allocator)
	}
	return EXIT_USAGE
}

main :: proc() {
	arena: virtual.Arena
	if err := virtual.arena_init_growing(&arena); err != nil {
		fmt.eprintln("noko-release: error: out_of_memory: arena")
		os.exit(EXIT_FAILED)
	}
	code := run(os.args[1:], virtual.arena_allocator(&arena))
	virtual.arena_destroy(&arena)
	os.exit(code)
}
