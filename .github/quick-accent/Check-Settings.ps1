#requires -Version 7.2
# Debug only. Use a fresh hosted Windows CI desktop, after the standalone selector test.
# pwsh -NoProfile -STA -File Check-Settings.ps1 -Exe <PowerToys.Settings.exe> -OutputDir <directory>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Exe,
    [Parameter(Mandatory)][string]$OutputDir,
    [string]$RepoRoot = $PWD.Path
)
$ErrorActionPreference = 'Stop'
if (-not $IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'Use only a disposable GitHub-hosted Windows runner.'
}
if (-not [Environment]::UserInteractive -or (Get-Process -Id $PID).SessionId -eq 0) {
    throw 'BLOCKED: No interactive Windows desktop.'
}
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
$Exe = (Resolve-Path -LiteralPath $Exe).Path
if ($Exe -notlike '*\Debug\WinUI3Apps\PowerToys.Settings.exe') { throw 'Expected the Debug Settings executable.' }
if (Get-Process -Name 'PowerToys.Settings','PowerToys','PowerToys.PowerAccent' -ErrorAction SilentlyContinue) {
    throw 'Settings, Runner or Quick Accent is already running.'
}
$OutputDir = [IO.Directory]::CreateDirectory($OutputDir).FullName
$helpers = Join-Path $RepoRoot '.github/skills/powertoys-verification/scripts'
. (Join-Path $helpers 'pt-quick-accent.ps1')
Initialize-PtUiAutomation
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
$settingsFolder = Join-Path $env:LOCALAPPDATA 'Microsoft/PowerToys'
$moduleJson = Join-Path $settingsFolder 'QuickAccent/settings.json'
$generalJson = Join-Path $settingsFolder 'settings.json'
foreach ($file in @($generalJson,$moduleJson)) {
    if (Test-Path -LiteralPath $file) { throw 'Use a clean Settings profile. Existing settings will not be overwritten.' }
}
$settingsApp = $null
$ownedSettings = $null
$expectedName = 'Kyrgyz Cyrillic'
$expectedPreview = 'ү ө ң'
$descendants = [Windows.Automation.TreeScope]::Descendants

