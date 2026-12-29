package emulator

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strings"
	"time"
)

// API tokens and the MCP server, as firmware 0.5.12 has them (upstream
// api_access.go, api_mcp.go), and fork firmware D24's proof (api_proof.go).
// The tools do nothing but show up in the input log and as activity.

// FeatureTokenProof is fork firmware D24: POST /api/proof.
const FeatureTokenProof = "tokenProof"

// mcpTools is the tool list of release/0.5.12-fork.4, each with the role it
// needs. The app's own copy is checked against it (AgentToolsTests).
//
//go:embed mcp_tools.json
var mcpToolsJSON []byte

type mcpTool struct {
	Name        string `json:"name"`
	Role        string `json:"role"`
	Description string `json:"description"`
	InputSchema struct {
		Type       string                     `json:"type"`
		Properties map[string]json.RawMessage `json:"properties"`
		Required   []string                   `json:"required,omitempty"`
	} `json:"inputSchema"`
}

var mcpRoles = map[string]int{"view": 1, "control": 2, "admin": 3}

type apiToken struct {
	ID         string     `json:"id"`
	Name       string     `json:"name"`
	Role       string     `json:"role"`
	Client     string     `json:"client"`
	LastUsedAt *time.Time `json:"lastUsedAt"`
	ExpiresAt  *time.Time `json:"expiresAt"`
	hash       [sha256.Size]byte
}

// mcpInputTools are the tools a person's control stops. Terminal and serial
// refuse input then too; power and disk images go on.
var mcpInputTools = map[string]bool{"click": true, "move_mouse": true, "drag": true, "scroll": true, "type_text": true, "paste_text": true, "press_key": true}

func (t apiToken) expired() bool { return t.ExpiresAt != nil && !time.Now().Before(*t.ExpiresAt) }

type apiState struct {
	enabled       bool
	personControl bool
	tokens        []apiToken
	// calls holds running tool calls, so taking control stops them.
	calls map[int]context.CancelFunc
	next  int
}

// MCPToken creates a token as createApiToken does and turns access on (for
// tests without a session).
func (s *Server) MCPToken(name, role string) (id, secret string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.api.enabled = true
	return s.createTokenLocked(name, role, "other", 0)
}

func (s *Server) createTokenLocked(name, role, clientName string, days int) (id, secret string) {
	random := func(n int) string {
		b := make([]byte, n)
		_, _ = rand.Read(b)
		return hex.EncodeToString(b)
	}
	id, secret = random(8), "jk_"+random(24)
	token := apiToken{ID: id, Name: name, Role: role, Client: clientName, hash: sha256.Sum256([]byte(secret))}
	if days > 0 {
		at := time.Now().Add(time.Duration(days) * 24 * time.Hour)
		token.ExpiresAt = &at
	}
	s.api.tokens = append(s.api.tokens, token)
	return id, secret
}

// apiRPC answers the methods of agent access; ok is false for others. It
// runs with s.mu held; after runs without.
func (s *Server) apiRPC(method string, params map[string]any) (result any, failure string, after func(), ok bool) {
	announce := func() func() {
		state := map[string]any{"enabled": s.api.enabled, "personControl": s.api.personControl}
		sess := s.session
		return func() {
			if sess != nil {
				_ = sess.sendEvent("apiAccessState", state)
			}
		}
	}
	switch method {
	case "getApiAccess":
		tokens := append([]apiToken{}, s.api.tokens...)
		return map[string]any{"enabled": s.api.enabled, "personControl": s.api.personControl, "tokens": tokens}, "", nil, true
	case "setApiAccessEnabled":
		s.api.enabled, _ = params["enabled"].(bool)
		return nil, "", announce(), true
	case "setPersonControl":
		s.api.personControl, _ = params["held"].(bool)
		if s.api.personControl {
			for _, cancel := range s.api.calls {
				cancel()
			}
		}
		return nil, "", announce(), true
	case "createApiToken":
		name, _ := params["name"].(string)
		role, _ := params["role"].(string)
		clientName, _ := params["client"].(string)
		days, _ := params["expiresInDays"].(float64)
		if name = strings.TrimSpace(name); name == "" || len(name) > 64 {
			return nil, "the token name must have 1 to 64 characters", nil, true
		}
		if mcpRoles[role] == 0 {
			return nil, "unknown role: " + role, nil, true
		}
		id, secret := s.createTokenLocked(name, role, clientName, int(days))
		return map[string]string{"id": id, "token": secret}, "", nil, true
	case "revokeApiToken":
		id, _ := params["id"].(string)
		before := len(s.api.tokens)
		s.api.tokens = slices.DeleteFunc(s.api.tokens, func(t apiToken) bool { return t.ID == id })
		if len(s.api.tokens) == before {
			return nil, "unknown token: " + id, nil, true
		}
		return nil, "", nil, true
	}
	return nil, "", nil, false
}

