// Must not compile. The observer internals are private to the reader.
package main

import dsl "../../../odin/doctorstorage/local"

main :: proc() {
	dsl.observe_into(nil, dsl.Request{})
}