function Assert-SettingsWindow {
    if ($settingsApp.HasExited) { throw "Settings exited with $($settingsApp.ExitCode)." }
    Assert-PtWindowIdentity $ownedSettings
    if (-not (Test-PtForeground -Hwnd $ownedSettings.hwnd)) { throw 'The owned Settings window lost foreground.' }
}
function Get-SettingsRoot {
    Assert-SettingsWindow
    [Windows.Automation.AutomationElement]::FromHandle([IntPtr]$ownedSettings.hwnd)
}
function Find-SettingsElement {
    param([string]$Id, [string]$Name, $Within)
    if (-not $Within) { $Within = Get-SettingsRoot }
    if ($Id) {
        $property = [Windows.Automation.AutomationElement]::AutomationIdProperty
        $wanted = $Id
    } elseif ($Name) {
        $property = [Windows.Automation.AutomationElement]::NameProperty
        $wanted = $Name
    } else { throw 'A scoped UI Automation locator is required.' }
    $predicate = [Windows.Automation.PropertyCondition]::new($property, $wanted)
    $found = @($Within.FindAll($descendants, $predicate))
    if ($found.Count) { Select-PtUniqueUiElement -Elements $found -Description "Settings element $wanted" }
}
function Wait-SettingsId([string]$Id) {
    Wait-PtCondition -Description "Settings UIA $Id" -TimeoutSeconds 15 -Probe {
        Find-SettingsElement -Id $Id
    }
}
function Show-SettingsControl($Control) {
    Assert-SettingsWindow
    $scrollItem = $null
    if ($Control.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern,[ref]$scrollItem)) {
        $scrollItem.ScrollIntoView()
    }
    if ($Control.Current.IsOffscreen) { $Control.SetFocus() }
    $null = Wait-PtCondition -Description 'enabled on-screen control' -TimeoutSeconds 5 -Probe {
        Assert-SettingsWindow
        $Control.Current.IsEnabled -and -not $Control.Current.IsOffscreen
    }
}
function Send-SettingsKey($Control, [uint16]$Code) {
    Assert-SettingsWindow
    if (-not $Control.Current.HasKeyboardFocus -or $Control.Current.IsOffscreen -or -not $Control.Current.IsEnabled -or
        $Control.Current.ProcessId -ne $settingsApp.Id) {
        throw 'The target control does not have focus in the owned Settings process.'
    }
    $null = Send-PtChord -Key $Code -Hwnd $ownedSettings.hwnd
}
function Confirm-SettingsCapture {
    Assert-SettingsWindow
    $r = (Get-PtNativeWindow -Hwnd $ownedSettings.hwnd).Rect
    foreach ($win in @(Get-PtNativeWindow -Visible)) {
        if ($win.Hwnd -eq $ownedSettings.hwnd) { return $true }
        if ($win.Minimized -or $win.Rect.Right -le $r.Left -or $win.Rect.Left -ge $r.Right -or
            $win.Rect.Bottom -le $r.Top -or $win.Rect.Top -ge $r.Bottom -or (Test-PtWindowCloaked $win.Hwnd)) { continue }
        if ($win.ProcessId -ne $settingsApp.Id) { throw 'Another window overlaps Settings. Capture blocked.' }
    }
    throw 'Settings is no longer visible.'
}
function Save-SettingsEvidence([string]$FileName) {
    Assert-SettingsWindow
    $client = [PtDesktop]::ClientBounds([IntPtr]$ownedSettings.hwnd)
    $area = [Windows.Forms.SystemInformation]::VirtualScreen
    $left = [int][Math]::Max($client.Left, $area.Left) + 12
    $top = [int][Math]::Max($client.Top, $area.Top) + 12
    $region = @{ Left=$left; Top=$top
        Width=([int][Math]::Min($client.Right,$area.Right) - $left - 12)
        Height=([int][Math]::Min($client.Bottom,$area.Bottom) - $top - 12) }
    $null = Save-PtPassiveScreenshot -Path (Join-Path $OutputDir $FileName) -WindowIdentity @($ownedSettings) -Region $region -Observe { Confirm-SettingsCapture }
}
function Get-CharacterSetRow {
    $list = Find-SettingsElement -Id 'AvailableCharacterSetsList'
    if (-not $list) { return }
    $typeCondition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::ListItem)
    $items = @($list.FindAll($descendants,$typeCondition))
    if ($items.Count -ne 1 -or $items[0].Current.IsOffscreen) { return }
    $names = @($items[0].Current.Name) + @($items[0].FindAll($descendants,[Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name })
    if ($names -ccontains $expectedName) { return $items[0] }
}
function Focus-SettingsControl($Element) {
    Assert-SettingsWindow
    $Element.SetFocus()
    $null = Wait-PtCondition -Description 'focus in the verified Settings control' -TimeoutSeconds 4 -Probe {
        Assert-SettingsWindow
        $Element.Current.HasKeyboardFocus
    }
}
function Find-KyrgyzRow($SearchGroup) {
    $edit = Wait-PtCondition -Description 'search character sets edit box' -Probe {
        Find-SettingsElement -Id 'TextBox' -Within $SearchGroup
    }
    $value = $edit.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    if ($value.Current.Value) { throw 'A fresh character-set dialog must start with an empty query.' }
    Focus-SettingsControl $edit
    # AutoSuggestBox only filters changes raised with the UserInput reason.
    foreach ($char in 'KYRGYZ'.ToCharArray()) { Send-SettingsKey $edit ([uint16]$char) }
    $null = Wait-PtCondition -Description 'confirmed Kyrgyz search input' -Probe { $value.Current.Value -eq 'kyrgyz' }
    Wait-PtCondition -Description 'one visible Kyrgyz Cyrillic list item' -Probe { Get-CharacterSetRow }
}
function Get-SelectionState($Row) {
    $Row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
}

