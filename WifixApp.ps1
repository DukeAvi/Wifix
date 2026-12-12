#requires -Version 5.1
# Wifix - Copyright (C) 2026 Avrit
# Licensed under the GNU General Public License v3.0. See LICENSE for details.
<#
    Wifix - setup and status app for the Wifix agent.
    Start it with "Wifix.cmd" (or the Start menu shortcut after installing).
#>
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[Windows.Forms.Application]::EnableVisualStyles()

# One window at a time.
$appMutex = [Threading.Mutex]::new($false, 'Local\WifixApp')
if (-not $appMutex.WaitOne(0)) {
    [Windows.Forms.MessageBox]::Show('Wifix is already open.', 'Wifix') | Out-Null
    return
}

$dataDir = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) 'Wifix'
$configPath = Join-Path $dataDir 'config.json'
$credPath = Join-Path $dataDir 'credentials.json'
$statusPath = Join-Path $dataDir 'status.json'
$requestPath = Join-Path $dataDir 'request.json'
$logPath = Join-Path $dataDir 'agent.log'
$programDir = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)) 'Wifix'
$installedEngine = Join-Path $programDir 'Wifix.ps1'
$localEngine = Join-Path $PSScriptRoot 'Wifix.ps1'
$psExe = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'

# ---------------------------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------------------------
function ConvertTo-Plain($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $table = [ordered]@{}
        foreach ($p in $Value.PSObject.Properties) { $table[$p.Name] = ConvertTo-Plain $p.Value }
        return $table
    }
    if ($Value -is [array]) { return , @($Value | ForEach-Object { ConvertTo-Plain $_ }) }
    return $Value
}

function Read-Json([string]$Path) {
    try {
        if (-not [IO.File]::Exists($Path)) { return $null }
        $text = [IO.File]::ReadAllText($Path)
        if ([string]::IsNullOrWhiteSpace($text)) { return $null }
        return ConvertTo-Plain ($text | ConvertFrom-Json)
    }
    catch { return $null }
}

