package hub

import "sync"

// locks lets only one at a time change the same thing, without keeping those
// waiting who change another: a sign-in takes as long as its homeserver does.
type locks struct {
	mu   sync.Mutex
	held map[string]*heldLock
}

type heldLock struct {
	mu    sync.Mutex
	users int
}

// lock returns how to unlock.
func (l *locks) lock(name string) func() {
	l.mu.Lock()
	if l.held == nil {
		l.held = map[string]*heldLock{}
	}
	lock := l.held[name]
	if lock == nil {
		lock = &heldLock{}
		l.held[name] = lock
	}
	lock.users++
	l.mu.Unlock()

	lock.mu.Lock()
	return func() {
		lock.mu.Unlock()
		l.mu.Lock()
		defer l.mu.Unlock()
		if lock.users--; lock.users == 0 {
			delete(l.held, name)
		}
	}
}
