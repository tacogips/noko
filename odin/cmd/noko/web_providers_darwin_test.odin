#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import lw "../../localweb"
import pv "../../providers"
import ps "../../providers/store"
import "../../webdispatch"
import "../../webhost"
import gql "../../../vendor/odin-graphql/graphql"

@(private = "file")
launch :: proc(name: string, operands: ..string) -> (grant: webhost.Launch_Grant) {
	grant.name = name
	grant.count = copy(grant.operands[:], operands)
	return
}

@(private = "file")
accepted :: proc(grants: ..webhost.Launch_Grant) -> bool {
	owner := Web_Owner{root = "/private/synthetic-config", profile = "default"}
	p := new(Web_Providers)
	defer free(p)
	p.owner = &owner
	return web_providers_grants(p, grants)
}

@(test)
web_providers_grants_refuse_duplicates_missing_revisions_and_mixed_actors :: proc(t: ^testing.T) {
	list, show := launch("list"), launch("show")
	add := launch("add", "--expected-revision", "2")
	testing.expect(t, accepted(list, show, add))
	testing.expect(t, !accepted(list, list))
	testing.expect(t, !accepted(add, launch("update", "--expected-revision", "2")))
	testing.expect(t, !accepted(launch("add")))
	testing.expect(t, !accepted(launch("list", "--expected-revision", "2")))
	testing.expect(t, !accepted(launch("list", "--actor", "one"), launch("show", "--actor", "two")))
	testing.expect(t, !accepted(launch("configuration")))
}

@(test)
web_providers_domain_selects_only_the_granted_roots :: proc(t: ^testing.T) {
	owner := Web_Owner{root = "/private/synthetic-config", profile = "default"}
	p := new(Web_Providers)
	defer free(p)
	p.owner = &owner
	testing.expect(t, web_providers_grants(p, {launch("list"), launch("refresh", "--expected-revision", "1")}))
	domain, built := web_providers_domain(p)
	testing.expect(t, built)
	testing.expect_value(t, len(domain.queries), 2)
	testing.expect_value(t, len(domain.mutations), 1)
	testing.expect_value(t, domain.queries[0].root.name, "providers")
	testing.expect_value(t, domain.queries[1].root.name, "modelCatalog")
	testing.expect_value(t, domain.mutations[0].root.name, "refreshProviders")
	testing.expect_value(t, domain.mutations[0].scope, lw.Graphql_Scope.Operate)
}

// Fails every resolver allocation after the first left ones.
@(private = "file")
Reply_Fault :: struct {
	backing:       mem.Allocator,
	left, refused: int,
}

@(private = "file", thread_local)
reply_fault: Reply_Fault

@(private = "file", thread_local)
provider_resolver: gql.Resolve_Proc

@(private = "file")
reply_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	f := cast(^Reply_Fault)data
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			f.refused += 1
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The production resolver, with a failing reply arena on the executing pass.
@(private = "file")
failing_reply :: proc(host, principal: rawptr, kind: gql.Op_Kind, field: string, args: gql.Value, arena: mem.Allocator) -> (gql.Value, gql.Resolver_Error) {
	if webdispatch.sizing(principal) { return provider_resolver(host, principal, kind, field, args, arena) }
	reply_fault.backing = arena
	return provider_resolver(host, principal, kind, field, args, {reply_alloc, &reply_fault})
}

@(private = "file")
reply_live :: proc(ctx: rawptr) -> bool {
	return true
}

@(private = "file")
stored_revision :: proc(t: ^testing.T, root: string) -> (u64, bool) {
	loc, reason := provider_resolve(root, "default", PROVIDER_DEFAULT_ACTOR)
	if !testing.expect_value(t, reason, pv.Reason.None) { return 0, false }
	snap, err := new(pv.Snapshot)
	if !testing.expect(t, err == nil, "cannot allocate provider snapshot") { return 0, false }
	defer free(snap)
	if !testing.expect_value(t, ps.load(&loc, PROVIDER_DEFAULT_ACTOR, snap), pv.Reason.None) { return 0, false }
	return snap.revision, true
}

// One add on a fresh adopted root. The caller deletes the body.
@(private = "file")
add_provider :: proc(t: ^testing.T, left: int) -> (body: string, persisted, ok: bool) {
	buf: [posix.PATH_MAX]u8
	identity: Web_Identity
	root, created := web_fixture_create(t, buf[:], "/web-provider-XXXXXX", &identity)
	if !created { return "", false, false }
	defer web_fixture_remove(t, cstring(&buf[0]), identity, populated = true)
	if !web_fixture_adopt(t, root) { return "", false, false }

	owner, owner_err := new(Web_Owner)
	if !testing.expect(t, owner_err == nil, "cannot allocate web owner") { return "", false, false }
	defer free(owner)
	if !testing.expect(t, web_owner_open(owner, root, "default", context.allocator)) { return "", false, false }
	p, providers_err := new(Web_Providers)
	if !testing.expect(t, providers_err == nil, "cannot allocate web providers") { return "", false, false }
	defer free(p)
	p.owner = owner
	// The list grant supplies the query root that a schema requires.
	if !testing.expect(t, web_providers_grants(p, {launch("list"), launch("add", "--expected-revision", "0")})) { return "", false, false }
	domain, built := web_providers_domain(p)
	if !testing.expect(t, built) { return "", false, false }
	provider_resolver = domain.mutations[0].root.resolve
	domain.mutations[0].root.resolve = failing_reply
	d, dispatcher_err := new(webdispatch.Dispatcher)
	if !testing.expect(t, dispatcher_err == nil, "cannot allocate web dispatcher") { return "", false, false }
	defer free(d)
	if !testing.expect_value(t, webdispatch.register(d, domain), webdispatch.Register_Error.None) { return "", false, false }
	if !testing.expect_value(t, webdispatch.mount(d), gql.Config_Error.None) { return "", false, false }

	attempt: lw.Graphql_Attempt
	_ = lw.graphql_head(&attempt, true, 0, 8)
	_ = lw.graphql_dispatch(&attempt, true, true)
	request := `{"query":"mutation { saveProviderInstance(input: {instanceId: \"team\", driver: \"codex\"}) { provider { instanceId } } }"}`
	reply_fault = {left = left}
	if !testing.expect(t, web_owner_begin_request(owner, 4100, context.allocator)) { return "", false, false }
	response, answered := webdispatch.execute(d, {attempt = &attempt, scope = .Read, live = reply_live}, transmute([]u8)string(request), context.allocator)
	web_owner_end_request(owner)
	transferred := false
	defer if !transferred { gql.destroy_response(&response, context.allocator) }
	if !testing.expect(t, answered) { return "", false, false }
	revision, read := stored_revision(t, root)
	if !read { return "", false, false }
	transferred = true
	return string(response.body), revision != 0, true
}

@(test)
web_providers_lost_reply_after_commit_is_indeterminate :: proc(t: ^testing.T) {
	lost_after_commit, completed := 0, false
	for left := 0; left < 256 && !completed; left += 1 {
		body, persisted, ok := add_provider(t, left)
		if !ok { return }
		defer delete(body)
		if reply_fault.refused == 0 {
			completed = true
			testing.expectf(t, persisted && strings.has_prefix(body, `{"data":{"saveProviderInstance"`), "control %s", body)
		} else {
			testing.expectf(t, body == webdispatch.INDETERMINATE_REPLY, "allocation %d gave %s", left, body)
			if persisted { lost_after_commit += 1 }
		}
	}
	testing.expect(t, completed, "the sweep never reached a failure free run")
	testing.expect(t, lost_after_commit > 0, "no failure happened after the commit")
}
