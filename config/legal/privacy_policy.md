# Privacy Policy

> **THIS IS EXAMPLE TEXT.** It ships with Waterhole as a starting point and is not
> legal advice. It describes what the software actually does, which should make it
> a useful skeleton — but the legal framing, your lawful basis, and your retention
> periods are yours to determine.
> Run `bin/rails waterhole:legal:install` to copy it into your legal directory
> (`WATERHOLE_LEGAL_DIR`, default `storage/legal`) and edit it there; this
> template is only shown until you do.

## Who is responsible

**[OPERATOR NAME]**, **[POSTAL ADDRESS]**, **[EMAIL]**.

Note the split of responsibility: for the personal data of **applicants**, the
Mastodon instance is the controller and this deployment processes that data on the
instance's behalf. For the personal data of **moderators** signing in here, this
deployment is the controller.

## What this service processes, and why

### About people applying to join a Mastodon instance

Mirrored from the instance's own admin API so moderators can review them:

- username, display name, profile note, avatar URL and profile URL
- **email address**, and the domain part separately
- the most recent **IP address** Mastodon recorded for the account, the country
  and network operator (ASN) derived from it, and whether the address belongs to
  Apple's iCloud Private Relay or to a Tor relay
- the mail servers of the email domain (its public MX records and their
  addresses) and the mail provider derived from them
- the free-text reason given for wanting to join
- locale, signup time, whether the address was confirmed, whether the account
  is frozen, and whether the account was created through an app rather than the
  website
- the moderators' notes and decision about the application

This is used for one purpose: deciding whether to admit the applicant. It is not
used for advertising, profiling beyond that decision, or automated rejection.
Automated flags are advisory only — a person makes every decision.

### Cross-instance signals

If an instance opts in and we approve it, this service can tell its moderators
that the same email address or the same signup network is currently in use on
**another** instance that has also opted in. This is reciprocal: an instance only
sees this if it also contributes. Email addresses are compared as keyed hashes,
never shared in the clear, and only the other instance's **domain** is shown — never its applicants'
details. In the same way, a fingerprint of the reason for joining (never the
text) is compared to find near-identical reasons, and the email domain, the
pattern of the username and the language are compared to find bursts of similar
signups from different networks. These fingerprints and patterns are deleted
together with the application they are derived from (see Retention).

Matches include applicants who have already been approved, until their data is
deleted (see Retention). Because each instance's server supplies its own
registrations, an administrator of a participating instance could misuse the
signal to find out whether a particular address or network has been used to join
another participating instance. Participating instances agree in our terms not to
do this, and we end the participation of any that does, but we cannot technically
prevent it.

### About moderators

Mastodon account identifier, username, display name, avatar, role, when you last
signed in, an access token issued by your own instance, session records
including IP address and browser user agent, and when you consented to which
version of this policy.

Moderators are asked for their consent right after first signing in, and again
whenever this privacy policy changes; until they agree they can only read the
legal pages. Declining signs them out and deletes their record, or anonymises
it where their notes or decisions are part of an instance's records.

> **Optional — keep this paragraph only if you set `WATERHOLE_VAPID_PUBLIC_KEY`;
> otherwise delete it together with this note.**

Moderators can choose to receive push notifications about their queue. For each
browser they enable, we store the address and keys that its vendor's push service
issued for it, and their notification settings including a time zone. We do not
track whether a moderator is using the service at the time. Turning notifications
off for a browser deletes its address and keys immediately. The settings stay until
the moderator's record is deleted or anonymised as above, which deletes them too.

> **Optional — keep the next two paragraphs only if you set `WATERHOLE_CHAT_BOTS`;
> otherwise delete them together with this note.**

Moderators can link an account on a chat service to decide on applications from
their team's chat room. We then store that account's identifier until they unlink
it, the chat bot is removed, or the moderator's record is deleted or anonymised as
above. To link it, they post a one-time code, valid for at most 15 minutes, which
their browser keeps in the `_waterhole_session` cookie. While a bot is connected,
this service reads new messages in its room to find codes and decisions. It stores
those, with their sender, until it has dealt with them, for at most a day, and no
other messages. The bot's access tokens and encryption keys are encrypted at rest.

Whether or not they linked an account, a connected bot posts a moderator's name with
each decision they make on an application it posted. That message stays in the room
until the application is deleted, also when the moderator's record is deleted before.

## Cookies

This service sets up to three cookies, all first-party. The first two are needed
for it to work; the third is set only if you ask for it. None is used for
tracking, analytics or advertising, and nothing is stored in your browser's
local storage.

