#+build !darwin
package main

import web "../../connectors/web"

@(private)
web_main :: proc(args: []string) -> int {
	return web.process_main(args)
}
