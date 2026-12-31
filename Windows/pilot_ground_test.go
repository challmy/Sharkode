package main

import (
	"context"
	"strings"
	"testing"
)

type pilotLevelFake struct {
	pilotLocalFake
	pilotSoundFake
}

func TestPilotLevelRouting(t *testing.T) {
	f := new(pilotLevelFake)
	for _, s := range []string{"关闭静音", "恢复声音", "请取消静音"} {
		r, ok := pilotLocal(context.Background(), f, nil, pilotTurn{Goal: s, marks: &pilotMarks{ctx: context.Background()}}, mainDisplay)
		if !ok || r.code != 34 || f.amount != -2 || f.op != "" {
			t.Fatal(s, r, f)
		}
	}
	for s, want := range map[string]pilotLevel{
		"当前音量是多少？": {read: true}, "屏幕亮度多少": {light: true, read: true},
		"亮度调到百分之六十五": {light: true, value: 65}, "请把音量调小一点": {relative: true, value: -10},
		"增加音量百分之十五": {relative: true, value: 15}, "把屏幕亮度调低20%": {light: true, relative: true, value: -20}, "音量调到一百": {value: 100}, "音量调到十": {value: 10},
	} {
		got, ok := parsePilotLevel(s)
		if !ok || got != want {
			t.Error(s, got, ok)
		}
	}
	for _, s := range []string{"输入关闭静音", "不要降低音量", "音量调到一百二", "亮度调到101", "关闭静音再打开浏览器", "音量调到十三十"} {
		if _, ok := parsePilotLevel(s); ok {
			t.Fatal(s)
		}
	}
}

type labelDesk struct {
	pilotFake
	controls string
	shift    bool
}

func (d *labelDesk) observe(context.Context, string, bool) (pilotScene, error) {
	return pilotScene{Controls: d.controls}, nil
}
func (d *labelDesk) act(_ context.Context, _ pilotScene, a pilotAction) error {
	if d.shift {
		d.shift = false
		return pilotRelocate
	}
	d.actions = append(d.actions, a.Tool)
	d.controls = "300,404 ControlType.Text 新页面 focus=True"
	return nil
}
func TestPilotGroundedLoop(t *testing.T) {
	const one = "10,20 ControlType.Button 下一页 focus=False\r\n"
	a := pilotAction{Tool: "activate", Target: "下一页"}
	check := pilotAction{Tool: "check", Target: "新页面"}
	done := pilotAction{Tool: "done", Text: "完成"}
	for _, tc := range []struct {
		controls string
		shift    bool
		plan     []pilotAction
		want     int
		code     byte
	}{
		{one, false, []pilotAction{a, check, done}, 1, 34},
		{one, true, []pilotAction{a, a, check, done}, 1, 34},
		{one + one, false, []pilotAction{a, done}, 0, 35},
		{"33,43 OCR 下一页", false, []pilotAction{a, done}, 0, 35},
		{one, false, []pilotAction{check, done}, 0, 35},
	} {
		d := &labelDesk{controls: tc.controls, shift: tc.shift}
		i := 0
		r := pilotLoop(context.Background(), d, func(_ context.Context, turn pilotTurn) (pilotAction, error) {
			if i > 0 && tc.plan[i-1].Tool == "check" && !strings.Contains(turn.Actions[i-1], "条目数") {
				t.Fatal(turn)
			}
			op := tc.plan[i]
			i++
			return op, nil
		}, pilotTurn{}, mainDisplay, false)
		if len(d.actions) != tc.want || r.code != tc.code {
			t.Fatal(tc, d.actions, r)
		}
	}
}
