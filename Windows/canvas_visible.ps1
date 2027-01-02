$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$ae=[System.Windows.Automation.AutomationElement]
$ct=[System.Windows.Automation.ControlType]
$root=$ae::FromHandle([IntPtr][Int64]$env:PULSELINK_WINDOW)
$pidOfRoot=$root.Current.ProcessId
$scoped=$env:PULSELINK_CHAT_SCOPE -eq '1'
if($scoped){
    $walker=[System.Windows.Automation.TreeWalker]::RawViewWalker
    try { $aria=[System.Windows.Automation.AutomationProperty]::LookupById(30101) }
    catch { $aria=$null }
    $memo=@{}
}

function InConversation($item) {
    # Cache shared ancestors. Walking the entire path per token can exhaust the RPC deadline.
    $path=[Collections.Generic.List[object]]::new()
    $keep=$false
    for($depth=0; $depth -lt 64 -and $null -ne $item; $depth++){
        if($root.Equals($item)){ $keep=$true; break }
        if($memo.ContainsKey($item)){ $keep=$memo[$item]; break }
        $path.Add($item)
        $v=$item.Current
        if($v.ProcessId -ne $pidOfRoot -or $v.IsPassword){ break }
        if($v.ControlType -in @($ct::Edit,$ct::ComboBox,$ct::Menu,$ct::MenuBar,$ct::ToolBar,$ct::Button,$ct::Tree)){ break }
        if($aria){
            $role=$item.GetCurrentPropertyValue($aria,$true)
            if($role -is [string] -and $role -match '(^|\s)(navigation|complementary|search|searchbox|textbox|toolbar|banner|contentinfo|dialog|alertdialog|menu|tablist)(\s|$)'){ break }
        }
        $item=$walker.GetParent($item)
    }
    foreach($ancestor in $path){ $memo[$ancestor]=$keep }
    return $keep
}

function VisibleBody {
$memo=@{}
$filter=[System.Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty,$ct::Text)
$nodes=$root.FindAll([System.Windows.Automation.TreeScope]::Descendants,$filter)
$out=New-Object System.Text.StringBuilder
$limit=if($scoped){24576}else{12000}
for($i=$nodes.Count-1; $i -ge 0 -and $i -ge $nodes.Count-800 -and $out.Length -lt $limit; $i--){
    try {
        $v=$nodes[$i].Current
        if ($v.IsOffscreen -or $v.IsPassword -or $v.ProcessId -ne $pidOfRoot) {continue}
        if ($scoped -and !(InConversation $nodes[$i])) {continue}
        $s=$v.Name.Trim()
        if(!$s.Length){continue}
        if(!$scoped){
            [void]$out.Insert(0,$s.Substring(0,[Math]::Min($s.Length,12000)) + [Environment]::NewLine)
            continue
        }
        $sep=if($out.Length){[Environment]::NewLine}else{''}
        $room=$limit-$out.Length-$sep.Length
        if($room -le 0){break}
        $start=[Math]::Max(0,$s.Length-$room)
        if([char]::IsLowSurrogate($s[$start])){$start++}
        [void]$out.Insert(0,$s.Substring($start)+$sep)
        if($start -gt 0){break}
    } catch {continue}
}
return $out.ToString()
}
$body=VisibleBody
if($env:PULSELINK_CHAT_WRITE -ne '1'){
    [Console]::Write($body)
    return
}
if(!$scoped -or !$body.Trim()){return}

function ChatControl($type) {
    $memo=@{}
    $condition=[System.Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty,$type)
    foreach($el in $root.FindAll([System.Windows.Automation.TreeScope]::Descendants,$condition)){
        $v=$el.Current
        if($v.ProcessId -ne $pidOfRoot -or $v.IsOffscreen -or $v.IsPassword){continue}
        if(!(InConversation ($walker.GetParent($el)))){continue}
        if($type -eq $ct::Edit){
            $hint=($v.Name+' '+$v.HelpText+' '+$v.AutomationId).Trim()
            if($hint -match 'search|password|find in|搜索|查找|密码'){continue}
            if($hint -match '发消息|发送消息|输入消息|向千问提问|给豆包发消息|继续追问|输入问题|ask anything|send a message|chat-input|prompt-textarea'){ $el }
        } elseif($v.Name.Trim() -match '^(发送|发送消息|send|send message)( \(enter\)|（回车）)?$'){ $el }
    }
}
function SameEditor {
    $fields=@(ChatControl $ct::Edit)
    return ($fields.Count -eq 1 -and $fields[0].Equals($box) -and $box.Current.IsEnabled -and !$pattern.Current.IsReadOnly)
}
function VerifiedButton {
    if(!(SameEditor)){return}
    $buttons=@(ChatControl $ct::Button)
    if($buttons.Count -ne 1 -or !$buttons[0].Current.IsEnabled){return}
    if((VisibleBody) -cne $body -or $pattern.Current.Value -cne $text){return}
    return $buttons[0]
}
$boxes=@(ChatControl $ct::Edit)
if($boxes.Count -ne 1 -or !$boxes[0].Current.IsEnabled){return}
$box=$boxes[0]
$pattern=$box.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
if($pattern.Current.IsReadOnly -or $pattern.Current.Value -cne ''){return}
[Console]::WriteLine('VIEW '+[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($body)))
$line=[Console]::ReadLine()
if(!$line){return}
$text=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($line))
if(!$text.Trim() -or (VisibleBody) -cne $body -or !(SameEditor) -or $pattern.Current.Value -cne ''){return}
$pattern.SetValue($text)
for($i=0;$i -lt 4;$i++){
    Start-Sleep -Milliseconds 80
    $button=VerifiedButton
    if($button){break}
}
if(!$button){return}
[Console]::WriteLine('READY')
if([Console]::ReadLine() -cne 'SEND'){return}
$final=VerifiedButton
if(!$final -or !$final.Equals($button)){[Console]::WriteLine('STOP');return}
$final.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
[Console]::WriteLine('OK')
