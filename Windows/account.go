package main

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strings"
	"time"
)

type profile struct {
	Wake                            string
	Allowed                         bool
	Server, Username, Token, Device string
	Key                             []byte
}
type packet struct {
	ID   string `json:"id"`
	Data []byte `json:"data"`
}

type accountStatusError int

func (e accountStatusError) Error() string {
	switch int(e) {
	case http.StatusPreconditionFailed:
		return "请更新 Sharkode 后再连接。"
	case http.StatusPaymentRequired:
		return "当前套餐的发送或设备额度已用完。可在设置中查看会员与次数。"
	case http.StatusForbidden:
		return "当前账号或电脑没有这项权限，请检查设备绑定和权益。"
	default:
		return fmt.Sprintf("账号服务 HTTP %d", int(e))
	}
}

var accountHTTP = &http.Client{Timeout: 18 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

const productionServer = "https://gateway.example.invalid"

func (p profile) endpoint() string {
	switch p.Server {
	case productionServer, productionServer + ":443", "https://legacy.example.invalid", "https://legacy.example.invalid:443", "https://192.0.2.45", "https://preview.example.invalid", "https://192.0.2.45:443", "https://preview.example.invalid:443":
		return productionServer
	default:
		return p.Server
	}
}

func (p profile) post(path string, v any) ([]byte, error) {
	return p.postContext(context.Background(), path, v)
}
func (p profile) postContext(ctx context.Context, path string, v any) ([]byte, error) {
	return p.postTimed(ctx, path, v, nil)
}
func (p profile) postTimed(ctx context.Context, path string, v any, received *time.Time) ([]byte, error) {
	return p.postUsing(ctx, path, v, received, accountHTTP)
}
func (p profile) postUsing(ctx context.Context, path string, v any, received *time.Time, client *http.Client) ([]byte, error) {
	body, e := json.Marshal(v)
	if e != nil {
		return nil, e
	}
	req, e := http.NewRequestWithContext(ctx, "POST", p.endpoint()+"/v1/"+path, bytes.NewReader(body))
	if e != nil {
		return nil, e
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Sharkode-Meter", "1")
	if strings.HasPrefix(path, "private-relay/") {
		req.Header.Set("X-Sharkode-Client", "Windows/"+releaseVersion+"/"+releaseBuild)
	}
	if strings.HasSuffix(path, "/pull") {
		req.Header.Set("X-Sharkode-Upload-Meter", "1")
		req.Header.Set("X-Sharkode-Join", "1")
		req.Header.Set("X-Sharkode-Client", "Windows/"+releaseVersion+"/"+releaseBuild)
		req.Header.Set("X-Sharkode-Peer", "yes")
		if status := localEncoder.status(); status != "" {
			req.Header.Set("X-Sharkode-Encoder", status)
		}
	}
	if p.Token != "" {
		req.Header.Set("Authorization", "Bearer "+p.Token)
	}
	resp, e := client.Do(req)
	if e != nil {
		return nil, e
	}
	defer resp.Body.Close()
	if received != nil {
		*received, _ = http.ParseTime(resp.Header.Get("Date"))
		if received.IsZero() {
			*received = time.Now()
		}
	}
	if resp.StatusCode != 200 && resp.StatusCode != 204 {
		return nil, accountStatusError(resp.StatusCode)
	}
	return io.ReadAll(io.LimitReader(resp.Body, 3500000))
}
func (p profile) bindingState(ctx context.Context) (string, error) {
	// Only this read-only lookup is safe to replay. Never replay invite or unlink.
	ctx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	payload := map[string]string{"device": p.Device}
	raw, err := p.postContext(ctx, "commerce/binding-state", payload)
	interrupted := func(e error) bool { return errors.Is(e, io.EOF) || errors.Is(e, io.ErrUnexpectedEOF) }
	if interrupted(err) {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case <-time.After(250 * time.Millisecond):
		}
		transport := accountHTTP.Transport
		if transport == nil {
			transport = http.DefaultTransport
		}
		if tr, ok := transport.(*http.Transport); ok {
			fresh := tr.Clone()
			defer fresh.CloseIdleConnections()
			transport = fresh
		}
		retry := &http.Client{Transport: transport, CheckRedirect: accountHTTP.CheckRedirect, Timeout: accountHTTP.Timeout}
		raw, err = p.postUsing(ctx, "commerce/binding-state", payload, nil, retry)
		if interrupted(err) {
			return "", errors.New("核对绑定时连接中断，请重新生成绑定码。若多次出现，请检查代理或切换网络。")
		}
	}
	if err != nil {
		return "", err
	}
	var data struct{ State string }
	if json.Unmarshal(raw, &data) != nil || data.State != "active" && data.State != "revoked" {
		return "", errors.New("绑定回执无效。")
	}
	return data.State, nil
}
func (p profile) unlink() error {
	_, err := p.post("commerce/unlink", map[string]string{"Device": p.Device})
	return err
}

func (p profile) link() url.URL {
	u, _ := url.Parse(p.endpoint())
	port := u.Port()
	if port == "" {
		port = "443"
	}
	return url.URL{Scheme: "sharkode", Host: net.JoinHostPort(u.Hostname(), port), RawQuery: url.Values{"device": {p.Device}}.Encode(), Fragment: base64.StdEncoding.EncodeToString(p.Key)}
}
func (p profile) process(ctx context.Context, h *host, peer *peerSession, raw []byte, now float64) error {
	var req struct {
		packet
		RelayDenied string `json:"relayDenied"`
		AccountJoin bool   `json:"accountJoin"`
	}
	if err := json.Unmarshal(raw, &req); err != nil {
		return err
	}
	if req.AccountJoin {
		wrapped, e := p.joinReply(req.ID, req.Data)
		if e != nil {
			return nil
		}
		_, e = p.postContext(ctx, "devices/"+p.Device+"/reply", packet{req.ID, wrapped})
		if e == accountStatusError(http.StatusGone) {
			return nil
		}
		return e
	}
	block, err := aes.NewCipher(p.Key)
	if err != nil {
		return err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return err
	}
	if len(req.Data) < gcm.NonceSize() {
		return errors.New("短消息")
	}
	aad := p.Device + "/" + strings.ToLower(req.ID) + "/"
	plain, err := gcm.Open(nil, req.Data[:gcm.NonceSize()], req.Data[gcm.NonceSize():], []byte(aad+"call"))
	if err != nil {
		return err
	}
	var call struct {
		Request     map[string]json.RawMessage
		Expires     float64
		StillDigest []byte
	}
	if err = json.Unmarshal(plain, &call); err != nil {
		return err
	}
	var result object
	if !h.acceptSignal(req.ID, call.Expires, now) {
		result = reject("请求已过期或重复，请检查手机和电脑的自动时间设置后重试。")
	} else if req.RelayDenied != "" && isRelayPicture(call.Request) {
		result = reject("当前无法使用画面中转，请切换网络后重试直连。")
	} else {
		result, err = p.execute(ctx, h, peer, call.Request)
	}
	if err != nil {
		return err
	}
	if call.Request["screen"] != nil || call.Request["window"] != nil {
		compactRelayStill(result, call.StillDigest)
	}
	data, err := json.Marshal(result)
	if err != nil {
		return err
	}
	nonce := make([]byte, gcm.NonceSize())
	rand.Read(nonce)
	enc := gcm.Seal(nonce, nonce, data, []byte(aad+"reply"))
	_, err = p.post("devices/"+p.Device+"/reply", packet{req.ID, enc})
	if err == nil && (call.Request["screen"] != nil || call.Request["window"] != nil || call.Request["videoWindow"] != nil) && result["state"] != nil {
		h.recordVideoPath("服务器中继")
	}
	// A viewer can cancel an in-flight relay frame when direct video takes over.
	if err == accountStatusError(http.StatusGone) {
		return nil
	}
	return err
}
func (p profile) work(ctx context.Context, h *host, peer *peerSession, report func(bool), expired func()) {
	pullFailures := 0
	for ctx.Err() == nil {
		var received time.Time
		raw, err := p.postTimed(ctx, "devices/"+p.Device+"/pull", nil, &received)
		if ctx.Err() != nil {
			return
		}
		if err == accountStatusError(http.StatusUnauthorized) {
			expired()
			return
		}
		report(err == nil)
		delay := 3 * time.Second
		if err == nil {
			pullFailures = 0
		} else {
			var transport *url.Error
			if errors.As(err, &transport) || errors.Is(err, io.ErrUnexpectedEOF) || errors.Is(err, io.EOF) {
				if pullFailures == 0 {
					delay = 250 * time.Millisecond
				} else if pullFailures == 1 {
					delay = time.Second
				}
				pullFailures++
			}
		}
		if err == nil && len(raw) > 0 {
			err = p.process(ctx, h, peer, raw, float64(received.UnixMilli())/1000)
		}
		if err != nil {
			fmt.Println("公网连接：", err)
			select {
			case <-ctx.Done():
				return
			case <-time.After(delay):
			}
		}
	}
}
func deviceInvitation(ctx context.Context, display func(url.URL), bind func(*profile) error) error {
	for ctx.Err() == nil {
		p := profile{Server: productionServer, Device: uuid(), Key: make([]byte, 32)}
		if _, err := rand.Read(p.Key); err != nil {
			return err
		}
		raw, err := p.postContext(ctx, "enroll/start", map[string]string{"device": p.Device})
		if err != nil {
			return err
		}
		var grant struct{ Claim, Poll string }
		if json.Unmarshal(raw, &grant) != nil || grant.Claim == "" || grant.Poll == "" {
			return errors.New("绑定码响应无效")
		}
		link := p.link()
		q := link.Query()
		q.Set("claim", grant.Claim)
		link.RawQuery = q.Encode()
		display(link)
		deadline := time.Now().Add(4*time.Minute + 30*time.Second)
		for time.Now().Before(deadline) {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(2 * time.Second):
			}
			raw, err = p.postContext(ctx, "enroll/poll", map[string]string{"device": p.Device, "secret": grant.Poll})
			if err != nil {
				return err
			}
			if len(raw) == 0 {
				continue
			}
			var result struct{ Username, Token string }
			if json.Unmarshal(raw, &result) != nil || result.Username == "" || result.Token == "" {
				return errors.New("电脑凭证无效")
			}
			p.Username, p.Token = result.Username, result.Token
			p.Allowed = true
			return bind(&p)
		}
	}
	return ctx.Err()
}

