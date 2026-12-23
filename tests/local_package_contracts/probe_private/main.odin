// Must not compile. Every name below stays inside the adapter.
package main

// The alias matches the package name that the gate expects in each diagnostic.
import pkgcli "../../../odin/pkgcli"

main :: proc() {
	_ = pkgcli.parse_command
	_ = pkgcli.parse_json
	_ = pkgcli.decode_manifest
	_ = pkgcli.validate_package
	_ = pkgcli.capture_scope
	_ = pkgcli.run_init
}
