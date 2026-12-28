// The same command parsers and consumers with TLS restricted to private
// recorded fixtures. The installed command has no path to this adapter.
package registry_driver

import "base:runtime"
import "core:crypto/cert_store"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import host "../../../odin/cmd/noko"
import github "../../../odin/connectors/github"
import transport "../../../odin/connectors/transport"
import node "../../../odin/nodecatalog/local"
import pkgcli "../../../odin/pkgcli"
import reg "../../../odin/pkgregistry"

Grant :: struct {host: string, port: u16}
Config :: struct {
	cwd, home: string,
	roots: []string,
	grants: []Grant,
	fault: string,
	race_from, race_to: string,
}
Fixture :: struct {
	setup: transport.Test_Setup,
	cancel: transport.Cancel,
	config: Config,
}
Body :: struct {
	sink: reg.Sink,
	fixture: ^Fixture,
}

die :: proc(message: string) -> ! {
	fmt.eprintln(message)
	os.exit(70)
}

receive :: proc(ctx: rawptr, bytes: []byte) -> bool {
	body := (^Body)(ctx)
	if body.fixture.config.fault == "mid-body" {
		transport.cancel(&body.fixture.cancel)
		return false
	}
	return body.sink.write(body.sink.ctx, bytes)
}

open_client :: proc(ctx: rawptr, client: ^transport.Client, hosts: []string, allocator: mem.Allocator) -> transport.Code {
	fixture := (^Fixture)(ctx)
	return transport.client_open(client, {hosts = hosts, test = &fixture.setup}, allocator)
}

fetch :: proc(ctx: rawptr, request: reg.Acquisition, sink: reg.Sink) -> string {
	fixture := (^Fixture)(ctx)
	body := Body{sink, fixture}
	result := github.fetch_registry_with(request, {receive, &body}, &fixture.cancel, open_client, fixture, runtime.heap_allocator())
	if result != .None {return transport.code_text(result)}
	switch fixture.config.fault {
	case "precommit":
		transport.cancel(&fixture.cancel)
	case "replace":
		if os.rename(fixture.config.race_from, fixture.config.race_to) != nil {die("fixture rename failed")}
	}
	return ""
}

stopped :: proc(ctx: rawptr) -> bool {
	return transport.cancelled(&(^Fixture)(ctx).cancel)
}

checkpoint :: proc(ctx: rawptr, point: reg.Index_Cut) -> bool {
	fixture := (^Fixture)(ctx)
	switch point {
	case .Before_Rename:
		if fixture.config.fault == "before-rename" {os.exit(74)}
	case .After_Rename:
		if fixture.config.fault == "after-rename" {os.exit(74)}
	case .Before_Sync:
		if fixture.config.fault == "parent-sync" {return false}
	}
	return true
}

main :: proc() {
	if len(os.args) < 4 {die("registry fixture usage")}
	data, err := os.read_entire_file(os.args[1], context.allocator)
	fixture: Fixture
	if err != nil || json.unmarshal(data, &fixture.config) != nil {die("registry fixture config")}
	config := &fixture.config
	roots: cert_store.Store
	cert_store.init(&roots)
	for path in config.roots {
		pem, read_err := os.read_entire_file(path, context.allocator)
		if read_err != nil || cert_store.append_pem(&roots, pem) != nil {die("registry fixture roots")}
	}
	grants, alloc := make([]transport.Test_Grant, len(config.grants))
	if alloc != nil {die("registry fixture memory")}
	for grant, i in config.grants {grants[i] = {grant.host, {127, 0, 0, 1}, grant.port, false}}
	fixture.setup = {
		grants = grants, roots = &roots,
		resolve = proc(_: rawptr, name: string, _: []transport.Address) -> int {
			fmt.eprintln("fixture resolved", name)
			return 0
		},
		dialed = proc(_: rawptr, _: transport.Address, port: u16) {
			fmt.eprintfln("dialed %d", port)
		},
	}
	if config.fault == "before" {transport.cancel(&fixture.cancel)}
	service := reg.Service{fetch = fetch, cancelled = stopped, ctx = &fixture, index_checkpoint = checkpoint}
	args := os.args[2:]
	switch args[0] {
	case "package":
		args = args[1:]
	case "workflow":
		if args[1] != "package" || len(args) < 3 {die("registry fixture route")}
		args = args[2:]
	case "node":
		os.exit(host.node_catalog_at(args[1], args[2:], node.Roots{config.cwd, config.home}, service = service))
	case: die("registry fixture route")
	}
	if host.package_store_claims(args[0]) {
		os.exit(host.package_store_process(args, service))
	}
	if !pkgcli.claims(args[0]) || !strings.has_prefix(config.cwd, "/") {die("registry fixture verb")}
	os.exit(pkgcli.process_main(args, service))
}
