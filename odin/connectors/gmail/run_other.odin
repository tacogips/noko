#+build !darwin
package gmail

// Other platforms carry no transport and no store. Every route is refused.

import "core:os"
import "core:strings"

Env :: struct {
	ctx: ^Context,
}

execute :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	if st := admit(env.ctx, req, false); st != .Ok {return st}
	return .Unimplemented
}

process_main :: proc(args: []string) -> int {
	req, pst := parse(args)
	st := pst
	if pst == .Ok {
		env := Env{}
		b := strings.builder_make(context.temp_allocator)
		st = execute(&env, req, &b)
	}
	os.write_string(os.stdout, "{\"ok\":false,\"status\":\"")
	os.write_string(os.stdout, status_name(st))
	os.write_string(os.stdout, "\"}\n")
	return exit_code(st)
}
