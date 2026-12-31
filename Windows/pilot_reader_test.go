package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	"testing"
	"time"
)

func TestPilotReadChild(t *testing.T) {
	if os.Getenv("SHARKODE_TEST_READ") != "1" {
		return
	}
	s := bufio.NewScanner(os.Stdin)
	for s.Scan() {
		if s.Text() == "0 0 0 0 0" {
			time.Sleep(10 * time.Second)
			continue
		}
		fmt.Printf("OK:%s\r\n", base64.StdEncoding.EncodeToString([]byte("测试\n"+s.Text())))
	}
	os.Exit(0)
}

func TestPilotReaderLifetime(t *testing.T) {
	n := 0
	spawn := func() *exec.Cmd {
		n++
		cmd := exec.Command(os.Args[0], "-test.run=^TestPilotReadChild$")
		cmd.Env = append(os.Environ(), "SHARKODE_TEST_READ=1")
		return cmd
	}
	var r pilotReader
	defer r.close()
	check := func(i int) {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
		defer cancel()
		got, err := r.read(ctx, screenContext{window: uintptr(i), left: -1920, width: 1920, height: 1080}, spawn)
		if err != nil || got != fmt.Sprintf("测试\n%d -1920 1920 0 1080", i) {
			t.Fatal(got, err)
		}
	}
	for i := 1; i <= 20; i++ {
		check(i)
	}
	if n != 1 {
		t.Fatal(n)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 40*time.Millisecond)
	defer cancel()
	if _, err := r.read(ctx, screenContext{}, spawn); err != context.DeadlineExceeded || r.cmd != nil {
		t.Fatal(err, r.cmd)
	}
	check(21)
	if n != 2 {
		t.Fatal(n)
	}
}

type layoutDesk struct {
	fastDesk
	id string
}

func (d *layoutDesk) openedWindow() string { return d.id }
func TestPilotLayout(t *testing.T) {
	ctx := context.Background()
	for goal, op := range map[string]string{"麻烦帮忙打开示例编辑器，然后最大化": "maximize", "切换到示例编辑器并把它最小化": "minimize", "打开示例编辑器接着还原窗口": "restore", "打开示例编辑器然后关闭": "", "打开示例编辑器然后搜索内容然后最大化": "", "不要打开示例编辑器然后最大化": "", "打开示例编辑器并最大化再保存": ""} {
		d := &layoutDesk{id: "123/abc"}
		r, ok := pilotLocal(ctx, d, nil, pilotTurn{Goal: goal, marks: &pilotMarks{ctx: ctx}}, mainDisplay)
		if d.op != op || ok != (op != "") || ok && (r.code != 34 || d.expected != d.id) || !ok && d.target != "" {
			t.Errorf("%s: %+v %+v", goal, r, d)
		}
	}
	d := new(layoutDesk)
	r, ok := pilotLocal(ctx, d, nil, pilotTurn{Goal: "打开示例编辑器然后最大化", marks: &pilotMarks{ctx: ctx}}, mainDisplay)
	if !ok || r.code != 35 || d.op != "" {
		t.Fatal(r, d)
	}
}

func TestPilotPoliteLevel(t *testing.T) {
	for _, s := range []string{"你能为我把系统音量调到35%吗？", "能不能麻烦你把音量设置为35，谢谢", "方便帮我把电脑声音调成35吗"} {
		if v, ok := parsePilotLevel(s); !ok || v.value != 35 {
			t.Error(s, v)
		}
	}
	for _, s := range []string{"不要把音量调到35", "输入静音", "把音量设为35然后关机"} {
		if _, ok := parsePilotLevel(s); ok {
			t.Error(s)
		}
	}
}
