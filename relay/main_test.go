package main

import (
	"bytes"
	"context"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
)

const room = "00112233445566778899aabbccddeeff"

func dial(t *testing.T, url, path string) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, _, err := websocket.Dial(ctx, strings.Replace(url, "http", "ws", 1)+path, nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.CloseNow() })
	return conn
}

func send(t *testing.T, conn *websocket.Conn, text string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := conn.Write(ctx, websocket.MessageBinary, []byte(text)); err != nil {
		t.Fatal(err)
	}
}

func expect(t *testing.T, conn *websocket.Conn, text string) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	kind, data, err := conn.Read(ctx)
	if err != nil || kind != websocket.MessageBinary || string(data) != text {
		t.Fatalf("got %v %q %v, want %q", kind, data, err, text)
	}
}

func closed(t *testing.T, conn *websocket.Conn) error {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, _, err := conn.Read(ctx)
	if err == nil || ctx.Err() != nil {
		t.Fatalf("still open: %v", err)
	}
	return err
}

func start(t *testing.T) string {
	server := httptest.NewServer(handler())
	t.Cleanup(server.Close)
	return server.URL
}

func TestTwoParents(t *testing.T) {
	url := start(t)
	child1 := dial(t, url, "/v1/"+room+"/child")
	time.Sleep(50 * time.Millisecond)
	parent1 := dial(t, url, "/v1/"+room+"/parent")
	send(t, parent1, "hello 1")
	expect(t, child1, "hello 1")
	child2 := dial(t, url, "/v1/"+room+"/child") // the next one waits
	time.Sleep(50 * time.Millisecond)
	parent2 := dial(t, url, "/v1/"+room+"/parent")
	send(t, parent2, "hello 2")
	expect(t, child2, "hello 2")
	send(t, child1, "for 1")
	send(t, child2, "for 2")
	expect(t, parent1, "for 1")
	expect(t, parent2, "for 2")
	parent1.CloseNow()
	closed(t, child1)
	send(t, child2, "still there")
	expect(t, parent2, "still there")
	child2.CloseNow()
	closed(t, parent2)
}

func TestNobodyThere(t *testing.T) {
	url := start(t)
	err := closed(t, dial(t, url, "/v1/"+room+"/parent"))
	if websocket.CloseStatus(err) != nobodyThere {
		t.Fatal(err)
	}
	dial(t, url, "/v1/"+strings.Repeat("f", 32)+"/child") // another room
	time.Sleep(50 * time.Millisecond)
	if err := closed(t, dial(t, url, "/v1/"+room+"/parent")); websocket.CloseStatus(err) != nobodyThere {
		t.Fatal(err)
	}
}

func TestNewerChildReplacesOlder(t *testing.T) {
	url := start(t)
	old := dial(t, url, "/v1/"+room+"/child")
	time.Sleep(50 * time.Millisecond)
	child := dial(t, url, "/v1/"+room+"/child")
	closed(t, old)
	time.Sleep(50 * time.Millisecond)
	parent := dial(t, url, "/v1/"+room+"/parent")
	send(t, parent, "hi")
	expect(t, child, "hi")
}

func TestChildVanishesWhileWaiting(t *testing.T) {
	pingEvery, pingTimeout = 200*time.Millisecond, 200*time.Millisecond
	defer func() { pingEvery, pingTimeout = 20*time.Second, 15*time.Second }()
	url := start(t)
	dial(t, url, "/v1/"+room+"/child") // never reads, so it never answers a ping
	time.Sleep(700 * time.Millisecond)
	if err := closed(t, dial(t, url, "/v1/"+room+"/parent")); websocket.CloseStatus(err) != nobodyThere {
		t.Fatal(err)
	}
}

func TestLimits(t *testing.T) {
	url := start(t)
	if _, _, err := websocket.Dial(context.Background(), strings.Replace(url, "http", "ws", 1)+"/v1/short/child", nil); err == nil {
		t.Fatal("bad room accepted")
	}
	child := dial(t, url, "/v1/"+room+"/child")
	time.Sleep(50 * time.Millisecond)
	parent := dial(t, url, "/v1/"+room+"/parent")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	parent.Write(ctx, websocket.MessageBinary, bytes.Repeat([]byte("x"), maxMessage+1))
	closed(t, child)
	var opened int
	for i := 0; i < maxPerRoom+5; i++ {
		if conn, _, err := websocket.Dial(ctx, strings.Replace(url, "http", "ws", 1)+"/v1/"+strings.Repeat("a", 32)+"/child", nil); err == nil {
			opened++
			defer conn.CloseNow()
		}
	}
	if opened == 0 {
		t.Fatal("none opened")
	}
}
