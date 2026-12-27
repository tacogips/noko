#+test
#+build darwin
package knowledgecli

// Apple's linker driver supplies the runtime but lacks this version marker.
when .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	source_asan_version_check :: proc "c" () {}
}
