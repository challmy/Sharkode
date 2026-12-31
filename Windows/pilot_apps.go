package main

import (
	"context"
	"errors"
	"regexp"
	"strconv"
	"strings"
	"unicode"
)

var pilotAmbiguous = errors.New("找到多个同名应用，请说出完整应用名。")

func pilotAppKey(name string) string {
	name = strings.TrimSpace(strings.ToLower(name))
	name = strings.TrimSuffix(name, ".exe")
	return strings.Map(func(c rune) rune {
		if unicode.IsSpace(c) {
			return -1
		}
		if c >= 0xff01 && c <= 0xff5e {
			return c - 0xfee0
		}
		return c
	}, name)
}

// Match registered application identities only. Do not trust window titles,
// document names, spoken paths or arbitrary prefix/substring matches.
func pilotNames(raw string) []string {
	key := pilotAppKey(raw)
	if key == "" {
		return nil
	}
	names := []string{key}
	switch key {
	case "网易云音乐", "网易云", "neteasecloudmusic", "cloudmusic":
		names = append(names, "网易云音乐", "neteasecloudmusic", "cloudmusic")
	case "记事本", "notepad":
		names = append(names, "记事本", "notepad")
	case "计算器", "calculator":
		names = append(names, "计算器", "calculator", "calculatorapp")
	case "vscode", "visualstudiocode":
		names = append(names, "visualstudiocode", "vscode")
	case "微信", "wechat":
		names = append(names, "微信", "wechat", "weixin")
	case "谷歌浏览器", "googlechrome", "chrome":
		names = append(names, "谷歌浏览器", "googlechrome", "chrome")
	case "edge", "微软浏览器", "microsoftedge":
		names = append(names, "microsoftedge", "msedge")
	}
	return names
}
func pilotMatches(names []string, name string) bool {
	k := pilotAppKey(name)
	for _, a := range names {
		if a == k {
			return true
		}
	}
	return false
}
func pilotRunning(names []string, list []windowTarget) (string, error) {
	var id string
	for _, w := range list {
		if isDisplay(w.ID) || !pilotMatches(names, w.App) {
			continue
		}
		if id != "" && id != w.ID {
			return "", pilotAmbiguous
		}
		id = w.ID
	}
	return id, nil
}

// Match whole utterances only. A level change is never inferred from dictated text.
type pilotLevel struct {
	light, read, relative bool
	value                 int
}

const levelTarget = "(音量|声音|屏幕亮度|亮度)"
const levelNumber = "([0-9]{1,3}|一百|[零〇一二两三四五六七八九十]{1,3})"

var levelPrefix = regexp.MustCompile(`^(?:把|将)?(?:当前|现在)?(?:电脑|系统)?的?`)
var levelRead = regexp.MustCompile(`^(?:查看|查询|告诉我|看看)?(?:当前|现在)?(?:电脑|系统)?的?` + levelTarget + `(?:现在|当前)?(?:是|有)?(?:多少|多大|几)?$`)
var levelSet = regexp.MustCompile(`^` + levelTarget + `(?:设置为|调到|调整到|调至|设为|设置成|调成|设成)(?:百分之)?` + levelNumber + `%?$`)
var levelDelta = regexp.MustCompile(`^` + levelTarget + `(?:再)?(调高|调大|增大|提高|增加|大|调亮|亮|调低|调小|降低|减少|减小|小|调暗|暗)(?:一点点?|一些|点|(?:百分之)?` + levelNumber + `%?)?$`)
var levelReverse = regexp.MustCompile(`^(调高|调低|调大|调小|提高|降低|增加|减少|调亮|调暗)` + levelTarget + `(.*)$`)

func pilotNumber(s string) (int, bool) {
	if n, e := strconv.Atoi(s); e == nil {
		return n, n >= 0 && n <= 100
	}
	if s == "一百" {
		return 100, true
	}
	s = strings.NewReplacer("两", "二", "〇", "零").Replace(s)
	digit := func(x string) int {
		if len([]rune(x)) != 1 {
			return -1
		}
		idx := strings.Index("零一二三四五六七八九", x)
		if idx < 0 {
			return -1
		}
		return idx / 3
	}
	a, b, ok := strings.Cut(s, "十")
	if !ok {
		n := digit(a)
		return n, n >= 0
	}
	if a == "" {
		a = "一"
	}
	if b == "" {
		b = "零"
	}
	x, y := digit(a), digit(b)
	return 10*x + y, x > 0 && y >= 0
}

func parsePilotLevel(goal string) (pilotLevel, bool) {
	s := strings.ToLower(strings.Join(strings.Fields(pilotCommandText(goal)), ""))
	s = levelPrefix.ReplaceAllString(strings.ReplaceAll(s, "％", "%"), "")
	switch s {
	case "静音", "打开静音", "开启静音", "mute":
		return pilotLevel{value: -1}, true
	case "取消静音", "解除静音", "关闭静音", "恢复声音", "unmute":
		return pilotLevel{value: -2}, true
	}
	if m := levelRead.FindStringSubmatch(s); m != nil {
		return pilotLevel{light: strings.Contains(m[1], "亮度"), read: true}, true
	}
	if m := levelSet.FindStringSubmatch(s); m != nil {
		n, ok := pilotNumber(m[2])
		return pilotLevel{light: strings.Contains(m[1], "亮度"), value: n}, ok
	}
	s = levelReverse.ReplaceAllString(s, "${2}${1}${3}")
	if m := levelDelta.FindStringSubmatch(s); m != nil {
		n := 10
		if m[3] != "" {
			var ok bool
			n, ok = pilotNumber(m[3])
			if !ok {
				return pilotLevel{}, false
			}
		}
		switch m[2] {
		case "调低", "调小", "降低", "减少", "减小", "小", "调暗", "暗":
			n = -n
		}
		return pilotLevel{light: strings.Contains(m[1], "亮度"), relative: true, value: n}, true
	}
	return pilotLevel{}, false
}

type pilotVolume interface {
	adjustLevel(context.Context, pilotLevel) (string, error)
}

func pilotSound(ctx context.Context, desktop pilotDesktop, goal string) (pilotReply, bool) {
	v, ok := desktop.(pilotVolume)
	if !ok || ctx.Err() != nil {
		return pilotReply{}, false
	}
	order, ok := parsePilotLevel(goal)
	if !ok {
		return pilotReply{}, false
	}
	pilotProgress(ctx, "正在读取系统设置")
	msg, err := v.adjustLevel(ctx, order)
	if err != nil {
		return pilotReply{35, err.Error(), goal}, true
	}
	return pilotReply{34, msg, goal}, true
}
