package connector_web

import "core:strings"
import store "../webcollect"

@(private)
Strategy_Output :: struct {
	key, source, kind, field: string,
	revision: u64,
	sample_count: int,
}

@(private)
render_strategy :: proc(out: ^strings.Builder, s: store.Strategy) -> Status {
	kinds := [store.Rule_Kind]string{.Invalid = "", .Feed = "feed", .Json_Field = "json-field", .Visible_Links = "visible-links", .Model = "model"}
	return render_data(out, Strategy_Output{s.key, s.source, kinds[s.kind], s.field, s.revision, s.count})
}

@(private)
Item :: struct {
	url, title: string,
	published_at: Maybe(string),
}

@(private)
Items :: struct {
	values: [store.STRATEGY_ITEMS]Item,
	count: int,
}

@(private)
Items_Output :: struct {
	items: []Item,
	untrusted: bool,
	notice: string,
}

@(private)
render_items :: proc(out: ^strings.Builder, items: []Item) -> Status {
	return render_data(out, Items_Output{items, true, NOTICE})
}
