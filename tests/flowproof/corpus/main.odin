package main

import "core:fmt"
import "core:os"

main :: proc() {
	output: [4096]byte
	root, root_err := os.lookup_env(output[:], "RAVEN_OUTPUT_DIR")
	if root_err != nil {
		fmt.eprintfln("flowproof corpus: RAVEN_OUTPUT_DIR: %v", root_err)
		os.exit(1)
	}
	scope: [4096]byte
	scoped, scope_err := os.lookup_env(scope[:], "FLOWPROOF_CORPUS_DIR")
	if scope_err == .Env_Var_Not_Found {
		scoped = ""
	} else if scope_err != nil || scoped == "" {
		fmt.eprintln("flowproof corpus: invalid FLOWPROOF_CORPUS_DIR")
		os.exit(1)
	}
	if !record_corpus(os.args[1:], root, scoped) {
		os.exit(1)
	}
}