| Cookie | What it holds | How long it lasts |
|---|---|---|
| `_waterhole_session` | Protection against forged form submissions, one-off status messages, and short-lived sign-in state (a random value that ties the Mastodon login back to your browser, and the page to return to afterwards) | Until you close your browser |
| `session_id` | A reference to your sign-in, set only once you have signed in | Until you sign out, after 24 hours without use, or at the latest 7 days after signing in |
| `recent_instances` | Only if you tick "Remember this instance in this browser" when signing in: the domains of up to five Mastodon instances you chose to remember, so the sign-in page can offer them again | 90 days after your last sign-in. Signing in without the tick, or **Forget** on the sign-in page, removes an entry sooner |

## Retention

An application is deleted **[N] days** after it is decided (here or directly in
Mastodon) or withdrawn, with everything
about it: the applicant's data, the moderators' notes, the automated flags and
the decision. Only the Mastodon account's numeric ID is kept, while the
instance uses this service, so that the application is not imported again
while the instance still lists it as pending. The instance's moderators can also purge an application earlier, with
the same effect. An application that is never decided is kept for as long as it
is pending on its instance. If the instance stops using this service and does
not return within 14 days, all its applications are deleted, together with the
stored account IDs.

A moderator's record is kept while their instance uses this service. If the
instance stops (its authorisation is removed or blocked, or it does not accept
changed terms in time) and does not return within 14 days, the record is
deleted along with the instance's applications.

Server logs are deleted after **[N] days**.

## Storage and security

Access tokens and email addresses are encrypted at rest. Access requires both DNS
authorisation from the instance administrator and a Mastodon login with
permission to manage users on that instance.

## Your rights

Depending on where you live you may have rights of access, rectification, erasure,
restriction, portability and objection. **Applicants should contact their Mastodon
instance first** — it is the controller for that data. For moderator data, or if
your instance directs you here, contact us at **[EMAIL]**.

The moderators of the instance an applicant applied to can also purge the
application from this service at any time: it is then deleted straight away, as
described under Retention, and not imported again. That does not change
anything on the Mastodon instance itself.

You also have the right to lodge a complaint with a data protection supervisory
authority: **[YOUR SUPERVISORY AUTHORITY]**.

## Third parties

IP geolocation uses public-domain datasets downloaded from a third party, and we
also download Apple's list of iCloud Private Relay addresses and the Tor
Project's list of Tor relays. Your IP address is **not** sent to any of them —
every lookup happens on our own server.

> **Optional — keep this paragraph only if you set `WATERHOLE_VAPID_PUBLIC_KEY`;
> otherwise delete it together with this note.**

A push notification reaches a moderator's browser through the push service of
that browser's vendor (Apple, Google, Mozilla or Microsoft), which sees your
browser's push address and when a message was sent, and so may learn that this
service sent you one. The message itself is encrypted, and contains only a count
such as "2 new registrations are waiting": no applicant's data and no instance name.

> **Optional — keep the next three paragraphs only if you set `WATERHOLE_CHAT_BOTS`;
> otherwise delete them together with this note.**

An instance can connect a chat bot that posts new applications to a chat room of
its moderators: each applicant's username, the country of their IP address and our
automated flags, and, if the instance turned it on, the email address, the IP
address with its network, and the reason for joining. It also posts who approved or
rejected the application. Of cross-instance signals, only how many there are and
how serious is posted, such as "other herds: 1 warning", never which signal or which
instance. Everyone in the room can read the messages, without signing in here.

The messages are end-to-end encrypted. The chat servers of the bot and of the people
in the room pass them on and store them without being able to read them. They can
see who is in the room, when someone posts, and reactions, and so that a
moderator approved or rejected something, but not whose application it was. The
instance chooses these servers, not we. [If you share a bot with your instances
(`waterhole:chat:login`), add: Unless it connects an account of its own, the bot's
server is NAME OF THE HOMESERVER, run by WHO RUNS IT.]

When an application is deleted here, we ask the chat server to delete the messages
about it. We cannot make sure that it, other servers taking part in the room or the
people in it keep no copies, and we can no longer ask once the instance has removed
the bot, shut it out of its account or the room, or stopped using this service.

> **Optional — keep this paragraph only if you set `SENTRY_DSN`; otherwise
> delete it together with this note.**

When something in this service breaks, a technical error report is sent to
**[ERROR TRACKER, e.g. "Sentry (Functional Software, Inc.)" or "our own
GlitchTip server"]** so that we can fix it. A report says where in the software
the error happened and which page or background task was running. It is
configured not to include applicants' email addresses, IP addresses, reasons for
joining or moderators' notes, and it does not identify the signed-in moderator;
cookies, form contents and search terms are removed before it is sent. Reports
are kept for **[N] days**.

_Last updated: [DATE]_
