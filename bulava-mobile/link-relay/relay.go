package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"
)

const copyBuffer = 32 << 10

// message is everything the Mac and the relay say to each other on the Mac's standing connection.
type message struct {
	Type string `json:"type"`
	// challenge
	Nonce string `json:"nonce,omitempty"`
	// register
	Key       string `json:"key,omitempty"`
	Signature string `json:"signature,omitempty"`
	// ready
	Host string `json:"host,omitempty"`
	Port int    `json:"port,omitempty"`
	// incoming
	ID   string `json:"id,omitempty"`
	Peer string `json:"peer,omitempty"`
	// refused
	Reason string `json:"reason,omitempty"`
}

// mac is one registered Mac: its standing connection and the phones joined to it.
type mac struct {
	route string
	conn  *websocket.Conn
	gone  context.CancelFunc
}

// caller is a phone that has dialled and waits for its Mac to pick up.
type caller struct {
	conn   net.Conn
	first  []byte
	route  string
	taken  chan struct{}
	hangup chan struct{}
}

type relay struct {
	cfg config
	// peerKey makes the tag a Mac is given instead of a phone's address: the same phone looks the
	// same to it for as long as this process runs, and the address itself is never passed on.
	peerKey []byte

	mu         sync.Mutex
	macs       map[string]*mac
	waiting    map[string]*caller
	seen       map[string]time.Time
	allowances map[string]*allowance

	held    counter // phone connections by address
	ringing counter // of those, not picked up yet
	joined  counter // by route
	asks    asks

	carried atomic.Int64
	served  atomic.Int64
}

func newRelay(cfg config) *relay {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return &relay{cfg: cfg, peerKey: key, macs: map[string]*mac{}, waiting: map[string]*caller{},
		seen: map[string]time.Time{}, allowances: map[string]*allowance{}}
}

func (r *relay) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(http.StatusNoContent) })
	mux.HandleFunc("GET /v1/status", r.status)
	mux.HandleFunc("GET /v1/mac", r.register)
	mux.HandleFunc("GET /v1/stream/{id}", r.pickUp)
	return mux
}

func (r *relay) from(req *http.Request) string {
	// The proxy in front overwrites this header with the address it saw.
	if r.cfg.proxyProtocol {
		if forwarded := req.Header.Get("X-Forwarded-For"); forwarded != "" {
			parts := strings.Split(forwarded, ",")
			return address(strings.TrimSpace(parts[len(parts)-1]))
		}
	}
	return address(req.RemoteAddr)
}

