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

// What each reaction decides.
var reactions = map[string]string{"✅": "approve", "❌": "reject", "👍": "approve", "👎": "reject"}

// Reactions come with or without a variation selector, and thumbs in any skin
// tone.
var decoration = regexp.MustCompile(`[\x{FE0F}\x{1F3FB}-\x{1F3FF}]`)

type command int

const (
	nothing command = iota
	connects
	links
	decides
	// Aimed at one of the bot's messages, but not a command.
	unclear
)

// parse tidies up the event's text, too.
func parse(event *service.Event) command {
	if event.Kind == service.Reaction {
		event.Text = decoration.ReplaceAllString(event.Text, "")
		switch {
		case event.Target == "":
			return nothing
		case reactions[event.Text] != "":
			return decides
		}
		return unclear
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
	case event.ReplyTo != "":
		return unclear
	}
	return nothing
}
