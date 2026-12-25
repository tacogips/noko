// The options of `noko mesh serve` with an agent, and the runner that
// odin/meshserve drives. The agent options are those of `noko send`.
package meshagent

import delegate "../delegate"

Request :: struct {
	launch:     delegate.Launch_Request,
	max_drones: int,
}

// Stands in for the task text, which every accepted task brings itself.
@(private)
PLACEHOLDER :: "task"

// args is argv after "mesh". Only the agent form is claimed.
claims :: proc(args: []string) -> bool {
	if len(args) == 0 || args[0] != "serve" {return false}
	for a in args[1:] {
		if a == "--agent" || a == "--authorize-launch" {return true}
	}
	return false
}

@(private)
usage_message :: proc(u: delegate.Usage) -> string {
	switch u {
	case .None, .Invalid: return "invalid mesh option"
	case .Authorize_Required: return "--authorize-launch is required"
	case .Agent_Required: return "--agent and --executable are required"
	case .Unsupported_Agent: return "this agent runs no tools and cannot take a task"
	case .Home_Required: return "--home is required for this agent"
	case .Home_Refused: return "--home is not used by this agent"
	}
	return "invalid mesh option"
}

@(private)
drone_count :: proc(text: string) -> (int, bool) {
	if len(text) != 1 || text[0] < '1' || int(text[0] - '0') > delegate.MAX_ACTIVE {return 0, false}
	return int(text[0] - '0'), true
}

// args is argv after "serve". The strings of the request borrow from args. An
// empty problem admits it.
parse :: proc(args: []string) -> (req: Request, problem: string) {
	invalid :: "invalid mesh option"
	rest := make([dynamic]string, context.temp_allocator)
	if _, err := append(&rest, PLACEHOLDER); err != nil {return {}, "out of memory"}
	max_drones := 1
	seen_max := false
	for i := 0; i < len(args); i += 1 {
		name := args[i]
		switch name {
		case "--authorize-launch":
			if _, err := append(&rest, name); err != nil {return {}, "out of memory"}
		case "--agent", "--executable", "--home", "--model", "--access", "--working-dir", "--deadline-ms":
			if i + 1 >= len(args) {return {}, invalid}
			if _, err := append(&rest, name, args[i + 1]); err != nil {return {}, "out of memory"}
			i += 1
		case "--max-drones":
			if seen_max || i + 1 >= len(args) {return {}, invalid}
			count, ok := drone_count(args[i + 1])
			if !ok {return {}, "--max-drones must be 1 to 4"}
			max_drones, seen_max = count, true
			i += 1
		case:
			return {}, invalid
		}
	}
	command, usage, _ := delegate.parse_send(rest[:])
	if usage != .None {return {}, usage_message(usage)}
	launch, is_launch := command.(delegate.Launch_Request)
	if !is_launch {return {}, invalid}
	launch.text = ""
	return {launch, max_drones}, ""
}
