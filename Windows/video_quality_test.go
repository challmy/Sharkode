package main

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
)

func TestLocalPointerNegotiation(t *testing.T) {
	for _, raw := range []string{`{"mediaWindow":"desktop"}`, `{"mediaWindow":"desktop","localPointer":true}`} {
		var m mediaRequest
		if err := json.Unmarshal([]byte(raw), &m); err != nil {
			t.Fatal(err)
		}
		for _, weak := range []bool{false, true} {
			ctx := m.captureContext(context.Background(), weak)
			if (ctx.Value(localPointerKey{}) == true) != strings.Contains(raw, "true") {
				t.Fatal(raw, weak)
			}
		}
	}
	sc := screenContext{width: 1921, height: 1081, left: -1920, top: -400}
	if x, y := relativePoint(sc, 0.5, 0.25); x != -960 || y != -130 {
		t.Fatal(x, y)
	}
}

func TestVideoQualityProfiles(t *testing.T) {
	for _, tc := range []struct {
		request string
		edge    int
		rate    string
	}{
		{`{"mediaWindow":"desktop"}`, 1600, "3500k"},
		{`{"quality":"unknown"}`, 1600, "3500k"},
		{`{"quality":"smooth"}`, 1280, "1650k"},
		{`{"quality":"relay-auto"}`, 1280, "1050k"},
		{`{"quality":"relay-low"}`, 960, "550k"},
		{`{"quality":"hd"}`, 2560, "8000k"},
		{`{"quality":"original"}`, 4096, "16000k"},
	} {
		var req mediaRequest
		if err := json.Unmarshal([]byte(tc.request), &req); err != nil {
			t.Fatal(err)
		}
		edge, rate := videoProfile(context.WithValue(context.Background(), qualityKey{}, req.Quality))
		if edge != tc.edge || rate != tc.rate {
			t.Errorf("%s: got %d %s", tc.request, edge, rate)
		}
	}
}

func TestAndroidUnpacedFallback(t *testing.T) {
	for _, q := range []string{"auto", "smooth", "relay-low"} {
		ctx := (mediaRequest{Quality: q, CompactVideo: true, PrioritizeFrames: true}).videoContext(context.Background())
		edge, rate := videoProfile(ctx)
		if edge != 960 || rate != "2200k" || ctx.Value(pacedVideoKey{}) == true {
			t.Fatalf("unexpected profile for %s", q)
		}
	}
}

func TestRecoveryArgs(t *testing.T) {
	for _, tc := range []struct {
		relay, compat, fast bool
		gop                 string
	}{{true, false, false, "30"}, {false, true, false, "8"}, {false, false, false, "15"}, {false, false, true, "12"}} {
		args := videoEncoderArgs(tc.relay, tc.compat, tc.fast, "1650k")
		has := func(k, v string) bool {
			for i := 1; i < len(args); i++ {
				if args[i-1] == k && args[i] == v {
					return true
				}
			}
			return false
		}
		if !has("-g", tc.gop) || strings.Contains(strings.Join(args, " "), "-force_key_frames expr:") == tc.relay || !has("-b:v", "1650k") {
			t.Fatal(args)
		}
	}
}

func TestWeakDirectProfile(t *testing.T) {
	for _, q := range []string{"", "auto", "hd", "original", "smooth", "relay-low", "responsive"} {
		m := mediaRequest{CompactVideo: true, Quality: q}
		normal := m.videoContext(context.Background())
		w, b := videoProfile(normal)
		for _, weak := range []bool{false, true, false} {
			profile := m.captureContext(context.Background(), weak)
			edge, rate := videoProfile(profile)
			if weak && (q == "" || q == "auto") {
				if edge != 960 || rate != "950k" || profile.Value(pacedVideoKey{}) != nil {
					t.Fatal(q, edge, rate)
				}
			} else if edge != w || rate != b {
				t.Fatal(q, edge, rate)
			}
		}
	}
}
