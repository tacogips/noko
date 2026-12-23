// Must not compile. Every name below stays inside the adapter.
package main

// The alias matches the package name that the gate expects in each diagnostic.
import pkgcli "../../../odin/pkgcli"

main :: proc() {
	_ = pkgcli.parse_workflow_args
	_ = pkgcli.workflow_decode
	_ = pkgcli.unsupported_key
	_ = pkgcli.semantic_problem
	_ = pkgcli.read_manifest_file
	_ = pkgcli.lacks_algorithm
}
