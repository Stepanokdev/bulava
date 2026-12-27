package main

import (
	"errors"
	"os"
	"strings"
	"testing"
	"time"
)

// TestLive asks the deployed relay the same things, from wherever this runs: through the public
// name, its real certificate and the proxy in front of it. It registers a Mac of its own with a key
// made for the occasion.
//
//	BULAVA_LINK_LIVE=bulava-link.stepanok.com go test -run TestLive -v .
func TestLive(t *testing.T) {
	host := os.Getenv("BULAVA_LINK_LIVE")
	if host == "" {
		t.Skip("set BULAVA_LINK_LIVE to the deployed relay's name")
	}
	w := &world{t: t, api: "https://" + host, host: host, phones: func(name string) string { return name + ":443" }}
	mac, stranger := newMac(w), newMac(w)

	if _, online, _ := w.ask(mac.pin); online {
		t.Fatal("a Mac nobody has met is online")
	}
	if _, reply, _ := w.knock(func(n string) message { return mac.claim(n, host, stranger.key) }); reply.Type == "ready" {
		t.Fatal("registered with somebody else's key")
	}
	if _, err := w.dial(routeFor(mac.pin)+"."+host, mac.pin); err == nil || !strings.Contains(err.Error(), "unrecognized name") {
		t.Fatalf("nobody there: %v", err)
	}
	mac.arrive()
	if !strings.HasSuffix(mac.host, "."+host) {
		t.Fatalf("host %q", mac.host)
	}
	if _, online, _ := w.ask(mac.pin); !online {
		t.Fatal("registered and not online")
	}
	began := time.Now()
	phone, err := w.dial(mac.host, mac.pin)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("a phone is through in %v", time.Since(began).Round(time.Millisecond))
	began = time.Now()
	echo(t, phone, "there and back")
	t.Logf("a word there and back in %v", time.Since(began).Round(time.Millisecond))
	if _, err := w.dial(mac.host, stranger.pin); !errors.Is(err, errWrongMac) {
		t.Fatalf("the phone accepted another Mac: %v", err)
	}
}
