#+build !darwin
package main

import "core:os"
import operator "../../operator"
import args "subscriptionargs"

subscription_main :: proc(route: args.Route, tail: []string) -> int {
	_, action := args.parse(tail)
	if route == .Listing || (route == .Leaf && action == .Help) {
		storage: [SUBSCRIPTION_VALUE_LIMIT]u8
		text: []u8
		ok: bool
		if route == .Listing {
			text, ok = operator.render_queries(storage[:])
		} else {
			text, ok = operator.render_query(.Subscription_Usage, storage[:])
		}
		if !ok {return 1}
		n, err := os.write(os.stdout, text)
		return 0 if err == nil && n == len(text) else 1
	}
	if route == .Usage || action == .Usage {
		_, err := os.write(os.stderr, transmute([]u8)"noko ai subscription-usage: usage\n")
		return 2 if err == nil else 1
	}
	_, _ = os.write(os.stderr, transmute([]u8)"noko ai subscription-usage: unsupported\n")
	return 1
}
