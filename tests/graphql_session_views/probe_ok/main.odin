#+build darwin
package main

// The public session view surface of runhost and sessionview compiles for an
// outside caller.

import runhost "../../../odin/runhost"
import sv "../../../odin/sessionview"

main :: proc() {
	_ = runhost.session_view_read
	_ = runhost.view_code
	_ = runhost.Session_View{}
	_ = sv.admit
	_ = sv.may_read
	_ = sv.publication
	_ = sv.Query_Ctx{}
	_ = sv.Grant.Family
	_ = sv.Code.Ok
}
