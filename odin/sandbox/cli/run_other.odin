#+build !darwin
package sandbox_cli

import "core:fmt"

// args are the words after `sandbox run`. Only the parse and the usage work
// here; nothing is ever started.
process_main :: proc(args: []string) -> int {
	o: Options
	defer destroy(&o)
	problem := parse(args, &o)
	if problem.text != "" {
		fmt.eprintfln("%s%s", problem.text, problem.detail)
		fmt.eprintln(USAGE_LINE)
		return 2
	}
	if o.help {
		fmt.println(USAGE)
		return 0
	}
	message := refusal_before_start(&o)
	if message == "" {message = "sandbox policy blocked: Seatbelt requires macOS"}
	fmt.eprintfln("sandbox error: %s", message)
	return 125
}
