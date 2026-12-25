#+build !darwin
package gmail

// Other platforms carry no transport and no store. Every route is refused.

import "core:strings"

Env :: struct {
	ctx: ^Context,
}

execute :: proc(env: ^Env, req: Request, out: ^strings.Builder) -> Status {
	if st := admit(env.ctx, req, false); st != .Ok {return st}
	return .Unimplemented
}
