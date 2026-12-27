package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	proxyproto "github.com/pires/go-proxyproto"
)

const testHost, testZone = "relay.test", "link.test"

// world is a relay with both of its doors open on this machine.
type world struct {
	t      *testing.T
	relay  *relay
	api    string // where Macs go: http(s)://…
	host   string // the name they sign for
	phones func(name string) string
}

func newWorld(t *testing.T, change func(*config)) *world {
	t.Helper()
	cfg, err := configFromEnv(func(k string) string {
		return map[string]string{"API_HOST": testHost, "ZONE": testZone}[k]
	})
	if err != nil {
		t.Fatal(err)
	}
	if change != nil {
		change(&cfg)
	}
	r := newRelay(cfg)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	if cfg.proxyProtocol {
		listener = &proxyproto.Listener{Listener: listener}
	}
	go r.servePhones(listener)
	api := httptest.NewServer(r.routes())
	t.Cleanup(func() { listener.Close(); r.closeAll(); api.CloseClientConnections(); api.Close() })
	return &world{t: t, relay: r, api: api.URL, host: testHost,
		phones: func(string) string { return listener.Addr().String() }}
}

func (w *world) ws(path string) string { return "ws" + strings.TrimPrefix(w.api, "http") + path }

// testMac behaves as Bulava on a Mac does: proves its key, and ends the phones' TLS itself.
type testMac struct {
	w    *world
	key  *ecdsa.PrivateKey
	pin  string
	cert tls.Certificate
	conn *websocket.Conn
	host string
	said chan message
	// raw keeps every byte the relay handed over, to look for what must not be in it.
	mu  sync.Mutex
	raw bytes.Buffer
}

func newMac(w *world) *testMac {
	key, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	template := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "Bulava Mac"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, _ := x509.CreateCertificate(rand.Reader, template, template, &key.PublicKey, key)
	spki, _ := x509.MarshalPKIXPublicKey(&key.PublicKey)
	print := sha256.Sum256(spki)
	return &testMac{w: w, key: key, pin: base64.RawURLEncoding.EncodeToString(print[:]),
		cert: tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, said: make(chan message, 16)}
}

func (m *testMac) claim(nonce, host string, signer *ecdsa.PrivateKey) message {
	point, _ := m.key.PublicKey.Bytes()
	digest := sha256.Sum256(registrationMessage(host, nonce))
	signature, _ := ecdsa.SignASN1(rand.Reader, signer, digest[:])
	return message{Type: "register", Key: base64.StdEncoding.EncodeToString(point),
		Signature: base64.StdEncoding.EncodeToString(signature)}
}

// knock opens a standing connection and answers its challenge with what answer makes of the nonce.
func (w *world) knock(answer func(nonce string) message) (*websocket.Conn, message, error) {
	ctx := context.Background()
	conn, _, err := websocket.Dial(ctx, w.ws("/v1/mac"), nil)
	if err != nil {
		return nil, message{}, err
	}
	var challenge, reply message
	if err := hear(ctx, conn, 2*time.Second, &challenge); err != nil {
		return conn, message{}, err
	}
	if err := say(ctx, conn, answer(challenge.Nonce)); err != nil {
		return conn, message{}, err
	}
	err = hear(ctx, conn, 2*time.Second, &reply)
	return conn, reply, err
}

// arrive registers and answers every phone with an echo of what it says, under the Mac's own TLS.
func (m *testMac) arrive() {
	m.w.t.Helper()
	conn, ready, err := m.w.knock(func(nonce string) message { return m.claim(nonce, m.w.host, m.key) })
	if err != nil || ready.Type != "ready" {
		m.w.t.Fatalf("not registered: %+v %v", ready, err)
	}
	m.conn, m.host = conn, ready.Host
	go func() {
		defer close(m.said)
		for {
			_, data, err := conn.Read(context.Background())
			if err != nil {
				return
			}
			var got message
			_ = json.Unmarshal(data, &got)
			m.said <- got
			if got.Type == "incoming" {
				go m.answer(got.ID)
			}
		}
	}()
}

