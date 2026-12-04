package rig

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

// TestPingIsExact: the relay answers a ping only when the message is
// exactly {"op":"ping"} (a Worker's auto-response matches the text), and
// closes a socket that doesn't ping. A trailing newline would cost the
// relay route every 75 s.
func TestPingIsExact(t *testing.T) {
	got := make(chan string, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		c, err := (&websocket.Upgrader{}).Upgrade(w, r, nil)
		if err != nil {
			return
		}
		defer c.Close()
		_, data, _ := c.ReadMessage()
		got <- string(data)
	}))
	defer srv.Close()
	c, _, err := websocket.DefaultDialer.Dial("ws"+strings.TrimPrefix(srv.URL, "http"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := (&conn{c: c}).write(map[string]string{"op": "ping"}); err != nil {
		t.Fatal(err)
	}
	select {
	case text := <-got:
		if text != `{"op":"ping"}` {
			t.Fatalf("the ping is %q", text)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no ping arrived")
	}
}

func TestChannelURLs(t *testing.T) {
	for base, want := range map[string]string{"http://192.168.1.40": "ws://192.168.1.40/approvals/v1/ws",
		"https://mac-mini-jetkvm.example.ts.net/": "wss://mac-mini-jetkvm.example.ts.net/approvals/v1/ws",
		"192.168.1.40": "ws://192.168.1.40/approvals/v1/ws"} {
		if got, err := directURL(base); err != nil || got != want {
			t.Errorf("directURL(%q) = %q, %v", base, got, err)
		}
	}
	for base, want := range map[string]string{"https://relay.example": "wss://relay.example/v1/b/BROKER/approver/ME",
		"https://relay.example/x/": "wss://relay.example/x/v1/b/BROKER/approver/ME", "http://127.0.0.1:8787": "ws://127.0.0.1:8787/v1/b/BROKER/approver/ME"} {
		if got, err := relayURL(base, "BROKER", "ME"); err != nil || got != want {
			t.Errorf("relayURL(%q) = %q, %v", base, got, err)
		}
	}
	if _, err := directURL("http://"); err == nil {
		t.Error("an address without a host")
	}
}
