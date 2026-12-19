package hub

import (
	"testing"
	"time"

	"github.com/tootio/waterhole/chat/service"
	"github.com/tootio/waterhole/chat/store"
)

func TestMessagesGoBeforeWhatIsNotImportant(t *testing.T) {
	now := time.Now()
	turns := newTurns()
	turns.now = func() time.Time { return now }
	busy, quiet := store.NewID(), store.NewID()
	goes := func(err error, want bool) {
		t.Helper()
		if (err == nil) != want {
			t.Errorf("got %v", err)
		}
	}

	goes(turns.take(busy), true)
	now = now.Add(time.Second)
	goes(turns.take(quiet), true)
	// A button of the busy one hears that it was too much. That doesn't put the busy
	// one in front of the quiet one.
	goes(turns.spare(), true)
	turns.spareResult(&service.Error{Kind: service.RateLimited, RetryAfter: 5 * time.Second})
	goes(turns.spare(), false)
	now = now.Add(6 * time.Second)
	goes(turns.take(quiet), true)

	// A message that was turned away goes first.
	turns.result(quiet, &service.Error{Kind: service.RateLimited, RetryAfter: 5 * time.Second})
	now = now.Add(6 * time.Second)
	goes(turns.spare(), false)
	goes(turns.take(quiet), true)
	goes(turns.spare(), true)

	// Unless nobody comes back for it.
	turns.result(quiet, &service.Error{Kind: service.RateLimited, RetryAfter: time.Second})
	now = now.Add(keepPlace + time.Second)
	goes(turns.spare(), true)
}
