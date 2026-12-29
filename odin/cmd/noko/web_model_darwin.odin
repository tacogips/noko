#+build darwin
package main

import "core:sync"
import "core:sys/posix"
import web "../../connectors/web"
import transport "../../connectors/transport"
import "./webmodel"

@(private)
web_stop: transport.Cancel

@(private)
web_interrupt :: proc "c" (sig: posix.Signal) {
	sync.atomic_store(&web_stop.flag, 1)
}

@(private)
web_broken_pipe :: proc "c" (sig: posix.Signal) {}

@(private)
web_main :: proc(args: []string) -> int {
	if len(args) == 0 || (args[0] != "rest" && args[0] != "strategy") {return web.process_main(args)}
	sync.atomic_store(&web_stop.flag, 0)
	prior_int := posix.signal(.SIGINT, web_interrupt)
	prior_term := posix.signal(.SIGTERM, web_interrupt)
	prior_pipe := posix.signal(.SIGPIPE, web_broken_pipe)
	defer posix.signal(.SIGINT, prior_int)
	defer posix.signal(.SIGTERM, prior_term)
	defer posix.signal(.SIGPIPE, prior_pipe)
	owner := webmodel.Owner{home = process_home(), cancel = &web_stop}
	defer webmodel.destroy(&owner)
	return web.process_main(args, webmodel.host(&owner))
}