func (m *testMac) answer(id string) {
	ws, _, err := websocket.Dial(context.Background(), m.w.ws("/v1/stream/"+id), nil)
	if err != nil {
		return
	}
	ws.SetReadLimit(-1)
	stream := &tap{Conn: websocket.NetConn(context.Background(), ws, websocket.MessageBinary), mac: m}
	secure := tls.Server(stream, &tls.Config{Certificates: []tls.Certificate{m.cert}, MinVersion: tls.VersionTLS13})
	_, _ = io.Copy(secure, secure)
	_ = secure.Close()
}

type tap struct {
	net.Conn
	mac *testMac
}

func (t *tap) Read(p []byte) (int, error) {
	n, err := t.Conn.Read(p)
	t.mac.mu.Lock()
	t.mac.raw.Write(p[:n])
	t.mac.mu.Unlock()
	return n, err
}

var errWrongMac = errors.New("not the Mac this phone was paired with")

// dial is the phone: it goes to the relay, names the route and accepts one key only.
func (w *world) dial(name, pin string) (*tls.Conn, error) {
	return w.dialFrom(name, pin, nil)
}

func (w *world) dialFrom(name, pin string, before func(net.Conn)) (*tls.Conn, error) {
	conn, err := net.DialTimeout("tcp", w.phones(name), 5*time.Second)
	if err != nil {
		return nil, err
	}
	if before != nil {
		before(conn)
	}
	secure := tls.Client(conn, &tls.Config{ServerName: name, InsecureSkipVerify: true,
		VerifyConnection: func(state tls.ConnectionState) error {
			print := sha256.Sum256(state.PeerCertificates[0].RawSubjectPublicKeyInfo)
			if base64.RawURLEncoding.EncodeToString(print[:]) != pin {
				return errWrongMac
			}
			return nil
		}})
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	if err := secure.Handshake(); err != nil {
		conn.Close()
		return nil, err
	}
	return secure, nil
}

func echo(t *testing.T, conn *tls.Conn, text string) {
	t.Helper()
	if _, err := conn.Write([]byte(text)); err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(text))
	if _, err := io.ReadFull(conn, got); err != nil || string(got) != text {
		t.Fatalf("got %q, %v", got, err)
	}
}

func eventually(t *testing.T, what string, is func() bool) {
	t.Helper()
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); time.Sleep(5 * time.Millisecond) {
		if is() {
			return
		}
	}
	t.Fatalf("never: %s", what)
}

func TestThePhoneReachesItsMacAndTheRelaySeesOnlyCiphertext(t *testing.T) {
	var written bytes.Buffer
	log.SetOutput(&written)
	defer log.SetOutput(io.Discard)
	w := newWorld(t, nil)
	mac := newMac(w)
	mac.arrive()
	if want := routeFor(mac.pin) + "." + testZone; mac.host != want {
		t.Fatalf("host %q, want %q", mac.host, want)
	}
	phone, err := w.dial(mac.host, mac.pin)
	if err != nil {
		t.Fatal(err)
	}
	const secret = "CANARY: the pairing token and every word of the chat"
	echo(t, phone, secret)
	// Large enough to cross every buffer on the way, both directions at once.
	big := make([]byte, 3<<20)
	_, _ = rand.Read(big)
	go phone.Write(big)
	got := make([]byte, len(big))
	if _, err := io.ReadFull(phone, got); err != nil || !bytes.Equal(got, big) {
		t.Fatalf("3 MB did not come back whole: %v", err)
	}
	mac.mu.Lock()
	defer mac.mu.Unlock()
	if mac.raw.Len() < len(big) || bytes.Contains(mac.raw.Bytes(), []byte("CANARY")) {
		t.Fatalf("the relay handed over %d bytes; plaintext among them: %v", mac.raw.Len(), bytes.Contains(mac.raw.Bytes(), []byte("CANARY")))
	}
	if out := written.String(); strings.Contains(out, routeFor(mac.pin)) || strings.Contains(out, "127.0.0.1") {
		t.Fatalf("the log names somebody: %s", out)
	}
}

