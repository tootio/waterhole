//go:build matrixserver

package main

import (
	"io"
	"net/http"
	"net/http/cookiejar"
	"net/url"
	"regexp"
	"strings"
)

var csrf = regexp.MustCompile(`name="csrf" value="([^"]+)"`)

// signInAt is someone with a browser: signs in and allows what the page asks.
func signInAt(c check, page, code, name string) {
	c.Helper()
	jar, _ := cookiejar.New(nil)
	browser := &http.Client{Jar: jar}
	read := func(res *http.Response, err error) (string, *url.URL) {
		c.Helper()
		if err != nil {
			c.Fatal(err)
		}
		defer res.Body.Close()
		body, _ := io.ReadAll(res.Body)
		if res.StatusCode >= 400 {
			c.Fatalf("%s: %s", res.Request.URL, body)
		}
		return string(body), res.Request.URL
	}
	body, at := read(browser.Get(page))
	for range 5 {
		token := csrf.FindStringSubmatch(body)
		if token == nil {
			break // done
		}
		form := url.Values{"csrf": {token[1]}}
		if strings.Contains(body, `name="password"`) {
			form.Set("username", name)
			form.Set("password", name+"-password")
		} else if strings.Contains(body, `name="code"`) {
			form.Set("code", code)
		} else if strings.Contains(at.Path, "device") {
			form.Set("confirm_device", "on")
			form.Set("action", "consent")
		}
		action := at.String()
		body, at = read(browser.PostForm(action, form))
		if strings.Contains(at.Path, "device") && !strings.Contains(body, `value="consent"`) {
			break
		}
	}
	if strings.Contains(at.Path, "login") {
		c.Fatalf("%s could not sign in: %q", name, regexp.MustCompile(`(?s)<[^>]*>|\s+`).ReplaceAllString(body, " "))
	}
}
