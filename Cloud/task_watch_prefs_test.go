package main

import "testing"

func TestWatchPreferenceIsolation(t *testing.T) {
	s := watchRecord{Completed: true, MuteApproval: true, MuteFailure: true}
	for kind, want := range map[string]bool{"approval": false, "failed": false, "input_required": true, "finished": true, "turn_finished": true, "unknown": false} {
		if got := s.enabled(kind); got != want {
			t.Errorf("%s got %v want %v", kind, got, want)
		}
	}
	old := watchRecord{}
	if !old.enabled("approval") || !old.enabled("input_required") || !old.enabled("failed") || old.enabled("turn_finished") {
		t.Fatal("legacy preferences changed")
	}
}

func TestWatchAlertSource(t *testing.T) {
	for raw, want := range map[string]string{"Muse": "Muse", "WorkBuddy": "WorkBuddy", "DoubaoWork": "豆包工作", "codex": "Codex", "\nCodex\u202e": "Codex"} {
		if got := watchAlertTitle("approval", watchSource(raw)); got != "✋ "+want+" · 等你审批" {
			t.Fatal(got)
		}
	}
	if got := watchAlertTitle("input_required", ""); got != "💬 需要你回答" {
		t.Fatal(got)
	}
}
