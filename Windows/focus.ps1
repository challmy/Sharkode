$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$ae = [System.Windows.Automation.AutomationElement]
$root = $ae::FromHandle([IntPtr][Int64]$env:PULSELINK_WINDOW)
$walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
function Writable($item) {
    if (!$item -or !$item.Current.IsEnabled -or $item.Current.IsPassword -or $item.Current.IsOffscreen) { return $false }
    if ($item.Current.ControlType -ne [System.Windows.Automation.ControlType]::Edit) { return $false }
    if (($item.Current.Name + " " + $item.Current.AutomationId) -match "(?i)search|搜索|查找") { return $false }
    $value = $null
    if ($item.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$value)) { return !$value.Current.IsReadOnly }
    # Electron contenteditable composers may expose TextPattern without ValuePattern.
    $tp = $null
    if ((Composer $item) -and $item.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern,[ref]$tp)) {
        $ro = $tp.DocumentRange.GetAttributeValue([System.Windows.Automation.TextPattern]::IsReadOnlyAttribute)
        return ($ro -is [bool] -and !$ro)
    }
    return $false
}
function Inside($item) {
    while ($item) {
        if ($item.Equals($root)) { return $true }
        $item = $walker.GetParent($item)
    }
    return $false
}
function Composer($item) {
    $label = $item.Current.AutomationId + ' ' + $item.Current.Name + ' ' + $item.Current.HelpText
    if ($env:PULSELINK_MUSE -eq '1' -and $label -match '(?i)search|find in|搜索|查找') { return $false }
    if ($env:PULSELINK_MUSE -eq '1' -and $label -match '(?i)(ask|message|chat with|tell) muse|(给|询问|向)\s*muse') { return $true }
    return $label -match '(?i)prosemirror|work with codex|和 codex 一起工作|ask codex|give codex|ask cursor|message codex|message chatgpt|chat.?input|prompt.textarea|composer|message claude|ask a follow|ask anything|send a message|reply to|输入消息|发送消息|输入指令|继续追问|询问后续|给 (claude|codex)'
}
$focus = $ae::FocusedElement
if ((Writable $focus) -and (Inside $focus) -and (Composer $focus)) { exit 0 }
$condition = New-Object System.Windows.Automation.PropertyCondition($ae::ControlTypeProperty, [System.Windows.Automation.ControlType]::Edit)
$fields = @($root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition) | Where-Object { Writable $_ })
$composers = @($fields | Where-Object { Composer $_ })
if ($composers.Count -eq 1) { $chosen = $composers[0] }
elseif ($env:PULSELINK_MUSE -ne '1' -and $fields.Count -eq 1) { $chosen = $fields[0] }
else { exit 2 }
$chosen.SetFocus()
Start-Sleep -Milliseconds 60
if (!$chosen.Equals($ae::FocusedElement)) { exit 3 }
