package negative

// The same shape through the public surface compiles.
import catalog "../../../odin/connectors/catalog"

main :: proc() {
	storage: [1]string
	r := catalog.resolve("noko.document.convert", 1, .Convert_Request, .Markdown, nil, {}, storage[:])
	_ = r.refusal
	d, _ := catalog.at(0)
	_ = d.id
}
