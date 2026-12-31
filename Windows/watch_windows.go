package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

func isQwen(app string) bool {
	switch strings.ToLower(app) {
	case "千问办公", "qwenworkcn", "qwenwork", "qwen work":
		return true
	}
	return false
}

func (d *winDesktop) watchSource(id, key string) string {
	_, raw, ok := strings.Cut(id, "/")
	n, err := strconv.ParseUint(raw, 16, 64)
	if !ok || err != nil || windowID(uintptr(n)) != id {
		return ""
	}
	base := filepath.Base(windowPath(uintptr(n)))
	app := strings.TrimSuffix(base, filepath.Ext(base))
	if watchKey(id, app, titleOf(uintptr(n))) != key {
		return ""
	}
	if isQwen(app) {
		return "千问办公"
	}
	if source := agentName(app); source != "" {
		return source
	}
	return app
}

func (d *winDesktop) watchState(ctx context.Context, id, key string) string {
	_, raw, ok := strings.Cut(id, "/")
	n, e := strconv.ParseUint(raw, 16, 64)
	if !ok || e != nil {
		return ""
	}
	h := uintptr(n)
	valid := func() bool {
		// Watching a task also works while its window is minimized, if UIA still exposes controls.
		if windowID(h) != id {
			return false
		}
		name := filepath.Base(windowPath(h))
		title := titleOf(h)
		return title != "" && watchKey(id, strings.TrimSuffix(name, filepath.Ext(name)), title) == key
	}
	if !valid() {
		return ""
	}
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	name := filepath.Base(windowPath(h))
	office := "$false"
	if officeClient(strings.TrimSuffix(name, filepath.Ext(name))) {
		office = "$true"
	}
	// Return only a state. Evaluate all buttons so UI tree order cannot suppress an approval.
	workBuddy := "$false"
	if strings.EqualFold(strings.TrimSuffix(name, filepath.Ext(name)), "WorkBuddy") {
		workBuddy = "$true"
	}
	agent := "$false"
	if agentName(strings.TrimSuffix(name, filepath.Ext(name))) != "" {
		agent = "$true"
	}
	script := fmt.Sprintf(`$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
$root = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]%d)
$filter = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
    [System.Windows.Automation.ControlType]::Button)
$office = %s
$workBuddy = %s
$agent = %s
$qwen = $%t
$opencode = $%t
$antigravity = $%t
$debugInfo = $false
$retry = $false
$cursor = $%t
$muse = $%t
$openAI = $%t
$cursorButtons = @{}
if ($antigravity) {
    $combo = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::ComboBox)
    $filter = [System.Windows.Automation.OrCondition]::new($filter,$combo)
}
if ($cursor) {
    $check = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,[System.Windows.Automation.ControlType]::CheckBox)
    $filter = [System.Windows.Automation.OrCondition]::new($filter,$check)
}
$qbuttons = @{}
$decision = $false
$reject = $false
$navigation = @{}
$answer = $false
$running = $false
$idle = $false
foreach ($button in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $filter)) {
    $label = $button.Current.Name.Trim().ToLowerInvariant()
    if ($muse) {
        if ($label -in @('stop','stop task','stop answering','停止','停止回答','停止响应','停止执行')) { $running = $true }
        if ($label -in @('allow once','approve once','allow this time','允许一次','仅允许一次','仅本次允许')) { 'approval'; exit }
        if ($label -in @('submit response','提交回复')) { $answer = $true }
    }
    if ($openAI) {
        if ($label -in @('stop','stop response','stop streaming','stop generation','停止','停止回答','停止响应')) { $running = $true }
        if ($label -in @('send','发送','send prompt','发送提示','start voice mode','启动语音模式','开始语音模式','听写','dictate')) { $idle = $true }
        if ($label -in @('approve once','allow this time','仅允许一次','仅本次允许')) { 'approval'; exit }
        if ($label -in @('submit answers','submit response','提交答案','提交回复')) { $answer = $true }
    }
    if ($antigravity) {
        if ($label.StartsWith('agent permissions preset selector, current:')) { $idle = $true }
        if ($label -in @('copy debug info','复制调试信息')) { $debugInfo = $true }
        if ($label -in @('retry','重试')) { $retry = $true }
        if ($label -in @('cancel (ctrl+c)','cancel (⌃c)')) { $running = $true }
    }
    if ($cursor -and $label -in @('skip','collapse questionnaire','expand questionnaire','fork chat','copy message','start voice input')) { $cursorButtons[$label] = $true }
    if ($opencode -and $label -in @('收起问题','展开问题','minimize question','restore question')) { $answer = $true }
    if ($opencode -and $label -in @('stop','停止')) { $running = $true }
    if ($qwen -and $label -in @('让ai推荐','跳过','提交')) { $qbuttons[$label] = $true }
    if ($agent) {
        if ($label -in @('提问 等待回答','submit answer','submit answers','submit response','提交答案','提交回答','提交回复')) { $answer = $true }
        if ($label -in @('approve','allow','accept','run','批准','允许','运行')) { $decision = $true }
        if ($label -in @('reject','deny','skip command','拒绝','跳过命令')) { $reject = $true }
        if ($label -in @('stop agent','stop response','stop streaming','stop generation','停止任务')) { $running = $true }
        if ($label -in @('send','send prompt','发送','发送提示')) { $idle = $true }
    }
    if ($workBuddy) {
        if ($label -in @('上一题','下一题','全部跳过')) { $navigation[$label] = $true }
        if ($label -in @('停止','发送中…')) { $running = $true }
    }
    if ($label -in @('allow once','approve once','allow this time','允许一次','仅允许一次','仅本次允许') -or ($office -and $label -in @('仅本次允许','允许本次操作','批准执行'))) {
        'approval'
        exit
    }
    if ($label -in @('submit answer','提交回答') -or ($office -and $label -in @('提交补充信息','提交答案'))) { $answer = $true }
    if ($label -in @('stop generating','停止生成','停止回复') -or ($office -and $label -in @('停止执行','停止任务','停止回答'))) { $running = $true }
    if ($label -in @('send message','发送消息') -or ($office -and $label -in @('发送','发送提示','send prompt'))) { $idle = $true }
}
if ($debugInfo -and $retry) { 'failed' } elseif ($cursorButtons['skip'] -and ($cursorButtons['collapse questionnaire'] -or $cursorButtons['expand questionnaire'])) { 'input_required' } elseif ($decision -and $reject) { 'approval' } elseif ($answer -or $navigation.Count -eq 3 -or $qbuttons.Count -eq 3) { 'input_required' } elseif ($running) { 'running' } elseif ($idle -or ($cursorButtons['fork chat'] -and $cursorButtons['copy message'] -and $cursorButtons['start voice input'])) { 'idle' }`, n, office, workBuddy, agent, isQwen(strings.TrimSuffix(name, filepath.Ext(name))), agentName(strings.TrimSuffix(name, filepath.Ext(name))) == "OpenCode", agentName(strings.TrimSuffix(name, filepath.Ext(name))) == "Antigravity", strings.EqualFold(name, "Cursor.exe"), agentName(strings.TrimSuffix(name, filepath.Ext(name))) == "Muse", strings.EqualFold(name, "ChatGPT.exe") || strings.EqualFold(name, "Codex.exe"))
	cmd := exec.CommandContext(ctx, filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", script)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	out, e := cmd.Output()
	if e != nil || !valid() {
		return ""
	}
	return strings.TrimSpace(string(out))
}
