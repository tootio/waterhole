package hub

import (
	"regexp"
	"strings"

	"github.com/tootio/waterhole/chat/service"
)

// What people can say to a bot. Rails reads it again and decides what comes of it
// (Chat::Interaction); this is so that the rest of their conversation goes
// nowhere.
var (
	connectCommand = regexp.MustCompile(`(?i)^!?connect\s+\d{1,18}-[0-9a-z]{1,32}$`)
	linkCommand    = regexp.MustCompile(`(?i)^!?link\s+\d{1,18}-[0-9a-z]{1,32}$`)
	decision       = regexp.MustCompile(`(?i)^(approve|accept|reject)$`)
)

var reactions = map[string]bool{"✅": true, "❌": true}

// Reactions come with or without it.
const variationSelector = "️"

type command int

const (
	nothing command = iota
	connects
	links
	decides
)

// parse tidies up the event's text, too.
func parse(event *service.Event) command {
	if event.Kind == service.Reaction {
		event.Text = strings.ReplaceAll(event.Text, variationSelector, "")
		if event.Target != "" && reactions[event.Text] {
			return decides
		}
		return nothing
	}
	event.Text = strings.TrimSpace(event.Text)
	switch {
	case connectCommand.MatchString(event.Text):
		return connects
	case !event.Protected:
		// Channels are in encrypted rooms only, so this was not sent by anyone's app.
		return nothing
	case linkCommand.MatchString(event.Text):
		return links
	case event.Target != "" && decision.MatchString(event.Text):
		return decides
	}
	return nothing
}
