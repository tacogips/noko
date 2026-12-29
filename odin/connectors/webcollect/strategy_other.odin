#+build !darwin
package webcollect

strategy_read :: proc(home, key, source: string, read: ^Strategy_Read) -> (Strategy, Decision) {
	return {}, .Unsupported
}

strategy_save :: proc(home: string, expected: ^Strategy_Read, rule: Strategy, h := Observer{}) -> Decision {
	return .Unsupported
}
