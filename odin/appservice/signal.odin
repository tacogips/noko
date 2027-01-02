// One waitable per service. Stop is sticky and wins over a notification.
package appservice

import "core:sync"
import "core:time"

Wake :: enum u8 {
	Timeout,
	Notified,
	Stopped,
}

Signal :: struct {
	mutex:             sync.Mutex,
	cond:              sync.Cond,
	stopped, notified: bool, // guarded by mutex
}

// Waits for a stop or a notification, at most timeout_ms (never negative), and
// takes the notification.
signal_wait :: proc(s: ^Signal, timeout_ms: int) -> Wake {
	start := time.tick_now()
	limit := time.Duration(max(timeout_ms, 0)) * time.Millisecond
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	for {
		if s.stopped {return .Stopped}
		if s.notified {
			s.notified = false
			return .Notified
		}
		left := limit - time.tick_since(start)
		if left <= 0 {return .Timeout}
		sync.cond_wait_with_timeout(&s.cond, &s.mutex, left)
	}
}

signal_notify :: proc(s: ^Signal) {
	sync.mutex_lock(&s.mutex)
	s.notified = true
	sync.cond_broadcast(&s.cond)
	sync.mutex_unlock(&s.mutex)
}

signal_stop :: proc(s: ^Signal) {
	sync.mutex_lock(&s.mutex)
	s.stopped = true
	sync.cond_broadcast(&s.cond)
	sync.mutex_unlock(&s.mutex)
}

signal_stopped :: proc(s: ^Signal) -> bool {
	sync.mutex_lock(&s.mutex)
	defer sync.mutex_unlock(&s.mutex)
	return s.stopped
}
