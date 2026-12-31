package main

import (
	"bytes"
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
)

// Use the installed Windows language packs. Screenshots only travel over
// stdin to the local decoder, never via a temporary file or a command line.
func pilotOCR(parent context.Context, jpeg []byte) string {
	ctx, cancel := context.WithTimeout(parent, 3500*time.Millisecond)
	defer cancel()
	const script = `
$ErrorActionPreference='Stop'
[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)
Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null=[Windows.Media.Ocr.OcrEngine,Windows.Foundation,ContentType=WindowsRuntime]
$null=[Windows.Media.Ocr.OcrResult,Windows.Foundation,ContentType=WindowsRuntime]
$null=[Windows.Graphics.Imaging.BitmapDecoder,Windows.Foundation,ContentType=WindowsRuntime]
$null=[Windows.Graphics.Imaging.SoftwareBitmap,Windows.Foundation,ContentType=WindowsRuntime]
$convert=[System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.IsGenericMethod -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq ('IAsyncOperation'+[char]96+'1') } | Select-Object -First 1
function WaitResult($op,[Type]$result) {
 $task=$convert.MakeGenericMethod($result).Invoke($null,@($op))
 $task.GetAwaiter().GetResult()
}
$engine=[Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
if(!$engine){exit 1}
$buf=[IO.MemoryStream]::new()
[Console]::OpenStandardInput().CopyTo($buf)
$buf.Position=0
$stream=[System.IO.WindowsRuntimeStreamExtensions]::AsRandomAccessStream($buf)
$decoder=WaitResult ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
$image=WaitResult ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
$result=WaitResult ($engine.RecognizeAsync($image)) ([Windows.Media.Ocr.OcrResult])
$n=0
foreach($line in $result.Lines){
 foreach($word in $line.Words){
  $b=$word.BoundingRect
  $x=[int](1000*($b.X+$b.Width/2)/$image.PixelWidth)
  $y=[int](1000*($b.Y+$b.Height/2)/$image.PixelHeight)
  [Console]::WriteLine("$x,$y OCR $($word.Text)")
  $n++
  if($n -ge 320){exit}
 }
}`
	cmd := exec.CommandContext(ctx, filepath.Join(os.Getenv("SystemRoot"), "System32", "WindowsPowerShell", "v1.0", "powershell.exe"), "-NoProfile", "-NonInteractive", "-Command", script)
	hideCanvas(cmd)
	cmd.Stdin = bytes.NewReader(jpeg)
	out, e := cmd.Output()
	if e != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}
