package main

import (
	"context"
	"regexp"
	"strings"
)

// Local app commands must consume the whole utterance; leave in-app goals
// and follow-up clauses intact for the desktop planner.
var pilotAppTail = regexp.MustCompile(`(?:[ ，,]*(?:一下|吧|呀|啊|呢|啦|好吗|可以吗|谢谢|好不好|行吗|呗))+$`)
var pilotFiller = regexp.MustCompile(`^(?:(?:能不能麻烦你|麻烦帮忙|能帮忙|方便帮我|我想让你|我想请你|我希望你|能麻烦你|麻烦您|请问|能否请你|请您|劳烦|麻烦|帮我|给我|那个|嗯|呃|麻烦你|麻烦|请你|请|帮我|帮忙|给我|替我|为我|你能不能|能不能|能否|可以|你能|您能|能|您|你|可不可以)[，, ]*)+`)
var pilotCommandGap = regexp.MustCompile(`^(打开|启动|切换到|切到|关闭|关掉|退出|开|关)(?:[，, ]+|那个|一下子|一下)+`)

func pilotCommandText(goal string) string {
	s := strings.Trim(goal, " \r\n。！!，,.？?")
	if pilotFiller.MatchString(s) {
		s = strings.TrimRight(strings.TrimSuffix(s, "吗"), " ，,")
	}
	s = pilotFiller.ReplaceAllString(s, "")
	s = pilotAppTail.ReplaceAllString(s, "")
	return pilotCommandGap.ReplaceAllString(s, "${1}")
}

var pilotTaskTail = regexp.MustCompile(`(?:然后|接下来|再帮|并且|并|之后|搜索|查找|播放|写入|输入|新建|创建|再给|帮忙|帮我|写一|模式|设置页面|标签页|选项卡|菜单|对话框|聊天框|发送|保存|导出|点击|登录|网页|网址|文件夹|文档|链接|目录|网站|浏览器里|里面|中的|里的|帮我|不要|别打开|再打开|再切|并切|同时|[，,。！？?!；;\n/\\:\x00])`)
var pilotSwitch = regexp.MustCompile(`^(?:切换一下到|切换到|切换至|切换回|切回到|切回|切到|转到|回到|切换窗口到|切换一下|切换|调出|调到|switch to )(.+)$`)
var pilotBring = regexp.MustCompile(`^(?:把|将)(.+?)(?:切换回来|切换出来|调出来|调到前台|切到前台|切出来|切回来|切换到前台|打开|启动)$`)
var pilotAppSuffix = regexp.MustCompile(`(?:这个软件|这个应用|这个程序|的?窗口)$`)

func pilotAppPhrase(goal string) string {
	s := strings.ToLower(pilotCommandText(goal))
	if strings.HasPrefix(s, "开一下") {
		s = "打开" + strings.TrimPrefix(s, "开一下")
	} else if strings.HasPrefix(s, "开个") {
		s = "打开" + strings.TrimPrefix(s, "开个")
	} else if strings.HasPrefix(s, "开") && !strings.HasPrefix(s, "开启") && !strings.HasPrefix(s, "开始") && !strings.HasPrefix(s, "开发") {
		s = "打" + s
	}
	if m := pilotBring.FindStringSubmatch(s); m != nil {
		s = "打开" + m[1]
	}
	if m := pilotSwitch.FindStringSubmatch(s); m != nil {
		s = "打开" + m[1]
	}
	return strings.TrimSpace(s)
}

type pilotSwitcher interface {
	previousWindow(context.Context, string) (string, error)
}

func pilotPrevious(s string) bool {
	switch s {
	case "切换窗口", "切换一下窗口", "换个窗口", "切换应用", "切换一下应用", "切换到上一个窗口", "切回上个窗口", "切回上一个窗口", "切换到上个窗口", "切到上一个窗口", "回到刚才的窗口", "切回刚才的窗口", "上一个窗口", "切回去", "切回上一个应用", "切换到上一个应用", "切到上一个应用", "切换到上一个软件":
		return true
	}
	return false
}
