package main

import (
	"context"
	"regexp"
	"strings"
	"time"
)

// A local, ephemeral status channel. Never render transcripts, titles or model content.
type pilotStageKey struct{}

func pilotProgress(ctx context.Context, label string) {
	if notify, ok := ctx.Value(pilotStageKey{}).(func(string)); ok && ctx.Err() == nil {
		notify(label)
	}
}
func (s *pilotSession) show(text string) {
	if s.progress == nil {
		return
	}
	select {
	case s.progress <- text:
	default:
	}
}
func pilotProgressLoop(ctx context.Context, screen string, updates <-chan string) {
	var dismiss context.CancelFunc
	defer func() {
		if dismiss != nil {
			dismiss()
		}
	}()
	for {
		select {
		case <-ctx.Done():
			return
		case text := <-updates:
			if dismiss != nil {
				dismiss()
			}
			if text == "" {
				continue
			}
			var visible context.Context
			switch text {
			case "正在切换窗口", "正在核对结果", "正在操作窗口", "正在绘制", "正在读取系统设置", "正在听", "正在思考", "正在转写", "正在执行", "正在观察桌面", "改用文字控件", "正在查找应用":
				visible, dismiss = context.WithCancel(ctx)
			default:
				visible, dismiss = context.WithTimeout(ctx, 5*time.Second)
			}
			pilotBubble(visible, screen, text)
		}
	}
}

var pilotOpen = regexp.MustCompile(`^(?:(?:麻烦|请|帮我|给我|帮忙|你|可以|一下|帮我把|帮我将)[，, ]*)*(?:打开|启动|运行|切换到|切到|open |launch )(?:一下|一个)?[ ]*([^，,。？！!？;；\n]{1,48})$`)

func pilotOpenName(goal string) string {
	goal = pilotAppPhrase(goal)
	m := pilotOpen.FindStringSubmatch(goal)
	if len(m) != 2 {
		return ""
	}
	name := strings.Trim(strings.TrimSpace(m[1]), "“”「」《》")
	name = pilotAppSuffix.ReplaceAllString(name, "")
	if pilotTaskTail.MatchString(name) || strings.Contains(name, "://") {
		return ""
	}
	return name
}

type pilotLauncher interface {
	openApp(context.Context, string, string) (bool, error)
}

func pilotDirect(ctx context.Context, d pilotDesktop, goal, screen string) (pilotReply, bool) {
	if r, ok := pilotSound(ctx, d, goal); ok {
		return r, true
	}
	if pilotPrevious(pilotCommandText(goal)) {
		if w, ok := d.(pilotSwitcher); ok {
			pilotProgress(ctx, "正在切换窗口")
			msg, e := w.previousWindow(ctx, screen)
			if e != nil {
				return pilotReply{35, e.Error(), goal}, true
			}
			return pilotReply{34, msg, goal}, true
		}
	}
	name := pilotOpenName(goal)
	launcher, ok := d.(pilotLauncher)
	if name == "" || !ok || ctx.Err() != nil {
		return pilotReply{}, false
	}
	pilotProgress(ctx, "正在查找应用")
	matched, err := launcher.openApp(ctx, screen, name)
	if err != nil {
		return pilotReply{35, err.Error(), goal}, true
	}
	if !matched {
		return pilotReply{36, "未找到唯一匹配的开始菜单应用，请说出完整的应用名称。", goal}, true
	}
	return pilotReply{34, "已切换到目标应用。", goal}, true
}

// The last outcome is scoped to this authorization, in memory only.
func (p *pilotPermission) remember(text string) {
	if p == nil || p.ctx.Err() != nil {
		return
	}
	text = time.Now().Format("15:04:05") + " · " + text
	p.last.Store(&text)
}
func (g *pilotGate) lastStatus() string {
	if p := g.current.Load(); p != nil {
		if msg := p.last.Load(); msg != nil {
			return *msg
		}
	}
	return ""
}
func pilotSummary(r pilotReply, stage string) string {
	switch r.code {
	case 34:
		return "已完成"
	case 36:
		return "需要确认，请查看手机"
	}
	for _, prefix := range []string{"模型回复格式", "模型没有返回", "模型回复未完整", "模型返回多个", "模型拒绝了", "模型接口返回错误", "目标应用已运行", "未能识别语音", "Windows 拒绝启动应用", "找到多个同名应用", "无法确认 Windows 默认播放设备", "此架构暂不支持精确设置音量", "听写服务返回 ", "模型接口返回 ", "听写连接失败", "没有收到完整听写结果", "模型请求失败", "模型未返回有效操作", "画面或前台窗口已变化", "Windows 未能执行应用启动请求", "未找到唯一匹配的开始菜单应用", "已向 Windows 发出启动请求", "请在电脑上自行输入密码", "已停止操作", "操作没有进展", "无法确认该操作", "请重新登录电脑端", "未听清"} {
		if strings.HasPrefix(r.msg, prefix) {
			return r.msg
		}
	}
	if strings.HasPrefix(r.msg, "听写失败") {
		return "听写失败，请检查听写服务与额度"
	}
	return stage + " · 未完成，请查看手机"
}

// Never pass raw model responses or the recognized command into the overlay.
func pilotFailureLabel(msg, stage string) string {
	for _, rule := range [][2]string{
		{"听写服务返回", "听写授权或服务异常"},
		{"听写连接", "无法连接听写服务"},
		{"没有收到完整听写", "听写中断，请重说"},
		{"未能识别语音", "没听清，请重说"},
		{"听写失败", "听写服务报错"},
		{"未找到唯一", "未找到匹配的应用"},
		{"找到多个", "有多个同名应用"},
		{"目标应用已运行", "无法切到前台"},
		{"未确认唯一的空", "输入框未确认"},
		{"输入期间", "部分文字可能已写入"},
		{"没有唯一匹配", "目标控件不唯一"},
		{"目标控件已变化", "目标控件已变化"},
		{"没有核对到", "未找到指定原文"},
		{"无法确认屏幕亮度", "亮度未确认"},
		{"窗口状态未确认", "请检查保存或退出提示"},
		{"没有找到该应用", "未找到目标窗口"},
		{"无法显示屏幕标注", "标注显示失败"},
		{"未生成有效的绘图", "绘图路径无效"},
		{"请指定有效的标注", "标注编号或路径无效"},
		{"Windows 拒绝", "操作被系统拒绝"},
		{"Windows 未能", "无法访问开始菜单"},
		{"已向 Windows", "未确认应用窗口"},
		{"画面或前台", "前台窗口已变化"},
		{"模型接口返回 401", "模型密钥校验失败"},
		{"模型接口返回 403", "模型访问被拒绝"},
		{"模型接口返回 404", "模型或地址不存在"},
		{"模型接口返回 429", "模型额度或频率受限"},
		{"模型接口返回", "模型接口报错"},
		{"模型未返回", "模型回复格式有误"},
		{"模型回复格式", "操作格式不兼容"},
		{"模型没有返回", "模型未返回正文"},
		{"模型回复未完整", "模型回复被截断"},
		{"模型拒绝了", "模型拒绝执行"},
		{"模型返回多个", "模型返回多个操作"},
		{"模型请求", "模型连接失败或超时"},
		{"操作没有进展", "操作重复，已暂停"},
		{"无法确认 Windows", "音量设置未确认"},
		{"无法确认该操作", "无法定位操作目标"},
	} {
		if strings.HasPrefix(msg, rule[0]) {
			return rule[1]
		}
	}
	return strings.TrimPrefix(stage, "正在") + "失败 · 查看设置"
}
