package main

import "base:runtime"
import "core:sync"
import "core:sys/posix"
import github "../../connectors/github"
import transport "../../connectors/transport"
import reg "../../pkgregistry"
import pkgcli "../../pkgcli"

registry_transfer :: proc(ctx: rawptr, request: reg.Acquisition, sink: reg.Sink) -> string {
	result := github.fetch_registry(request, sink, (^transport.Cancel)(ctx), allocator = runtime.heap_allocator())
	return "" if result == .None else transport.code_text(result)
}

registry_cancelled :: proc(ctx: rawptr) -> bool {
	return transport.cancelled((^transport.Cancel)(ctx))
}

registry_service :: proc(cancel: ^transport.Cancel = nil) -> reg.Service {
	return {fetch = registry_transfer, cancelled = registry_cancelled, ctx = cancel}
}

@(private)
registry_interrupt: transport.Cancel

@(private)
registry_stop :: proc "c" (_: posix.Signal) {
	transport.cancel(&registry_interrupt)
}

Registry_Signals :: struct {
	interrupt, terminate: proc "c" (_: posix.Signal),
	active: bool,
}

registry_grant_present :: proc(args: []string) -> bool {
	for arg in args {
		if arg == "--authorize-registry" {return true}
	}
	return false
}

registry_watch :: proc(args: []string) -> Registry_Signals {
	if !registry_grant_present(args) {return {}}
	sync.atomic_store(&registry_interrupt.flag, 0)
	return {posix.signal(.SIGINT, registry_stop), posix.signal(.SIGTERM, registry_stop), true}
}

registry_unwatch :: proc(watch: Registry_Signals) {
	if !watch.active {return}
	_ = posix.signal(.SIGINT, watch.interrupt)
	_ = posix.signal(.SIGTERM, watch.terminate)
}

package_query_main :: proc(args: []string) -> int {
	watch := registry_watch(args)
	defer registry_unwatch(watch)
	return pkgcli.process_main(args, registry_service(&registry_interrupt))
}
