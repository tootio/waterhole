package matrix

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"time"

	"maunium.net/go/mautrix"

	"github.com/tootio/waterhole/chat/netguard"
	"github.com/tootio/waterhole/chat/service"
)

// explain turns what the library returns into a *service.Error.
func explain(err error) error {
	var known *service.Error
	var answer mautrix.HTTPError
	switch {
	case err == nil:
		return nil
	case errors.As(err, &known):
		return err
	case errors.Is(err, netguard.ErrBlocked):
		return service.NewError(service.Unavailable, "The homeserver is not on the public internet.")
	case errors.As(err, &answer) && answer.Response != nil:
		return explainAnswer(answer)
	}
	var timeout net.Error
	if errors.Is(err, context.DeadlineExceeded) || errors.As(err, &timeout) && timeout.Timeout() {
		return service.NewError(service.Unavailable, "The homeserver took too long to answer.")
	} else if errors.As(err, &answer) {
		return service.NewError(service.Unavailable, "No connection to the homeserver.")
	}
	// Of the library, or the database: not the owner's to read.
	return fmt.Errorf("matrix: %w", err)
}

func explainAnswer(answer mautrix.HTTPError) error {
	status := answer.Response.StatusCode
	if status == http.StatusTooManyRequests {
		return &service.Error{Kind: service.RateLimited, Message: "The homeserver asked us to slow down.", RetryAfter: retryAfter(answer)}
	}
	if answer.RespError == nil {
		// Without an error code it wasn't the homeserver but something in front of
		// it, whose opinion is worth a retry.
		return service.NewError(service.Unavailable, fmt.Sprintf("The homeserver answered with HTTP %d.", status))
	}
	code := cut(answer.RespError.ErrCode, 60)
	said := fmt.Sprintf("%s (HTTP %d)", code, status)
	switch {
	case status == http.StatusUnauthorized, code == "invalid_grant", code == "M_USER_DEACTIVATED":
		return service.NewError(service.SignedOut, "The homeserver signed the bot out. Sign it in again.")
	case code == "M_RESOURCE_LIMIT_EXCEEDED":
		// Full or closed for now, which has nothing to do with the bot.
		return service.NewError(service.Unavailable, "The homeserver answered "+said+".")
	case status == http.StatusForbidden:
		return service.NewError(service.Refused, "The homeserver does not let the bot do this: "+said+".")
	case status == http.StatusNotFound:
		return service.NewError(service.NotFound, "The homeserver answered "+said+".")
	case status == http.StatusBadRequest, status == http.StatusRequestEntityTooLarge:
		return service.NewError(service.Unprocessable, "The homeserver answered "+said+".")
	}
	return service.NewError(service.Unavailable, "The homeserver answered "+said+".")
}

func retryAfter(answer mautrix.HTTPError) time.Duration {
	if seconds, err := strconv.Atoi(answer.Response.Header.Get("Retry-After")); err == nil && seconds >= 0 {
		return max(time.Duration(min(seconds, 86400))*time.Second, time.Second)
	}
	if answer.RespError != nil {
		if ms, ok := answer.RespError.ExtraData["retry_after_ms"].(float64); ok && ms >= 0 {
			return max(time.Duration(min(ms, 86400_000))*time.Millisecond, time.Second)
		}
	}
	return 0
}
