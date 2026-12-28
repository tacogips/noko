#+test
#+build darwin
package pkgstore_local

import "core:fmt"
import "core:testing"
import vmem "core:mem/virtual"
import archives "../../pkgarchive/testarchive"
import reg "../../pkgregistry"

@(private = "file")
Registry_Fault :: struct {
	wire: []byte,
	block: Step,
	calls: int,
}

@(private = "file")
registry_fault_fetch :: proc(ctx: rawptr, request: reg.Acquisition, sink: reg.Sink) -> string {
	f := (^Registry_Fault)(ctx)
	f.calls += 1
	if request.purpose != .Release || !sink.write(sink.ctx, f.wire) {return "fixture release stream failed"}
	return ""
}

@(private = "file")
registry_fault_cut :: proc(ctx: rawptr, step: Step, _: int) -> bool {
	return step != (^Registry_Fault)(ctx).block
}

@(private)
registry_fault_cases :: proc(t: ^testing.T) {
	f := fixture(t)
	defer fixture_destroy(f)
	context.allocator = vmem.arena_allocator(&f.arena)
	context.temp_allocator = context.allocator
	wire, built := archives.build({
		{name = MANIFEST_NAME, text = `{"name":"release","version":"1.0.0","workflowDirectory":"."}`},
		{name = DEFINITION_NAME, text = `{"id":"release"}`},
	}, nil)
	if !testing.expect(t, built) {return}
	put(t, f.env.cwd, ".noko/workflow-packages/registries.json",
	    `{"registries":[{"id":"main","url":"https://github.com/owner/repo"}]}`)
	put(t, f.env.home, ".noko/registries/main/registry-index.json",
	    fmt.aprintf(`{{"packages":[{{"name":"release","version":"1.0.0","directory":"packages/release","archiveURL":"https://github.com/owner/repo/releases/download/1.0.0/release-1.0.0.nokopkg","archiveSHA256":"%s"}}]}}`,
	                hex_sha256(wire)))
	control := Registry_Fault{wire = wire}
	services := SERVICES
	services.registry = {fetch = registry_fault_fetch, ctx = &control}
	options := Options{verb = .Install, target = "release", registry = "main", authorize_registry = true}
	prior, prior_rows := snapshot(f), rows(f)
	stages, listed := archive_stages()
	if !testing.expect(t, listed) {return}
	for cut in ([]Step{.Journal_Write, .Store_Sync, .Lock_Rename}) {
		control.block = cut
		control.calls = 0
		out := drive(f, options, probe = {&control, registry_fault_cut}, services = services)
		testing.expectf(t, out.code == 1 && control.calls == 1, "cut %v: %d %s", cut, out.code, out.err)
		after, complete := archive_stages()
		testing.expect(t, complete && after == stages, "release staging left behind")
		testing.expect(t, snapshot(f) == prior, "rollback preserves store")
		testing.expect(t, rows(f) == prior_rows, "rollback preserves database")
	}
	control.calls = 0
	out := drive(f, options, services = services)
	testing.expectf(t, out.code == 0 && control.calls == 1, "clean registry release: %d %s", out.code, out.err)
	testing.expect(t, exists(store_file(f, "release")))
}

