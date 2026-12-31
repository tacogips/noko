package quotaquery_consumer

// Match the sanitizer compatibility shim in .agents/odin-safety/examples.
when .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	asan_version_mismatch_check :: proc "c" () {}
}
