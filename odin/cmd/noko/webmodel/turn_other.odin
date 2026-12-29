#+build !darwin
package webmodel

import web "../../../connectors/web"
import transport "../../../connectors/transport"

Owner :: struct {
	home: string,
	cancel: ^transport.Cancel,
	policy: proc(data: rawptr) -> bool,
	policy_data: rawptr,
}

host :: proc(o: ^Owner) -> web.Host {return {cancel = o.cancel}}
destroy :: proc(o: ^Owner) {o^ = {}}
