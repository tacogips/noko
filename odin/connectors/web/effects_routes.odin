package connector_web

// The same parsed route tags select execution and let an offline description
// verify that its argument form reaches the intended route.
Route :: enum u8 {
	None, Fetch, Feed, Collect, Read, Stop, Rest_Get, Rest_Post, Rest_Put, Rest_Patch, Rest_Delete,
	Strategy_Show, Strategy_Apply, Strategy_Learn, Strategy_Update,
	Model_Apply, Model_Learn, Model_Update,
}

@(private)
command_route :: proc(c: Command) -> Route {
	switch c.rest.method {
	case .Get: return .Rest_Get
	case .Post: return .Rest_Post
	case .Put: return .Rest_Put
	case .Patch: return .Rest_Patch
	case .Delete: return .Rest_Delete
	case .Invalid:
	}
	switch c.strategy.action {
	case .Show: return .Strategy_Show
	case .Apply: return .Model_Apply if c.strategy.model else .Strategy_Apply
	case .Learn: return .Model_Learn if c.strategy.model else .Strategy_Learn
	case .Update: return .Model_Update if c.strategy.model else .Strategy_Update
	case .Invalid:
	}
	switch c.action {
	case .Collect: return .Collect
	case .Read: return .Read
	case .Stop: return .Stop
	case .None:
	}
	if c.help || c.url == "" {return .None}
	return .Feed if c.options.feed_only else .Fetch
}

// Runs the production CLI parser without accessing a client, store or host.
route_of :: proc(tail: []string) -> Route {
	c, ok := parse_arguments(tail)
	return command_route(c) if ok else .None
}
