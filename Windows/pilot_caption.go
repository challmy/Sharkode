package main

import (
	"context"
	"regexp"
	"strconv"
	"strings"
)

var pilotCaptionLocation = regexp.MustCompile(`^(?:在|到)?(?:电脑|桌面|屏幕|显示器|桌面屏幕|电脑屏幕)(?:上面|上|里|中)?(?:给我|为我|帮我)?`)

func pilotCaptionText(goal string) string {
	s := strings.ToLower(strings.Join(strings.Fields(pilotCommandText(goal)), ""))
	s = pilotCaptionLocation.ReplaceAllString(s, "")
	s = strings.TrimSuffix(s, "吗")
	for _, phrase := range []string{"我们之间的对话", "我们的对话", "我们交互的", "我们说话的", "对话的", "实时对话", "交互", "聊天", "对话"} {
		s = strings.ReplaceAll(s, phrase+"字幕", "字幕")
	}
	return s
}
func (m *pilotMarks) subtitle(d pilotLocalDesktop, screen, heard, reply string) error {
	sc, e := d.geometry(screen)
	if e != nil {
		return e
	}
	text := heard
	if reply != "" {
		text = "我  " + heard + "\nPilot  " + reply
	}
	c, cancel := context.WithCancel(context.WithValue(m.ctx, pilotCaptionKey{}, m.style))
	if err := d.caption(c, sc, text); err != nil {
		cancel()
		return err
	}
	if m.captionStop != nil {
		m.captionStop()
	}
	m.captionStop = cancel
	return nil
}

type pilotCaptionKey struct{}
type pilotSubtitleStyle struct {
	size  int
	color uintptr
}

var pilotSubtitleSize = regexp.MustCompile(`([0-9]{1,2}|[一二三四五六]?十[一二三四五六七八九]?)(?:字?号|磅|点)`)

func (m *pilotMarks) captionStyle(text string, apply bool) bool {
	if m == nil {
		return false
	}
	for _, word := range []string{"不要", "电影", "文件", "视频", "搜索", "网页", "文档", "输入", "点击", "播放", "发送", "绘制", "画个"} {
		if strings.Contains(text, word) {
			return false
		}
	}
	explicit := strings.Contains(text, "字幕")
	if !explicit && !m.captions {
		return false
	}
	next := m.style
	if next.size == 0 {
		next.size = 24
	}
	match := false
	if mm := pilotSubtitleSize.FindStringSubmatch(text); len(mm) > 1 {
		n, e := strconv.Atoi(mm[1])
		if e != nil {
			a, b, _ := strings.Cut(mm[1], "十")
			if a == "" {
				a = "一"
			}
			idx := func(d string) int {
				if d == "" {
					return 0
				}
				return strings.Index("零一二三四五六七八九", d) / 3
			}
			n = idx(a)*10 + idx(b)
		}
		next.size = min(60, max(14, n))
		match = true
	} else if strings.Contains(text, "调大") || strings.Contains(text, "大一点") || strings.Contains(text, "字太小") {
		next.size = min(60, next.size+4)
		match = true
	} else if strings.Contains(text, "调小") || strings.Contains(text, "小一点") || strings.Contains(text, "字太大") {
		next.size = max(14, next.size-4)
		match = true
	}
	for word, c := range map[string]uintptr{"蓝色": 0xffad66, "红色": 0x6262ff, "白色": 0xfafafa, "绿色": 0x8bed72, "黄色": 0x52dcff, "紫色": 0xff8ada, "橙色": 0x509aff, "粉色": 0xca99ff, "青色": 0xf7f470} {
		if strings.Contains(text, word) {
			next.color = c
			match = true
			break
		}
	}
	if match && apply {
		m.style = next
	}
	return match
}
