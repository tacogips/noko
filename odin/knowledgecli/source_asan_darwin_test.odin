#+test
#+build darwin
package knowledgecli

// Apple's linker driver supplies the runtime but lacks this version marker.
// The standalone test build supplies it explicitly. Importing tests own
// their own marker.
when #config(KNOWLEDGECLI_SOURCE_ASAN_SHIM, false) && .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	source_asan_version_check :: proc "c" () {}
}
