package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"
)

// Optional local bridge for Cherry agent sessions only. Credentials and
// agent/session pairs never come from the phone or ACP command line.
const cherryBridgeName = "Cherry Studio Agent"

type cherryJSON = map[string]any
type cherryConfig struct {
	Port     int
	Token    string
	Sessions map[string]string // session ID -> agent ID
}

var cherryIdentifier = regexp.MustCompile("^[a-zA-Z0-9_-]{1,160}$")

func cherryConfigPath() string {
	root, e := os.UserConfigDir()
	if e != nil || !filepath.IsAbs(root) || strings.HasPrefix(root, `\\`) {
		return ""
	}
	path := filepath.Join(root, "Sharkode", "cherry-agent.json")
	st, e := os.Lstat(path)
	if e != nil || !st.Mode().IsRegular() || st.Size() > 32768 || runtime.GOOS != "windows" && st.Mode().Perm()&0077 != 0 {
		return ""
	}
	return path
}

type cherrySession struct{ agent, cwd, title, updated string }

func readCherryConfig() cherryConfig {
	var cfg cherryConfig
	data, e := os.ReadFile(cherryConfigPath())
	if e != nil || json.Unmarshal(data, &cfg) != nil || cfg.Port < 1 || cfg.Port > 65535 || len(cfg.Token) < 8 || len(cfg.Sessions) > 24 {
		return cherryConfig{}
	}
	return cfg
}
func cherryCatalog() (cherryConfig, string, map[string]cherrySession) {
	rooms := map[string]cherrySession{}
	cfg := readCherryConfig()
	if len(cfg.Sessions) == 0 {
		return cherryConfig{}, "", rooms
	}
	root, e := os.UserConfigDir()
	if e != nil {
		return cherryConfig{}, "", rooms
	}
	db := filepath.Join(root, "CherryStudio", "Data", "agents.db")
	resolved, e := filepath.EvalSymlinks(db)
	if e != nil || resolved != db {
		return cherryConfig{}, "", rooms
	}
	for _, suffix := range []string{"", "-shm", "-wal", "-journal"} {
		if st, e := os.Lstat(db + suffix); e == nil && !st.Mode().IsRegular() {
			return cherryConfig{}, "", rooms
		}
	}
	var ids []string
	for id, a := range cfg.Sessions {
		if cherryIdentifier.MatchString(id) && cherryIdentifier.MatchString(a) {
			ids = append(ids, "'"+id+"'")
		}
	}
	if len(ids) == 0 {
		return cfg, db, rooms
	}
	for _, v := range localSQL(db, "SELECT id,agent_id,coalesce(name,''),updated_at,accessible_paths FROM sessions WHERE id IN ("+strings.Join(ids, ",")+")", 5, 24, 256<<10) {
		var paths []string
		if cfg.Sessions[v[0]] != v[1] || v[1] == "" || json.Unmarshal([]byte(v[4]), &paths) != nil || len(paths) == 0 || !filepath.IsAbs(paths[0]) || strings.HasPrefix(paths[0], `\\`) || strings.HasPrefix(paths[0], "//") {
			continue
		}
		rooms[v[0]] = cherrySession{v[1], filepath.Clean(paths[0]), canvasRedact(v[2]), v[3]}
	}
	return cfg, db, rooms
}

type cherryLine struct{ role, text, seq, status string }

func cherryLines(db, id string) []cherryLine {
	if !cherryIdentifier.MatchString(id) {
		return nil
	}
	rows := localSQL(db, "SELECT role,CAST(content AS TEXT),CAST(rowid AS TEXT) FROM session_messages WHERE session_id='"+id+"' AND role IN ('user','assistant') ORDER BY rowid DESC LIMIT 200", 3, 200, 8<<20)
	var lines []cherryLine
	for i := len(rows) - 1; i >= 0; i-- {
		var msg struct {
			Message struct{ Status string }
			Blocks  []struct {
				Type    string
				Content json.RawMessage
			}
		}
		if json.Unmarshal([]byte(rows[i][1]), &msg) != nil {
			return nil
		}
		var text []string
		for _, b := range msg.Blocks {
			var segment string
			if b.Type == "main_text" && json.Unmarshal(b.Content, &segment) == nil && segment != "" {
				text = append(text, segment)
			}
		}
		joined := strings.Join(text, "\n")
		if len(joined) > 256<<10 {
			return nil
		}
		// A client can edit an existing row in place without allocating a new ID.
		revision := fmt.Sprintf("%s:%x", rows[i][2], sha256.Sum256([]byte(rows[i][0]+"\x00"+rows[i][1])))
		lines = append(lines, cherryLine{rows[i][0], joined, revision, msg.Message.Status})
	}
	return lines
}

