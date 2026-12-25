#+build darwin
#+test
package main

import "core:strings"
import "core:testing"
import notion "../../connectors/notion"

// The token storage is wiped when a command returns, also from an early
// refusal, so nothing of it lasts into the report.
@(test)
notion_wipes_its_token_storage_before_it_reports :: proc(t: ^testing.T) {
	for args in ([][]string{{"--bogus"}, {"sendFileUpload"}, {"--help"}}) {
		buffer: [32]u8
		copy(buffer[:], "secret_canary_token_0123456789")
		out: notion.Sink
		defer strings.builder_destroy(&out.b)
		code, changed := notion_execute(args, buffer[:], &out)
		testing.expect_value(t, buffer, [32]u8{})
		testing.expect(t, !changed && strings.builder_len(out.b) > 0)
		testing.expect_value(t, code, args[0] == "--help" ? 0 : 2)
	}
}
