package datastep

// noko/json-compose: the rendered payload object is the result.
@(private)
op_compose :: proc(w: ^Work, config: ^Value) -> (^Value, Reason) {
	payload, ok := member(config, "payload")
	if !ok {return nil, .Config}
	if payload.kind != .Object {return nil, .Shape}
	if payload.size > w.limits.value_bytes || payload.height > MAX_VALUE_DEPTH {return nil, .Limit}
	return payload, .None
}
