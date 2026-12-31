package main

import (
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestVoiceReport(t *testing.T) {
	f := mailSetup(t)
	enableFixtureEmail(t, f)
	form := emailForm{Email: "voice@example.org", Purpose: "register", Language: "en", Password: "first-password"}
	mailRequest(t, f.public, "POST", "/v1/email/code", form, 202)
	form.Code = f.letters[0].Code
	var session map[string]string
	json.Unmarshal([]byte(mailRequest(t, f.public, "POST", "/v1/email/finish", form, 200)), &session)
	post := func(token, body string, want int) {
		r := httptest.NewRequest("POST", "/v1/voice-usage", strings.NewReader(body))
		r.Header.Set("Authorization", "Bearer "+token)
		w := httptest.NewRecorder()
		f.public.ServeHTTP(w, r)
		if w.Code != want {
			t.Fatalf("got %d want %d", w.Code, want)
		}
	}
	token := session["token"]
	id := strings.Repeat("a", 32)
	post("", "{}", 401)
	post(token, `{"mode":"pilot","stage":"press","id":"`+id+`","text":"no"}`, 400)
	post(token, `{"mode":"skydive","stage":"done","id":"`+id+`"}`, 400)
	for _, stage := range []string{"done", "done", "failed", "submit", "heard", "heard", "press"} {
		post(token, `{"mode":"pilot","stage":"`+stage+`","id":"`+id+`","ms":230}`, 200)
	}
	post(token, `{"mode":"skydive","stage":"heard","id":"`+id+`","ms":50}`, 200)
	raw := mailRequest(t, f.admin, "GET", "/api/voice-usage", nil, 200)
	if strings.Contains(raw, id) || strings.Contains(raw, "@") {
		t.Fatal("identifier exposed")
	}
	var result struct{ Modes map[string]voiceSummary }
	if err := json.Unmarshal([]byte(raw), &result); err != nil {
		t.Fatal(err)
	}
	p, s := result.Modes["pilot"], result.Modes["skydive"]
	if p.Users != 1 || p.Heard != 1 || p.Done != 1 || p.Failed != 0 || p.Free != 1 || p.AckMS != 230 || p.DoneMS != 230 || len(p.Days) != 30 || p.Days[29].Users != 1 || s.Users != 1 || s.AckMS != 50 || s.Done != 0 {
		t.Fatal(p, s)
	}
}
func TestVoiceDays(t *testing.T) {
	now := time.Date(2026, 12, 17, 15, 59, 0, 0, time.UTC)
	var p voiceUser
	for i, id := range []string{"a", "b", "c"} {
		p.add(voiceEvent{"pilot", "heard", strings.Repeat(id, 32), 20}, now.Add(time.Duration(i)*time.Minute))
	}
	var summary voiceSummary
	summary.merge(p, customer{GiftPermanent: true}, now)
	if summary.Returned != 1 || summary.Users != 1 || summary.Lifetime != 1 || summary.Heard != 3 || len(p.Days) != 2 {
		t.Fatal(summary)
	}
	p.add(voiceEvent{"pilot", "press", strings.Repeat("f", 32), 0}, now.AddDate(0, 0, 31))
	if len(p.Days) != 1 || p.Total.Heard != 3 {
		t.Fatal(p)
	}
	g := gateway{dir: t.TempDir()}
	s := &speechSample{recognized: true}
	s.bytes.Store(32000)
	g.speechStats(now, s)
	a, e := g.speechStats(now, nil)
	if e != nil || a.Bytes != 32000 || a.Recognized != 1 || a.Samples != 1 {
		t.Fatal(a, e)
	}
}
