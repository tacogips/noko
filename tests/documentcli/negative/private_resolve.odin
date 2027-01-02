package negative

// Only the shipped table resolves: resolving against a caller table is not public.
import catalog "../../../odin/connectors/catalog"

main :: proc() {
	storage: [1]string
	_ = catalog.resolve_table(nil, "x", 1, .None, .None, nil, {}, storage[:])
}
