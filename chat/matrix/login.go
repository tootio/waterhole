// Package matrix takes part in Matrix rooms with ordinary accounts, end-to-end
// encrypted.
package matrix

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"time"

	"github.com/rs/zerolog"
	"go.mau.fi/util/random"
	"maunium.net/go/mautrix"
	"maunium.net/go/mautrix/crypto"
	"maunium.net/go/mautrix/id"
	"maunium.net/go/mautrix/oauth"

	"github.com/tootio/waterhole/chat/netguard"
	"github.com/tootio/waterhole/chat/service"
)

const deviceName = "Waterhole"

type Provider struct {
	// Where this Waterhole is, shown on login pages.
	baseOfWaterhole string
	// Allows homeservers on this machine, for development and tests.
	local bool
	http  *http.Client
	log   zerolog.Logger
}

func New(waterholeURL string, local bool, log zerolog.Logger) *Provider {
	return &Provider{baseOfWaterhole: waterholeURL, local: local, http: netguard.Client(local), log: log}
}

func (p *Provider) userAgent() string { return "Waterhole (+" + p.baseOfWaterhole + ")" }

// secret is what makes a session: service.Account.Secret.
type secret struct {
	Server      string      `json:"server"`
	DeviceID    id.DeviceID `json:"device"`
	AccessToken string      `json:"access_token"`
	// The rest only where the homeserver has the new login.
	ClientID     string    `json:"client,omitempty"`
	RefreshToken string    `json:"refresh_token,omitempty"`
	ExpiresAt    time.Time `json:"expires_at,omitzero"`
	// Whether the account has vouched for this device.
	Verified bool `json:"verified"`
}

// pending is a login under way: service.Challenge.Pending.
type pending struct {
	Server      string      `json:"server"`
	RedirectURI string      `json:"redirect_uri,omitempty"`
	DeviceID    id.DeviceID `json:"device"`
	ClientID    string      `json:"client,omitempty"`
	Verifier    string      `json:"verifier,omitempty"`
	DeviceCode  string      `json:"device_code,omitempty"`
}

func (p *Provider) client(server string) (*mautrix.Client, error) {
	client, err := mautrix.NewClient(server, "", "")
	if err != nil {
		return nil, err
	}
	client.Client = p.http
	client.UserAgent = p.userAgent()
	client.Log = p.log
	// Rails and the hub decide when to try again.
	client.DefaultHTTPRetries = 0
	client.IgnoreRateLimit = true
	// A busy account's answer to the first sync has a few megabytes.
	client.ResponseSizeLimit = 64 << 20
	return client, nil
}

func (p *Provider) clientFor(s secret) (*mautrix.Client, error) {
	client, err := p.client(s.Server)
	if err != nil {
		return nil, err
	}
	client.DeviceID = s.DeviceID
	client.AccessToken = s.AccessToken
	if s.RefreshToken != "" {
		client.OAuthSetTokens(s.ClientID, s.RefreshToken, s.AccessToken, s.ExpiresAt)
	}
	// Whoever keeps the secret replaces this.
	client.SaveNewToken = func(context.Context, string, string, time.Time) error { return nil }
	return client, nil
}

// --- signing in --------------------------------------------------------------

func (p *Provider) Begin(ctx context.Context, req service.LoginRequest) (service.Challenge, error) {
	server, err := p.homeserver(ctx, req.Server)
	if err != nil {
		return service.Challenge{}, err
	}
	client, err := p.client(server)
	if err != nil {
		return service.Challenge{}, err
	}
	start := pending{Server: server, RedirectURI: req.RedirectURI, DeviceID: id.DeviceID("WATERHOLE" + strings.ToUpper(random.String(8)))}

	metadata, err := client.OAuthGetServerMetadata(ctx)
	switch {
	case err == nil && metadata != nil && req.RedirectURI != "":
		return p.beginBrowser(ctx, client, start)
	case err == nil && metadata != nil && metadata.DeviceAuthorizationEndpoint != "":
		return p.beginDevice(ctx, client, start)
	case err == nil && metadata != nil:
		return service.Challenge{}, service.NewError(service.Refused, "This homeserver has no sign-in for devices without a browser.")
	case service.Is(explain(err), service.RateLimited):
		return service.Challenge{}, explain(err)
	}
	// Homeservers that don't have it yet answer all sorts of things.
	return p.beginLegacy(ctx, client, start)
}

