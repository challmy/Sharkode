package main

import (
	"errors"
	"fmt"
	"regexp"
	"strconv"
	"strings"
)

var pilotRelocate = errors.New("目标控件已变化，未点击。")
var pilotControlLine = regexp.MustCompile(`^([0-9]{1,4}),([0-9]{1,4}) (ControlType\.[A-Za-z]+|OCR) (.*)$`)

type pilotControl struct {
	x, y        int
	role, label string
}

func pilotLabels(text string) []pilotControl {
	var labels []pilotControl
	for _, line := range strings.Split(text, "\n") {
		m := pilotControlLine.FindStringSubmatch(strings.TrimSuffix(line, "\r"))
		if m == nil {
			continue
		}
		x, _ := strconv.Atoi(m[1])
		y, _ := strconv.Atoi(m[2])
		label := m[4]
		if m[3] != "OCR" {
			label = strings.TrimSuffix(strings.TrimSuffix(label, " focus=True"), " focus=False")
		}
		label = strings.TrimSpace(label)
		if x <= 1000 && y <= 1000 && label != "" {
			labels = append(labels, pilotControl{x, y, m[3], label})
		}
	}
	return labels
}
func pilotLocate(text, target string) (pilotControl, int) {
	var found pilotControl
	n := 0
	for _, c := range pilotLabels(text) {
		if c.role == "OCR" || !strings.EqualFold(c.label, strings.TrimSpace(target)) {
			continue
		}
		n++
		found = c
	}
	return found, n
}
func pilotCheck(text, target string) (string, bool) {
	n := 0
	target = strings.TrimSpace(target)
	for _, c := range pilotLabels(text) {
		if target != "" && strings.Contains(c.label, target) {
			n++
		}
	}
	return fmt.Sprintf("当前可见标签或识别文字中包含该原文的条目数为 %d，不代表已执行操作。", n), n > 0
}