func apiError(w http.ResponseWriter, status, code int, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": nil, "error": map[string]any{"code": code, "message": message}})
}

// authenticate finds the request's token, or answers as the firmware does.
func (s *Server) authenticate(w http.ResponseWriter, r *http.Request) (apiToken, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.api.enabled {
		apiError(w, http.StatusForbidden, -32004, "API access is off. A person must turn it on in the JetKVM settings.")
		return apiToken{}, false
	}
	secret, _ := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	hash := sha256.Sum256([]byte(secret))
	for i := range s.api.tokens {
		if s.api.tokens[i].hash == hash && !s.api.tokens[i].expired() {
			now := time.Now().UTC()
			s.api.tokens[i].LastUsedAt = &now
			return s.api.tokens[i], true
		}
	}
	apiError(w, http.StatusUnauthorized, -32001, "The token is not valid. It was revoked or it never existed.")
	return apiToken{}, false
}

func (s *Server) handleAPIProof(w http.ResponseWriter, r *http.Request) {
	if !s.cfg.TokenProof {
		http.NotFound(w, r)
		return
	}
	var request struct{ Token, Nonce string }
	err := json.NewDecoder(io.LimitReader(r.Body, 1024)).Decode(&request)
	nonce, nonceErr := hex.DecodeString(request.Nonce)
	if err != nil || nonceErr != nil || len(nonce) != 32 {
		apiError(w, http.StatusBadRequest, -32602, "bad request")
		return
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.api.enabled {
		apiError(w, http.StatusForbidden, -32004, "API access is off. A person must turn it on in the JetKVM settings.")
		return
	}
	i := slices.IndexFunc(s.api.tokens, func(t apiToken) bool { return t.ID == request.Token })
	if i < 0 || s.api.tokens[i].expired() {
		apiError(w, http.StatusUnauthorized, -32001, "The token is not valid. It was revoked or it never existed.")
		return
	}
	mac := hmac.New(sha256.New, s.api.tokens[i].hash[:])
	mac.Write([]byte("jetkvm-token-proof-v1\n" + request.Token + "\n"))
	mac.Write(nonce)
	_ = json.NewEncoder(w).Encode(map[string]string{"proof": hex.EncodeToString(mac.Sum(nil))})
}

func (s *Server) handleAPIMCP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.NotFound(w, r)
		return
	}
	body, _ := io.ReadAll(io.LimitReader(r.Body, 1<<20))
	token, ok := s.authenticate(w, r)
	if !ok {
		return
	}
	var request struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
		Params struct {
			Name      string                     `json:"name"`
			Arguments map[string]json.RawMessage `json:"arguments"`
		} `json:"params"`
	}
	if json.Unmarshal(body, &request) != nil || request.Method == "" {
		apiError(w, http.StatusBadRequest, -32700, "Send one JSON-RPC 2.0 request object with a method.")
		return
	}
	if s.cfg.Faults.DropMCPCalls && request.Method == "tools/call" {
		// The request arrived, and the connection breaks before the answer.
		s.appendInput("mcp", "dropped", string(body))
		if conn, _, err := w.(http.Hijacker).Hijack(); err == nil {
			_ = conn.Close()
		}
		return
	}
	var tools []mcpTool
	_ = json.Unmarshal(mcpToolsJSON, &tools)
	tools = slices.DeleteFunc(tools, func(t mcpTool) bool { return mcpRoles[t.Role] > mcpRoles[token.Role] })
	if s.cfg.OldMCPTools {
		// Stock 0.5.12: no layout, system or seconds, and other arguments are
		// ignored.
		for i := range tools {
			for _, name := range []string{"layout", "system", "seconds"} {
				delete(tools[i].InputSchema.Properties, name)
			}
		}
	}
	answer := func(result any) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": request.ID, "result": result})
	}
	text := func(message string, isError bool) {
		result := map[string]any{"content": []any{map[string]string{"type": "text", "text": message}}}
		if isError {
			result["isError"] = true
		}
		answer(result)
	}
	switch request.Method {
	case "initialize":
		answer(map[string]any{"protocolVersion": "2025-06-18", "capabilities": map[string]any{"tools": map[string]any{}},
			"serverInfo": map[string]string{"name": "jetkvm", "version": s.cfg.DeviceVersion}})
	case "tools/list":
		list := []map[string]any{}
		for _, tool := range tools {
			list = append(list, map[string]any{"name": tool.Name, "description": tool.Description, "inputSchema": tool.InputSchema})
		}
		answer(map[string]any{"tools": list})
	case "tools/call":
		i := slices.IndexFunc(tools, func(t mcpTool) bool { return t.Name == request.Params.Name })
		if i < 0 {
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": request.ID,
				"error": map[string]any{"code": -32602, "message": "Unknown tool: " + request.Params.Name}})
			return
		}
		tool := tools[i]
		if !s.cfg.OldMCPTools {
			for name := range request.Params.Arguments {
				if _, known := tool.InputSchema.Properties[name]; !known && len(tool.InputSchema.Properties) > 0 {
					text(fmt.Sprintf("%s does not have the argument %q.", tool.Name, name), true)
					return
				}
			}
		}
		arguments, _ := json.Marshal(request.Params.Arguments)
		s.appendInput("mcp", tool.Name, string(arguments))
		ctx, done := s.startCall(r.Context(), mcpInputTools[tool.Name])
		defer done()
		if ctx.Err() != nil {
			text("A person has control of the keyboard and mouse. Wait and try again.", true)
			return
		}
		s.announceActivity(token, tool)
		if raw, slow := request.Params.Arguments["seconds"]; slow {
			var seconds float64
			_ = json.Unmarshal(raw, &seconds)
			select {
			case <-ctx.Done():
				s.appendInput("mcp", "cancelled", tool.Name)
				text("The input was stopped before the end.", true)
				return
			case <-time.After(time.Duration(seconds * float64(time.Second))):
			}
		}
		if tool.Role == "view" {
			// A 1x1 GIF: enough of an image to pass through.
			answer(map[string]any{"content": []any{
				map[string]string{"type": "text", "text": fmt.Sprintf("The screen is %dx%d.", s.cfg.Width, s.cfg.Height)},
				map[string]string{"type": "image", "mimeType": "image/gif", "data": "R0lGODlhAQABAAAAACwAAAAAAQABAAA="},
			}})
			return
		}
		text(tool.Name+" done", false)
	default:
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": request.ID,
			"error": map[string]any{"code": -32601, "message": "Method not found: " + request.Method}})
	}
}

// startCall runs a tool call until the client leaves or, for input, a person
// takes control.
func (s *Server) startCall(parent context.Context, input bool) (context.Context, func()) {
	ctx, cancel := context.WithCancel(parent)
	s.mu.Lock()
	defer s.mu.Unlock()
	if !input {
		return ctx, cancel
	}
	if s.api.personControl {
		cancel()
		return ctx, func() {}
	}
	if s.api.calls == nil {
		s.api.calls = map[int]context.CancelFunc{}
	}
	id := s.api.next
	s.api.next++
	s.api.calls[id] = cancel
	return ctx, func() {
		cancel()
		s.mu.Lock()
		delete(s.api.calls, id)
		s.mu.Unlock()
	}
}

func (s *Server) announceActivity(token apiToken, tool mcpTool) {
	action := "Took a screenshot"
	if tool.Role != "view" {
		action = "Used " + tool.Name
	}
	s.mu.Lock()
	sess := s.session
	s.mu.Unlock()
	if sess != nil {
		_ = sess.sendEvent("apiActivity", map[string]string{"token": token.Name, "client": token.Client, "action": action})
	}
}