func (p *Provider) register(ctx context.Context, client *mautrix.Client, start *pending, grant oauth.GrantType) error {
	metadata := &oauth.ClientMetadata{
		ApplicationType: oauth.ApplicationTypeWeb, ClientName: deviceName, ClientURI: p.baseOfWaterhole + "/",
		GrantTypes:              []oauth.GrantType{grant, oauth.GrantTypeRefreshToken},
		TokenEndpointAuthMethod: oauth.AuthMethodNone,
	}
	if start.RedirectURI != "" {
		metadata.RedirectURIs = []string{start.RedirectURI}
		metadata.ResponseTypes = []oauth.ResponseType{oauth.ResponseTypeCode}
	}
	registered, err := client.OAuthRegisterClient(ctx, metadata)
	if err != nil {
		return explain(err)
	}
	start.ClientID = registered.ClientID
	return nil
}

func scopes(device id.DeviceID) oauth.ScopeList {
	return oauth.ScopeList{oauth.ScopeOpenID, oauth.ScopeClientAPI, oauth.ScopeDevice(device)}
}

func (p *Provider) beginBrowser(ctx context.Context, client *mautrix.Client, start pending) (service.Challenge, error) {
	if err := p.register(ctx, client, &start, oauth.GrantTypeAuthorizationCode); err != nil {
		return service.Challenge{}, err
	}
	page, err := client.OAuthGetAuthorizationURL(ctx, oauth.GetAuthorizationURLParams{
		ClientID: start.ClientID, RedirectURI: start.RedirectURI, ResponseMode: oauth.ResponseModeQuery, Scopes: scopes(start.DeviceID),
	})
	if err != nil {
		return service.Challenge{}, explain(err)
	}
	start.Verifier = page.CodeVerifier
	// The library's state is the time and a counter, which can be guessed.
	challenge := service.Challenge{Method: service.MethodBrowser, State: rand32()}
	if challenge.URL, err = withState(page.URL, challenge.State); err != nil {
		return challenge, err
	}
	return p.challenge(challenge, start)
}

func (p *Provider) beginDevice(ctx context.Context, client *mautrix.Client, start pending) (service.Challenge, error) {
	if err := p.register(ctx, client, &start, oauth.GrantTypeDeviceCode); err != nil {
		return service.Challenge{}, err
	}
	code, err := client.OAuthGenerateDeviceCode(ctx, oauth.GenerateDeviceCodeParams{ClientID: start.ClientID, Scopes: scopes(start.DeviceID)})
	if err != nil {
		return service.Challenge{}, explain(err)
	}
	start.DeviceCode = code.DeviceCode
	page := code.VerificationURIComplete
	if page == "" {
		page = code.VerificationURI
	}
	return p.challenge(service.Challenge{Method: service.MethodDevice, URL: page, Code: code.UserCode}, start)
}

// beginLegacy is for homeservers without the new login.
func (p *Provider) beginLegacy(ctx context.Context, client *mautrix.Client, start pending) (service.Challenge, error) {
	flows, err := client.GetLoginFlows(ctx)
	if err != nil {
		return service.Challenge{}, explain(err)
	}
	has := func(kind mautrix.AuthType) bool {
		return slices.ContainsFunc(flows.Flows, func(flow mautrix.LoginFlow) bool { return flow.Type == kind })
	}
	var challenge service.Challenge
	if has(mautrix.AuthTypeSSO) && start.RedirectURI != "" {
		challenge.Method = service.MethodBrowser
		// This kind of login carries none of its own.
		challenge.State = rand32()
		back, err := withState(start.RedirectURI, challenge.State)
		if err != nil {
			return challenge, err
		}
		challenge.URL = client.BuildURLWithQuery(mautrix.ClientURLPath{"v3", "login", "sso", "redirect"}, map[string]string{"redirectUrl": back})
	}
	if has(mautrix.AuthTypePassword) {
		challenge.Method = service.MethodPassword
	}
	if challenge.Method == "" {
		return challenge, service.NewError(service.Refused, "This homeserver offers no sign-in that Waterhole knows.")
	}
	return p.challenge(challenge, start)
}

