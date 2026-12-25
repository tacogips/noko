#+test
#+build darwin
package main

import "core:testing"

@(test)
definition_public_flags_are_explicit_host_choices :: proc(t: ^testing.T) {
	compatible, ok := definition_serve_parse({"--read", "--source"})
	testing.expect(t, ok && !compatible.public_contract && compatible.caller.source && !compatible.caller.author)
	public, public_ok := definition_serve_parse({"--public-contract", "--read", "--source-file", "a=a.json", "--source-file", "b=b.json", "--allow-source-export"})
	testing.expect(t, public_ok && public.public_contract && public.allow_export && public.source_count == 2)
	for tail in ([5][]string {
		{"--public-contract"},
		{"--read", "--source-file", "a=a.json"},
		{"--read", "--allow-source-export"},
		{"--read", "--public-contract", "--source-file"},
		{"--read", "--public-contract", "--public-contract"},
	}) {
		_, admitted := definition_serve_parse(tail)
		testing.expect(t, !admitted)
	}
}
