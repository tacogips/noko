package negative

// The descriptor table is private: a consumer cannot read or replace it.
import catalog "../../../odin/connectors/catalog"

main :: proc() {
	_ = catalog.TABLE
}