// Cherry 1.9.13 exposes cumulative text snapshots. Only consume public
// text blocks. Reasoning, tool payloads and provider debug fields stay local.
type cherryStream struct {
	id, pending    string
	open, finished bool
	output         strings.Builder
}

func (s *cherryStream) accept(raw string) bool {
	var event struct {
		Type, ID, Text, FinishReason, RawFinishReason string
		Error                                         any
		ProviderMetadata                              struct{ Text struct{ Value *string } }
	}
	if json.Unmarshal([]byte(raw), &event) != nil || event.Error != nil {
		return false
	}
	switch event.Type {
	case "error", "abort", "cancelled":
		return false
	case "text-start":
		if s.open || s.finished {
			return false
		}
		s.id, s.pending, s.open = event.ID, "", true
	case "text-delta":
		if !s.open || s.id != event.ID || s.finished {
			return false
		}
		s.pending = event.Text
	case "text-end":
		if !s.open || s.id != event.ID || s.finished {
			return false
		}
		block := s.pending
		if override := event.ProviderMetadata.Text.Value; override != nil {
			block = *override
		}
		if s.output.Len()+len(block) > 256<<10 {
			return false
		}
		s.output.WriteString(block)
		s.open = false
	case "finish":
		if s.open || s.finished || event.FinishReason != "stop" || event.RawFinishReason != "" && event.RawFinishReason != "success" {
			return false
		}
		s.finished = true
	}
	return true
}

// A stream terminator alone is insufficient. Prefer a matching saved pair,
// otherwise require a complete text stream and an unchanged session.
func cherryPrompt(ctx context.Context, cfg cherryConfig, db, id, seq, text string) (string, string) {
	a := cfg.Sessions[id]
	if !cherryIdentifier.MatchString(a) || !cherryIdentifier.MatchString(id) || strings.TrimSpace(text) == "" || len(text) > 48000 {
		return "", ""
	}
	prior := cherryLines(db, id)
	if len(prior) == 0 || prior[len(prior)-1].seq != seq {
		return "", ""
	}
	payload, _ := json.Marshal(cherryJSON{"content": text})
	url := fmt.Sprintf("http://127.0.0.1:%d/v1/agents/%s/sessions/%s/messages", cfg.Port, a, id)
	req, e := http.NewRequestWithContext(ctx, "POST", url, bytes.NewReader(payload))
	if e != nil {
		return "", ""
	}
	req.Header.Set("Authorization", "Bearer "+cfg.Token)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "text/event-stream")
	client := http.Client{Transport: &http.Transport{DisableKeepAlives: true}, Timeout: 3 * time.Minute, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, e := client.Do(req)
	if e != nil {
		return "", ""
	}
	defer res.Body.Close()
	if res.StatusCode/100 != 2 || strings.TrimSpace(strings.Split(res.Header.Get("Content-Type"), ";")[0]) != "text/event-stream" {
		return "", ""
	}
	scan := bufio.NewScanner(io.LimitReader(res.Body, 16<<20))
	scan.Buffer(nil, 2<<20)
	var stream cherryStream
	for scan.Scan() {
		raw, ok := strings.CutPrefix(scan.Text(), "data:")
		if !ok {
			continue
		}
		if strings.TrimSpace(raw) != "[DONE]" {
			if !stream.accept(raw) {
				return "", ""
			}
			continue
		}
		for n := 0; n < 10; n++ {
			if ctx.Err() != nil {
				return "", ""
			}
			rows := cherryLines(db, id)
			l := len(rows)
			if l >= 3 && rows[l-3].seq == seq && rows[l-2].role == "user" && rows[l-2].text == text && rows[l-1].role == "assistant" && rows[l-1].text != "" && (rows[l-1].status == "" || rows[l-1].status == "success") {
				return canvasRedact(rows[l-1].text), rows[l-1].seq
			}
			if stream.finished && n >= 1 && l > 0 && rows[l-1].seq == seq && strings.TrimSpace(stream.output.String()) != "" {
				return canvasRedact(stream.output.String()), seq
			}
			time.Sleep(100 * time.Millisecond)
		}
		return "", ""
	}
	return "", ""
}

type cherryRequest struct {
	ID     json.RawMessage
	Method string
	Params struct {
		SessionID, Cwd string
		Prompt         []struct{ Type, Text string }
	}
}
type cherryLoaded struct{ agent, cwd, seq string }

