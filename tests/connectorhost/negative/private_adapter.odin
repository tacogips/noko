package main

// The release adapters are package private. odin check must fail on adapter_r1.
import host "../../../odin/connectors/host"

main :: proc() {
	_ = host.adapter_r1
}
