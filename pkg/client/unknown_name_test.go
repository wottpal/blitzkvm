package client

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// A JetKVM without a password answers a name it doesn't know with a 421. The
// window says what to do about it, whether the ID check or signaling meets
// it first.
func TestConnectExplainsAnUnknownName(t *testing.T) {
	device := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusMisdirectedRequest)
		_, _ = w.Write([]byte(`{"error":"Unknown host","hint":"..."}`))
	}))
	defer device.Close()
	for _, expected := range []string{"", "0123456789abcdef"} {
		c, err := New(Config{BaseURL: device.URL, ExpectedDeviceID: expected})
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		err = c.Connect(ctx)
		cancel()
		c.Close()
		if !errors.Is(err, errUnknownName) {
			t.Errorf("expected ID %q: %v, want errUnknownName", expected, err)
		}
	}
}
