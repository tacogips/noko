#+build darwin
#+test
package runhost

// Apple ships a compatible ASan runtime without this version marker.
when .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	verified_prefix_asan_version :: proc "c" () {}
}
