package main

// Positive control: the public surface compiles.
import catalog "../../../odin/connectors/catalog"
import host "../../../odin/connectors/host"

main :: proc() {
	t := catalog.registration_table()
	_ = catalog.registration_validate(t[:])
	_ = host.apply
	_ = host.admit
	_ = host.decide_invoke
	_ = host.change_step
	_ = host.process_main
	_ = host.store_open
}
