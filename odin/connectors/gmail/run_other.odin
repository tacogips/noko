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

collect :: proc(env: ^Env, req: Request) -> (Collection_Report, Status) {
	if !collection_request_valid(req) {return {}, .Invalid}
	if env == nil {return {}, .Denied}
	return {}, admit(env.ctx, req, false)
}
