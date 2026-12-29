package engine_test

import (
	"bytes"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/pkg/emulator"
	"github.com/wottpal/blitzkvm/pkg/engineipc"
)

func postJSON(t *testing.T, url, bearer, body string) (int, map[string]any) {
	t.Helper()
	req, err := http.NewRequest(http.MethodPost, url, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = resp.Body.Close() }()
	data, _ := io.ReadAll(resp.Body)
	var answer map[string]any
	_ = json.Unmarshal(data, &answer)
	return resp.StatusCode, answer
}

// The app creates a token over its session, an agent uses it at /api/mcp,
// and the app hears of it.
func TestAgentTokenAndActivity(t *testing.T) {
	srv := startEmulatorWith(t, emulator.Config{AgentAccess: true, TokenProof: true})
	h := startEngine(t)
	h.send(engineipc.Command{ID: 1, Cmd: "connect", BaseURL: strings.TrimPrefix(srv.BaseURL(), "http://"), Password: "pw"})
	h.waitFor(10*time.Second, "connected snapshot", func(f frame) bool {
		return f.typ == engineipc.TypeEvent && bytes.Contains(f.payload, []byte(`"Phase":"connected"`))
	})
	// An event may come before the answer to the call that caused it.
	var heard []engineipc.AgentEvent
	note := func(f frame) {
		var evt engineipc.Event
		if f.typ == engineipc.TypeEvent && json.Unmarshal(f.payload, &evt) == nil && evt.Type == "agent" {
			heard = append(heard, *evt.Agent)
		}
	}
	rpc := func(id int64, method, params string) engineipc.RPCResult {
		h.send(engineipc.Command{ID: id, Cmd: "rpc", Method: method, Params: json.RawMessage(params)})
		var result engineipc.RPCResult
		h.waitFor(5*time.Second, method, func(f frame) bool {
			note(f)
			return f.typ == engineipc.TypeRPCResult && json.Unmarshal(f.payload, &result) == nil && result.ID == id
		})
		return result
	}
	agent := func(what, method string) map[string]any {
		next := func() map[string]any {
			for i, evt := range heard {
				if evt.Method == method {
					heard = append(heard[:i:i], heard[i+1:]...)
					params, _ := evt.Params.(map[string]any)
					return params
				}
			}
			return nil
		}
		params := next()
		if params == nil {
			h.waitFor(5*time.Second, what, func(f frame) bool {
				note(f)
				params = next()
				return params != nil
			})
		}
		return params
	}

	if r := rpc(2, "setApiAccessEnabled", `{"enabled":true}`); r.Error != "" {
		t.Fatal(r.Error)
	}
	if state := agent("access state", "apiAccessState"); state["enabled"] != true {
		t.Fatalf("state %v", state)
	}
	var created struct{ ID, Token string }
	if err := json.Unmarshal(rpc(3, "createApiToken", `{"name":"blitzkvm · Test","role":"control","client":"other"}`).Result, &created); err != nil {
		t.Fatal(err)
	}

	nonce := strings.Repeat("ab", 32)
	raw, _ := hex.DecodeString(nonce)
	key := sha256.Sum256([]byte(created.Token))
	mac := hmac.New(sha256.New, key[:])
	mac.Write([]byte("jetkvm-token-proof-v1\n" + created.ID + "\n"))
	mac.Write(raw)
	if code, answer := postJSON(t, srv.BaseURL()+"/api/proof", "", `{"token":"`+created.ID+`","nonce":"`+nonce+`"}`); code != 200 || answer["proof"] != hex.EncodeToString(mac.Sum(nil)) {
		t.Fatalf("proof: %d %v", code, answer)
	}

	call := `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"press_key","arguments":{"keys":"a"}}}`
	if code, answer := postJSON(t, srv.BaseURL()+"/api/mcp", created.Token, call); code != 200 || answer["result"] == nil {
		t.Fatalf("call: %d %v", code, answer)
	}
	if activity := agent("activity", "apiActivity"); activity["token"] != "blitzkvm · Test" || activity["action"] != "Used press_key" {
		t.Fatalf("activity %v", activity)
	}

	rpc(4, "setPersonControl", `{"held":true}`)
	if state := agent("person control", "apiAccessState"); state["personControl"] != true {
		t.Fatalf("state %v", state)
	}
	if _, answer := postJSON(t, srv.BaseURL()+"/api/mcp", created.Token, call); answer["result"].(map[string]any)["isError"] != true {
		t.Fatalf("input while a person has control: %v", answer)
	}

	if r := rpc(5, "revokeApiToken", `{"id":"`+created.ID+`"}`); r.Error != "" {
		t.Fatal(r.Error)
	}
	if code, _ := postJSON(t, srv.BaseURL()+"/api/mcp", created.Token, call); code != http.StatusUnauthorized {
		t.Fatalf("revoked token: %d", code)
	}
}

func TestAgentAccessNeedsFirmware0512(t *testing.T) {
	srv := startEmulator(t)
	h := startEngine(t)
	h.send(engineipc.Command{ID: 1, Cmd: "connect", BaseURL: strings.TrimPrefix(srv.BaseURL(), "http://"), Password: "pw"})
	h.waitFor(10*time.Second, "connected snapshot", func(f frame) bool {
		return f.typ == engineipc.TypeEvent && bytes.Contains(f.payload, []byte(`"Phase":"connected"`))
	})
	h.send(engineipc.Command{ID: 2, Cmd: "rpc", Method: "getApiAccess"})
	res := h.waitFor(5*time.Second, "result", func(f frame) bool { return f.typ == engineipc.TypeRPCResult })
	if !bytes.Contains(res.payload, []byte("Method not found")) {
		t.Fatalf("got %s", res.payload)
	}
}
