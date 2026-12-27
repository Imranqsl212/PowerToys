#requires -Version 7.2
# Scope: standalone Quick Accent on a fresh, interactive, hosted Windows runner.
# From checkout root: pwsh -NoProfile -STA -File Check-QuickAccent.ps1 -Exe <exe> -OutputDir <folder>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Exe,
    [Parameter(Mandatory)][string]$OutputDir,
    [string]$RepoRoot = $PWD.Path
)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -eq 'self-hosted') {
    throw 'This smoke test is only for a disposable GitHub-hosted Windows runner.'
}
if (-not [Environment]::UserInteractive -or (Get-Process -Id $PID).SessionId -eq 0) {
    throw 'BLOCKED: No interactive Windows desktop available.'
}
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
$Exe = (Resolve-Path -LiteralPath $Exe).Path
if ([IO.Path]::GetFileName($Exe) -ne 'PowerToys.PowerAccent.exe') { throw 'Expected PowerToys.PowerAccent.exe.' }
if (Get-Process -Name PowerToys.PowerAccent -ErrorAction SilentlyContinue) { throw 'Quick Accent is already running.' }
$OutputDir = [IO.Directory]::CreateDirectory($OutputDir).FullName
. (Join-Path $RepoRoot '.github/skills/powertoys-verification/scripts/pt-quick-accent.ps1')
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Initialize-PtUiAutomation
$qaRoot = Join-Path $env:LOCALAPPDATA 'Microsoft/PowerToys/QuickAccent'
$qaSettings = Join-Path $qaRoot 'settings.json'
$qaUsage = Join-Path $qaRoot 'UsageInfo.json'
if ((Test-Path -LiteralPath $qaSettings) -or (Test-Path -LiteralPath $qaUsage)) {
    throw 'Expected a clean runner, refusing to overwrite existing Quick Accent settings or usage.'
}
$null = [IO.Directory]::CreateDirectory($qaRoot)
$qaOptions = @{
    name='QuickAccent'; version='0.0.1'
    properties=@{
        activation_key=1; do_not_activate_on_game_mode=$true; toolbar_position=@{value='Center'}
        input_time_ms=@{value=300}; hold_duration_ms=@{value=500}
        selected_lang=@{value='KY_CYRL'}; excluded_apps=@{value=''}
        show_description=$true; sort_by_usage_frequency=$false; start_selection_from_the_left=$false
    }
}
function Assert-EditorFocus {
    [Windows.Forms.Application]::DoEvents()
    if (-not $qaText.Focused -or -not (Test-PtForeground -Hwnd $qaEditorHandle)) {
        throw 'The owned text box lost focus. No further gestures will be performed.'
    }
    if ($qaApp.HasExited) { throw "Quick Accent exited with $($qaApp.ExitCode)." }
}
function Confirm-CaptureScope {
    Assert-EditorFocus
    Assert-PtWindowIdentity $qaPopup
    if (Test-PtWindowCloaked $qaPopup.hwnd) { throw 'Overlay was cloaked during capture.' }
    $r = (Get-PtNativeWindow -Hwnd $qaPopup.hwnd).Rect
    $client = [PtDesktop]::ClientBounds($qaForm.Handle)
    if ($r.Left -lt $client.Left -or $r.Top -lt $client.Top -or $r.Right -gt $client.Right -or $r.Bottom -gt $client.Bottom) {
        throw 'Selector lies outside the private test background.'
    }
    # Restrict the image to the selector rectangle with the opaque test form beneath it.
    $seenPopup = $false
    foreach ($win in @(Get-PtNativeWindow -Visible)) {
        if ($win.Hwnd -eq $qaEditorHandle) {
            if (-not $seenPopup) { throw 'Selector is behind the editor.' }
            return $true
        }
        if ($win.Hwnd -eq $qaPopup.hwnd) { $seenPopup = $true; continue }
        if ($win.Minimized -or $win.Rect.Right -le $r.Left -or $win.Rect.Left -ge $r.Right -or
            $win.Rect.Bottom -le $r.Top -or $win.Rect.Top -ge $r.Bottom -or (Test-PtWindowCloaked $win.Hwnd)) { continue }
        throw 'An unrelated window overlaps the selector. Capture blocked.'
    }
    throw 'Editor window not visible.'
}
function Set-TestCapsLock([bool]$Enabled) {
    Assert-EditorFocus
    if ([Windows.Forms.Control]::IsKeyLocked([Windows.Forms.Keys]::CapsLock) -eq $Enabled) { return }
    $null = Send-PtChord -Hwnd $qaEditorHandle -Key 0x14
    $null = Wait-PtCondition -TimeoutSeconds 3 -Description "Caps Lock state $Enabled" -Probe {
        Assert-EditorFocus
        [Windows.Forms.Control]::IsKeyLocked([Windows.Forms.Keys]::CapsLock) -eq $Enabled
    }
}
function Test-SelectorGesture {
    param([char]$Letter, [char]$Base, [char]$Expected, [bool]$WithShift, [bool]$Caps = $false)
    $qaText.Clear()
    Assert-EditorFocus
    if ([Windows.Forms.Control]::IsKeyLocked([Windows.Forms.Keys]::CapsLock) -ne $Caps) {
        throw 'Unexpected Caps Lock state.'
    }
    if (-not (Test-PtWindowCloaked $qaPopup.hwnd)) { throw 'Quick Accent is already visible.' }
    $qaExpectedText = [string]$Expected
    $qaBaseText = if ($WithShift -or $Caps) { ([string]$Base).ToUpperInvariant() } else { [string]$Base }
    $qaCode = 'U+{0:X4}' -f [int]$Expected
    $qaSuffix = if ($Caps) { '-CapsLock' } else { '' }
    $qaCapture = Join-Path $OutputDir "$qaLayout-$Letter-$qaCode$qaSuffix.png"
    [uint16[]]$qaMods = @()
    if ($WithShift) { $qaMods = @(0xA0) }
    Write-Host "Testing $qaLayout VK_$Letter Shift=$WithShift CapsLock=$Caps -> $qaCode"
    Invoke-PtQuickAccentGesture -WindowHandle $qaEditorHandle -KeyCode ([uint16]$Letter) -TriggerCode 0x20 -Modifiers $qaMods -DelayMs 0 -Observe {
        $null = Wait-PtCondition -TimeoutSeconds 12 -Description "visible toolbar for $qaCode" -Probe {
            Assert-EditorFocus
            -not (Test-PtWindowCloaked $qaPopup.hwnd)
        }
        if ($qaText.Text -cne $qaBaseText) { throw 'The base key did not produce its expected layout character.' }
        $null = Wait-PtCondition -TimeoutSeconds 5 -Description "Quick Accent UI Automation item $qaCode" -Probe {
            Assert-EditorFocus
            $root = [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$qaPopup.hwnd)
            $byName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $qaExpectedText)
            $match = $root.FindFirst([Windows.Automation.TreeScope]::Descendants, $byName)
            $null -ne $match -and -not $match.Current.IsOffscreen
        }
        $null = Save-PtPassiveScreenshot -Path $qaCapture -WindowIdentity @($qaPopup) -Observe { Confirm-CaptureScope }
        Assert-EditorFocus
    }
    $null = Wait-PtCondition -TimeoutSeconds 5 -Description "hidden toolbar and exact inserted character $qaCode" -Probe {
        Assert-EditorFocus
        (Test-PtWindowCloaked $qaPopup.hwnd) -and $qaText.Text -ceq $qaExpectedText
    }
    Write-Host "PASS $qaLayout VK_$Letter Shift=$WithShift CapsLock=$Caps visible selector and exact insertion $qaCode"
}
$qaApp = $null
$qaForm = $null
$qaOldLayout = [Windows.Forms.InputLanguage]::CurrentInputLanguage
# Request the Windows-provided standard Russian keyboard only on this temporary test desktop.
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class TestKeyboardLayout {
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadKeyboardLayout(string id, uint flags);
    [DllImport("user32.dll")]
    public static extern bool UnloadKeyboardLayout(IntPtr layout);
}
'@
$qaAddedLayout = [IntPtr]::Zero
try {
    [IO.File]::WriteAllText($qaSettings, ($qaOptions | ConvertTo-Json -Depth 5))
    $qaApp = Start-Process -FilePath $Exe -WorkingDirectory (Split-Path -Parent $Exe) -PassThru
    Write-Host "Standalone Quick Accent $((Get-FileHash -Algorithm SHA256 $Exe).Hash) PID=$($qaApp.Id)"
    $qaPopup = Wait-PtCondition -TimeoutSeconds 45 -Description 'the initial cloaked Quick Accent window' -Probe {
        if ($qaApp.HasExited) { throw "Quick Accent exited with $($qaApp.ExitCode)." }
        $windows = @(Get-PtNativeWindow -ProcessId $qaApp.Id -Visible | Where-Object { $_.Title -eq 'Quick Accent' })
        if ($windows.Count -eq 1 -and (Test-PtWindowCloaked $windows[0].Hwnd)) {
            Get-PtWindowIdentity $windows[0].Hwnd
        }
    }
    $qaForm = [Windows.Forms.Form]::new()
    $qaForm.Text = 'Quick Accent test editor'
    $qaForm.StartPosition = 'CenterScreen'
    $qaForm.WindowState = 'Maximized'
    $qaForm.BackColor = [Drawing.Color]::White
    $qaText = [Windows.Forms.TextBox]::new()
    $qaText.Dock = 'Top'
    $qaForm.Controls.Add($qaText)
    $qaForm.Show()
    $qaForm.Activate()
    $null = $qaText.Focus()
    $qaEditorHandle = $qaForm.Handle.ToInt64()
    $null = Wait-PtCondition -TimeoutSeconds 5 -Description 'foreground text box in the test editor' -Probe {
        [Windows.Forms.Application]::DoEvents()
        $qaText.Focused -and (Test-PtForeground -Hwnd $qaEditorHandle)
    }
    $qaCount = 0
    foreach ($qaLayout in @('en-US','ru-RU')) {
        $inputLanguage = [Windows.Forms.InputLanguage]::InstalledInputLanguages |
            Where-Object { $_.Culture.Name -eq $qaLayout } | Select-Object -First 1
        if (-not $inputLanguage -and $qaLayout -eq 'ru-RU') {
            Assert-EditorFocus
            $qaAddedLayout = [TestKeyboardLayout]::LoadKeyboardLayout('00000419', 1)
            if ($qaAddedLayout -eq [IntPtr]::Zero) { throw 'Could not load the Russian keyboard.' }
            $inputLanguage = [Windows.Forms.InputLanguage]::CurrentInputLanguage
        }
        if (-not $inputLanguage -or $inputLanguage.Culture.Name -ne $qaLayout) {
            throw "Required layout $qaLayout unavailable."
        }
        [Windows.Forms.InputLanguage]::CurrentInputLanguage = $inputLanguage
        Assert-EditorFocus
        if ([Windows.Forms.InputLanguage]::CurrentInputLanguage.Handle -ne $inputLanguage.Handle) { throw 'Layout switch failed.' }
        Write-Host "Thread layout: $qaLayout, $($inputLanguage.LayoutName)"
        $allCases = @(
            @{ Letter='Y'; Russian=0x043D; Lower=0x04A3; Upper=0x04A2 }
            @{ Letter='J'; Russian=0x043E; Lower=0x04E9; Upper=0x04E8 }
            @{ Letter='E'; Russian=0x0443; Lower=0x04AF; Upper=0x04AE }
        )
        foreach ($case in $allCases) {
            $baseLetter = if ($qaLayout -eq 'ru-RU') { [char]$case.Russian } else { $case.Letter.ToLowerInvariant() }
            Test-SelectorGesture $case.Letter $baseLetter ([char]$case.Lower) $false
            Test-SelectorGesture $case.Letter $baseLetter ([char]$case.Upper) $true
            $qaCount += 2
        }
        try {
            Set-TestCapsLock $true
            foreach ($case in $allCases) {
                $baseLetter = if ($qaLayout -eq 'ru-RU') { [char]$case.Russian } else { $case.Letter.ToLowerInvariant() }
                Test-SelectorGesture $case.Letter $baseLetter ([char]$case.Upper) $false $true
                $qaCount++
            }
        } finally {
            Set-TestCapsLock $false
        }
    }
    if ($qaCount -ne 18) { throw "Expected eighteen successful key gestures, got $qaCount." }
    Write-Host "PASS $qaCount gestures with standalone PowerToys.PowerAccent.exe. Settings UI and Runner were not exercised."
} catch {
    if ($qaApp -and -not $qaApp.HasExited) {
        Get-PtNativeWindow -ProcessId $qaApp.Id | Select-Object ClassName, Visible, Title | Format-Table | Out-Host
    }
    Get-ChildItem -Path "$qaRoot/Logs" -Filter '*.log' -Recurse -ErrorAction SilentlyContinue |
        Select-String -Pattern 'Languages selected:|[Ee]rror|[Ee]xception' | Select-Object -Last 5 |
        ForEach-Object { Write-Host $_.Line.Substring(0, [Math]::Min(250, $_.Line.Length)) }
    throw
} finally {
    [Windows.Forms.InputLanguage]::CurrentInputLanguage = $qaOldLayout
    if ($qaAddedLayout -ne [IntPtr]::Zero) { $null = [TestKeyboardLayout]::UnloadKeyboardLayout($qaAddedLayout) }
    if ($qaForm) { $qaForm.Dispose() }
    if ($qaApp -and -not $qaApp.HasExited) {
        $qaApp.Kill()
        $null = $qaApp.WaitForExit(5000)
    }
    # Both files were absent on the fresh hosted runner before this test.
    foreach ($f in @($qaSettings, $qaUsage)) {
        if ([IO.File]::Exists($f)) { [IO.File]::Delete($f) }
    }
}