// The same billing and transfer logic handles authenticated relay and direct requests.
func (p profile) execute(ctx context.Context, h *host, peer *peerSession, req map[string]json.RawMessage) (object, error) {
	if raw := req["chat"]; raw != nil && len(req) == 1 {
		return h.canvasRPC(ctx, raw, func(action, phase string) error {
			check, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			_, err := p.postContext(check, "commerce/meter", map[string]string{"Device": p.Device, "Action": action, "Phase": phase})
			return err
		}), nil
	}
	var result object
	var command struct {
		Value struct {
			ID      string
			Gesture map[string]json.RawMessage
		} `json:"_0"`
	}
	parts := strings.Split(p.Token, ":")
	if raw := req["attachment"]; raw != nil {
		if len(req) != 1 {
			return nil, errors.New("无效附件请求")
		}
		result = h.receiveUpload(raw, func(id, phase string) error {
			check, cancel := context.WithTimeout(context.Background(), 4*time.Second)
			defer cancel()
			_, err := p.postContext(check, "commerce/upload-meter", map[string]string{"Device": p.Device, "Action": id, "Phase": phase})
			return err
		})
	} else if raw := req["privacyScreen"]; raw != nil {
		var request struct {
			Mode string `json:"_2"`
		}
		if len(req) != 1 || json.Unmarshal(raw, &request) != nil {
			return nil, errors.New("无效隐私屏请求")
		}
		if request.Mode == "on" {
			check, cancel := context.WithTimeout(ctx, 3*time.Second)
			_, err := p.postContext(check, "commerce/privacy-access", nil)
			cancel()
			if err == accountStatusError(http.StatusPaymentRequired) {
				result = reject("隐私屏仅限 Pro 会员使用。")
			} else if err != nil {
				result = reject("暂时无法核实隐私屏权限。")
			}
		}
		if result == nil {
			result = h.handle(req)
		}
	} else if raw := req["openPreview"]; raw != nil {
		result = p.relayVideo(ctx, h, peer, raw)
	} else if req["peerLease"] != nil || req["peerOffer"] != nil || req["peerCandidates"] != nil {
		result = peer.signal(ctx, h, p.endpoint(), req, p)
	} else if len(parts) == 4 && strings.HasPrefix(parts[2], "dev.") && json.Unmarshal(req["control"], &command) == nil && command.Value.Gesture["type"] != nil {
		phase := func(s string) error {
			_, e := p.post("commerce/meter", map[string]string{"Device": p.Device, "Action": command.Value.ID, "Phase": s})
			return e
		}
		if e := phase("reserve"); e != nil {
			if e != accountStatusError(http.StatusPaymentRequired) && e != accountStatusError(http.StatusForbidden) {
				return nil, e
			}
			result = reject(e.Error())
		} else {
			result = h.handle(req)
			op := "commit"
			if result["rejected"] != nil {
				op = "release"
			}
			if e := phase(op); e != nil {
				return nil, e
			}
		}
	} else {
		result = h.handle(req)
	}
	return result, nil
}

