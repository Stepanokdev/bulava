package main

import (
	"context"
	"errors"
	"net"
	"strconv"
	"sync"
	"time"

	"golang.org/x/time/rate"
)

type config struct {
	listenAPI, listenPhones string
	// apiHost is the name Macs dial and sign for; zone is what every route's name ends in.
	apiHost, zone string
	publicPort    int
	proxyProtocol bool

	macs, phones       int // connections held at once, in all
	phonesPerRoute     int // phone connections one Mac may have through here
	phonesPerIP        int // connections one address may hold
	waitingPerIP       int // of those, ones no Mac has answered yet
	askPerMinute       int // registrations and status questions from one address
	bytesPerSecond     int // both directions of one route together
	bytesPerDay        int64
	slowBytesPerSecond int // what a route gets once its day is spent
	helloWithin        time.Duration
	answerWithin       time.Duration
	idle               time.Duration
	pingEvery          time.Duration
}

func configFromEnv(env func(string) string) (config, error) {
	or := func(key, fallback string) string {
		if v := env(key); v != "" {
			return v
		}
		return fallback
	}
	cfg := config{
		listenAPI: or("LISTEN_API", ":8080"), listenPhones: or("LISTEN_PHONES", ":8443"),
		apiHost: env("API_HOST"), zone: env("ZONE"), proxyProtocol: env("PROXY_PROTOCOL") == "1",
		macs: 5000, phones: 8000, phonesPerRoute: 24, phonesPerIP: 200, waitingPerIP: 12, askPerMinute: 60,
		bytesPerSecond: 4 << 20, bytesPerDay: 20 << 30, slowBytesPerSecond: 64 << 10,
		helloWithin: 10 * time.Second, answerWithin: 10 * time.Second, idle: 3 * time.Minute, pingEvery: 30 * time.Second,
	}
	if cfg.apiHost == "" || cfg.zone == "" {
		return cfg, errors.New("API_HOST and ZONE are required")
	}
	port, err := strconv.Atoi(or("PUBLIC_PORT", "443"))
	if err != nil {
		return cfg, errors.New("PUBLIC_PORT is not a number")
	}
	cfg.publicPort = port
	return cfg, nil
}

// address is who a connection counts against: an IPv4 address, or the /64 an IPv6 customer gets.
func address(remote string) string {
	host, _, err := net.SplitHostPort(remote)
	if err != nil {
		host = remote
	}
	ip := net.ParseIP(host)
	if ip == nil {
		return "unknown"
	}
	if v4 := ip.To4(); v4 != nil {
		return v4.String()
	}
	return ip.Mask(net.CIDRMask(64, 128)).String()
}

// counter holds how many of something each key has open, up to a limit.
type counter struct {
	mu   sync.Mutex
	open map[string]int
	all  int
}

func (c *counter) take(key string, each, total int) bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.open == nil {
		c.open = map[string]int{}
	}
	if c.open[key] >= each || c.all >= total {
		return false
	}
	c.open[key]++
	c.all++
	return true
}

func (c *counter) give(key string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.all--
	if c.open[key]--; c.open[key] <= 0 {
		delete(c.open, key)
	}
}

func (c *counter) total() int {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.all
}

// asks allows so many requests a minute from one address. Forgotten whole every minute, which is
// all the precision a nuisance limit needs and leaves nothing behind about who asked.
type asks struct {
	mu    sync.Mutex
	since time.Time
	seen  map[string]int
}

func (a *asks) allow(key string, perMinute int) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.seen == nil || time.Since(a.since) > time.Minute {
		a.seen, a.since = map[string]int{}, time.Now()
	}
	a.seen[key]++
	return a.seen[key] <= perMinute
}

// allowance is what one route may carry: a rate, and a day's worth of bytes after which the rate
// drops to a trickle that still shows chats but is no use as anybody's free tunnel.
type allowance struct {
	mu      sync.Mutex
	limiter *rate.Limiter
	day     int
	spent   int64
	slowed  bool
}

func newAllowance(cfg config) *allowance {
	return &allowance{limiter: rate.NewLimiter(rate.Limit(cfg.bytesPerSecond), max(cfg.bytesPerSecond/2, copyBuffer))}
}

func (a *allowance) spend(ctx context.Context, n int, cfg config) error {
	a.mu.Lock()
	if today := time.Now().UTC().YearDay(); today != a.day {
		a.day, a.spent = today, 0
		if a.slowed {
			a.slowed = false
			a.limiter.SetLimit(rate.Limit(cfg.bytesPerSecond))
		}
	}
	a.spent += int64(n)
	if a.spent > cfg.bytesPerDay && !a.slowed {
		a.slowed = true
		a.limiter.SetLimit(rate.Limit(cfg.slowBytesPerSecond))
	}
	a.mu.Unlock()
	return a.limiter.WaitN(ctx, n)
}

func (a *allowance) light(under int64) bool {
	a.mu.Lock()
	defer a.mu.Unlock()
	return a.spent < under
}
