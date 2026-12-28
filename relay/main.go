// The relay behind Moonwave's internet route. A child unit waits in a room, a parent unit comes in,
// and from then on the relay copies messages between the two. They are encrypted end to end, and the
// relay neither stores nor logs them.
//
//	GET /v1/<room>/child    waits until a parent unit comes, one waiting connection per room
//	GET /v1/<room>/parent   joined with the waiting child unit, or closed with code 4404
//	GET /health             "ok"
package main

import (
	"context"
	"errors"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"regexp"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/coder/websocket"
)

// Anyone can reach the relay, so everything has a limit. A connection carries about 3 kB/s of sound.
const (
	maxMessage     = 64 << 10
	bytesPerSecond = 16 << 10
	burst          = 256 << 10
	maxConns       = 2000
	maxPerAddress  = 40
	maxPerRoom     = 16
	nobodyThere    = websocket.StatusCode(4404)
)

var (
	pingEvery   = 20 * time.Second
	pingTimeout = 15 * time.Second
	validRoom   = regexp.MustCompile(`^[0-9a-f]{32}$`)
)

type waiting struct {
	conn   *websocket.Conn
	parent chan *websocket.Conn // the parent unit that was joined
	gone   chan struct{}
}

type relay struct {
	mu        sync.Mutex
	rooms     map[string]*waiting
	total     int
	byAddress map[string]int
	byRoom    map[string]int
}

func newRelay() *relay {
	return &relay{rooms: map[string]*waiting{}, byAddress: map[string]int{}, byRoom: map[string]int{}}
}

func (r *relay) enter(address, room string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.total >= maxConns || r.byAddress[address] >= maxPerAddress || r.byRoom[room] >= maxPerRoom {
		return false
	}
	r.total++
	r.byAddress[address]++
	r.byRoom[room]++
	return true
}

func (r *relay) leave(address, room string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.total--
	for m, key := range map[*map[string]int]string{&r.byAddress: address, &r.byRoom: room} {
		if (*m)[key]--; (*m)[key] <= 0 {
			delete(*m, key)
		}
	}
}

// The relay listens on localhost behind a proxy, which puts the real address last.
func addressOf(req *http.Request) string {
	if list := strings.Split(req.Header.Get("X-Forwarded-For"), ","); list[0] != "" {
		return strings.TrimSpace(list[len(list)-1])
	}
	host, _, _ := net.SplitHostPort(req.RemoteAddr)
	return host
}

func (r *relay) serve(w http.ResponseWriter, req *http.Request) {
	room, side := req.PathValue("room"), req.PathValue("side")
	if !validRoom.MatchString(room) || (side != "child" && side != "parent") {
		http.NotFound(w, req)
		return
	}
	address := addressOf(req)
	if !r.enter(address, room) {
		http.Error(w, "too many connections", http.StatusTooManyRequests)
		return
	}
	defer r.leave(address, room)
	conn, err := websocket.Accept(w, req, &websocket.AcceptOptions{CompressionMode: websocket.CompressionDisabled})
	if err != nil {
		return
	}
	defer conn.CloseNow()
	conn.SetReadLimit(maxMessage)
	ctx, cancel := context.WithCancel(req.Context())
	defer cancel()
	if side == "child" {
		r.child(ctx, cancel, conn, room)
	} else {
		r.parent(ctx, cancel, conn, room)
	}
}

func (r *relay) child(ctx context.Context, cancel func(), conn *websocket.Conn, room string) {
	me := &waiting{conn: conn, parent: make(chan *websocket.Conn, 1), gone: make(chan struct{})}
	defer close(me.gone)
	r.mu.Lock()
	old := r.rooms[room]
	r.rooms[room] = me
	r.mu.Unlock()
	if old != nil { // left over from before the child unit lost its network
		old.conn.CloseNow()
	}
	defer func() {
		r.mu.Lock()
		if r.rooms[room] == me {
			delete(r.rooms, room)
		}
		r.mu.Unlock()
	}()
	go keepAlive(ctx, cancel, conn)

	// Pongs only arrive while something reads, so this reads from the start. A child unit has nothing to
	// say before a parent unit is there.
	bucket := newBucket()
	var parent *websocket.Conn
	for {
		kind, data, err := conn.Read(ctx)
		if parent == nil {
			select {
			case parent = <-me.parent:
			default:
			}
		}
		if err != nil {
			if parent != nil {
				parent.CloseNow()
			}
			return
		}
		if parent == nil || !bucket.take(ctx, len(data)) || write(ctx, parent, kind, data) != nil {
			if parent != nil {
				parent.CloseNow()
			}
			return
		}
	}
}

func (r *relay) parent(ctx context.Context, cancel func(), conn *websocket.Conn, room string) {
	r.mu.Lock()
	child := r.rooms[room]
	if child != nil {
		delete(r.rooms, room)
		child.parent <- conn
	}
	r.mu.Unlock()
	if child == nil {
		conn.Close(nobodyThere, "nobody there")
		return
	}
	defer child.conn.CloseNow()
	go keepAlive(ctx, cancel, conn)
	go func() {
		select {
		case <-child.gone:
			cancel()
		case <-ctx.Done():
		}
	}()
	bucket := newBucket()
	for {
		kind, data, err := conn.Read(ctx)
		if err != nil || !bucket.take(ctx, len(data)) || write(ctx, child.conn, kind, data) != nil {
			return
		}
	}
}

func write(ctx context.Context, conn *websocket.Conn, kind websocket.MessageType, data []byte) error {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	return conn.Write(ctx, kind, data)
}

func keepAlive(ctx context.Context, cancel func(), conn *websocket.Conn) {
	tick := time.NewTicker(pingEvery)
	defer tick.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-tick.C:
			ping, done := context.WithTimeout(ctx, pingTimeout)
			err := conn.Ping(ping)
			done()
			if err != nil {
				cancel()
				conn.CloseNow()
				return
			}
		}
	}
}

// bucket slows a sender down to bytesPerSecond.
type bucket struct {
	left float64
	last time.Time
}

func newBucket() *bucket { return &bucket{left: burst, last: time.Now()} }

func (b *bucket) take(ctx context.Context, n int) bool {
	now := time.Now()
	b.left = min(burst, b.left+now.Sub(b.last).Seconds()*bytesPerSecond)
	b.last = now
	b.left -= float64(n)
	if b.left >= 0 {
		return true
	}
	select {
	case <-time.After(time.Duration(-b.left / bytesPerSecond * float64(time.Second))):
		return true
	case <-ctx.Done():
		return false
	}
}

func handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/{room}/{side}", newRelay().serve)
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok\n")) })
	return mux
}

func main() {
	listen := os.Getenv("LISTEN")
	if listen == "" {
		listen = "127.0.0.1:8090"
	}
	server := &http.Server{Addr: listen, Handler: handler(), ReadHeaderTimeout: 10 * time.Second, MaxHeaderBytes: 16 << 10}
	stop, done := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer done()
	go func() { <-stop.Done(); server.Close() }()
	log.Printf("listening on %s", listen)
	if err := server.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}
