package hub

import (
	"errors"
	"sync"
	"time"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

// turns shares one account's allowance of messages between its channels.
// Homeservers count per account, so with a bot that many instances share, one
// instance's spam wave would otherwise use up everyone's.
//
// Nobody waits in here: Rails' few job threads are for all instances. A channel
// that comes too early is told when to come back, and then goes before those
// that had their turn after it.
type turns struct {
	mu        sync.Mutex
	now       func() time.Time
	notBefore time.Time
	served    map[store.ID]time.Time
	// Turned away, and since when.
	waiting map[store.ID]time.Time
}

const (
	// How long a place in the queue is kept for someone who doesn't come back.
	// Rails looks after each bot about every ten seconds.
	keepPlace = 45 * time.Second
	comeBack  = 5 * time.Second
	// When the service says to slow down, but not for how long.
	defaultPause = 30 * time.Second
	maxPause     = time.Hour
)

func newTurns() *turns {
	return &turns{now: time.Now, served: map[store.ID]time.Time{}, waiting: map[store.ID]time.Time{}}
}

func (t *turns) take(channel store.ID) error {
	t.mu.Lock()
	defer t.mu.Unlock()
	now := t.now()
	if wait := t.notBefore.Sub(now); wait > 0 {
		t.waiting[channel] = now
		return tooEarly(wait)
	}
	for other, since := range t.waiting {
		if now.Sub(since) > keepPlace {
			delete(t.waiting, other)
		} else if other != channel && t.served[other].Before(t.served[channel]) {
			t.waiting[channel] = now
			return tooEarly(comeBack)
		}
	}
	delete(t.waiting, channel)
	t.served[channel] = now
	return nil
}

// result looks at how it went: the service may have had enough.
func (t *turns) result(channel store.ID, err error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.pause(err) {
		t.waiting[channel] = t.now()
	}
}

// spare is for what isn't important. That goes when nobody else is waiting, and doesn't
// queue: it must not keep a message waiting, nor count as its channel's turn.
func (t *turns) spare() error {
	t.mu.Lock()
	defer t.mu.Unlock()
	now := t.now()
	if wait := t.notBefore.Sub(now); wait > 0 {
		return tooEarly(wait)
	}
	for _, since := range t.waiting {
		if now.Sub(since) <= keepPlace {
			return tooEarly(comeBack)
		}
	}
	return nil
}

func (t *turns) spareResult(err error) {
	t.mu.Lock()
	defer t.mu.Unlock()
	t.pause(err)
}

// pause tells whether the service has had enough. With the lock held.
func (t *turns) pause(err error) bool {
	var e *service.Error
	if !errors.As(err, &e) || e.Kind != service.RateLimited {
		return false
	}
	if e.RetryAfter <= 0 {
		e.RetryAfter = defaultPause
	}
	e.RetryAfter = min(e.RetryAfter, maxPause)
	t.notBefore = t.now().Add(e.RetryAfter)
	return true
}

func tooEarly(wait time.Duration) error {
	return &service.Error{Kind: service.RateLimited, Message: "The chat service asked us to slow down.", RetryAfter: wait}
}