func TestOnlyTheKeysOwnerRegistersItsRoute(t *testing.T) {
	w := newWorld(t, nil)
	mac, thief := newMac(w), newMac(w)
	refuse := func(name string, answer func(nonce string) message) {
		_, reply, _ := w.knock(answer)
		if reply.Type == "ready" {
			t.Errorf("%s was let in", name)
		}
	}
	refuse("somebody else's signature", func(n string) message { return mac.claim(n, testHost, thief.key) })
	refuse("a signature for another relay", func(n string) message { return mac.claim(n, "evil.test", mac.key) })
	var overheard message
	conn, _, _ := w.knock(func(n string) message { overheard = mac.claim(n, testHost, mac.key); return overheard })
	conn.CloseNow()
	refuse("an overheard signature", func(string) message { return overheard })
	refuse("no key at all", func(string) message { return message{Type: "register"} })
	refuse("a point off the curve", func(n string) message {
		m := mac.claim(n, testHost, mac.key)
		m.Key = base64.StdEncoding.EncodeToString(append([]byte{4}, make([]byte, 64)...))
		return m
	})
}

func TestARelayThatLeadsElsewhereIsFoundOutBeforeAnythingIsSaid(t *testing.T) {
	w := newWorld(t, nil)
	mac, other := newMac(w), newMac(w)
	other.arrive()
	if _, err := w.dial(other.host, mac.pin); !errors.Is(err, errWrongMac) {
		t.Fatalf("the phone accepted another Mac: %v", err)
	}
}

func TestTwoMacsDoNotMeet(t *testing.T) {
	w := newWorld(t, nil)
	a, b := newMac(w), newMac(w)
	a.arrive()
	b.arrive()
	for _, m := range []*testMac{a, b} {
		phone, err := w.dial(m.host, m.pin)
		if err != nil {
			t.Fatal(err)
		}
		echo(t, phone, "mine")
	}
	for _, m := range []*testMac{a, b} {
		if got := <-m.said; got.Type != "incoming" || got.Peer == "" || strings.Contains(got.Peer, "127.0") {
			t.Fatalf("%+v", got)
		}
		if len(m.said) != 0 {
			t.Fatal("a Mac heard about somebody else's phone")
		}
	}
}

func TestNobodyThereIsToldAtOnce(t *testing.T) {
	w := newWorld(t, nil)
	mac := newMac(w)
	began := time.Now()
	for _, name := range []string{routeFor(mac.pin) + "." + testZone, "nonsense." + testZone, "example.com"} {
		if _, err := w.dial(name, mac.pin); err == nil || !strings.Contains(err.Error(), "unrecognized name") {
			t.Fatalf("%s: %v", name, err)
		}
	}
	if time.Since(began) > time.Second {
		t.Fatal("the phone was left waiting")
	}
}

func TestTheNewestConnectionOfAMacWinsAndTheOldOneIsTold(t *testing.T) {
	w := newWorld(t, nil)
	mac := newMac(w)
	mac.arrive()
	old := mac.said
	again := newMac(w)
	again.key, again.pin, again.cert = mac.key, mac.pin, mac.cert
	again.arrive()
	if got := <-old; got.Type != "replaced" {
		t.Fatalf("%+v", got)
	}
	eventually(t, "the old connection closes", func() bool { _, open := <-old; return !open })
	phone, err := w.dial(again.host, again.pin)
	if err != nil {
		t.Fatal(err)
	}
	echo(t, phone, "still here")
}

func (w *world) ask(pin string) (int, bool, int64) {
	req, _ := http.NewRequest("GET", w.api+"/v1/status", nil)
	req.Header.Set("X-Bulava-Pin", pin)
	response, err := http.DefaultClient.Do(req)
	if err != nil {
		w.t.Fatal(err)
	}
	defer response.Body.Close()
	var got struct {
		Online     bool
		LastSeenMs int64
	}
	_ = json.NewDecoder(response.Body).Decode(&got)
	return response.StatusCode, got.Online, got.LastSeenMs
}

func TestThePhoneCanAskWhetherItsMacIsHere(t *testing.T) {
	w := newWorld(t, nil)
	mac := newMac(w)
	if _, online, seen := w.ask(mac.pin); online || seen != 0 {
		t.Fatal("a Mac nobody has met")
	}
	mac.arrive()
	if _, online, _ := w.ask(mac.pin); !online {
		t.Fatal("it is here")
	}
	mac.conn.Close(websocket.StatusNormalClosure, "")
	eventually(t, "gone, and when", func() bool { _, online, seen := w.ask(mac.pin); return !online && seen > 0 })
	if code, _, _ := w.ask(routeFor(mac.pin)); code != http.StatusBadRequest {
		t.Fatalf("the route alone was answered: %d", code)
	}
}

