package documentocr_operands

import "core:mem"
import "../spec"

process_options :: proc(body: string, a: mem.Allocator) -> (out: Node, ok: bool) {
	if body == "" {return {kind = .Object}, true}
	root := parse(body, a) or_return
	if !only(root, {"skipHumanReview", "fieldMask", "processOptions", "labels", "imagelessMode"}) {return {}, false}
	for key, i in root.keys {
		item := root.items[i]
		switch key {
		case "skipHumanReview", "imagelessMode":
			if item.kind != .Bool {return {}, false}
		case "fieldMask":
			if item.kind != .String || len(item.text) > 4096 {return {}, false}
		case "labels":
			if item.kind != .Object || len(item.keys) > 64 {return {}, false}
			for label, index in item.keys {
				if !spec.segment(label) || item.items[index].kind != .String ||
				   len(item.items[index].text) > 63 {return {}, false}
			}
		case "processOptions":
			// Page selectors can narrow the cost only within the same document.
			if !only(item, {"fromStart", "fromEnd", "individualPageSelector"}) || len(item.keys) > 1 {return {}, false}
			for selector, index in item.keys {
				if selector == "individualPageSelector" {
					pages_object := item.items[index]
					pages := member(pages_object, "pages") or_return
					if !only(pages_object, {"pages"}) || pages.kind != .Array ||
					   len(pages.items) == 0 || len(pages.items) > 1000 {return {}, false}
					for page in pages.items {
						n := spec.decimal(page.text) or_return
						if page.kind != .Number || n == 0 || n > 2147483647 {return {}, false}
					}
				} else {
					n := natural(item, selector) or_return
					if n == 0 || n > 2147483647 {return {}, false}
				}
			}
		}
	}
	return root, true
}
