# The link relay

Joins a phone on any network to its Mac at home. Both call out to it; it passes the bytes between
them. The phone's TLS ends on the Mac, under the key the pairing code carried, so what goes through
here is ciphertext. The protocol is in [`link-protocol/README.md`](../../link-protocol/README.md),
"From another network".

**What it knows** while two are joined: their addresses, which Mac's route it is, how many bytes and
when. **What it keeps**: nothing on disk; in memory, when a Mac was last here and how much its route
carried today, until the next restart. **What it writes down**: one line an hour with totals.

## Run

```sh
go test -race ./...                                              # everything, on this machine
API_HOST=127.0.0.1 ZONE=localhost LISTEN_API=127.0.0.1:8790 \
  LISTEN_PHONES=127.0.0.1:8791 PUBLIC_PORT=8791 go run .          # and BULAVA_LINK_RELAY=ws://127.0.0.1:8790 for the Mac
BULAVA_LINK_LIVE=bulava-link.stepanok.com go test -run TestLive -v .  # the deployed one, from here
```

| variable | |
|---|---|
| `API_HOST` | the name Macs dial; it is in what they sign |
| `ZONE` | what every route's name ends in; needs a wildcard DNS record |
| `LISTEN_API`, `LISTEN_PHONES` | `:8080`, `:8443` |
| `PUBLIC_PORT` | the port phones dial, `443` |
| `PROXY_PROTOCOL` | `1` behind a proxy: the phones' port then takes only connections that begin with a PROXY header, and `X-Forwarded-For` is believed |

## Deploy

`docker compose up -d --build` in the folder on the server. Traefik ends TLS for `API_HOST` (Let's
Encrypt) and passes `<route>.<zone>` through untouched, by the name in the handshake. A restart drops
every connection; Macs and phones are back by themselves within seconds.

## Limits

In `limits.go`. A route carries 4 MB/s; after 20 GB in a day it drops to 64 KB/s, which still shows
chats. An address may hold twelve connections no Mac has answered yet, and a route 24 phones.