function Write-Atomic([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, $Text, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    }
    finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Protect-Text([string]$Plain) {
    ConvertFrom-SecureString -SecureString (ConvertTo-SecureString -String $Plain -AsPlainText -Force)
}

function Send-Request([string]$Action) {
    Write-Atomic $requestPath (@{ action = $Action; at = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress)
}

function Get-EngineFor([string]$Purpose) {
    # Installing uses the copy next to this app (it may be newer); everything else prefers the installed one.
    if ($Purpose -eq 'install' -and [IO.File]::Exists($localEngine)) { return $localEngine }
    if ([IO.File]::Exists($installedEngine)) { return $installedEngine }
    if ([IO.File]::Exists($localEngine)) { return $localEngine }
    return $null
}

# ---------------------------------------------------------------------------------------------
# UI
# ---------------------------------------------------------------------------------------------
$font = [Drawing.Font]::new('Segoe UI', 9)
$bold = [Drawing.Font]::new('Segoe UI Semibold', 13)
$mono = [Drawing.Font]::new('Consolas', 8.5)

$form = [Windows.Forms.Form]::new()
$form.Text = 'Wifix'
$form.Font = $font
$form.AutoScaleDimensions = [Drawing.SizeF]::new(96, 96)
$form.AutoScaleMode = [Windows.Forms.AutoScaleMode]::Dpi
$form.ClientSize = [Drawing.Size]::new(640, 760)
$form.FormBorderStyle = [Windows.Forms.FormBorderStyle]::FixedSingle
$form.MaximizeBox = $false
$form.StartPosition = [Windows.Forms.FormStartPosition]::CenterScreen

function New-Control([string]$Type, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text = '', $Parent = $form) {
    $control = New-Object "Windows.Forms.$Type"
    $control.Location = [Drawing.Point]::new($X, $Y)
    $control.Size = [Drawing.Size]::new($W, $H)
    if ($Text) { $control.Text = $Text }
    if ($control -is [Windows.Forms.Label] -and $control -isnot [Windows.Forms.LinkLabel]) { $control.UseMnemonic = $false }
    $Parent.Controls.Add($control)
    return $control
}

# Status header
$statusPanel = New-Control Panel 0 0 640 104
$statusPanel.BackColor = [Drawing.Color]::FromArgb(245, 246, 248)
$dot = New-Control Label 16 14 26 30 ([string][char]0x25CF) $statusPanel
$dot.Font = [Drawing.Font]::new('Segoe UI', 18)
$dot.ForeColor = [Drawing.Color]::Gray
$statusLabel = New-Control Label 44 16 580 28 'Checking...' $statusPanel
$statusLabel.Font = $bold
$detailLabel = New-Control Label 46 48 580 20 '' $statusPanel
$detailLabel.ForeColor = [Drawing.Color]::FromArgb(70, 70, 70)
$actionLabel = New-Control Label 46 68 580 16 '' $statusPanel
$actionLabel.ForeColor = [Drawing.Color]::FromArgb(110, 110, 110)
$locationLink = New-Control LinkLabel 46 85 580 17 'Windows is hiding Wi-Fi names from this app. Click to turn on Location for desktop apps (then reboot).' $statusPanel
$locationLink.Visible = $false
$locationLink.Add_LinkClicked({ Start-Process 'ms-settings:privacy-location' })

# 1. Network
$netBox = New-Control GroupBox 12 112 616 112 '1. Campus Wi-Fi network'
New-Control Label 14 28 140 20 'Network name (SSID)' $netBox | Out-Null
$ssidBox = New-Control ComboBox 160 25 330 24 '' $netBox
$ssidBox.DropDownStyle = [Windows.Forms.ComboBoxStyle]::DropDown
$scanButton = New-Control Button 500 24 100 27 'Scan' $netBox
New-Control Label 14 62 140 36 "Wi-Fi password`n(only if it has one)" $netBox | Out-Null
$wifiPassBox = New-Control TextBox 160 62 330 24 '' $netBox
$wifiPassBox.UseSystemPasswordChar = $true
$wifiHint = New-Control Label 500 65 110 20 '' $netBox
$wifiHint.ForeColor = [Drawing.Color]::Gray

# 2. Portal
$portalBox = New-Control GroupBox 12 232 616 168 '2. Captive portal sign-in'
New-Control Label 14 28 140 20 'Username / SRN' $portalBox | Out-Null
$userBox = New-Control TextBox 160 25 330 24 '' $portalBox
New-Control Label 14 60 140 20 'Password' $portalBox | Out-Null
$passBox = New-Control TextBox 160 57 330 24 '' $portalBox
$passBox.UseSystemPasswordChar = $true
$showPass = New-Control CheckBox 500 58 60 22 'Show' $portalBox
$forgetLink = New-Control LinkLabel 560 61 50 20 'Forget' $portalBox
$passHint = New-Control Label 160 83 330 18 '' $portalBox
$passHint.ForeColor = [Drawing.Color]::Gray
New-Control Label 14 108 140 20 'Sign-in method' $portalBox | Out-Null
$modeBox = New-Control ComboBox 160 105 330 24 '' $portalBox
$modeBox.DropDownStyle = [Windows.Forms.ComboBoxStyle]::DropDownList
$modes = @(
    @{ Text = 'Automatic (recommended)'; Value = 'auto' },
    @{ Text = 'Sophos / Cyberoam portal'; Value = 'sophos' },
    @{ Text = 'Web login form'; Value = 'form' },
    @{ Text = 'Just open my browser'; Value = 'browser' },
    @{ Text = 'Off'; Value = 'off' }
)
foreach ($m in $modes) { [void]$modeBox.Items.Add($m.Text) }
New-Control Label 14 140 140 20 'Portal address (optional)' $portalBox | Out-Null
$portalUrlBox = New-Control TextBox 160 137 330 24 '' $portalBox

# 3. Windows fixes
$fixBox = New-Control GroupBox 12 408 616 128 '3. Windows fixes'
$fixes = [ordered]@{
    keep_real_mac_address = New-Control CheckBox 14 24 590 20 'Use the real MAC address on this network (portal sessions stick)' $fixBox
    wifi_power_saving_off = New-Control CheckBox 14 44 590 20 'Turn off Wi-Fi power saving (plugged in and on battery)' $fixBox
    prevent_adapter_power_off = New-Control CheckBox 14 64 590 20 'Never let Windows switch the Wi-Fi adapter off to save power' $fixBox
    less_aggressive_roaming = New-Control CheckBox 14 84 590 20 'Lower roaming aggressiveness (fewer hops between access points)' $fixBox
    prefer_this_network = New-Control CheckBox 14 104 590 20 'Always connect automatically and never switch to other networks' $fixBox
}

# Buttons
$saveButton = New-Control Button 12 546 120 32 'Save'
$installButton = New-Control Button 140 546 160 32 'Install'
$installButton.Font = [Drawing.Font]::new('Segoe UI Semibold', 9)
$uninstallButton = New-Control Button 508 546 120 32 'Uninstall'
$loginButton = New-Control Button 12 586 120 30 'Sign in now'
$reconnectButton = New-Control Button 140 586 120 30 'Reconnect now'
$pauseButton = New-Control Button 268 586 100 30 'Pause'
$doctorButton = New-Control Button 376 586 124 30 'Diagnostics'
$logButton = New-Control Button 508 586 120 30 'Open log'

$output = New-Control TextBox 12 624 616 126 ''
$output.Multiline = $true
$output.ReadOnly = $true
$output.ScrollBars = [Windows.Forms.ScrollBars]::Vertical
$output.Font = $mono
$output.BackColor = [Drawing.Color]::White

$tips = [Windows.Forms.ToolTip]::new()
$tips.SetToolTip($scanButton, 'List the Wi-Fi networks around you')
$tips.SetToolTip($installButton, 'Save, then install or update the background agent (Windows asks for admin once)')
$tips.SetToolTip($uninstallButton, 'Remove the agent and undo every Windows change it made')
$tips.SetToolTip($loginButton, 'Ask the agent to sign in to the portal right now')
$tips.SetToolTip($reconnectButton, 'Ask the agent to drop and re-join the campus network')
$tips.SetToolTip($pauseButton, 'Stop or restart automatic management (for example, to use another network)')
$tips.SetToolTip($doctorButton, 'Full report: adapter, profile, Windows fixes, portal detection, recent drops')
$tips.SetToolTip($portalUrlBox, 'Leave empty: the portal is detected automatically. Fill in only if detection fails.')

function Write-Output2([string]$Text) {
    $output.AppendText(($Text -replace "`r?`n", "`r`n") + "`r`n")
}

# ---------------------------------------------------------------------------------------------
# Load / save settings
# ---------------------------------------------------------------------------------------------
function Get-Defaults {
    [ordered]@{
        version = 3; ssid = 'PESU-EC-Campus'
        portal = [ordered]@{ mode = 'auto'; login_url = '' }
        windows = [ordered]@{
            keep_real_mac_address = $true; wifi_power_saving_off = $true; prevent_adapter_power_off = $true
            less_aggressive_roaming = $true; prefer_this_network = $true
        }
    }
}

function Load-Settings {
    $config = Read-Json $configPath
    if ($config -isnot [Collections.IDictionary]) { $config = Get-Defaults }
    $ssidBox.Text = if ($config.ssid) { [string]$config.ssid } else { 'PESU-EC-Campus' }
    $mode = if ($config.portal -and $config.portal.mode) { [string]$config.portal.mode } else { 'auto' }
    $index = 0
    for ($i = 0; $i -lt $modes.Count; $i++) { if ($modes[$i].Value -eq $mode) { $index = $i } }
    $modeBox.SelectedIndex = $index
    $portalUrlBox.Text = if ($config.portal) { [string]$config.portal.login_url } else { '' }
    foreach ($key in $fixes.Keys) {
        $value = $true
        if ($config.windows -and $config.windows.Contains($key)) { $value = $config.windows[$key] -ne $false }
        $fixes[$key].Checked = $value
    }
    $cred = Read-Json $credPath
    $userBox.Text = if ($cred) { [string]$cred.username } else { '' }
    $passBox.Text = ''
    $wifiPassBox.Text = ''
    $passHint.Text = if ($cred -and $cred.password) { 'Saved. Leave empty to keep it.' } else { 'Not saved yet.' }
    $wifiHint.Text = if ($cred -and $cred.wifi_password) { 'saved' } else { '' }
}

function Save-Settings {
    $ssid = $ssidBox.Text.Trim()
    if (-not $ssid -or $ssid.Length -gt 32) {
        [Windows.Forms.MessageBox]::Show('Enter the campus network name (1-32 characters).', 'Wifix') | Out-Null
        return $false
    }
    $url = $portalUrlBox.Text.Trim()
    if ($url -and $url -notmatch '^https?://') {
        [Windows.Forms.MessageBox]::Show('The portal address must start with http:// or https://, or be left empty.', 'Wifix') | Out-Null
        return $false
    }
    $config = Read-Json $configPath
    if ($config -isnot [Collections.IDictionary]) { $config = Get-Defaults }
    if ($config.portal -isnot [Collections.IDictionary]) { $config['portal'] = [ordered]@{} }
    if ($config.windows -isnot [Collections.IDictionary]) { $config['windows'] = [ordered]@{} }
    if ($config['ssid'] -ne $ssid) { $config['profile_name'] = '' }
    $config['version'] = 3
    $config['ssid'] = $ssid
    $config.portal['mode'] = $modes[[Math]::Max(0, $modeBox.SelectedIndex)].Value
    $config.portal['login_url'] = $url
    foreach ($key in $fixes.Keys) { $config.windows[$key] = [bool]$fixes[$key].Checked }
    Write-Atomic $configPath ($config | ConvertTo-Json -Depth 6)

    $cred = Read-Json $credPath
    if ($cred -isnot [Collections.IDictionary]) { $cred = [ordered]@{} }
    $cred['username'] = $userBox.Text.Trim()
    if ($passBox.Text) { $cred['password'] = Protect-Text $passBox.Text }
    if ($wifiPassBox.Text) { $cred['wifi_password'] = Protect-Text $wifiPassBox.Text }
    Write-Atomic $credPath ($cred | ConvertTo-Json)
    $passBox.Text = ''
    $wifiPassBox.Text = ''
    $passHint.Text = if ($cred['password']) { 'Saved. Leave empty to keep it.' } else { 'Not saved yet.' }
    $wifiHint.Text = if ($cred['wifi_password']) { 'saved' } else { '' }
    return $true
}

# ---------------------------------------------------------------------------------------------
# Running the engine without freezing the window
# ---------------------------------------------------------------------------------------------
$script:job = $null
$jobButtons = @($installButton, $uninstallButton, $doctorButton, $scanButton)

function Start-EngineJob([string]$Purpose, [string[]]$EngineArgs, [string]$Title, [scriptblock]$OnDone) {
    if ($script:job) { Write-Output2 'Please wait for the current task to finish.'; return }
    $engine = Get-EngineFor $Purpose
    if (-not $engine) { Write-Output2 'Wifix.ps1 was not found next to this app.'; return }
    $quoted = '"' + $engine + '"'
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $psExe
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File $quoted " + ($EngineArgs -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($psi)
    $script:job = @{
        Process = $process; Title = $Title; OnDone = $OnDone
        Out = $process.StandardOutput.ReadToEndAsync(); Err = $process.StandardError.ReadToEndAsync()
    }
    foreach ($b in $jobButtons) { $b.Enabled = $false }
    $form.Cursor = [Windows.Forms.Cursors]::AppStarting
    Write-Output2 "$Title..."
}

function Complete-EngineJob {
    $job = $script:job
    if (-not $job -or -not $job.Process.HasExited -or -not $job.Out.IsCompleted) { return }
    $script:job = $null
    $text = $job.Out.Result
    $errors = $job.Err.Result
    $code = $job.Process.ExitCode
    $job.Process.Dispose()
    foreach ($b in $jobButtons) { $b.Enabled = $true }
    $form.Cursor = [Windows.Forms.Cursors]::Default
    if ($job.OnDone) { & $job.OnDone $text $code }
    else { if ($text) { Write-Output2 $text.TrimEnd() } }
    if ($errors -and $errors.Trim()) { Write-Output2 $errors.Trim() }
}

# ---------------------------------------------------------------------------------------------
# Live status
# ---------------------------------------------------------------------------------------------
function Update-Status {
    $installed = [IO.File]::Exists($installedEngine)
    $status = Read-Json $statusPath
    $alive = $false
    if ($status -and $status.updated) {
        try { $alive = ([datetime]::UtcNow - [datetime]::Parse([string]$status.updated).ToUniversalTime()).TotalSeconds -lt 60 } catch { }
    }
    $installButton.Text = if ($installed) { 'Save && update agent' } else { 'Save && install' }
    $uninstallButton.Enabled = $installed -and -not $script:job
    foreach ($b in @($loginButton, $reconnectButton, $pauseButton)) { $b.Enabled = $alive }

    if (-not $alive) { $locationLink.Visible = $false }
    if (-not $installed) {
        $dot.ForeColor = [Drawing.Color]::Gray
        $statusLabel.Text = 'Not set up yet'
        $detailLabel.Text = 'Fill in steps 1-3 and click "Save & install". Windows asks for admin permission once.'
        $actionLabel.Text = ''
        return
    }
    if (-not $alive) {
        $dot.ForeColor = [Drawing.Color]::Firebrick
        $statusLabel.Text = 'Agent is not running'
        $detailLabel.Text = 'Click "Save & update agent" to repair it, or sign out and back in.'
        $actionLabel.Text = if ($status) { [string]$status.last_error } else { '' }
        return
    }
    $color = switch ([string]$status.connectivity) {
        'full' { [Drawing.Color]::SeaGreen }
        'portal' { [Drawing.Color]::DarkOrange }
        'limited' { [Drawing.Color]::DarkOrange }
        default { [Drawing.Color]::SteelBlue }
    }
    if ($status.device -in @('paused', 'other', 'unavailable')) { $color = [Drawing.Color]::Gray }
    if ($status.device -in @('disconnected', 'connecting', 'ip-config')) { $color = [Drawing.Color]::SteelBlue }
    $dot.ForeColor = $color
    $statusLabel.Text = [string]$status.summary
    $parts = @()
    if ($status.ssid) { $parts += [string]$status.ssid }
    if ($status.ip) { $parts += [string]$status.ip }
    if ($status.signal) { $parts += "signal $($status.signal)%" }
    $parts += "today: $($status.drops_today) drops, $($status.recoveries_today) fixes, $($status.logins_today) sign-ins"
    $detailLabel.Text = $parts -join '  |  '
    $actionLabel.Text = if ($status.last_error) { "Last problem: $($status.last_error)" } elseif ($status.last_action) { "Last action: $($status.last_action)" } else { '' }
    $pauseButton.Text = if ($status.paused) { 'Resume' } else { 'Pause' }
    $locationLink.Visible = [bool]$status.location_blocked
}

# ---------------------------------------------------------------------------------------------
# After a button press, show what the agent actually did (read from status.json)
# ---------------------------------------------------------------------------------------------
$script:watch = $null
function Get-StatusKey($s) { if (-not $s) { return '' }; "$($s.last_action)|$($s.summary)|$($s.login_state)|$($s.paused)" }
function Start-Watch([string]$What) {
    $script:watch = @{ What = $What; Until = (Get-Date).AddSeconds(30); Key = (Get-StatusKey (Read-Json $statusPath)); Printed = $false }
}
function Update-Watch {
    $w = $script:watch
    if (-not $w) { return }
    $s = Read-Json $statusPath
    $key = Get-StatusKey $s
    if ($s -and $key -ne $w.Key) {
        $w.Key = $key
        $w.Printed = $true
        $action = ([string]$s.last_action) -replace '^\d\d:\d\d:\d\d ', ''
        if ($action) { Write-Output2 "Agent: $action" }
        if ($s.summary -and $s.summary -ne $action) { Write-Output2 "Status: $($s.summary)" }
        if ($s.login_state -in @('rejected', 'failed', 'limit', 'unsupported') -and $s.last_error) { Write-Output2 "Problem: $($s.last_error)" }
    }
    if ((Get-Date) -gt $w.Until) {
        $script:watch = $null
        if (-not $w.Printed) { Write-Output2 "$($w.What): no change reported by the agent in 30 s. Click ""Open log"" for details." }
    }
}

# ---------------------------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------------------------
$showPass.Add_CheckedChanged({ $passBox.UseSystemPasswordChar = -not $showPass.Checked; $wifiPassBox.UseSystemPasswordChar = -not $showPass.Checked })

$forgetLink.Add_LinkClicked({
    $cred = Read-Json $credPath
    if ($cred -is [Collections.IDictionary]) {
        $cred.Remove('password'); $cred.Remove('wifi_password')
        Write-Atomic $credPath ($cred | ConvertTo-Json)
    }
    $passHint.Text = 'Not saved yet.'
    $wifiHint.Text = ''
    Write-Output2 'Saved passwords removed.'
})

$saveButton.Add_Click({
    try { if (Save-Settings) { Write-Output2 'Saved. The running agent picks up changes within a few seconds.' } }
    catch { Write-Output2 "Could not save: $($_.Exception.Message)" }
})

$scanButton.Add_Click({
    Start-EngineJob 'list' @('-ListNetworks') 'Scanning for Wi-Fi networks' {
        param($text, $code)
        $data = $null
        try { $data = ConvertTo-Plain (($text.Trim() -split "`r?`n" | Select-Object -Last 1) | ConvertFrom-Json) } catch { }
        if ($data -and $data.error -eq 'location') {
            Write-Output2 'Windows blocks the list of nearby networks for desktop apps while Location is off. Type the network name, or turn on Location (link at the top of this window).'
            $locationLink.Visible = $true
            return
        }
        if (-not $data -or -not $data.networks) { Write-Output2 'No networks found (is Wi-Fi on?).'; return }
        $current = $ssidBox.Text
        $ssidBox.Items.Clear()
        foreach ($n in @($data.networks)) { [void]$ssidBox.Items.Add([string]$n.ssid) }
        $ssidBox.Text = $current
        $lines = @(foreach ($n in @($data.networks)) {
            '{0,-32} {1,3}%  {2}{3}' -f $n.ssid, $n.signal, $(if ($n.secured) { 'password' } else { 'open    ' }), $(if ($n.saved) { '  saved' } else { '' })
        })
        Write-Output2 ("Networks seen by $($data.adapter):`r`n" + ($lines -join "`r`n"))
    }
})

$installButton.Add_Click({
    try { if (-not (Save-Settings)) { return } }
    catch { Write-Output2 "Could not save: $($_.Exception.Message)"; return }
    Start-EngineJob 'install' @('-Install') 'Installing (approve the Windows admin prompt)' {
        param($text, $code)
        if ($text) { Write-Output2 $text.TrimEnd() }
        if ($code -eq 0) { Write-Output2 'Done. The agent is running in the background; this window can be closed.' }
        elseif ($code -eq 1223) { Write-Output2 'Install cancelled: administrator permission is needed once.' }
        else { Write-Output2 "Install finished with code $code." }
    }
})

$uninstallButton.Add_Click({
    $answer = [Windows.Forms.MessageBox]::Show(
        "Remove the Wifix agent and undo all Windows changes it made?`n`nYes = remove, keep my settings`nNo = remove and also delete my saved settings and passwords",
        'Uninstall Wifix', [Windows.Forms.MessageBoxButtons]::YesNoCancel, [Windows.Forms.MessageBoxIcon]::Question)
    if ($answer -eq [Windows.Forms.DialogResult]::Cancel) { return }
    $engineArgs = @('-Uninstall')
    if ($answer -eq [Windows.Forms.DialogResult]::No) { $engineArgs += '-Purge' }
    Start-EngineJob 'uninstall' $engineArgs 'Uninstalling (approve the Windows admin prompt)' {
        param($text, $code)
        if ($text) { Write-Output2 $text.TrimEnd() }
        Load-Settings
    }
})

$loginButton.Add_Click({ Start-Watch 'Sign in'; Send-Request 'login'; Write-Output2 'Asked the agent to sign in now...' })
$reconnectButton.Add_Click({ Start-Watch 'Reconnect'; Send-Request 'reconnect'; Write-Output2 'Asked the agent to reconnect now...' })
$pauseButton.Add_Click({
    Start-Watch $pauseButton.Text
    if ($pauseButton.Text -eq 'Resume') { Send-Request 'resume'; Write-Output2 'Resuming automatic management...' }
    else { Send-Request 'pause'; Write-Output2 'Pausing: the agent will not touch the connection until you resume...' }
})
$doctorButton.Add_Click({
    $output.Clear()
    Start-EngineJob 'doctor' @('-Doctor') 'Running diagnostics (takes about 15 seconds)' $null
})
$logButton.Add_Click({
    if ([IO.File]::Exists($logPath)) { Start-Process -FilePath (Join-Path $env:WINDIR 'notepad.exe') -ArgumentList ('"' + $logPath + '"') }
    else { Write-Output2 'No log yet. It appears once the agent has run.' }
})

$timer = [Windows.Forms.Timer]::new()
$timer.Interval = 1000
$tick = 0
$timer.Add_Tick({
    try {
        Complete-EngineJob
        Update-Watch
        $script:tick++
        if ($script:tick % 2 -eq 0) { Update-Status }
    }
    catch { }
})

$form.Add_Shown({
    Load-Settings
    Update-Status
    $timer.Start()
    if (-not [IO.File]::Exists($installedEngine)) {
        Write-Output2 'Welcome! 1) Check the network name (Scan lists what is around you). 2) Enter your portal username and password. 3) Click "Save & install".'
        $scanButton.PerformClick()
    }
})
$form.Add_FormClosing({ $timer.Stop() })

[void]$form.ShowDialog()
$timer.Dispose()
$form.Dispose()
$appMutex.ReleaseMutex()
$appMutex.Dispose()
