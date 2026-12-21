package negative

// Request identity is a closed tag, not a method string.
import catalog "../../../odin/connectors/catalog"

main :: proc() {
	storage: [1]string
	_ = catalog.resolve("noko.document.convert", 1, "convert", .Markdown, nil, {}, storage[:])
}
