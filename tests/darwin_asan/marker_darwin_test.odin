#+test
#+build darwin
package darwin_asan

// Apple's ASan runtime lacks the version marker Odin references. Share one
// export across Darwin test packages that can be compiled into the same binary.
when .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	asan_version_mismatch_check :: proc "c" () {}
}
