#+test
package flowplan

import "core:strings"
import "core:mem"
import "core:testing"

@(private)
NATIVE_BEGIN :: `{"format":"noko-plan-2","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"},{"id":"p","kind":"native","native":`
@(private)
NATIVE_END :: `}],"steps":[{"id":"s","nodeId":"s"},{"id":"p","nodeId":"p"}],"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"p"}}]}`

@(test)
native_compiler_closed_and_opt_in :: proc(t: ^testing.T) {
	for raw in ([7]string{
		`{"op":"public.search","query":" example ","providers":["bing-rss","bing-rss"],"max_providers":1}`,
		`{"op":"public.page","url":"https://example.org/","timeoutMs":1000}`,
		`{"op":"public.page","url":"https://example.org/","headers":[]}`,
		`{"op":"public.page","op":"public.page","url":"https://example.org/"}`,
		`{"op":"custom.op","url":"https://example.org/"}`,
		`{"op":"public.search","query":"x","credentialEnvironment":"UNAPPROVED"}`,
		`{"op":"public.search","query":"x","providers":[]}`,
	}) {
		source, problem := strings.concatenate({NATIVE_BEGIN, raw, NATIVE_END}, context.allocator)
		testing.expect(t, problem == nil)
		defer delete(source)
		plan, d := compile(transmute([]u8)source, nil, context.allocator)
		defer release(&plan)
		if !strings.contains(raw, "timeoutMs") && !strings.contains(raw, "max_providers") {
			testing.expect(t, d.code != .None && plan == nil)
			continue
		}
		testing.expect_value(t, d.code, Code.None)
		if plan == nil {continue}
		testing.expect_value(t, admit(&plan, {roles = {.Compute}}).code, Code.Denied)
		testing.expect_value(t, admit(&plan, {roles = {.Compute}, kinds = {.Native}}).code, Code.None)
		sum, ok := summary(&plan)
		testing.expect(t, ok && sum.natives == 1 && sum.plugins == 0)
		op, view, typed := native(&plan, 1)
		testing.expect(t, typed)
		switch row in view {
		case Google_Service_View, Gmail_View: testing.expect(t, false, "public fixture lowered as a connector")
		case Public_Search_View:
			testing.expect(t, op == .Public_Search && row.query == "example" && row.provider_count == 1)
		case Public_Page_View:
			testing.expect(t, op == .Public_Page && row.url == "https://example.org/" && row.timeout_ms == 1000)
		case Home_View:
			testing.expect(t, false, "public control returned Home Assistant operands")
		}
	}
}

@(test)
native_compile_allocation_failures_are_atomic :: proc(t: ^testing.T) {
	source := NATIVE_BEGIN + `{"op":"public.page","url":"https://example.org/","blockedHosts":["blocked.example"]}` + NATIVE_END
	audit: Compile_Allocation_Audit
	a := mem.Allocator{procedure = compile_audit_allocator, data = &audit}
	plan, d := compile(transmute([]u8)source, nil, a)
	testing.expect(t, plan != nil && d.code == .None)
	release(&plan)
	testing.expect_value(t, audit.live, 0)
	for failure in 1..=audit.attempts {
		control := Compile_Allocation_Audit{fail_at = failure}
		check := mem.Allocator{procedure = compile_audit_allocator, data = &control}
		failed, reason := compile(transmute([]u8)source, nil, check)
		testing.expect(t, failed == nil && reason.code == .Out_Of_Memory)
		release(&failed)
		testing.expect_value(t, control.live, 0)
	}
}