// status tells a phone that could not get through whether its Mac is here at all, so it can say
// "the Mac is offline" and not "something is wrong". Asked with the key's fingerprint, which only
// a paired phone has: the route alone, which anyone near the phone can see, is not enough.
func (r *relay) status(w http.ResponseWriter, req *http.Request) {
	if !r.asks.allow(r.from(req), r.cfg.askPerMinute) {
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	pin := req.Header.Get("X-Bulava-Pin")
	if raw, err := base64.RawURLEncoding.DecodeString(pin); err != nil || len(raw) != sha256.Size {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	route := routeFor(pin)
	r.mu.Lock()
	_, online := r.macs[route]
	last, known := r.seen[route]
	r.mu.Unlock()
	answer := struct {
		Online     bool  `json:"online"`
		LastSeenMs int64 `json:"lastSeenMs,omitempty"`
	}{Online: online}
	if known && !online {
		answer.LastSeenMs = last.UnixMilli()
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(answer)
}

// register holds a Mac's standing connection: a challenge, a signature, and from then on a line
// for every phone that calls.
func (r *relay) register(w http.ResponseWriter, req *http.Request) {
	if !r.asks.allow(r.from(req), r.cfg.askPerMinute) {
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	conn, err := websocket.Accept(w, req, nil)
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(4 << 10)
	ctx, cancel := context.WithCancel(req.Context())
	defer cancel()

	nonce := randomID()
	if say(ctx, conn, message{Type: "challenge", Nonce: nonce}) != nil {
		return
	}
	var claim message
	if hear(ctx, conn, r.cfg.helloWithin, &claim) != nil || claim.Type != "register" {
		return
	}
	route, err := provenRoute(claim.Key, claim.Signature, r.cfg.apiHost, nonce)
	if err != nil {
		_ = say(ctx, conn, message{Type: "refused", Reason: "not_the_owner"})
		_ = conn.Close(websocket.StatusPolicyViolation, "not the owner")
		return
	}

	me := &mac{route: route, conn: conn, gone: cancel}
	r.mu.Lock()
	old := r.macs[route]
	if old == nil && len(r.macs) >= r.cfg.macs {
		r.mu.Unlock()
		_ = say(ctx, conn, message{Type: "refused", Reason: "full"})
		return
	}
	r.macs[route] = me
	r.mu.Unlock()
	if old != nil {
		// The newest wins: far more often it is the same Mac back from a network change, whose old
		// connection has not noticed yet, than two Macs restored from one backup.
		go func() {
			_ = say(context.Background(), old.conn, message{Type: "replaced"})
			old.gone()
		}()
	}
	defer r.leave(me)
	if say(ctx, conn, message{Type: "ready", Host: route + "." + r.cfg.zone, Port: r.cfg.publicPort}) != nil {
		return
	}

	// Nothing more is expected from the Mac; reading on is how its pongs and its goodbye arrive.
	ctx = conn.CloseRead(ctx)
	ticker := time.NewTicker(r.cfg.pingEvery)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			ping, done := context.WithTimeout(ctx, 15*time.Second)
			err := conn.Ping(ping)
			done()
			if err != nil {
				return
			}
		}
	}
}

func (r *relay) leave(m *mac) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.macs[m.route] != m {
		return
	}
	delete(r.macs, m.route)
	if len(r.seen) > 100_000 {
		clear(r.seen)
	}
	r.seen[m.route] = time.Now()
	// What it carried today is forgotten with it, unless forgetting would hand out a second day.
	if a := r.allowances[m.route]; a != nil && a.light(r.cfg.bytesPerDay/10) {
		delete(r.allowances, m.route)
	}
}

// servePhones takes phones' connections: raw TLS, never opened here.
func (r *relay) servePhones(listener net.Listener) error {
	for {
		conn, err := listener.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return err
			}
			time.Sleep(50 * time.Millisecond)
			continue
		}
		go r.call(conn)
	}
}

// unrecognizedName is TLS's own way to say "nobody by that name": a fatal alert, unencrypted
// because no handshake has happened.
var unrecognizedName = []byte{0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x70}

func (r *relay) call(conn net.Conn) {
	defer conn.Close()
	from := address(conn.RemoteAddr().String())
	if !r.held.take(from, r.cfg.phonesPerIP, r.cfg.phones) {
		return
	}
	defer r.held.give(from)
	if !r.ringing.take(from, r.cfg.waitingPerIP, r.cfg.phones) {
		return
	}
	ringing := true
	answered := func() {
		if ringing {
			ringing = false
			r.ringing.give(from)
		}
	}
	defer answered()

	name, first, err := serverName(conn, r.cfg.helloWithin)
	if err != nil {
		return
	}
	route, ok := strings.CutSuffix(name, "."+r.cfg.zone)
	if !ok || !validRoute(route) {
		_, _ = conn.Write(unrecognizedName)
		return
	}
	r.mu.Lock()
	target := r.macs[route]
	r.mu.Unlock()
	if target == nil {
		_, _ = conn.Write(unrecognizedName)
		return
	}
	if !r.joined.take(route, r.cfg.phonesPerRoute, r.cfg.phones) {
		return
	}
	defer r.joined.give(route)

	id := randomID()
	c := &caller{conn: conn, first: first, route: route, taken: make(chan struct{}), hangup: make(chan struct{})}
	r.mu.Lock()
	r.waiting[id] = c
	r.mu.Unlock()
	ring, done := context.WithTimeout(context.Background(), r.cfg.answerWithin)
	defer done()
	err = say(ring, target.conn, message{Type: "incoming", ID: id, Peer: r.tag(from)})
	if err == nil {
		select {
		case <-c.taken:
			answered()
			<-c.hangup
			return
		case <-ring.Done():
		}
	}
	r.mu.Lock()
	_, still := r.waiting[id]
	delete(r.waiting, id)
	r.mu.Unlock()
	if !still {
		<-c.hangup // the Mac picked up in the same instant
	}
}

