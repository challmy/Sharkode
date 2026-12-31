package main

import (
	"strings"
	"unicode/utf8"
)

func timelineCursor(q canvasRequest) string {
	if q.SearchText != "" {
		return "matches"
	}
	return "questions"
}

// Only search visible conversation text. Never include tool payloads or thinking.
func timelineExcerpt(role, text, query string) string {
	if query == "" {
		if role != "user" {
			return ""
		}
		return short(text, 80)
	}
	if role != "assistant" && role != "user" {
		return ""
	}
	lower := strings.ToLower(text)
	needle := strings.ToLower(query)
	pos := strings.Index(lower, needle)
	if pos < 0 {
		return ""
	}
	index := utf8.RuneCountInString(lower[:pos])
	runes := []rune(text)
	start, end := max(0, index-30), min(len(runes), index+utf8.RuneCountInString(needle)+60)
	excerpt := string(runes[start:end])
	if start > 0 {
		excerpt = "…" + excerpt
	}
	if end < len(runes) {
		excerpt += "…"
	}
	return excerpt
}

func localTimeline(rows []canvasLocalLine, q canvasRequest, page object) string {
	end := len(rows)
	if q.Before != "" {
		for end > 0 && rows[end-1].ID != q.Before {
			end--
		}
		if end == 0 {
			return "消息有变化，请重新打开时间线。"
		}
		end--
	}
	lines := []object{}
	size := 0
	for i := end - 1; i >= 0; i-- {
		row := rows[i]
		text := timelineExcerpt(row.Role, row.Text, q.SearchText)
		if text == "" {
			continue
		}
		size += len(text)
		if len(lines) >= 40 || size > 16000 {
			page["more"] = true
			break
		}
		lines = append(lines, object{"id": row.ID, "role": row.Role, "text": text})
	}
	page["cursor"], page["lines"] = timelineCursor(q), lines
	return ""
}
