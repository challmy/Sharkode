package main

import (
	"context"
	"errors"
	"regexp"
	"strconv"
	"strings"
)

type pilotLocalDesktop interface {
	controlWindow(context.Context, string, string, string, string) (string, error)
	geometry(string) (screenContext, error)
	caption(context.Context, screenContext, string) error
}

var pilotPrefix = regexp.MustCompile(`^(?:(?:麻烦你|麻烦|请你|请|帮我|给我|帮忙|你|可以)[，, ]*)+`)
var pilotLayoutSequence = regexp.MustCompile(`^(.+?)[，, ]*(?:然后|并且|并|接着|之后)[，, ]*(?:把它|将它|把窗口)?(最大化|最小化|还原)(?:窗口|当前窗口)?$`)
var pilotWindowAction = regexp.MustCompile(`^(关闭掉|关闭|关掉|关上|退出|关一下|最小化|最大化|还原|恢复)(?:一下)?(.+)$`)
var pilotWindowReverse = regexp.MustCompile(`^(?:把|将)(.+?)(关闭掉|关闭|关掉|关上|关了|关一下|退出|最小化|最大化|还原|恢复)$`)
var pilotCompound = regexp.MustCompile(`[，,。；;！？?!\n]|然后|接着|顺便|并且|之后|再帮|打开并|并打开|并关闭|再打开|再关闭`)

func pilotLocalText(goal string) string {
	return pilotPrefix.ReplaceAllString(strings.Trim(goal, " \r\n。！!，,."), "")
}
func pilotWindowIntent(s string) (string, string) {
	s = pilotAppTail.ReplaceAllString(s, "")
	if pilotCompound.MatchString(s) || strings.ContainsAny(s, "/\\:\x00") {
		return "", ""
	}
	var op, name string
	if m := pilotWindowReverse.FindStringSubmatch(s); m != nil {
		op, name = m[2], m[1]
	} else if m := pilotWindowAction.FindStringSubmatch(s); m != nil {
		op, name = m[1], m[2]
	} else {
		return "", ""
	}
	name = strings.Trim(name, " “”“」「《》")

	switch name {
	case "当前窗口", "这个窗口", "当前应用", "当前软件", "当前程序", "前台窗口", "这个软件", "这个应用", "当前的窗口", "窗口":
		name = ""
	case "", "所有窗口", "所有应用", "所有软件":
		return "", ""
	default:
		name = pilotAppSuffix.ReplaceAllString(name, "")
		if name == "" || pilotTaskTail.MatchString(name) {
			return "", ""
		}
	}
	switch op {
	case "最小化":
		op = "minimize"
	case "最大化":
		op = "maximize"
	case "还原", "恢复":
		op = "restore"
	default:
		op = "close"
	}
	return op, name
}

const pilotRemove = `(?:清除掉|去除掉|清空|清除|清掉|清理|铲除|移除|去除|取消|关掉|关闭|隐藏|去掉|擦掉|擦除|抹掉|删除|删掉|删了|擦了|弄掉|消除|收起|撤销)`
const pilotArt = `(?:屏幕标注|标注|涂鸦|图案|绘画|画作|画画|图画|画的东西|画的画|画|图|笔迹)`
const pilotQuantity = `(?:所有的?|全部的?|这些|刚才的?|刚刚的?|屏幕上的?|之前的?|你画的|我画的)*`

var pilotEraseArt = regexp.MustCompile(`^(?:把|将)?(?:` + pilotRemove + pilotQuantity + pilotArt + `|` + pilotQuantity + pilotArt + `(?:都|全部|全都|全)?` + pilotRemove + `)(?:一下|掉|吧)?$`)
var pilotEraseOne = regexp.MustCompile(`^(?:把|将)?(` + pilotRemove + `)?(?:刚才的?)?(上一|最后一|第一|第[二三四五六七八九十]|第[0-9]{1,2})[幅张个笔](?:` + pilotArt + `)?(` + pilotRemove + `)?$`)

const pilotSubtitle = `(?:pilot|沙扣)?(?:实时|语音|屏幕)?(?:字幕|字慕)(?:功能)?`
const captionStart = `(?:开|开启|打开|启动|启用|显示|提供|展示|产出|生成|开起来|打开来|调出来|开上|开下)(?:一下)?`
const captionEnd = `(?:关|关了|关上|关掉|关一下|关掉了|停掉|停用|停下|不显示|` + pilotRemove + `)(?:一下)?`

var pilotCaptionOff = regexp.MustCompile(`^(?:把|将)?(?:` + captionEnd + `(?:所有的?|全部|屏幕上的?)?` + pilotSubtitle + `|` + pilotSubtitle + `(?:都|全部)?` + captionEnd + `)$`)
var pilotCaptionOn = regexp.MustCompile(`^(?:把|将)?(?:` + captionStart + pilotSubtitle + `|` + pilotSubtitle + captionStart + `)$`)
var pilotLabel = regexp.MustCompile(`^(?:显示|添加|打出|生成|设置)?字幕(?:内容)?(?:为|是|写上|改成|显示|[:：])(.+)$`)
var pilotSketch = regexp.MustCompile(`^(?:在屏幕(?:上|中间|中央)?|直接)?(?:给我|帮我)?(?:画|绘制|绘画|涂鸦|手绘|再画|再来一幅)`)

