package main

import (
	"context"
	"errors"
	"testing"
)

type pilotLocalFake struct {
	op, name, label string
	expected        string
	visible         context.Context
}

func (f *pilotLocalFake) geometry(string) (screenContext, error) {
	return screenContext{width: 1920, height: 1080}, nil
}
func (f *pilotLocalFake) caption(ctx context.Context, _ screenContext, s string) error {
	f.visible = ctx
	f.label = s
	return nil
}
func (f *pilotLocalFake) controlWindow(_ context.Context, _, op, name, expected string) (string, error) {
	f.expected = expected
	f.op, f.name = op, name
	return "完成", nil
}
func TestPilotNativeWindows(t *testing.T) {
	f := new(pilotLocalFake)
	m := &pilotMarks{ctx: context.Background()}
	for _, tc := range [][3]string{{"帮我关闭网易云音乐。", "close", "网易云音乐"}, {"把记事本关了", "close", "记事本"}, {"请退出微信", "close", "微信"}, {"帮我把当前窗口最小化", "minimize", ""}, {"最大化这个窗口", "maximize", ""}, {"还原 Visual Studio Code", "restore", "Visual Studio Code"}} {
		r, ok := pilotLocal(m.ctx, f, nil, pilotTurn{Goal: tc[0], marks: m}, mainDisplay)
		if !ok || r.code != 34 || f.op != tc[1] || f.name != tc[2] {
			t.Fatal(tc, r, f)
		}
	}
	m.lastOpened = "11/abc"
	follow := pilotTurn{Goal: "把它关掉", marks: m}
	if r, _ := pilotLocal(m.ctx, f, nil, follow, mainDisplay); r.code != 34 || f.expected != "11/abc" || f.name != "" {
		t.Fatal(r, f)
	}
	if r, _ := pilotLocal(m.ctx, f, nil, follow, mainDisplay); r.code != 36 {
		t.Fatal("reused stale target")
	}
	for _, s := range []string{"不要关闭微信", "关闭微信然后打开浏览器", "告诉我怎么关闭窗口", "请打开画图软件", "输入清除字幕", "画一只猫并保存到文件"} {
		if _, ok := pilotLocal(m.ctx, f, nil, pilotTurn{Goal: s, marks: m}, mainDisplay); ok {
			t.Fatal(s)
		}
	}
}
func TestPilotLayerSession(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	f := new(pilotLocalFake)
	count := 0
	m := &pilotMarks{ctx: ctx, render: func(_ context.Context, _ screenContext, layers []pilotPaths) error { return nil }}
	plan := func(_ context.Context, in pilotTurn) (pilotAction, error) {
		count++
		if !in.sketch || in.Scene.Screen != "1920x1080" || len(in.Scene.Image) > 0 || in.Scene.Controls != "" {
			t.Fatal("unexpected desktop")
		}
		return pilotAction{Tool: "draw", Paths: pilotPaths{{{count, 0}, {900, 800}}}}, nil
	}
	run := func(s string) {
		r, ok := pilotLocal(ctx, f, plan, pilotTurn{Goal: s, marks: m}, mainDisplay)
		if !ok || r.code != 34 {
			t.Fatal(s, r)
		}
	}
	run("显示字幕：你好")
	if f.label != "你好" {
		t.Fatal(f)
	}
	old := f.visible
	run("开启字幕")
	run("帮我画个画")
	if old.Err() == nil || f.label != "帮我画个画" {
		t.Fatal(f)
	}
	run("在屏幕上画一只猫")
	run("铲除字幕")
	if f.visible.Err() == nil || len(m.layers) != 2 || m.captions {
		t.Fatal("layers")
	}
	run("把第一幅画删掉")
	if len(m.layers) != 1 || m.layers[0][0][0][0] != 2 {
		t.Fatal(m.layers)
	}
	run("把所有涂鸦都去掉")
	run("清除字幕")
	if count != 2 || len(m.layers) != 0 {
		t.Fatal(count, m.layers)
	}
}
func TestPilotSketchIsolation(t *testing.T) {
	ctx := context.Background()
	f := new(pilotLocalFake)
	m := &pilotMarks{ctx: ctx, render: func(context.Context, screenContext, []pilotPaths) error { return errors.New("render failed") }}
	for _, op := range []string{"click", "draw"} {
		calls := 0
		plan := func(_ context.Context, in pilotTurn) (pilotAction, error) {
			calls++
			if in.repair != (calls == 2) {
				t.Fatal("repair")
			}
			return pilotAction{Tool: op, Paths: pilotPaths{{{2, 3}, {5, 7}}}}, nil
		}
		r, _ := pilotLocal(ctx, f, plan, pilotTurn{Goal: "画个太阳", marks: m}, mainDisplay)
		if r.code != 35 || len(m.layers) > 0 || calls > 2 || op == "draw" && calls != 1 {
			t.Fatal(r, calls)
		}
	}
}
