package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base32"
	"encoding/base64"
	"errors"
	"io"
	"net"
	"strings"
	"time"
)

// A route is where a Mac is found: 26 letters and digits made from the fingerprint of its key.
//
// A phone is told the route when it is paired, together with the fingerprint; the Mac proves the route is its own by signing with the key. The fingerprint is hashed once more
// so that the name in a phone's TLS handshake — which anyone on its network can read — does not
// give the fingerprint away.
const routeLength = 26

func routeFor(pin string) string {
	sum := sha256.Sum256([]byte("bulava-route-v1\n" + pin))
	return strings.ToLower(base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(sum[:]))[:routeLength]
}

func validRoute(s string) bool {
	if len(s) != routeLength {
		return false
	}
	for _, c := range s {
		if (c < 'a' || c > 'z') && (c < '2' || c > '7') {
			return false
		}
	}
	return true
}

// registrationMessage is what a Mac signs. The nonce is good for one connection, so a signature
// overheard is worth nothing; the relay's name is in it, so another relay cannot pass it on here.
func registrationMessage(host, nonce string) []byte {
	return []byte("bulava-link-register-v1\n" + host + "\n" + nonce)
}

var errNotTheOwner = errors.New("the signature does not match")

// provenRoute checks that whoever sent key and signature holds the private half, and returns the
// route that belongs to it.
func provenRoute(key, signature, host, nonce string) (string, error) {
	point, err := base64.StdEncoding.DecodeString(key)
	if err != nil {
		return "", err
	}
	public, err := ecdsa.ParseUncompressedPublicKey(elliptic.P256(), point)
	if err != nil {
		return "", err
	}
	sig, err := base64.StdEncoding.DecodeString(signature)
	if err != nil {
		return "", err
	}
	digest := sha256.Sum256(registrationMessage(host, nonce))
	if !ecdsa.VerifyASN1(public, digest[:], sig) {
		return "", errNotTheOwner
	}
	spki, err := x509.MarshalPKIXPublicKey(public)
	if err != nil {
		return "", err
	}
	print := sha256.Sum256(spki)
	return routeFor(base64.RawURLEncoding.EncodeToString(print[:])), nil
}

var errPeeked = errors.New("peeked")

// serverName reads the TLS ClientHello far enough to learn which name was asked for, and returns
// every byte it took so the Mac can be given the handshake from its first one.
func serverName(conn net.Conn, within time.Duration) (string, []byte, error) {
	if err := conn.SetReadDeadline(time.Now().Add(within)); err != nil {
		return "", nil, err
	}
	defer conn.SetReadDeadline(time.Time{})
	var seen bytes.Buffer
	var name string
	reader := readOnly{io.TeeReader(io.LimitReader(conn, 64<<10), &seen)}
	err := tls.Server(reader, &tls.Config{
		GetConfigForClient: func(hello *tls.ClientHelloInfo) (*tls.Config, error) {
			name = hello.ServerName
			return nil, errPeeked
		},
	}).Handshake()
	if name == "" {
		if err == nil || errors.Is(err, errPeeked) {
			err = errors.New("no server name")
		}
		return "", nil, err
	}
	return strings.ToLower(name), seen.Bytes(), nil
}

// readOnly lets crypto/tls parse a handshake without being able to answer it.
type readOnly struct{ io.Reader }

func (readOnly) Write([]byte) (int, error)        { return 0, io.ErrClosedPipe }
func (readOnly) Close() error                     { return nil }
func (readOnly) LocalAddr() net.Addr              { return nil }
func (readOnly) RemoteAddr() net.Addr             { return nil }
func (readOnly) SetDeadline(time.Time) error      { return nil }
func (readOnly) SetReadDeadline(time.Time) error  { return nil }
func (readOnly) SetWriteDeadline(time.Time) error { return nil }
