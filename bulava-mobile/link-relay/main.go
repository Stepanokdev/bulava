// Command link-relay lets a phone reach its Mac from any network.
//
// A Mac at home sits behind a router nobody can call into, and a phone on LTE has no address a Mac
// could call either. Both can call out, so both call here: the Mac keeps one connection open and
// says "this route is mine", the phone dials a name that belongs to that route, and this service
// joins the two.
//
// It joins them without being able to read a word. The phone's TLS session is not ended here — it
// ends on the Mac, under the one key the pairing code carried — so what passes through is
// ciphertext, and a relay that lied about which Mac it leads to would fail that key's check before
// the phone said anything. The only thing read is the server name at the front of the TLS
// handshake, because that is how it knows which Mac to ring.
//
// It keeps no accounts, no database and no log of who talked to whom.
package main

import (
	"context"
	"flag"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	proxyproto "github.com/pires/go-proxyproto"
)

func main() {
	health := flag.Bool("healthcheck", false, "ask the running service whether it is well, and exit")
	flag.Parse()
	cfg, err := configFromEnv(os.Getenv)
	if err != nil {
		log.Fatalf("link-relay: %v", err)
	}
	if *health {
		os.Exit(checkHealth(cfg.listenAPI))
	}

	relay := newRelay(cfg)
	api := &http.Server{
		Addr:              cfg.listenAPI,
		Handler:           relay.routes(),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
		// net/http names the caller's address in what it logs. Nothing here may.
		ErrorLog: log.New(io.Discard, "", 0),
	}
	phones, err := net.Listen("tcp", cfg.listenPhones)
	if err != nil {
		log.Fatalf("link-relay: %v", err)
	}
	if cfg.proxyProtocol {
		// Only the proxy in front can reach this port, and it always says who it speaks for: one
		// that does not is not the proxy.
		phones = &proxyproto.Listener{
			Listener:          phones,
			ReadHeaderTimeout: 5 * time.Second,
			ConnPolicy: func(proxyproto.ConnPolicyOptions) (proxyproto.Policy, error) {
				return proxyproto.REQUIRE, nil
			},
		}
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()
	go relay.report(ctx, time.Hour)
	go func() {
		if err := relay.servePhones(phones); err != nil && ctx.Err() == nil {
			log.Fatalf("link-relay: phones: %v", err)
		}
	}()
	go func() {
		if err := api.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("link-relay: api: %v", err)
		}
	}()
	log.Printf("link-relay: api on %s, phones on %s, zone %s", cfg.listenAPI, cfg.listenPhones, cfg.zone)

	<-ctx.Done()
	_ = phones.Close()
	relay.closeAll()
	_ = api.Close()
}

func checkHealth(listen string) int {
	_, port, err := net.SplitHostPort(listen)
	if err != nil {
		return 1
	}
	client := http.Client{Timeout: 3 * time.Second}
	response, err := client.Get("http://127.0.0.1:" + port + "/healthz")
	if err != nil {
		return 1
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusNoContent {
		return 1
	}
	return 0
}
