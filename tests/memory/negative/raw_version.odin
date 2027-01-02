// Must not compile. A revision version is a typed unsigned integer, not a string.
package probe

import memory "../../../odin/memory"

main :: proc() {
	r := memory.Revision{}
	r.version = "one"
}