func rand32() string { return random.String(32) }

func withState(address, state string) (string, error) {
	parsed, err := url.Parse(address)
	if err != nil {
		return "", err
	}
	query := parsed.Query()
	query.Set("state", state)
	parsed.RawQuery = query.Encode()
	return parsed.String(), nil
}

func (p *Provider) challenge(challenge service.Challenge, start pending) (service.Challenge, error) {
	if challenge.URL != "" && !p.webURL(challenge.URL) {
		return service.Challenge{}, service.NewError(service.Refused, "The homeserver's login page has no https:// address.")
	}
	var err error
	challenge.Pending, err = json.Marshal(start)
	return challenge, err
}

func (p *Provider) Finish(ctx context.Context, state []byte, answer service.Answer, identity service.IdentityFunc) (service.SignedIn, error) {
	var start pending
	if err := json.Unmarshal(state, &start); err != nil {
		return service.SignedIn{}, err
	}
	client, err := p.client(start.Server)
	if err != nil {
		return service.SignedIn{}, err
	}
	s, err := p.exchange(ctx, client, start, answer)
	if err != nil {
		return service.SignedIn{}, err
	}
	name, err := p.look(ctx, s, identity)
	if err != nil {
		cleanup, cancel := context.WithTimeout(context.WithoutCancel(ctx), 10*time.Second)
		defer cancel()
		p.signOut(cleanup, s)
		return service.SignedIn{}, err
	}
	data, err := json.Marshal(s)
	return service.SignedIn{Name: name, Server: start.Server, Secret: data}, err
}

// exchange gets tokens for what the sign-in came back with.
func (p *Provider) exchange(ctx context.Context, client *mautrix.Client, start pending, answer service.Answer) (secret, error) {
	s := secret{Server: start.Server, DeviceID: start.DeviceID, ClientID: start.ClientID}
	began := time.Now()
	var tokens *oauth.TokenResponse
	var err error
	switch {
	case start.DeviceCode != "":
		tokens, err = client.OAuthPollDeviceCode(ctx, oauth.PollDeviceCodeParams{ClientID: start.ClientID, DeviceCode: start.DeviceCode})
		if errors.Is(err, mautrix.ErrOAuthAuthorizationPending) || errorCode(err) == "slow_down" {
			return s, service.ErrWaiting
		}
	case start.ClientID != "":
		tokens, err = client.OAuthExchangeToken(ctx, oauth.ExchangeTokenParams{
			ClientID: start.ClientID, RedirectURI: start.RedirectURI, Code: answer.Code, CodeVerifier: start.Verifier})
	default:
		return p.exchangeLegacy(ctx, client, s, answer)
	}
	if e := explain(err); service.Is(e, service.SignedOut, service.Refused, service.Unprocessable) {
		return s, service.NewError(service.Refused, "The sign-in was declined or took too long. Please start again.")
	} else if e != nil {
		return s, e
	}
	if tokens.AccessToken == "" {
		return s, service.NewError(service.Unavailable, "The homeserver's answer made no sense.")
	}
	s.AccessToken, s.RefreshToken = tokens.AccessToken, tokens.RefreshToken
	s.ExpiresAt = began.Add(tokens.ExpiresIn.Duration)
	return s, nil
}

