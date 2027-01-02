#+test
package webgraphql

import "core:testing"

@(private = "file")
EMPTY :: `{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[]}}}`
@(private = "file")
ONE :: `{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"nightly","revision":"3"}]}}}`
@(private = "file")
NONE :: `{"data":{"webProbe":{"port":4100,"instanceStore":false,"instances":null}}}`

@(test)
probe_accepts_only_the_exact_envelope :: proc(t: ^testing.T) {
	testing.expect_value(t, PROBE_REQUEST, `{"query":"{ webProbe { port instanceStore instances { identity revision } } }"}`)
	for body in ([]string{EMPTY, ONE, NONE}) {
		testing.expectf(t, probe_valid(body, 4100), "refused %s", body)
		testing.expectf(t, !probe_valid(body, 4101), "wrong port %s", body)
		testing.expect(t, !probe_valid(body[:len(body) - 1], 4100))
	}
	refused := []string {
		"",
		`{"data":null,"errors":[{"message":"Resolver failed"}]}`,
		ONE + " ",
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[]}},"errors":[]}`,
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":null}}}`,
		`{"data":{"webProbe":{"port":4100,"instanceStore":false,"instances":[]}}}`,
		`{"data":{"webProbe":{"port":4100,"port":4100,"instanceStore":true,"instances":[]}}}`,
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"a b","revision":"3"}]}}}`,
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"nightly","revision":"03"}]}}}`,
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"nightly","revision":"0"}]}}}`,
		`{"data":{"webProbe":{"port":4100,"instanceStore":true,"instances":[{"identity":"a","revision":"1"},{"identity":"b","revision":"1"}]}}}`,
	}
	for body in refused {
		testing.expectf(t, !probe_valid(body, 4100), "accepted %s", body)
	}
}
