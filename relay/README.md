# Moonwave relay

Joins a child unit and a parent unit that can't reach each other directly, and copies messages between them. The
messages are encrypted from one unit to the other. The relay can't read them, stores nothing and logs no connections.

- `GET /v1/<room>/child`: the child unit waits here. One waiting connection per room, a newer one replaces the older.
- `GET /v1/<room>/parent`: joined with the waiting child unit. With nobody there, it's closed with code 4404.
- `GET /health`

It listens on `127.0.0.1:8090` (`LISTEN` changes that) and speaks plain HTTP, so it needs something in front that does
TLS and passes WebSockets. It takes the address for its limits from the last entry in `X-Forwarded-For`, so nobody
should reach it except through that. Without that header everyone counts as one address and shares its 40 connections.
It keeps everything in memory: a restart just makes the units connect again.

```sh
docker run --rm -v "$PWD":/src -w /src golang:1.26-alpine go test ./...
docker build -t moonwave-relay . && docker run -p 127.0.0.1:8090:8090 moonwave-relay
```

The app reads the relay's address from `relay.json` at the top of this repo: `{ "url": "wss://relay.example.com" }`.
Empty means there is none, and the app says so when someone turns the internet connection on. It has to be `wss://`.

To move the relay, start it in the new place, change `relay.json` on `main`, and stop the old one half an hour later. No
app update is needed: running units look at the file every ten minutes, or every two while they can't connect, and GitHub
may serve the old one for five minutes more. A connection in use stays on the old relay until that stops.