func (p *Provider) exchangeLegacy(ctx context.Context, client *mautrix.Client, s secret, answer service.Answer) (secret, error) {
	login := &mautrix.ReqLogin{DeviceID: s.DeviceID, InitialDeviceDisplayName: deviceName}
	if answer.Token != "" {
		login.Type, login.Token = mautrix.AuthTypeToken, answer.Token
	} else {
		login.Type, login.Password = mautrix.AuthTypePassword, answer.Password
		login.Identifier = mautrix.UserIdentifier{Type: mautrix.IdentifierTypeUser, User: strings.TrimSpace(answer.User)}
	}
	response, err := client.Login(ctx, login)
	if e := explain(err); service.Is(e, service.SignedOut, service.Refused, service.Unprocessable) {
		if answer.Token != "" {
			return s, service.NewError(service.Refused, "The sign-in was declined or took too long. Please start again.")
		}
		return s, service.NewError(service.Refused, "The homeserver did not accept this user name and password.")
	} else if e != nil {
		return s, e
	}
	s.AccessToken, s.DeviceID = response.AccessToken, response.DeviceID
	return s, nil
}

// look finds out whose account it is, and whether the bot may have it.
func (p *Provider) look(ctx context.Context, s secret, identity service.IdentityFunc) (string, error) {
	// Not renewing them: nobody would save the new ones.
	s.RefreshToken = ""
	client, err := p.clientFor(s)
	if err != nil {
		return "", err
	}
	who, err := client.Whoami(ctx)
	if err != nil {
		return "", explain(err)
	}
	if !strings.HasPrefix(string(who.UserID), "@") || who.DeviceID != s.DeviceID {
		return "", service.NewError(service.Unavailable, "The homeserver did not say whose account this is.")
	}
	master, err := masterKey(ctx, client, who.UserID)
	if err != nil || master == "" {
		return string(who.UserID), err
	}
	// Someone's app has set the account up. Taking it over would lock them out of
	// their encrypted messages, and their app could speak for the bot.
	ours, err := identity(ctx, string(who.UserID))
	if err != nil {
		return "", err
	}
	if known, err := readIdentity(ours); err != nil || known == nil || known.MasterKey.PublicKey() != master {
		return "", service.NewError(service.Refused,
			string(who.UserID)+" is already used in an app like Element. Make a new account just for the bot, and don't sign in to it elsewhere first.")
	}
	return string(who.UserID), nil
}

// masterKey is an account's public identity as the homeserver has it, or empty.
func masterKey(ctx context.Context, client *mautrix.Client, user id.UserID) (id.Ed25519, error) {
	keys, err := client.QueryKeys(ctx, &mautrix.ReqQueryKeys{DeviceKeys: map[id.UserID]mautrix.DeviceIDList{user: {}}})
	if err != nil {
		return "", explain(err)
	}
	for _, key := range keys.MasterKeys[user].Keys {
		return key, nil
	}
	return "", nil
}

func readIdentity(identity []byte) (*crypto.CrossSigningKeysCache, error) {
	if len(identity) == 0 {
		return nil, nil
	}
	var seeds crypto.CrossSigningSeeds
	if err := json.Unmarshal(identity, &seeds); err != nil {
		return nil, err
	}
	keys, err := seeds.Decode()
	return &keys, err
}

func (p *Provider) SignOut(ctx context.Context, data []byte) error {
	var s secret
	if err := json.Unmarshal(data, &s); err != nil {
		return err
	}
	return p.signOut(ctx, s)
}

func (p *Provider) signOut(ctx context.Context, s secret) error {
	client, err := p.clientFor(s)
	if err != nil {
		return err
	}
	if s.RefreshToken != "" {
		err = client.OAuthRevokeToken(ctx)
	} else {
		_, err = client.Logout(ctx)
	}
	if err = explain(err); service.Is(err, service.SignedOut) {
		return nil
	}
	return err
}

func errorCode(err error) string {
	var answer mautrix.HTTPError
	if errors.As(err, &answer) && answer.RespError != nil {
		return answer.RespError.ErrCode
	}
	return ""
}
