// `noko apple`: arguments are checked in full before a process starts (A2).
package connector_apple

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import registry "../registry"

@(private)
HELP :: `usage: noko apple permissions status
       noko apple permissions request --domain calendar|reminders|notes|mail
       noko apple calendar sources
       noko apple calendar list
       noko apple calendar events [--source NAME] [--start TIME] [--end TIME] [--first N] [--after CURSOR]
       noko apple reminders list [--source NAME] [--start TIME] [--end TIME] [--first N] [--after CURSOR]
       noko apple notes accounts
       noko apple notes folders [--account ID]
       noko apple notes list --folder ID [--first N] [--after CURSOR]
       noko apple notes get --id ID
       noko apple notes search --query TEXT [--first N] [--after CURSOR]
       noko apple mail accounts
       noko apple mail mailboxes [--account ID]
       noko apple mail messages --mailbox ID [--first N] [--after CURSOR]
       noko apple mail get --id NUMBER
       noko apple --help
Reads Calendar, Reminders, Notes and Mail on this Mac and changes no data.
TIME is RFC 3339 with an offset. The text of an app is untrusted data.
Without --start or --end, events cover one year before and after now; reminders have no bound.
`

// The messages are literals without quotes or backslashes.
@(private)
render_failure :: proc(out: ^strings.Builder, f: Failure) {
	strings.write_string(out, `{"ok":false,"code":"`)
	strings.write_string(out, STATUS_ROWS[f.status].code)
	strings.write_string(out, `","message":"`)
	strings.write_string(out, f.message)
	strings.write_string(out, "\"}\n")
}

// Checks args, runs at most one script and appends one line to out. Returns the
// exit status.
run :: proc(sys: ^System, args: []string, out: ^strings.Builder) -> int {
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		render_failure(out, failure(.Memory))
		return STATUS_ROWS[.Memory].exit
	}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)

	r, problem := parse_arguments(args, sys.now, allocator)
	f := Failure{status = .Ok}
	switch {
	case problem == MEMORY_PROBLEM: f = failure(.Memory)
	case problem != "": f = {.Usage, problem}
	case r.help: strings.write_string(out, HELP)
	case: f = read(sys, &r, out, allocator)
	}
	if f.status != .Ok {render_failure(out, f)}
	return STATUS_ROWS[f.status].exit
}

// run, then writes the line to standard output; exit 5 when that fails.
process_main :: proc(sys: ^System, args: []string) -> int {
	out := strings.builder_make()
	defer strings.builder_destroy(&out)
	code: int
	if _, found := registry.find("apple"); found {
		code = run(sys, args, &out)
	} else {
		render_failure(&out, failure(.Platform))
		code = STATUS_ROWS[.Platform].exit
	}
	text := strings.to_string(out)
	for len(text) > 0 {
		n, err := os.write_string(os.stdout, text)
		if err != nil || n <= 0 {
			fmt.eprintln("noko apple: output failed")
			return 5
		}
		text = text[n:]
	}
	return code
}
