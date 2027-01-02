package appdecide

// What the resident window scope does at one turn.

Phase :: enum u8 {
	Idle,
	Live,
	Draining,
	Ended,
}

Intents :: struct {
	open, close, quit: bool,
}

Act :: enum u8 {
	Wait,
	Open,
	Focus,
	Close,
	Quit,
}

// left holds the intents that wait for a later turn; everything else is used up.
decide_turn :: proc "contextless" (phase: Phase, i: Intents) -> (act: Act, left: Intents) {
	if i.quit {return .Quit, {}}
	switch phase {
	case .Idle:
		return .Open if i.open else .Wait, {}
	case .Live:
		if i.close {return .Close, {}}
		return .Focus if i.open else .Wait, {}
	case .Draining, .Ended:
		return .Wait, {open = i.open}
	}
	return .Wait, {}
}
