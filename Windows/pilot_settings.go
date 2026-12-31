package main

import (
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
)

type pilotView struct {
	Last                        string
	Endpoint, Model             string
	Saved, Enabled, Vision, OCR bool
	Protocol                    string
}

func pilotFile(p *profile) string {
	if p == nil || p.Username == "" {
		return ""
	}
	dir, e := os.UserConfigDir()
	if e != nil {
		return ""
	}
	return filepath.Join(dir, "PulseLink", fmt.Sprintf("pilot-%x.dpapi", sha256.Sum256([]byte(p.endpoint()+"\n"+p.Username))))
}
func readPilot(p *profile) pilotConfig {
	data, e := os.ReadFile(pilotFile(p))
	if e != nil {
		return pilotConfig{}
	}
	raw, e := pilotProtect(data, false)
	var c pilotConfig
	if e != nil || json.Unmarshal(raw, &c) != nil || !c.valid() {
		return pilotConfig{}
	}
	return c
}
func (g *pilotGate) view(p *profile) pilotView {
	c := readPilot(p)
	return pilotView{g.lastStatus(), c.Endpoint, c.Model, c.valid(), g.current.Load() != nil, c.Vision, c.OCR, c.Protocol}
}

// Accept a provider base URL as well as a complete Chat Completions endpoint.
// Normalize before comparing saved credentials; never reuse a key on another route.
func pilotEndpoint(input string) (string, error) {
	u, e := url.Parse(strings.TrimSpace(input))
	if e != nil || u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || u.Opaque != "" || u.RawPath != "" {
		return "", fmt.Errorf("请填写 HTTPS 模型地址，例如 https://api.example.com/v1，不要附带密钥或查询参数。")
	}
	u.Path = strings.TrimRight(u.Path, "/")
	if u.Path == "" {
		u.Path = "/v1"
	}
	if !strings.HasSuffix(u.Path, "/chat/completions") {
		u.Path += "/chat/completions"
	}
	return u.String(), nil
}

func (g *pilotGate) configure(p *profile, r *http.Request) error {
	file := pilotFile(p)
	if file == "" {
		return fmt.Errorf("请先登录电脑端。")
	}
	switch r.PostFormValue("pilotAction") {
	case "stop":
		g.disable()
		return nil
	case "forget":
		g.disable()
		if e := os.Remove(file); e != nil && !os.IsNotExist(e) {
			return fmt.Errorf("无法移除配置。")
		}
		return nil
	case "enable", "testLive":
	default:
		return fmt.Errorf("无效操作。")
	}
	if !p.Allowed || p.endpoint() != productionServer || !strings.Contains(p.Token, ":dev.") {
		return fmt.Errorf("请先登录并允许远程连接。")
	}
	protocol := r.PostFormValue("protocol")
	endpoint, err := pilotEndpoint(r.PostFormValue("endpoint"))
	if protocol != "" {
		endpoint = strings.TrimSpace(r.PostFormValue("endpoint"))
		err = nil
	}
	if err != nil {
		return err
	}
	c := pilotConfig{endpoint, strings.TrimSpace(r.PostFormValue("model")), strings.TrimSpace(r.PostFormValue("apiKey")), r.PostFormValue("vision") == "on", r.PostFormValue("ocr") == "on", protocol}
	if c.Key == "" {
		old := readPilot(p)
		if old.Key == "" {
			return fmt.Errorf("请填写 API Key。")
		}
		if c.Endpoint != old.Endpoint || c.Protocol != old.Protocol {
			return fmt.Errorf("更换地址时请重新输入密钥。")
		}
		c.Key = old.Key
	}
	if protocol != "" {
		if _, e := c.liveRequest(); e != nil {
			return e
		}
		if r.PostFormValue("pilotAction") == "testLive" {
			socket, e := c.liveConnect(r.Context())
			if e != nil {
				return e
			}
			socket.Close()
			return nil
		}
		if !c.Vision {
			return fmt.Errorf("实时交互需要允许共享画面。")
		}
	} else if r.PostFormValue("pilotAction") == "testLive" {
		return fmt.Errorf("请先选择实时协议。")
	}
	if !c.valid() {
		return fmt.Errorf("请填写模型名称，并检查 API Key 是否包含空格。")
	}
	raw, _ := json.Marshal(c)
	data, e := pilotProtect(raw, true)
	if e != nil || os.MkdirAll(filepath.Dir(file), 0700) != nil {
		return fmt.Errorf("无法加密保存配置。")
	}
	tmp, e := os.CreateTemp(filepath.Dir(file), "pilot-*")
	if e != nil {
		return fmt.Errorf("无法创建配置。")
	}
	defer os.Remove(tmp.Name())
	_, e = tmp.Write(data)
	if tmp.Close() != nil || e != nil || os.Rename(tmp.Name(), file) != nil {
		return fmt.Errorf("无法保存配置。")
	}
	g.enable(c, p.Token)
	return nil
}
