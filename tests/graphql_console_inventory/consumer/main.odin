package main

// An external consumer of odin/consolegraphql. It composes the descriptors into
// its own schema and reads through production GraphQL execution.

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import cgql "noko:consolegraphql"
import cv "noko:consoleview"
import gql "../../../vendor/odin-graphql/graphql"

Consumer :: struct {
	principal: u8,
	reads:     int,
	items:     [1]cgql.Instance_View,
}

principal_of :: proc(ctx: rawptr) -> rawptr { return &(cast(^Consumer)ctx).principal }
granted :: proc(ctx: rawptr) -> bool { return true }
check :: proc(ctx: rawptr, allowed: bool) -> gql.Decision { return .Allow if allowed else .Deny }
dispatch :: proc(ctx: rawptr) -> bool { return true }
done :: proc(ctx: rawptr, ok: bool) -> bool { return ok }

read :: proc(ctx: rawptr, request: cgql.Request, arena: mem.Allocator) -> (cgql.View, bool) {
	c := cast(^Consumer)ctx
	c.reads += 1
	c.items[0] = {
		definition = cv.Definition{id = "one", workflow_id = "w"},
		observed = cv.Observed{status = "stopped", detail = "no active generation"},
		scope = "user",
		workflow_scope = "user",
	}
	return {profile = "local", revision = 1, items = c.items[:], has_more = request.limit == 1}, true
}

expect :: proc(ok: bool, what: string) {
	if !ok {
		fmt.eprintln("consumer failed:", what)
		os.exit(1)
	}
}

main :: proc() {
	consumer: Consumer
	host := cgql.Host{version = .V2, ctx = &consumer, principal = principal_of, granted = granted, check = check, dispatch = dispatch, read = read, done = done}
	schema: cgql.Schema
	cgql.schema_init(&schema, .V2, cgql.resolve)
	types: [cgql.TYPE_COUNT]gql.Type_Def
	queries: [cgql.QUERY_COUNT]gql.Root
	type_count, query_count: int
	expect(!cgql.register(&schema, types[:2], &type_count, queries[:], &query_count), "capacity")
	expect(type_count == 0 && query_count == 0, "capacity changed the destination")
	expect(cgql.register(&schema, types[:], &type_count, queries[:], &query_count), "register")
	expect(!cgql.register(&schema, types[:], &type_count, queries[:], &query_count), "collision")
	expect(type_count == cgql.TYPE_COUNT && query_count == cgql.QUERY_COUNT, "counts")

	server, err := gql.mount({types = types[:type_count], queries = queries[:query_count]}, cgql.authorize, &host, gql.default_limits())
	expect(err == .None, "mount")
	body := `{"query":"{ consoleInstances(limit: 1) { hasMore items { id scope } } }"}`
	response, exec := gql.execute_single_json(&server, &consumer.principal, transmute([]u8)body, gql.default_limits())
	expect(exec == .None && strings.contains(string(response.body), `{"hasMore":true,"items":[{"id":"one","scope":"user"}]}`), "answer")
	gql.destroy_response(&response, context.allocator)
	other: u8
	response, exec = gql.execute_single_json(&server, &other, transmute([]u8)body, gql.default_limits())
	expect(exec == .None && !strings.contains(string(response.body), `"one"`), "foreign principal")
	gql.destroy_response(&response, context.allocator)
	expect(consumer.reads == 1, "a refused call was read")
	fmt.println("consumer ok")
}
