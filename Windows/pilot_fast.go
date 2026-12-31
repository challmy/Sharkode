package main

import (
	"context"

	"fmt"

	"time"
)

type pilotTiming struct {
	calls                  int
	model                  time.Duration
	start, heard, finished time.Time
	path                   string
}

func (t *pilotTiming) summary() string {
	if t == nil || t.heard.IsZero() || t.finished.IsZero() {
		return ""
	}
	return fmt.Sprintf(" · %s · 松手后听写 %d ms · 处理 %d ms · 模型 %d 次 %d ms", t.path, t.heard.Sub(t.start).Milliseconds(), t.finished.Sub(t.heard).Milliseconds(), t.calls, t.model.Milliseconds())
}
func pilotPoll(ctx context.Context, i int, limit time.Duration) bool {
	if i == 0 {
		return ctx.Err() == nil
	}
	return pilotPause(ctx, min(limit, time.Duration(12<<min(i-1, 4))*time.Millisecond))
}