func runCherryBridge(in io.Reader, out io.Writer) {
	ctx, stop := context.WithCancel(context.Background())
	defer stop()
	incoming := make(chan cherryRequest, 16)
	go func() {
		defer stop()
		scan := bufio.NewScanner(in)
		scan.Buffer(nil, 1<<20)
		for scan.Scan() {
			var q cherryRequest
			if json.Unmarshal(scan.Bytes(), &q) != nil {
				return
			}
			select {
			case incoming <- q:
			case <-ctx.Done():
				return
			}
		}
	}()
	enc := json.NewEncoder(out)
	loaded := map[string]cherryLoaded{}
	type reply struct {
		id, text, seq string
		rpc           json.RawMessage
	}
	replies := make(chan reply, 1)
	busy := map[string]context.CancelFunc{}
	update := func(id, role, text string) {
		if role == "assistant" {
			role = "agent"
		}
		enc.Encode(cherryJSON{"jsonrpc": "2.0", "method": "session/update", "params": cherryJSON{"sessionId": id, "update": cherryJSON{"sessionUpdate": role + "_message_chunk", "content": cherryJSON{"type": "text", "text": text}}}})
	}
	respond := func(rpc json.RawMessage, result cherryJSON) {
		value := cherryJSON{"jsonrpc": "2.0", "id": rpc}
		if result == nil {
			value["error"] = cherryJSON{"code": -32000, "message": "未确认 Cherry Studio 原会话，请在电脑核对后刷新。"}
		} else {
			value["result"] = result
		}
		enc.Encode(value)
	}
	for {
		select {
		case <-ctx.Done():
			return
		case r := <-replies:
			busy[r.id]()
			delete(busy, r.id)
			_, _, permitted := cherryCatalog()
			prev := loaded[r.id]
			if r.text == "" || permitted[r.id].agent != prev.agent || permitted[r.id].cwd != prev.cwd {
				delete(loaded, r.id)
				respond(r.rpc, nil)
				continue
			}
			loadedRoom := loaded[r.id]
			loadedRoom.seq = r.seq
			loaded[r.id] = loadedRoom
			update(r.id, "assistant", r.text)
			respond(r.rpc, cherryJSON{"stopReason": "end_turn", "_meta": cherryJSON{"sharkodeTransient": r.seq == prev.seq}})
		case q := <-incoming:
			id := q.Params.SessionID
			if q.Method == "session/cancel" {
				if cancel := busy[id]; cancel != nil {
					cancel()
				}
				continue
			}
			if len(q.ID) == 0 {
				continue
			}
			if q.Method == "initialize" {
				respond(q.ID, cherryJSON{"protocolVersion": 1, "agentCapabilities": cherryJSON{"loadSession": true, "sessionCapabilities": cherryJSON{"list": cherryJSON{}}}})
				continue
			}
			cfg, db, rooms := cherryCatalog()
			room, ok := rooms[id]
			var result cherryJSON
			switch q.Method {
			case "session/list":
				list := []cherryJSON{}
				for key, r := range rooms {
					list = append(list, cherryJSON{"sessionId": key, "cwd": r.cwd, "title": r.title, "updatedAt": r.updated})
				}
				result = cherryJSON{"sessions": list}
			case "session/load":
				if busy[id] != nil {
					break
				}
				delete(loaded, id)
				if !ok || q.Params.Cwd != room.cwd {
					break
				}
				lines := cherryLines(db, id)
				if len(lines) == 0 {
					break
				}
				for _, line := range lines {
					if line.text != "" {
						update(id, line.role, canvasRedact(line.text))
					}
				}
				loaded[id] = cherryLoaded{room.agent, room.cwd, lines[len(lines)-1].seq}
				result = cherryJSON{}
			case "session/prompt":
				previous := loaded[id]
				if !ok || busy[id] != nil || previous.agent != room.agent || previous.cwd != room.cwd || len(q.Params.Prompt) != 1 || q.Params.Prompt[0].Type != "text" {
					break
				}
				req, cancel := context.WithCancel(ctx)
				busy[id] = cancel
				go func() {
					text, seq := cherryPrompt(req, cfg, db, id, previous.seq, q.Params.Prompt[0].Text)
					select {
					case replies <- reply{id, text, seq, q.ID}:
					case <-ctx.Done():
					}
				}()
				continue
			}
			respond(q.ID, result)
		}
	}
}
