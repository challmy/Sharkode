package main

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

type canvasPrompt struct {
	thread, turn string
	request      any
	card         object
	kind         string
}
type canvasDraft struct {
	turn      string
	questions []canvasPrompt
	sent      bool
	failed    bool
}

func (c *canvasClient) registerWorkspace(row, room object) {
	folder := cs(row["cwd"])
	if !filepath.IsAbs(folder) || strings.HasPrefix(folder, "\\\\") {
		return
	}
	key := canvasKey("project/" + folder)
	if c.folders == nil {
		c.folders = map[string]string{}
	}
	c.folders[key] = folder
	room["workspace"] = key
	room["project"] = filepath.Base(folder)
}
func (c *canvasClient) create(q canvasRequest, page object) string {
	folder := c.folders[q.Workspace]
	if folder == "" || q.Provider != "" && q.Provider != "Codex" {
		return "请选择电脑上已有的 Codex 项目。"
	}
	if info, e := os.Stat(folder); e != nil || !info.IsDir() {
		return "项目目录不可用。"
	}
	r, e := c.call("thread/start", object{"cwd": folder, "approvalPolicy": "on-request", "sandbox": "workspace-write"})
	row := co(r["thread"])
	id := cs(row["id"])
	if e != nil || id == "" || c.catalog[id] != nil {
		return "暂时无法新建会话。"
	}
	if c.drafts == nil {
		c.drafts = map[string]*canvasDraft{}
	}
	c.drafts[id] = &canvasDraft{}
	room := canvasRoom(row)
	room["owned"] = true
	c.registerWorkspace(row, room)
	c.catalog[id] = room
	page["thread"] = room
	return ""
}
func (c *canvasClient) models(page object) string {
	r, e := c.call("model/list", object{"limit": 100})
	if e != nil {
		return "暂时无法读取模型。"
	}
	models := []object{}
	c.efforts = map[string][]string{}
	for _, v := range ca(r["data"]) {
		row := co(v)
		id := cs(row["model"])
		if id == "" {
			id = cs(row["id"])
		}
		if id == "" {
			continue
		}
		levels := []string{}
		for _, entry := range ca(row["supportedReasoningEfforts"]) {
			if level := cs(co(entry)["reasoningEffort"]); level != "" {
				levels = append(levels, level)
			}
		}
		name := cs(row["displayName"])
		if name == "" {
			name = id
		}
		c.efforts[id] = levels
		models = append(models, object{"id": id, "name": name, "efforts": levels, "images": false})
	}
	page["models"] = models
	return ""
}
func (c *canvasClient) event(v object) {
	p := co(v["params"])
	d := c.drafts[cs(p["threadId"])]
	if d == nil {
		return
	}
	switch v["method"] {
	case "serverRequest/resolved":
		if id := p["requestId"]; id != nil {
			kept := d.questions[:0]
			for _, question := range d.questions {
				if fmt.Sprint(question.request) != fmt.Sprint(id) {
					kept = append(kept, question)
				}
			}
			d.questions = kept
		}
	case "turn/started":
		if id := cs(co(p["turn"])["id"]); id != "" && id != d.turn {
			d.turn = id
			kept := d.questions[:0]
			for _, question := range d.questions {
				if question.turn == id {
					kept = append(kept, question)
				}
			}
			d.questions = kept
		}
	case "turn/completed":
		if d.turn != "" && cs(co(p["turn"])["id"]) == d.turn {
			d.failed = cs(co(p["turn"])["status"]) == "failed"
			d.turn = ""
			d.questions = nil
		}
	case "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/tool/requestUserInput":
		if v["id"] == nil || len(d.questions) >= 16 {
			return
		}
		if turn := cs(p["turnId"]); turn != "" && d.turn != "" && turn != d.turn {
			return
		}
		kind := cs(v["method"])
		detail := strings.Join([]string{cs(p["reason"]), cs(p["cwd"]), cs(p["command"]), cs(p["grantRoot"])}, "\n")
		if network := p["networkApprovalContext"]; network != nil {
			b, _ := json.Marshal(network)
			detail += string(b)
		}
		card := object{"id": uuid(), "title": "允许执行这项操作吗？", "detail": strings.TrimSpace(detail), "options": []string{}, "input": false}
		if kind == "item/tool/requestUserInput" {
			fields := []object{}
			for _, raw := range ca(p["questions"]) {
				x := co(raw)
				labels, notes := []string{}, []string{}
				for _, o := range ca(x["options"]) {
					labels = append(labels, cs(co(o)["label"]))
					notes = append(notes, cs(co(o)["description"]))
				}
				fields = append(fields, object{"id": cs(x["id"]), "title": cs(x["header"]), "question": cs(x["question"]), "labels": labels, "notes": notes, "multiple": false})
			}
			card["fields"] = fields
			card["input"] = true
			card["title"] = "需要补充信息"
		} else if kind == "item/fileChange/requestApproval" {
			card["title"] = "允许本次文件修改吗？"
		}
		turn := cs(p["turnId"])
		if turn == "" {
			turn = d.turn
		}
		d.questions = append(d.questions, canvasPrompt{thread: cs(p["threadId"]), turn: turn, request: v["id"], card: card, kind: kind})
	}
}
func (c *canvasClient) answer(d *canvasDraft, q canvasRequest) bool {
	if len(d.questions) == 0 || c.respond == nil {
		return false
	}
	p := d.questions[0]
	if p.thread != q.Thread || p.turn != d.turn || p.card["id"] != q.Prompt {
		return false
	}
	result := object{}
	if p.card["input"] == true {
		answers := object{}
		for _, field := range p.card["fields"].([]object) {
			key := cs(field["id"])
			v := q.Answers[key]
			if strings.TrimSpace(v) == "" {
				return false
			}
			answers[key] = object{"answers": []string{v}}
		}
		if len(answers) == 0 {
			return false
		}
		result["answers"] = answers
	} else {
		if q.Text != "decline" && q.Text != "accept" {
			return false
		}
		if q.Text == "accept" && p.card["detail"] == "" {
			return false
		}
		result["decision"] = q.Text
	}
	if c.respond(object{"id": p.request, "result": result}) != nil {
		return false
	}
	d.questions = d.questions[1:]
	return true
}