func pilotErase(s string, n int) (pilotAction, bool) {
	if pilotEraseArt.MatchString(s) || n > 0 && (s == "全部擦掉" || s == "都擦掉" || s == "把画都清了") {
		return pilotAction{Tool: "clear"}, true
	}
	m := pilotEraseOne.FindStringSubmatch(s)
	if m == nil || m[1] == "" && m[3] == "" {
		return pilotAction{}, false
	}
	i := n
	if strings.HasPrefix(m[2], "第") {
		num := strings.TrimPrefix(m[2], "第")
		i, _ = strconv.Atoi(num)
		if idx := strings.Index("一二三四五六七八九十", num); idx >= 0 {
			i = idx/3 + 1
		}
	}
	return pilotAction{Tool: "erase", Steps: i}, true
}
func pilotLocal(ctx context.Context, d pilotLocalDesktop, plan pilotPlanner, t pilotTurn, screen string) (pilotReply, bool) {
	goal, m := t.Goal, t.marks
	s := pilotLocalText(goal)
	var previous string
	if m != nil {
		previous = m.lastOpened
		m.lastOpened = ""
	}
	finish := func(msg string, e error) (pilotReply, bool) {
		if e != nil {
			return pilotReply{35, e.Error(), goal}, true
		}
		return pilotReply{34, msg, goal}, true
	}
	if ctx.Err() != nil || m == nil || m.ctx.Err() != nil || pilotEscape() {
		return finish("", context.Canceled)
	}
	cmd := pilotCommandText(goal)
	subtitle := pilotCaptionText(goal)
	if pilotCaptionOff.MatchString(subtitle) {
		m.hideCaption()
		return finish("Pilot 字幕已关闭。", nil)
	}
	label := pilotLabel.FindStringSubmatch(s)
	enable := pilotCaptionOn.MatchString(subtitle) || m.captionStyle(goal, true)
	if enable || label != nil || m.captions {
		text := goal
		if enable {
			text = "字幕已开启"
		} else if label != nil {
			text = strings.TrimSpace(label[1])
		}
		e := m.subtitle(d, screen, text, "")
		if e == nil && enable {
			m.captions = true
		}
		if enable || label != nil {
			return finish("已显示 Pilot 字幕。", e)
		}
	}
	if a, ok := pilotErase(s, len(m.layers)); ok {
		var sc screenContext
		if a.Tool == "erase" && len(m.layers) > 1 {
			var e error
			sc, e = d.geometry(screen)
			if e != nil {
				return finish("", e)
			}
		}
		return finish("已清理屏幕标注。", m.apply(sc, a))
	}
	if desktop, ok := d.(pilotDesktop); ok {
		if parts := pilotLayoutSequence.FindStringSubmatch(cmd); parts != nil && pilotOpenName(parts[1]) != "" {
			if w, ok := desktop.(interface{ openedWindow() string }); ok {
				op, _ := pilotWindowIntent(parts[2] + "当前窗口")
				if op != "" {
					result, handled := pilotDirect(ctx, desktop, parts[1], screen)
					if handled {
						result.goal = goal
						if result.code != 34 {
							return result, true
						}
						id := w.openedWindow()
						if id == "" || ctx.Err() != nil || pilotEscape() {
							return finish("", errors.New("未确认目标窗口，未调整大小。"))
						}
						msg, err := d.controlWindow(ctx, screen, op, "", id)
						if err == nil {
							m.lastOpened = id
						}
						return finish(msg, err)
					}
				}
			}
		}
		if result, handled := pilotDirect(ctx, desktop, goal, screen); handled {
			if w, ok := desktop.(interface{ openedWindow() string }); ok && result.code == 34 {
				m.lastOpened = w.openedWindow()
			}
			return result, true
		}
	}
	if op, name := pilotWindowIntent(cmd); op != "" {
		pilotProgress(ctx, "正在操作窗口")
		expected := ""
		if name == "它" || name == "刚才打开的软件" || name == "刚才打开的应用" {
			if previous == "" {
				return pilotReply{36, "请说出应用名，或明确说当前窗口。", goal}, true
			}
			expected = previous
			name = ""
		}
		msg, e := d.controlWindow(ctx, screen, op, name, expected)
		return finish(msg, e)
	}
	if !pilotSketch.MatchString(cmd) || pilotCompound.MatchString(s) || strings.HasPrefix(cmd, "画面") || strings.HasPrefix(cmd, "画图软件") || strings.Contains(s, "文件") || strings.Contains(s, "保存") || strings.Contains(s, "按钮") {
		return pilotReply{}, false
	}
	sc, e := d.geometry(screen)
	if e != nil {
		return finish("", e)
	}
	if len(m.layers) >= 12 {
		return finish("", errors.New("已有 12 幅画，请先清理标注。"))
	}
	pilotProgress(ctx, "正在绘制")
	t.sketch = true
	t.Scene.Screen = strconv.Itoa(sc.width) + "x" + strconv.Itoa(sc.height)
	t.Scene.DrawingCount = len(m.layers)
	a, e := plan(ctx, t)
	if ctx.Err() == nil && (errors.Is(e, pilotBadFormat) || errors.Is(e, pilotEmpty) || e == nil && (a.Tool != "draw" || !a.Paths.valid()) && a.Tool != "ask") {
		t.repair = true
		a, e = plan(ctx, t)
	}
	if ctx.Err() != nil || pilotEscape() {
		return finish("", context.Canceled)
	}
	if e != nil {
		return finish("", e)
	}
	if a.Tool == "ask" {
		return pilotReply{36, a.Text, goal}, true
	}
	if a.Tool != "draw" || !a.Paths.valid() {
		return finish("", errors.New("未生成有效的绘图路径，请简化描述。"))
	}
	sc, e = d.geometry(screen)
	if e == nil {
		e = m.apply(sc, a)
	}
	return finish("已绘制第 "+strconv.Itoa(len(m.layers))+" 幅。", e)
}
