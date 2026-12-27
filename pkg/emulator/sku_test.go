package emulator

import (
	"context"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/wottpal/blitzkvm/pkg/client"
)

// The model shows before login (/device/status) and in getLocalVersion from
// firmware 0.5.11 on; older firmware has no such field in either.
func TestDeviceReportsItsModel(t *testing.T) {
	for _, tt := range []struct{ sku, status string }{
		{"", `{"isSetup":true}`},
		{"jetkvm-v2", `{"isSetup":true,"sku":"jetkvm-v2"}`},
	} {
		t.Run("sku="+tt.sku, func(t *testing.T) {
			srv := startTestServer(t, Config{SKU: tt.sku})
			resp, err := (&http.Client{Transport: &http.Transport{DisableKeepAlives: true}}).Get(srv.BaseURL() + "/device/status")
			if err != nil {
				t.Fatal(err)
			}
			defer resp.Body.Close()
			body, err := io.ReadAll(resp.Body)
			if err != nil {
				t.Fatal(err)
			}
			if got := strings.TrimSpace(string(body)); got != tt.status {
				t.Errorf("/device/status = %s, want %s", got, tt.status)
			}
			version, err := connectClient(t, client.Config{BaseURL: srv.BaseURL()}).GetLocalVersion(context.Background())
			if err != nil {
				t.Fatal(err)
			}
			if version.SKU != tt.sku {
				t.Errorf("getLocalVersion sku = %q, want %q", version.SKU, tt.sku)
			}
		})
	}
}
