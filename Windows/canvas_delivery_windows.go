package main

import (
	"context"
	"encoding/base64"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// UIA only. Neither the message nor the thread identifier is executable script.
// A missing document URL, ambiguous editor or pre-existing draft fails closed.
func canvasDesktopSend(parent context.Context, thread, text string) string {
	const script = `
$ErrorActionPreference='Stop'
Add-Type -AssemblyName UIAutomationClient
$id=[Guid]::ParseExact([Console]::ReadLine(),'D').ToString()
$text=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([Console]::ReadLine()))
$ae=[System.Windows.Automation.AutomationElement]
$scope=[System.Windows.Automation.TreeScope]
$ct=[System.Windows.Automation.ControlType]
$vp=[System.Windows.Automation.ValuePattern]::Pattern
$ip=[System.Windows.Automation.InvokePattern]::Pattern
$urls=@("codex://threads/$id","app://-/local/$id","app://-/threads/$id")
function find($root,$type){
 $condition=[System.Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty,$type)
 $root.FindAll($scope::Descendants,$condition)
}
function target($doc){
 $v=$doc.GetCurrentPropertyValue([System.Windows.Automation.ValuePattern]::ValueProperty)
 ($v -is [string]) -and ($urls -contains $v)
}
$matchesList=@()
foreach($w in $ae::RootElement.FindAll($scope::Children,[System.Windows.Automation.Condition]::TrueCondition)){
 $proc=Get-Process -Id $w.Current.ProcessId -ErrorAction SilentlyContinue
 if(!$proc -or $proc.Name -notin @('Codex','ChatGPT')){continue}
 if(!$proc.Path -or !$proc.Path.StartsWith(($env:ProgramFiles+'\WindowsApps\OpenAI.'),[StringComparison]::OrdinalIgnoreCase)){continue}
 $docs=@(find $w $ct::Document)
 if($docs.Count -eq 1 -and (target $docs[0])){$matchesList+=$docs[0]}
}
if($matchesList.Count -ne 1){exit 2}
$doc=$matchesList[0]
$boxes=@(find $doc $ct::Edit | Where-Object {$_.Current.IsEnabled -and !$_.Current.IsPassword -and !$_.Current.IsOffscreen -and $_.Current.Name -match '^(Ask |Message |Send a message|输入消息|发送消息|继续追问|描述任务)'})
function buttons {find $doc $ct::Button | Where-Object {!$_.Current.IsOffscreen -and $_.Current.Name -match '^(Send|Send message|Send prompt|发送|发送消息|发送提示)( \(Enter\))?$'}}
if($boxes.Count -ne 1 -or @(buttons).Count -ne 1){exit 2}
$editor=$boxes[0].GetCurrentPattern($vp)
if($editor.Current.IsReadOnly -or !(target $doc) -or $editor.Current.Value -cne ''){exit 2}
$editor.SetValue($text)
for($i=0;$i -lt 10;$i++){
 Start-Sleep -Milliseconds 50
 $send=@(buttons)
 if(!(target $doc) -or $editor.Current.Value -cne $text){exit 3}
 if($send.Count -eq 1 -and $send[0].Current.IsEnabled){
  $send[0].GetCurrentPattern($ip).Invoke()
  for($j=0;$j -lt 15;$j++){
   Start-Sleep -Milliseconds 50
   if((target $doc) -and $editor.Current.Value -ceq ''){exit 0}
  }
  exit 3
 }
}
exit 3`
	ctx, cancel := context.WithTimeout(parent, 5*time.Second)
	defer cancel()
	path := filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	cmd := exec.CommandContext(ctx, path, "-NoProfile", "-NonInteractive", "-Command", script)
	hideCanvas(cmd)
	cmd.Stdin = strings.NewReader(thread + "\n" + base64.StdEncoding.EncodeToString([]byte(text)) + "\n")
	if err := cmd.Run(); err == nil {
		return "accepted"
	} else if ex, ok := err.(*exec.ExitError); ok && ex.ExitCode() == 2 {
		return "rejected"
	}
	return "unknown"
}
