package main

// The escape digits are private: a consumer cannot overwrite them. Without the
// define this is the public control, which compiles. With it, the one private
// access does not.
import documentcli "../../../odin/documentcli"

PRIVATE :: #config(DOCUMENTCLI_PRIVATE_PROBE, false)

main :: proc() {
	_ = documentcli.JSON_SLACK
	when PRIVATE {
		_ = documentcli.HEX
	}
}
