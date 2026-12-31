package main

import (
	"context"
	"fmt"
	"strings"
	"testing"
)

const field = "120,60 ControlType.Edit 名称 focus=False\n"
const label = "200,60 ControlType.Text 已更新 focus=False\n"

type chainDesk struct {
	frames  []pilotScene
	reads   int
	actions []string
	writes  int
	refused bool
}

func (d *chainDesk) observe(ctx context.Context, id string, vision bool) (pilotScene, error) {
	s := d.frames[min(d.reads, len(d.frames)-1)]
	d.reads++
	return s, nil
}
func (d *chainDesk) act(ctx context.Context, s pilotScene, a pilotAction) error {
	d.actions = append(d.actions, a.Tool)
	return nil
}
func (d *chainDesk) writeEmpty(ctx context.Context, s pilotScene, c pilotControl, text string) error {
	if d.refused {
		return pilotNoField
	}
	d.writes++
	return nil
}
func chainScene(id, controls string) pilotScene {
	return pilotScene{Foreground: id, Controls: controls, Screen: mainDisplay, focus: 10}
}
func TestPilotChainFill(t *testing.T) {
	ctx := context.Background()
	m := &pilotMarks{ctx: ctx}
	a := chainScene("A", field)
	done := chainScene("A", field+label)
	d := &chainDesk{frames: []pilotScene{a, a, a, done}}
	calls := 0
	plan := func(ctx context.Context, in pilotTurn) (pilotAction, error) {
		calls++
		if calls == 1 {
			return pilotDecodeAction(`{"tool":"fill","target":"名称","text":"demo","verify":"已更新"}`, "")
		}
		if len(in.References) != 1 || in.References[0] != (pilotReference{"A", "已更新"}) {
			t.Fatal(in.References)
		}
		return pilotAction{Tool: "done", Text: "已更新"}, nil
	}
	r := pilotLoop(ctx, d, plan, pilotTurn{marks: m}, mainDisplay, false)
	if r.code != 34 || calls != 2 || d.writes != 1 || strings.Join(d.actions, ",") != "activate" {
		t.Fatal(r, calls, d)
	}
	if strings.Contains(fmt.Sprint(m.refs), "demo") {
		t.Fatal("input retained")
	}
}
func TestPilotChainFocus(t *testing.T) {
	a := chainScene("A", field)
	missing := a
	missing.focus = 0
	for _, after := range []pilotScene{chainScene("B", field), missing, chainScene("A", field+field), chainScene("A", ""), a} {
		d := &chainDesk{frames: []pilotScene{after}, refused: after.Foreground == "A" && after.Controls == field && after.focus != 0}
		e := pilotFill(context.Background(), d, a, pilotAction{Tool: "fill", Target: "名称", Text: "demo"})
		if e == nil || d.writes != 0 || len(d.actions) != 1 {
			t.Fatal(after, e, d)
		}
	}
	for _, s := range []string{`{"tool":"fill","target":"名称","text":"a\nb"}`, `{"tool":"fill","text":"demo"}`, `{"tool":"done","text":"ok","verify":"x"}`} {
		if _, e := pilotDecodeAction(s, ""); e == nil {
			t.Fatal(s)
		}
	}
}
func TestPilotChainEvidence(t *testing.T) {
	a := chainScene("A", field)
	b := chainScene("B", label)
	for _, tc := range []struct {
		frames  []pilotScene
		actions []pilotAction
		want    int
	}{
		{[]pilotScene{a, a, b, b}, []pilotAction{{Tool: "check", Target: "已更新"}, {Tool: "switch", Target: "B"}, {Tool: "check", Target: "已更新"}}, 1},
		{[]pilotScene{a, b, b}, []pilotAction{{Tool: "activate", Target: "名称", Verify: "已更新"}}, 1},
		{[]pilotScene{a, a}, []pilotAction{{Tool: "type", Text: "abc"}, {Tool: "type", Text: "abc", Verify: "已更新"}}, 1},
		{[]pilotScene{b}, []pilotAction{{Tool: "click", Verify: "已更新"}}, 0},
	} {
		i := 0
		d := &chainDesk{frames: tc.frames}
		r := pilotLoop(context.Background(), d, func(_ context.Context, in pilotTurn) (pilotAction, error) {
			if i == len(tc.actions) {
				return pilotAction{Tool: "done", Text: "完成"}, nil
			}
			i++
			return tc.actions[i-1], nil
		}, pilotTurn{}, mainDisplay, false)
		if r.code != 35 || len(d.actions) != tc.want {
			t.Fatal(tc, r, d)
		}
	}
}
func TestPilotChainReferenceBound(t *testing.T) {
	m := new(pilotMarks)
	for i := 0; i < 12; i++ {
		m.rememberSeen("a", fmt.Sprint(i))
	}
	m.rememberSeen("a", "7")
	if len(m.refs) != 6 || m.refs[5].Seen != "7" {
		t.Fatal(m.refs)
	}
}
