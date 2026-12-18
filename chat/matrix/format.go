package matrix

import (
	"html"
	"strings"

	"maunium.net/go/mautrix/event"
	"maunium.net/go/mautrix/id"

	"github.com/tootio/waterhole/chat/service"
)

const hint = "React with ✅ or 👍 to approve, ❌ or 👎 to reject, or reply with approve or reject."

func format(message service.Message) *event.MessageEventContent {
	// Mentions says who is pinged, and that nobody else is: an applicant named @room
	// in a card wakes no one.
	content := &event.MessageEventContent{MsgType: event.MsgText, Mentions: &event.Mentions{}}
	switch {
	case message.Card != nil:
		formatCard(content, message.Card)
	case message.ReplyTo != nil:
		to := message.ReplyTo
		content.MsgType = event.MsgNotice
		// Addressed to them: a thread under a card is easily missed.
		content.Body = to.Sender + ": " + message.Text
		content.Mentions.UserIDs = []id.UserID{id.UserID(to.Sender)}
		if to.Thread != "" {
			content.RelatesTo = (&event.RelatesTo{}).SetThread(id.EventID(to.Thread), id.EventID(to.Thread))
		} else {
			content.RelatesTo = (&event.RelatesTo{}).SetReplyTo(id.EventID(to.EventID))
		}
	default:
		content.Body = message.Text
		if message.URL != "" {
			content.Body += " " + message.URL
			content.Format = event.FormatHTML
			content.FormattedBody = html.EscapeString(message.Text) + "<br>" + link(message.URL)
		}
	}
	return content
}

func formatEdit(messageID string, message service.Message) *event.MessageEventContent {
	content := format(message)
	// What apps show that don't know edits. The library cuts it short, and with it
	// the outcome and the link.
	whole := "* " + content.Body
	content.SetEdit(id.EventID(messageID))
	content.Body = whole
	return content
}

func link(url string) string {
	return `<a href="` + html.EscapeString(url) + `">Open in Waterhole</a>`
}

func formatCard(content *event.MessageEventContent, card *service.Card) {
	text := []string{card.Title}
	rich := []string{"<strong>" + html.EscapeString(card.Title) + "</strong>"}
	for _, row := range card.Rows {
		text = append(text, row[0]+": "+row[1])
		rich = append(rich, html.EscapeString(row[0])+": "+strings.ReplaceAll(html.EscapeString(row[1]), "\n", "<br>"))
	}
	text = append(text, card.URL)
	rich = append(rich, link(card.URL))
	for _, note := range append(append([]string{}, card.Notes...), hint) {
		text = append(text, note)
		rich = append(rich, "<em>"+html.EscapeString(note)+"</em>")
	}
	content.Body = strings.Join(text, "\n")
	content.Format = event.FormatHTML
	content.FormattedBody = strings.Join(rich, "<br>")
}

// withoutQuote: older clients repeat what they reply to, each line after a ">".
func withoutQuote(body string) string {
	lines := strings.Split(body, "\n")
	quoted := 0
	for quoted < len(lines)-1 && strings.HasPrefix(lines[quoted], ">") {
		quoted++
	}
	if quoted > 0 && quoted < len(lines)-1 && lines[quoted] == "" {
		quoted++
	}
	return strings.Join(lines[quoted:], "\n")
}
