package main

// producer ROOT RUN_ID SCENARIO writes one synthetic review run and exits 0.
// The open-run scenarios exit from inside the fixture barrier.

import "core:os"
import "core:reflect"
import "core:strconv"
import fixture "../fixture"

main :: proc() {
	if len(os.args) != 4 { os.exit(2) }
	id, id_ok := strconv.parse_u64_of_base(os.args[2], 10)
	scenario, known := reflect.enum_from_name(fixture.Scenario, os.args[3])
	if !id_ok || !known { os.exit(2) }
	_, ok := fixture.produce(os.args[1], id, scenario)
	if !ok { os.exit(1) }
}
