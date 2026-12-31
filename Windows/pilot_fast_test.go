package main

import (
	"context"

	"strings"
	"testing"
	"time"
)

type fastDesk struct {
	pilotLocalFake
	pilotOpenFake
	switched bool
}

func (d *fastDesk) previousWindow(context.Context, string) (string, error) {
	d.switched = true
	return "切换成功", nil
}
func TestPilotFastLocal(t *testing.T) {
	ctx := context.Background()
	for _, s := range []string{"你能为我关闭示例编辑器吗？", "你能帮我切换到示例编辑器吗？", "你可以为我切换窗口吗？", "打开示例编辑器", "帮我把示例编辑器打开一下。", "请把示例编辑器切到前台", "切回示例编辑器的窗口", "帮我切换到示例编辑器窗口", "调出示例编辑器", "回到示例编辑器", "切到示例编辑器", "打开一下示例编辑器吧", "切换窗口", "切换到上一个窗口", "把示例编辑器关掉", "关闭当前窗口", "关闭示例编辑器窗口", "最小化这个窗口", "帮我切回去", "切回刚才的窗口", "打开未安装应用"} {
		d := new(fastDesk)
		r, ok := pilotLocal(ctx, d, nil, pilotTurn{Goal: s, marks: &pilotMarks{ctx: ctx}}, mainDisplay)
		if !ok || r.code != 34 && !(s == "打开未安装应用" && r.code == 36) {
			t.Error(s, r, d)
		}
		if strings.Contains(s, "示例编辑器") && d.target != "示例编辑器" && d.name != "示例编辑器" {
			t.Error("bad target", s, d)
		}
	}
	for _, s := range []string{"打开示例编辑器并搜索", "切换到微信然后发送消息", "不要关闭示例编辑器", "切到深色模式", "关闭示例编辑器并打开浏览器", "打开浏览器搜索天气", "打开文件夹", "帮我打开示例编辑器，再输入你好"} {
		if _, ok := pilotLocal(ctx, new(fastDesk), nil, pilotTurn{Goal: s, marks: &pilotMarks{ctx: ctx}}, mainDisplay); ok {
			t.Error("not local", s)
		}
	}
}

type speechDesk struct{ fastDesk }

func (d *speechDesk) openApp(_ context.Context, screen, name string) (bool, error) {
	d.target = name
	return pilotMatches(pilotNames(name), "cloudmusic.exe"), nil
}
func TestPilotSpokenShortcuts(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	d := new(speechDesk)
	m := &pilotMarks{ctx: ctx}
	run := func(goal string) {
		t.Helper()
		r, ok := pilotLocal(ctx, d, func(context.Context, pilotTurn) (pilotAction, error) {
			t.Fatal("unexpected planner", goal)
			return pilotAction{}, nil
		}, pilotTurn{marks: m, Goal: goal}, mainDisplay)
		if !ok || r.code != 34 {
			t.Fatal(goal, r, d.target)
		}
	}
	for _, s := range []string{"你能为我产出字幕吗？", "能帮我开启一下字幕吗？", "你可以帮我把字幕打开吗？", "开字幕", "给我开字幕啊。", "把字幕打开", "帮我开一下实时字幕吧", "请打开 Pilot 字幕", "显示字幕", "打开字幕呀", "开启字幕", "把字幕打开一下"} {
		run(s)
		if !m.captions {
			t.Fatal(s)
		}
		run("关字幕")
		if m.captions {
			t.Fatal("still on")
		}
	}
	for _, s := range []string{"你可以为我打开网易云音乐吗？", "能帮我打开网易云音乐吗", "打开网易云音乐", "帮我打开网易云音乐。", "给我打开，网易云音乐。", "开网易云", "打开一下那个网易云音乐吧", "帮我把网易云音乐打开", "你能不能给我打开网易云音乐？", "帮我切到网易云音乐的窗口", "嗯，帮我打开网易云音乐，谢谢。"} {
		d.target = ""
		run(s)
		if d.target == "" {
			t.Fatal(s)
		}
	}
	for _, s := range []string{"不要开字幕", "在网页里打开字幕", "打开网易云音乐然后播放一首歌", "输入开字幕"} {
		if _, ok := pilotLocal(ctx, d, nil, pilotTurn{marks: m, Goal: s}, mainDisplay); ok {
			t.Fatal(s)
		}
	}
}
func TestPilotBusyIsNotRevocation(t *testing.T) {
	s := newPilotTest(t)
	s.job = make(chan pilotReply, 1)
	request := append(skyMsg(22, 8), skyMsg(20, 1)[1:]...)
	if code := s.receive(request, time.Now())[0]; code != 4 || !s.active || s.permission == nil {
		t.Fatal("lost authorization", code)
	}
	s.job <- pilotReply{code: 34, msg: "完成"}
	s.cancel = func() {}
	s.tick(time.Now())
	if code := s.receive(request, time.Now())[0]; code != 2 {
		t.Fatal("failed to resume", code)
	}
}