try {
    $null = [IO.Directory]::CreateDirectory($settingsFolder)
    # Only the new disposable runner profile is initialized. No per-module selection is seeded.
    [IO.File]::WriteAllText($generalJson, '{"enabled":{"QuickAccent":true}}')
    $settingsApp = Start-Process -FilePath $Exe -WorkingDirectory (Split-Path -Parent $Exe) -PassThru
    Write-Host "Standalone Debug Settings $((Get-FileHash -Algorithm SHA256 $Exe).Hash) PID=$($settingsApp.Id)"
    $ownedSettings = Wait-PtCondition -Description 'the owned PowerToys Settings main window' -TimeoutSeconds 30 -Probe {
        if ($settingsApp.HasExited) { throw "Standalone Settings exited with $($settingsApp.ExitCode)." }
        foreach ($win in @(Get-PtNativeWindow -ProcessId $settingsApp.Id -Visible)) {
            if ($win.Minimized -or (Test-PtWindowCloaked -Hwnd $win.Hwnd)) { continue }
            if ($win.Title -in @('PowerToys Settings','Administrator: PowerToys Settings')) {
                return Get-PtWindowIdentity -Hwnd $win.Hwnd
            }
        }
    }
    $null = Wait-PtCondition -Description 'Settings foreground ownership' -Probe { Test-PtForeground -Hwnd $ownedSettings.hwnd }
    $root = Get-SettingsRoot
    $windowPattern = $null
    if ($root.TryGetCurrentPattern([Windows.Automation.WindowPattern]::Pattern,[ref]$windowPattern) -and $windowPattern.Current.CanMaximize) {
        $windowPattern.SetWindowVisualState([Windows.Automation.WindowVisualState]::Maximized)
    }
    $null = Wait-PtCondition -TimeoutSeconds 12 -Description 'Settings shell loaded' -Probe {
        (Find-SettingsElement -Id 'DashboardNavItem') -or (Find-SettingsElement -Id 'SearchBox') -or (Find-SettingsElement -Id 'AppTitleBar')
    }
    if (-not (Find-SettingsElement -Id 'InputOutputNavItem')) {
        $paneToggle = Find-SettingsElement -Id 'PaneToggleButton'
        if (-not $paneToggle) { $paneToggle = Find-SettingsElement -Id 'PaneButton' }
        if ($paneToggle -and $paneToggle.Current.IsEnabled -and -not $paneToggle.Current.IsOffscreen) {
            Assert-SettingsWindow
            $paneToggle.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        }
    }
    $group = Wait-SettingsId 'InputOutputNavItem'
    $expander = $group.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expander.Current.ExpandCollapseState -eq [Windows.Automation.ExpandCollapseState]::Collapsed) {
        Assert-SettingsWindow
        $expander.Expand()
    }
    $nav = Wait-SettingsId 'QuickAccentNavItem'
    Assert-SettingsWindow
    $invokeNav = $null
    if ($nav.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern,[ref]$invokeNav)) {
        $invokeNav.Invoke()
    } else {
        $nav.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        try {
            $null = Wait-PtCondition -Description 'Quick Accent content after navigation selection' -TimeoutSeconds 4 -Probe {
                Find-SettingsElement -Id 'Toggle_QuickAccent'
            }
        } catch [TimeoutException] {
            # SelectionChanged alone may not raise the ItemInvoked command for an already expanded group.
            $nav = Wait-SettingsId 'QuickAccentNavItem'
            Show-SettingsControl $nav
            Focus-SettingsControl $nav
            Send-SettingsKey $nav 0x0D
        }
    }
    $toggle = Wait-SettingsId 'Toggle_QuickAccent'
    $toggleState = $toggle.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    if ($toggleState.Current.ToggleState -eq [Windows.Automation.ToggleState]::Off) {
        Assert-SettingsWindow
        $toggleState.Toggle()
    }
    $null = Wait-PtCondition -Description 'Quick Accent enabled on the Settings page' -Probe {
        $toggleState.Current.ToggleState -eq [Windows.Automation.ToggleState]::On
    }
    $manage = Wait-PtCondition -Description 'Manage character sets' -Probe { Find-SettingsElement -Name 'Manage character sets' }
    Show-SettingsControl $manage
    Write-Host 'PASS Opened Quick Accent and found the enabled Manage character sets button.'
    Invoke-PtQuickAccentCharacterDialog -WindowHandle $ownedSettings.hwnd -ManageButtonName 'Manage character sets' -TimeoutSeconds 12 -Action {
        param($searchGroup,$identity)
        Assert-SettingsWindow
        $check = Wait-SettingsId 'SelectAllCharacterSetsCheckBox'
        $checkState = $check.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
        $saveButton = Wait-SettingsId 'PrimaryButton'
        if ($checkState.Current.ToggleState -ne [Windows.Automation.ToggleState]::On) { throw 'Fresh profile did not start with ALL.' }
        Focus-SettingsControl $check
        Send-SettingsKey $check 0x20
        $null = Wait-PtCondition -Description 'all unchecked, Save disabled' -Probe {
            $checkState.Current.ToggleState -eq [Windows.Automation.ToggleState]::Off -and -not $saveButton.Current.IsEnabled
        }
        $row = Find-KyrgyzRow $searchGroup
        $preview = $row.FindFirst($descendants,[Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$expectedPreview))
        $previewExposed = $null -ne $preview -and -not $preview.Current.IsOffscreen
        Write-Host "PASS Filtered to the single visible $expectedName row. UIA preview '$expectedPreview' exposed=$previewExposed."
        if (Get-SelectionState $row) { throw 'Found an unexpected preselected row.' }
        Assert-SettingsWindow
        $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
        $null = Wait-PtCondition -Description 'Kyrgyz row checked, Save enabled' -Probe {
            (Get-SelectionState $row) -and $saveButton.Current.IsEnabled -and $checkState.Current.ToggleState -eq [Windows.Automation.ToggleState]::On
        }
        Save-SettingsEvidence 'settings-kyrgyz-selected.png'
        if (-not $previewExposed) { Write-Warning 'REVIEW the screenshot manually for the preview. The WinUI provider omitted the expected text.' }
        Assert-SettingsWindow
        $saveButton.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        $null = Wait-PtCondition -Description 'character sets dialog closed by Save' -Probe {
            -not (Find-SettingsElement -Id 'CharacterSetsSearchBox')
        }
    }
    $manage = Wait-PtCondition -Description 'Manage button after saving' -Probe { Find-SettingsElement -Name 'Manage character sets' }
    Show-SettingsControl $manage
    Save-SettingsEvidence 'settings-kyrgyz-summary.png'
    Invoke-PtQuickAccentCharacterDialog -WindowHandle $ownedSettings.hwnd -ManageButtonName 'Manage character sets' -TimeoutSeconds 12 -Action {
        param($searchGroup,$identity)
        $counter = Wait-SettingsId 'SelectedCharacterSetsCountText'
        if ($counter.Current.Name -notmatch '^1 of [0-9]+ selected$') { throw 'Expected exactly one set after Save.' }
        $row = Find-KyrgyzRow $searchGroup
        if (-not (Get-SelectionState $row)) { throw 'Kyrgyz was not selected when the dialog reopened.' }
        Save-SettingsEvidence 'settings-kyrgyz-reopened.png'
        Write-Host "PASS Save and reopen in the same Settings process: $expectedName remains selected, $($counter.Current.Name)."
    }
    # Open the actual Settings-owned guide. Never invoke the character copy buttons.
    $card = Wait-SettingsId 'ReferenceGuideCard'
    Show-SettingsControl $card
    $mainSettings = $ownedSettings
    $knownWindows = @(Get-PtNativeWindow -ProcessId $settingsApp.Id | ForEach-Object { $_.Hwnd })
    Assert-SettingsWindow
    # SettingsCard advertises InvokePattern but the WinUI provider can reject the cast.
    Focus-SettingsControl $card
    Send-SettingsKey $card 0x0D
    $ownedSettings = Wait-PtCondition -Description 'new foreground Character reference guide owned by Settings' -TimeoutSeconds 20 -Probe {
        foreach ($w in @(Get-PtNativeWindow -Visible -ProcessId $settingsApp.Id)) {
            if ($w.Hwnd -notin $knownWindows -and $w.Title -eq 'Character reference guide' -and
                -not (Test-PtWindowCloaked $w.Hwnd) -and (Test-PtForeground -Hwnd $w.Hwnd)) {
                return Get-PtWindowIdentity $w.Hwnd
            }
        }
    }
    try {
        # The guide filters by character, not set name. Read UIA properties only for the resulting card.
        $search = Wait-SettingsId 'SearchBox'
        $inputBox = Wait-PtCondition -Description 'guide character search field' -Probe { Find-SettingsElement -Id 'TextBox' -Within $search }
        $query = $inputBox.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
        Assert-SettingsWindow
        if ($query.Current.Value -or $inputBox.Current.ProcessId -ne $settingsApp.Id) { throw 'Unexpected guide search field.' }
        $query.SetValue('ң')
        $guideList = Wait-PtCondition -Description 'guide filtered to Kyrgyz Cyrillic' -Probe {
            $list = Find-SettingsElement -Id 'LanguagesListView'
            if (-not $list -or $query.Current.Value -cne 'ң') { return }
            $nameProp = [Windows.Automation.AutomationElement]::NameProperty
            $headings = @($list.FindAll($descendants,[Windows.Automation.PropertyCondition]::new($nameProp,$expectedName)) | Where-Object { -not $_.Current.IsOffscreen })
            $keyE = $list.FindFirst($descendants,[Windows.Automation.PropertyCondition]::new($nameProp,'E'))
            if ($headings.Count -and $keyE -and -not $keyE.Current.IsOffscreen) { $list }
        }
        Save-SettingsEvidence 'settings-kyrgyz-guide.png'
        $parts = @($guideList.FindAll($descendants,[Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
            $p = $_.Current
            if ($p.Name -and -not $p.IsOffscreen -and $p.BoundingRectangle.Width -gt 0) {
                [pscustomobject]@{ Name=$p.Name; Rect=$p.BoundingRectangle; Type=$p.ControlType.ProgrammaticName }
            }
        })
        foreach ($pair in @(
            @{ Key='E'; Letter='ү'; Name='CYRILLIC SMALL LETTER STRAIGHT U' }
            @{ Key='J'; Letter='ө'; Name='CYRILLIC SMALL LETTER BARRED O' }
            @{ Key='Y'; Letter='ң'; Name='CYRILLIC SMALL LETTER EN WITH DESCENDER' }
        )) {
            $keyLabel = @($parts | Where-Object { $_.Name -ceq $pair.Key -and $_.Type -eq 'ControlType.Text' })
            $buttons = @($parts | Where-Object { $_.Name -in @($pair.Name,$pair.Letter) -and $_.Type -eq 'ControlType.Button' })
            if ($keyLabel.Count -ne 1 -or $buttons.Count -ne 1) { throw "Unexpected guide entries for $($pair.Key). UIA names: $($parts.Name -join ', ')" }
            $k = $keyLabel[0].Rect
            $b = $buttons[0].Rect
            if ($k.Right -gt $b.Left -or $k.Bottom -le $b.Top -or $k.Top -ge $b.Bottom) { throw "Guide row mismatch for $($pair.Key)." }
            Write-Host "PASS Guide UIA $($pair.Key) -> $($pair.Letter) [$($buttons[0].Name)] on the same visible row."
        }
        Assert-SettingsWindow
        (Get-SettingsRoot).GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
    } catch {
        $guideFailure = $_
        try {
            Save-SettingsEvidence 'guide-diagnostic.png'
            $guideIds = (Get-SettingsRoot).FindAll($descendants,[Windows.Automation.Condition]::TrueCondition) |
                ForEach-Object { $_.Current.AutomationId } | Where-Object { $_ } | Select-Object -Unique -First 45
            Write-Host "Guide identifiers: $($guideIds -join ', ')"
        } catch { Write-Warning 'No safe capture of reference guide on failure.' }
        throw $guideFailure
    } finally {
        $ownedSettings = $mainSettings
    }

    $saved = if (Test-Path -LiteralPath $moduleJson) { (Get-Content -LiteralPath $moduleJson -Raw | ConvertFrom-Json).properties.selected_lang.value }
    if ($saved -ceq 'KY_CYRL') { Write-Host 'Module JSON contains KY_CYRL. A restart was not tested.' }
    else { Write-Host 'Standalone Debug mode has no Runner IPC. Disk persistence is NOT verified.' }
} catch {
    $originalFailure = $_
    Write-Host $originalFailure.ScriptStackTrace
    if ($settingsApp -and -not $settingsApp.HasExited) {
        foreach ($win in @(Get-PtNativeWindow -ProcessId $settingsApp.Id)) {
            if ($win.Visible) {
                Write-Host "Settings window class=$($win.ClassName) title=$($win.Title) minimized=$($win.Minimized) cloaked=$(Test-PtWindowCloaked $win.Hwnd)"
            }
        }
    }
    Get-ChildItem -Path "$settingsFolder/Settings/Logs" -Filter '*.log' -Recurse -ErrorAction SilentlyContinue |
        Select-String -Pattern 'Error|Exception|failed' | Select-Object -Last 8 |
        ForEach-Object { Write-Host $_.Line.Substring(0, [Math]::Min(250, $_.Line.Length)) }
    if ($ownedSettings -and $settingsApp -and -not $settingsApp.HasExited) {
        try {
            Save-SettingsEvidence 'settings-diagnostic.png'
            $ids = (Get-SettingsRoot).FindAll($descendants,[Windows.Automation.Condition]::TrueCondition) |
                ForEach-Object { $_.Current.AutomationId } | Where-Object { $_ -match '(NavItem|CharacterSet|QuickAccent|PrimaryButton|CloseButton|TextBox|Pane|TitleBar|Search|Menu|Navigation)' }
            Write-Warning "Scoped Settings UIA identifiers: $($ids -join ', ')"
        } catch { Write-Warning 'No readable Settings navigation tree on failure.' }
    }
    throw $originalFailure
} finally {
    if ($settingsApp -and -not $settingsApp.HasExited) {
        $null = $settingsApp.CloseMainWindow()
        if (-not $settingsApp.WaitForExit(5000)) { $settingsApp.Kill(); $null = $settingsApp.WaitForExit(5000) }
    }
    # Only remove fixture files that were absent on entry to this disposable hosted runner.
    foreach ($file in @($generalJson,$moduleJson)) {
        if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    }
}
