#+build !darwin
package main

@(private)
service_child_platform :: proc(opts: Service_Child_Options) -> int {
	return service_refuse("unavailable")
}