// Only inspect decrypted cloud calls, never the peer input or media channels.
func isRelayPicture(request map[string]json.RawMessage) bool {
	for _, k := range []string{"screen", "window", "videoWindow", "readingWindow", "detailedWindow", "openPreview"} {
		if request[k] != nil {
			return true
		}
	}
	return false
}

func (h *host) acceptSignal(id string, expires, now float64) bool {
	if expires < now || expires > now+60 {
		return false
	}
	h.signalMu.Lock()
	defer h.signalMu.Unlock()
	if h.signals == nil {
		h.signals = make(map[string]float64)
	}
	if len(h.signals) >= 512 {
		for k, v := range h.signals {
			if v < now {
				delete(h.signals, k)
			}
		}
	}
	id = strings.ToLower(id)
	if _, used := h.signals[id]; used || len(h.signals) >= 8192 {
		return false
	}
	h.signals[id] = expires
	return true
}

// The digest travels inside the encrypted request. Never suppress fresh frame IDs.
func compactRelayStill(reply object, digest []byte) {
	if len(digest) != sha256.Size {
		return
	}
	box, _ := reply["state"].(object)
	state, _ := box["_0"].(object)
	frame, _ := state["frame"].(object)
	image, _ := frame["jpeg"].([]byte)
	if len(image) == 0 {
		return
	}
	sum := sha256.Sum256(image)
	if bytes.Equal(sum[:], digest) {
		frame["jpeg"] = []byte{}
	}
}

func (p profile) joinReply(id string, der []byte) ([]byte, error) {
	if len(der) != 270 || len(p.Key) != 32 || len(id) != 36 {
		return nil, errors.New("invalid join")
	}
	pub, err := x509.ParsePKCS1PublicKey(der)
	if err != nil || pub.N.BitLen() != 2048 || pub.E != 65537 {
		return nil, errors.New("invalid public key")
	}
	prefix := strings.ToLower(p.Device + "/" + id + "/")
	return rsa.EncryptOAEP(sha256.New(), rand.Reader, pub, append([]byte(prefix), p.Key...), nil)
}
