#+test
#+build darwin
package webcli

import "core:crypto/sha2"
import "core:encoding/base64"
import "core:strings"
import "core:testing"

@(test)
ordinary_host_document_contains_packed_bytes_and_exact_csp_tokens :: proc(t: ^testing.T) {
	document := browser_document()
	if !testing.expect(t, document.body == #load("browser.html", string), "mount the packed document verbatim") {return}
	testing.expect(t, 0 < len(document.body) && len(document.body) <= 15_360)

	blocks := [?]struct {open, close, token: string} {
		{"<script>", "</script>", document.script_csp},
		{"<style>", "</style>", document.style_csp},
	}
	for block in blocks {
		testing.expect_value(t, strings.count(document.body, block.open), 1)
		testing.expect_value(t, strings.count(document.body, block.close), 1)
		_, open_tag, after_open := strings.partition(document.body, block.open)
		inner, close_tag, _ := strings.partition(after_open, block.close)
		if !testing.expect(t, open_tag != "" && close_tag != "" && inner != "") {continue}

		hash: sha2.Context_256
		digest: [32]u8
		sha2.init_256(&hash)
		sha2.update(&hash, transmute([]u8)inner)
		sha2.final(&hash, digest[:])
		prefix :: "sha256-"
		token: [len(prefix) + 44]u8
		copy(token[:], prefix)
		encoded, err := base64.encode_into_buf(token[len(prefix):], digest[:])
		if !testing.expect(t, err == nil && len(encoded) == 44) {continue}
		testing.expectf(t, block.token == string(token[:]), "incorrect token for %s", block.open)
	}
}
