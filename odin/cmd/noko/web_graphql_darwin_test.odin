#+test
#+build darwin
package main

import "core:mem"
import "core:strings"
import "core:testing"
import ins "../../instances"
import lw "../../localweb"
import wg "../../webgraphql"
import "../../webhost"

@(private = "file")
WEB_TEST_PORT :: 4100
@(private = "file")
WEB_TEST_STORE :: "/private/synthetic-store"
@(private = "file")
WEB_TEST_LIST :: `{"query":"{ workflowInstances { instances { identity } hasMore } }"}`

@(private = "file", thread_local)
web_test_reads: int
@(private = "file", thread_local)
web_test_error: ins.Error

@(private = "file")
web_test_read :: proc(target: ins.Target, op: ins.Operation, allocator: mem.Allocator) -> (result: ins.Result) {
	web_test_reads += 1
	result.allocator = allocator
	if web_test_error != .None {
		result.error = web_test_error
		return
	}
	items, err := make([]ins.Instance, 1, allocator)
	if err != nil {
		result.error = .Resource
		return
	}
	items[0].identity, _ = ins.text_make("nightly")
	items[0].profile, _ = ins.text_make(target.profile)
	items[0].revision = 3
	result.items = items
	return
}

@(private = "file")
web_test_attempt :: proc(length: int) -> (attempt: lw.Graphql_Attempt) {
	_ = lw.graphql_head(&attempt, true, u64(length), lw.graphql_cap(instance_limits().body_bytes))
	_ = lw.graphql_receive(&attempt, u64(length))
	_ = lw.graphql_dispatch(&attempt, true, true)
	return
}

// The caller deletes the returned text.
@(private = "file")
web_test_answer :: proc(t: ^testing.T, attempt: ^lw.Graphql_Attempt, query: string, store: string) -> string {
	request := webhost.Graphql_Request {
		body    = transmute([]u8)query,
		port    = WEB_TEST_PORT,
		store   = {root = store, scope = .User},
		profile = "default",
		attempt = attempt,
	}
	body, ok := web_graphql_answer(&request, web_test_read, context.allocator)
	testing.expect(t, ok)
	return string(body)
}

@(test)
web_graphql_without_a_grant_enters_no_store :: proc(t: ^testing.T) {
	web_test_reads, web_test_error = 0, .None
	attempt := web_test_attempt(len(wg.PROBE_REQUEST))
	sample := web_test_answer(t, &attempt, wg.PROBE_REQUEST, "")
	defer delete(sample)
	testing.expect_value(t, sample, `{"data":{"webProbe":{"port":4100,"instanceStore":false,"instances":null}}}`)
	testing.expect(t, wg.probe_valid(sample, WEB_TEST_PORT) && !wg.probe_valid(sample, WEB_TEST_PORT + 1))
	listing := web_test_attempt(len(WEB_TEST_LIST))
	refused := web_test_answer(t, &listing, WEB_TEST_LIST, "")
	defer delete(refused)
	testing.expect(t, strings.contains(refused, `"errors"`) && !strings.contains(refused, `"data":{`))
	testing.expect_value(t, web_test_reads, 0)
}

@(test)
web_graphql_grant_enters_the_store_once_per_attempt :: proc(t: ^testing.T) {
	web_test_reads, web_test_error = 0, .None
	attempt := web_test_attempt(len(wg.PROBE_REQUEST))
	sample := web_test_answer(t, &attempt, wg.PROBE_REQUEST, WEB_TEST_STORE)
	defer delete(sample)
	testing.expect_value(t, sample, `{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"nightly","revision":"3"}]}}}`)
	testing.expect(t, wg.probe_valid(sample, WEB_TEST_PORT))
	testing.expect_value(t, web_test_reads, 1)
	// The same attempt has spent its one read.
	again := web_test_answer(t, &attempt, wg.PROBE_REQUEST, WEB_TEST_STORE)
	defer delete(again)
	testing.expect(t, strings.contains(again, `"errors"`) && !strings.contains(again, "nightly"))
	testing.expect_value(t, web_test_reads, 1)
	listing := web_test_attempt(len(WEB_TEST_LIST))
	rows := web_test_answer(t, &listing, WEB_TEST_LIST, WEB_TEST_STORE)
	defer delete(rows)
	testing.expect_value(t, rows, `{"data":{"workflowInstances":{"instances":[{"identity":"nightly"}],"hasMore":false}}}`)
	testing.expect_value(t, web_test_reads, 2)
}

@(test)
web_graphql_refusals_and_failures_publish_no_data :: proc(t: ^testing.T) {
	web_test_reads, web_test_error = 0, .None
	documents := []string {
		`{"query":"mutation { deleteWorkflowInstance(identity: \"nightly\", ifRevision: \"3\") { removed } }"}`,
		`{"query":"{ __typename }"}`,
		`{"query":"{ webProbe { port } workflowInstances { hasMore } }"}`,
		`{"query":"{ a: webProbe { port } }"}`,
		`{"query":`,
	}
	for document in documents {
		attempt := web_test_attempt(len(document))
		body := web_test_answer(t, &attempt, document, WEB_TEST_STORE)
		defer delete(body)
		testing.expectf(t, strings.contains(body, `"errors"`) && !strings.contains(body, `"data":{`), "answered %s", document)
	}
	testing.expect_value(t, web_test_reads, 0)
	web_test_error = .IO
	attempt := web_test_attempt(len(wg.PROBE_REQUEST))
	failed := web_test_answer(t, &attempt, wg.PROBE_REQUEST, WEB_TEST_STORE)
	defer delete(failed)
	testing.expect(t, strings.contains(failed, `"data":null`) && !strings.contains(failed, "instances"))
	testing.expect_value(t, web_test_reads, 1)
	// An attempt the host did not dispatch is never answered.
	fresh: lw.Graphql_Attempt
	request := webhost.Graphql_Request{port = WEB_TEST_PORT, profile = "default", attempt = &fresh}
	body, ok := web_graphql_answer(&request, web_test_read, context.allocator)
	testing.expect(t, !ok && body == nil)
	testing.expect_value(t, web_test_reads, 1)
}