// pickUp is the Mac answering one phone: the id it was given a moment ago is the key to it, good
// once.
func (r *relay) pickUp(w http.ResponseWriter, req *http.Request) {
	id := req.PathValue("id")
	r.mu.Lock()
	c := r.waiting[id]
	delete(r.waiting, id)
	r.mu.Unlock()
	if c == nil {
		w.WriteHeader(http.StatusNotFound)
		return
	}
	close(c.taken)
	defer close(c.hangup)
	ws, err := websocket.Accept(w, req, nil)
	if err != nil {
		return
	}
	defer ws.CloseNow()
	ws.SetReadLimit(4 << 20)
	ctx, cancel := context.WithCancel(req.Context())
	defer cancel()
	macSide := websocket.NetConn(ctx, ws, websocket.MessageBinary)
	r.served.Add(1)
	r.join(ctx, cancel, c, macSide)
}

// join passes bytes both ways until either side leaves or nothing has moved for a while.
func (r *relay) join(ctx context.Context, cancel context.CancelFunc, c *caller, macSide net.Conn) {
	allowance := r.allowance(c.route)
	var moved atomic.Int64
	moved.Store(time.Now().UnixNano())
	pass := func(to io.Writer, from io.Reader) {
		defer cancel()
		buffer := make([]byte, copyBuffer)
		for {
			n, err := from.Read(buffer)
			if n > 0 {
				moved.Store(time.Now().UnixNano())
				r.carried.Add(int64(n))
				if allowance.spend(ctx, n, r.cfg) != nil {
					return
				}
				if _, werr := to.Write(buffer[:n]); werr != nil {
					return
				}
				moved.Store(time.Now().UnixNano())
			}
			if err != nil {
				return
			}
		}
	}
	var both sync.WaitGroup
	both.Go(func() { pass(macSide, io.MultiReader(strings.NewReader(string(c.first)), c.conn)) })
	both.Go(func() { pass(c.conn, macSide) })
	watch := time.NewTicker(max(r.cfg.idle/6, 10*time.Millisecond))
	defer watch.Stop()
	for open := true; open; {
		select {
		case <-ctx.Done():
			open = false
		case <-watch.C:
			open = time.Since(time.Unix(0, moved.Load())) < r.cfg.idle
		}
	}
	cancel()
	_ = c.conn.Close()
	_ = macSide.Close()
	both.Wait()
}

func (r *relay) allowance(route string) *allowance {
	r.mu.Lock()
	defer r.mu.Unlock()
	a := r.allowances[route]
	if a == nil {
		a = newAllowance(r.cfg)
		r.allowances[route] = a
	}
	return a
}

func (r *relay) tag(from string) string {
	mac := hmac.New(sha256.New, r.peerKey)
	mac.Write([]byte(from))
	return hex.EncodeToString(mac.Sum(nil)[:8])
}

func (r *relay) closeAll() {
	r.mu.Lock()
	defer r.mu.Unlock()
	for _, m := range r.macs {
		m.gone()
	}
}

// report says how busy the relay is, in totals. It is the only thing it ever writes down.
func (r *relay) report(ctx context.Context, every time.Duration) {
	ticker := time.NewTicker(every)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			r.mu.Lock()
			macs := len(r.macs)
			r.mu.Unlock()
			log.Printf("link-relay: %d macs, %d phones; since the last line %d connections, %d MB",
				macs, r.joined.total(), r.served.Swap(0), r.carried.Swap(0)>>20)
		}
	}
}

func say(ctx context.Context, conn *websocket.Conn, m message) error {
	data, err := json.Marshal(m)
	if err != nil {
		return err
	}
	ctx, done := context.WithTimeout(ctx, 10*time.Second)
	defer done()
	return conn.Write(ctx, websocket.MessageText, data)
}

func hear(ctx context.Context, conn *websocket.Conn, within time.Duration, into *message) error {
	ctx, done := context.WithTimeout(ctx, within)
	defer done()
	_, data, err := conn.Read(ctx)
	if err != nil {
		return err
	}
	return json.Unmarshal(data, into)
}

func randomID() string {
	b := make([]byte, 24)
	_, _ = rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}