func TestAMacThatDoesNotPickUpDoesNotHoldThePhone(t *testing.T) {
	w := newWorld(t, func(c *config) { c.answerWithin = 100 * time.Millisecond })
	mac := newMac(w)
	conn, ready, err := w.knock(func(n string) message { return mac.claim(n, testHost, mac.key) })
	if err != nil {
		t.Fatal(err)
	}
	defer conn.CloseNow()
	if _, err := w.dial(ready.Host, mac.pin); err == nil {
		t.Fatal("nobody picked up")
	}
	eventually(t, "nothing is left waiting", func() bool {
		w.relay.mu.Lock()
		defer w.relay.mu.Unlock()
		return len(w.relay.waiting) == 0 && w.relay.held.total() == 0 && w.relay.joined.total() == 0
	})
	if response, _ := http.Get(w.api + "/v1/stream/guess"); response.StatusCode != http.StatusNotFound {
		t.Fatalf("a guessed id: %d", response.StatusCode)
	}
}

func TestAStrangerWhoHoldsLinesOpenLeavesRoomForThePhone(t *testing.T) {
	w := newWorld(t, func(c *config) { c.proxyProtocol = true; c.waitingPerIP = 3; c.phonesPerIP = 5 })
	mac := newMac(w)
	mac.arrive()
	speaksFor := func(ip string) func(net.Conn) {
		return func(c net.Conn) {
			header := proxyproto.HeaderProxyFromAddrs(2, &net.TCPAddr{IP: net.ParseIP(ip), Port: 1}, &net.TCPAddr{IP: net.ParseIP("10.0.0.1"), Port: 443})
			_, _ = header.WriteTo(c)
		}
	}
	for range 40 {
		conn, err := net.Dial("tcp", w.phones(""))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		speaksFor("203.0.113.9")(conn) // and then says nothing
	}
	eventually(t, "the stranger is held to its share", func() bool { return w.relay.ringing.total() == 3 })
	phone, err := w.dialFrom(mac.host, mac.pin, speaksFor("198.51.100.7"))
	if err != nil {
		t.Fatal(err)
	}
	echo(t, phone, "I am in")
}

func TestASilentConnectionIsLetGoAndALivelyOneIsNot(t *testing.T) {
	w := newWorld(t, func(c *config) { c.idle = 300 * time.Millisecond })
	mac := newMac(w)
	mac.arrive()
	phone, err := w.dial(mac.host, mac.pin)
	if err != nil {
		t.Fatal(err)
	}
	for range 8 {
		time.Sleep(100 * time.Millisecond)
		echo(t, phone, "beat")
	}
	_ = phone.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := phone.Read(make([]byte, 1)); err == nil || errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("still open: %v", err)
	}
	eventually(t, "nothing is left", func() bool { return w.relay.held.total() == 0 })
}

func TestADaysAllowanceSlowsARouteDownAndNoFurther(t *testing.T) {
	cfg, _ := configFromEnv(func(k string) string { return map[string]string{"API_HOST": "a", "ZONE": "b"}[k] })
	cfg.bytesPerDay = 1000
	a := newAllowance(cfg)
	_ = a.spend(t.Context(), 900, cfg)
	if a.slowed {
		t.Fatal("too early")
	}
	_ = a.spend(t.Context(), 200, cfg)
	if !a.slowed || int(a.limiter.Limit()) != cfg.slowBytesPerSecond {
		t.Fatal("not slowed")
	}
	a.day-- // midnight
	_ = a.spend(t.Context(), 1, cfg)
	if a.slowed || int(a.limiter.Limit()) != cfg.bytesPerSecond {
		t.Fatal("a new day starts afresh")
	}
}

// The example in link-protocol/README.md; the Mac's test holds the same one.
func TestTheRouteIsTheOneTheMacWorksOut(t *testing.T) {
	if got := routeFor("AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"); got != "56zxghgia7mfaug5lwtol7uppq" || !validRoute(got) {
		t.Fatal(got)
	}
}
