package negative

import tp "../../../odin/topics"

// A topic revision is not the global order version.
main :: proc() {
	revision := tp.Revision(1)
	order: tp.Order_Version = revision
	_ = order
}
