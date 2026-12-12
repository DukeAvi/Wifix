#requires -Version 5.1
# Wifix - Copyright (C) 2026 Avrit
# Licensed under the GNU General Public License v3.0. See LICENSE for details.
<#
.SYNOPSIS
    Wifix - a NetworkManager-style Wi-Fi and captive-portal agent for Windows.

.DESCRIPTION
    Windows cannot run NetworkManager, so this agent reproduces the parts of it that keep
    Linux desktops reliably online on campus Wi-Fi:

      * a device state machine (unavailable -> disconnected -> connecting -> ip-config -> activated)
      * NM connectivity checking (full / portal / limited) against Ubuntu's NetworkManager endpoint
      * autoconnect with retries and backoff, immediately after a drop or resume
      * a "dispatcher" step that signs in to the captive portal and keeps the session alive
      * NM-like link settings applied to Windows: real MAC address, no Wi-Fi power saving,
        no adapter power-off, low roaming aggressiveness, no auto-switching to other networks

    Usage (normally driven by WifixApp.ps1):
      Wifix.ps1                     diagnostics (same as -Doctor)
      Wifix.ps1 -Install            install or update, asks for admin once
      Wifix.ps1 -Uninstall [-Purge] remove the agent and undo every Windows change it made
      Wifix.ps1 -LoginNow           ask the running agent to sign in to the portal now
      Wifix.ps1 -Reconnect          ask the running agent to reconnect now
      Wifix.ps1 -Pause / -Resume    stop / restart automatic management
      Wifix.ps1 -ListNetworks       visible Wi-Fi networks as JSON
      Wifix.ps1 -Agent              the background loop (started by Task Scheduler)
#>
[CmdletBinding(DefaultParameterSetName = 'Doctor')]
param(
    [Parameter(ParameterSetName = 'Doctor')][switch]$Doctor,
    [Parameter(Mandatory, ParameterSetName = 'Agent')][switch]$Agent,
    [Parameter(Mandatory, ParameterSetName = 'Install')][switch]$Install,
    [Parameter(Mandatory, ParameterSetName = 'Uninstall')][switch]$Uninstall,
    [Parameter(ParameterSetName = 'Uninstall')][switch]$Purge,
    [Parameter(Mandatory, ParameterSetName = 'LoginNow')][switch]$LoginNow,
    [Parameter(Mandatory, ParameterSetName = 'Reconnect')][switch]$Reconnect,
    [Parameter(Mandatory, ParameterSetName = 'Pause')][switch]$Pause,
    [Parameter(Mandatory, ParameterSetName = 'Resume')][switch]$Resume,
    [Parameter(Mandatory, ParameterSetName = 'ListNetworks')][switch]$ListNetworks,
    [Parameter(ParameterSetName = 'Install', DontShow)]
    [Parameter(ParameterSetName = 'Uninstall', DontShow)][string]$ExpectedUserSid,
    [Parameter(ParameterSetName = 'Install', DontShow)]
    [Parameter(ParameterSetName = 'Uninstall', DontShow)][string]$RunId
)

$ErrorActionPreference = 'Stop'
$Version = '3.3.0'

# ---------------------------------------------------------------------------------------------
# Paths and identity
# ---------------------------------------------------------------------------------------------
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$userSid = $identity.User.Value
$isAdmin = ([Security.Principal.WindowsPrincipal]::new($identity)).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

$dataDir = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) 'Wifix'
$configPath = Join-Path $dataDir 'config.json'
$credPath = Join-Path $dataDir 'credentials.json'
$statusPath = Join-Path $dataDir 'status.json'
$requestPath = Join-Path $dataDir 'request.json'
$logPath = Join-Path $dataDir 'agent.log'
$cookiePath = Join-Path $dataDir 'portal-cookies.txt'

$programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
$programDir = Join-Path $programFiles 'Wifix'
$installedEngine = Join-Path $programDir 'Wifix.ps1'
$installedApp = Join-Path $programDir 'WifixApp.ps1'
$backupDir = Join-Path $env:ProgramData 'Wifix'
$backupPath = Join-Path $backupDir "windows-changes-$userSid.json"

$taskPath = '\Wifix\'
$taskName = "Agent-$userSid"

# Earlier releases of this tool were installed as "CampusWifi"; the older watchdog script lived inside that folder.
$previousDataDir = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::LocalApplicationData)) 'CampusWifi'
$previousProgramDir = Join-Path $programFiles 'CampusWifi'
$previousBackupDir = Join-Path $env:ProgramData 'CampusWifi'
$previousBackupPath = Join-Path $previousBackupDir "windows-changes-$userSid.json"
$previousTaskPath = '\CampusWifi\'
$previousShortcut = 'Campus Wi-Fi.lnk'
$legacyTaskName = 'CampusWifiWatchdog'                    # the older watchdog script
$legacyDir = Join-Path $previousProgramDir $userSid       # where its installer put it

$systemDir = [Environment]::SystemDirectory
$psExe = Join-Path $systemDir 'WindowsPowerShell\v1.0\powershell.exe'
$curlExe = Join-Path $systemDir 'curl.exe'
$wlanLog = 'Microsoft-Windows-WLAN-AutoConfig/Operational'
$utcMin = [datetime]::MinValue
$messages = [Collections.Generic.List[string]]::new()

# Power plan: Wireless Adapter Settings > Power Saving Mode (0 = Maximum Performance)
$wifiPowerSubgroup = '19cbb8fa-5279-450e-9fac-8a3d5fedd0c1'
$wifiPowerSetting = '12bbebe6-58d6-4636-95bb-3217ef867c1a'
$nsProfileV1 = 'http://www.microsoft.com/networking/WLAN/profile/v1'
$nsProfileV3 = 'http://www.microsoft.com/networking/WLAN/profile/v3'

# ---------------------------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------------------------
function Write-Out([string]$Message) {
    $messages.Add($Message)
    Write-Host $Message
}

function Write-AgentLog([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    $logMutex = [Threading.Mutex]::new($false, "Global\WifixLog-$userSid")
    $held = $false
    try {
        try { $held = $logMutex.WaitOne(3000) }
        catch [Threading.AbandonedMutexException] { $held = $true }
        if (-not $held) { return }
        [void][IO.Directory]::CreateDirectory($dataDir)
        if ([IO.File]::Exists($logPath) -and ([IO.FileInfo]::new($logPath)).Length -ge 1MB) {
            $old = "$logPath.old"
            [IO.File]::Delete($old)
            [IO.File]::Move($logPath, $old)
        }
        [IO.File]::AppendAllText($logPath, $line + [Environment]::NewLine)
    }
    catch { }
    finally {
        if ($held) { $logMutex.ReleaseMutex() }
        $logMutex.Dispose()
    }
}

function ConvertTo-NativeArgument([string]$Value) {
    # Windows argv rules: double backslashes before a quote or the closing quote.
    '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Invoke-SystemProgram {
    param([string]$Path, [string[]]$Arguments, [int]$TimeoutSeconds = 30, [string]$StdIn, [switch]$Utf8)
    $info = [Diagnostics.ProcessStartInfo]::new()
    $info.FileName = $Path
    $info.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.RedirectStandardInput = $true
    if ($Utf8) { $info.StandardOutputEncoding = [Text.Encoding]::UTF8 }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        if ($PSBoundParameters.ContainsKey('StdIn')) { $process.StandardInput.Write($StdIn) }
        $process.StandardInput.Close()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { }
            return [pscustomobject]@{ Code = -1; Output = ''; Error = 'timed out' }
        }
        $process.WaitForExit()
        [pscustomobject]@{
            Code = $process.ExitCode
            Output = $out.GetAwaiter().GetResult()
            Error = $err.GetAwaiter().GetResult()
        }
    }
    finally { $process.Dispose() }
}

function ConvertTo-Plain($Value) {
    if ($null -eq $Value) { return $null }
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        $table = [ordered]@{}
        foreach ($property in $Value.PSObject.Properties) { $table[$property.Name] = ConvertTo-Plain $property.Value }
        return $table
    }
    if ($Value -is [array]) { return , @($Value | ForEach-Object { ConvertTo-Plain $_ }) }
    return $Value
}

function Read-JsonFile([string]$Path) {
    if (-not [IO.File]::Exists($Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    ConvertTo-Plain ($text | ConvertFrom-Json)
}

function Write-TextAtomic([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Path))
    $temp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($temp, $Text, [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temp, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temp, $Path) }
    }
    finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Get-FileStamp([string]$Path) {
    if ([IO.File]::Exists($Path)) { return [IO.File]::GetLastWriteTimeUtc($Path).Ticks }
    return 0
}

function Get-HttpUri([string]$Value, [uri]$BaseUri) {
    if ([string]::IsNullOrWhiteSpace($Value)) { return $null }
    $Value = [Net.WebUtility]::HtmlDecode($Value.Trim())
    $parsed = $null
    if ($BaseUri) { $valid = [uri]::TryCreate($BaseUri, $Value, [ref]$parsed) }
    else { $valid = [uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$parsed) }
    if ($valid -and $parsed.IsAbsoluteUri -and $parsed.Scheme -in @('http', 'https') -and $parsed.Host -and
        -not $parsed.UserInfo -and $Value -notmatch '[\x00-\x1f\x7f]') {
        return $parsed
    }
    return $null
}

function Test-ProfileName([string]$Name, [string]$Base) {
    # Windows names duplicate profiles "SSID 2", "SSID 3" ...
    if (-not $Base -or -not $Name) { return $false }
    if ($Name -ieq $Base) { return $true }
    $Name.Length -gt $Base.Length -and $Name.StartsWith($Base, [StringComparison]::OrdinalIgnoreCase) -and
        $Name.Substring($Base.Length) -match '^ \d+$'
}

# ---------------------------------------------------------------------------------------------
# Native Wi-Fi (wlanapi.dll) - the same layer NetworkManager talks to through wpa_supplicant
# ---------------------------------------------------------------------------------------------
function Initialize-Wlan {
    if ('Wifix.Wlan' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace Wifix
{
    public class WlanInterface { public Guid Guid; public string Description; public int State; }

    public class WlanConnection
    {
        public int State; public int Mode; public string Profile; public string Ssid; public string Bssid;
        public int PhyType; public int SignalQuality; public int RxRateKbps; public int TxRateKbps;
        public bool SecurityEnabled; public bool OneX; public int Auth; public int Cipher;
    }

    public class WlanNetwork
    {
        public string Ssid; public string Profile; public int SignalQuality; public bool Connectable;
        public bool Secured; public int Auth; public int Flags;
    }

    public class WlanProfileXml { public string Xml; public int Flags; }

    public static class Wlan
    {
        // Last error from a location-gated call. 5 (ERROR_ACCESS_DENIED) = Windows 11 24H2+ location privacy.
        public static uint LastError;

        [DllImport("wlanapi.dll")] static extern uint WlanOpenHandle(uint version, IntPtr reserved, out uint negotiated, out IntPtr handle);
        [DllImport("wlanapi.dll")] static extern uint WlanCloseHandle(IntPtr handle, IntPtr reserved);
        [DllImport("wlanapi.dll")] static extern void WlanFreeMemory(IntPtr memory);
        [DllImport("wlanapi.dll")] static extern uint WlanEnumInterfaces(IntPtr handle, IntPtr reserved, out IntPtr list);
        [DllImport("wlanapi.dll")] static extern uint WlanQueryInterface(IntPtr handle, ref Guid adapter, uint opcode, IntPtr reserved, out uint size, out IntPtr data, IntPtr valueType);
        [DllImport("wlanapi.dll")] static extern uint WlanGetAvailableNetworkList(IntPtr handle, ref Guid adapter, uint flags, IntPtr reserved, out IntPtr list);
        [DllImport("wlanapi.dll")] static extern uint WlanScan(IntPtr handle, ref Guid adapter, IntPtr ssid, IntPtr ie, IntPtr reserved);
        [DllImport("wlanapi.dll")] static extern uint WlanGetProfileList(IntPtr handle, ref Guid adapter, IntPtr reserved, out IntPtr list);
        [DllImport("wlanapi.dll", CharSet = CharSet.Unicode)] static extern uint WlanGetProfile(IntPtr handle, ref Guid adapter, string name, IntPtr reserved, out IntPtr xml, ref uint flags, out uint access);
        [DllImport("wlanapi.dll", CharSet = CharSet.Unicode)] static extern uint WlanSetProfile(IntPtr handle, ref Guid adapter, uint flags, string xml, string security, bool overwrite, IntPtr reserved, out uint reason);
        [DllImport("wlanapi.dll")] static extern uint WlanConnect(IntPtr handle, ref Guid adapter, ref ConnectionParameters parameters, IntPtr reserved);
        [DllImport("wlanapi.dll")] static extern uint WlanDisconnect(IntPtr handle, ref Guid adapter, IntPtr reserved);
        [DllImport("wlanapi.dll", CharSet = CharSet.Unicode)] static extern uint WlanReasonCodeToString(uint code, uint size, StringBuilder buffer, IntPtr reserved);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct ConnectionParameters
        {
            public uint Mode;
            [MarshalAs(UnmanagedType.LPWStr)] public string Profile;
            public IntPtr Ssid;
            public IntPtr DesiredBssidList;
            public uint BssType;
            public uint Flags;
        }

        static IntPtr Open()
        {
            uint version; IntPtr handle;
            uint status = WlanOpenHandle(2, IntPtr.Zero, out version, out handle);
            if (status != 0) throw new Win32Exception((int)status);
            return handle;
        }

        static string ReadSsid(IntPtr p)
        {
            int length = Marshal.ReadInt32(p);
            if (length < 0 || length > 32) length = 0;
            byte[] bytes = new byte[length];
            Marshal.Copy(IntPtr.Add(p, 4), bytes, 0, length);
            return Encoding.UTF8.GetString(bytes);
        }

        public static WlanInterface[] Interfaces()
        {
            IntPtr handle = Open(); IntPtr list = IntPtr.Zero;
            try
            {
                uint status = WlanEnumInterfaces(handle, IntPtr.Zero, out list);
                if (status != 0) throw new Win32Exception((int)status);
                int count = Marshal.ReadInt32(list);
                WlanInterface[] result = new WlanInterface[count];
                for (int i = 0; i < count; i++)
                {
                    IntPtr entry = IntPtr.Add(list, 8 + i * 532);      // WLAN_INTERFACE_INFO
                    byte[] guid = new byte[16];
                    Marshal.Copy(entry, guid, 0, 16);
                    result[i] = new WlanInterface();
                    result[i].Guid = new Guid(guid);
                    result[i].Description = Marshal.PtrToStringUni(IntPtr.Add(entry, 16));
                    result[i].State = Marshal.ReadInt32(entry, 528);
                }
                return result;
            }
            finally
            {
                if (list != IntPtr.Zero) WlanFreeMemory(list);
                WlanCloseHandle(handle, IntPtr.Zero);
            }
        }

        static uint Query(Guid adapter, uint opcode, out IntPtr data, out IntPtr handle)
        {
            handle = Open(); uint size;
            return WlanQueryInterface(handle, ref adapter, opcode, IntPtr.Zero, out size, out data, IntPtr.Zero);
        }

        // 1 connected, 2 ad hoc, 3 disconnecting, 4 disconnected, 5 associating, 6 discovering, 7 authenticating
        public static int InterfaceState(Guid adapter)
        {
            IntPtr data, handle;
            uint status = Query(adapter, 6, out data, out handle);
            try { return status == 0 ? Marshal.ReadInt32(data) : 0; }
            finally { if (status == 0) WlanFreeMemory(data); WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static bool RadioOn(Guid adapter)
        {
            IntPtr data, handle;
            uint status = Query(adapter, 4, out data, out handle);
            try
            {
                if (status != 0) return true;                       // unknown: assume on
                int phys = Marshal.ReadInt32(data);
                if (phys <= 0) return true;
                for (int i = 0; i < phys && i < 64; i++)
                {
                    int software = Marshal.ReadInt32(data, 4 + i * 12 + 4);
                    int hardware = Marshal.ReadInt32(data, 4 + i * 12 + 8);
                    if (software == 1 && hardware == 1) return true;
                }
                return false;
            }
            finally { if (status == 0) WlanFreeMemory(data); WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static WlanConnection Connection(Guid adapter)
        {
            IntPtr data, handle;
            uint status = Query(adapter, 7, out data, out handle);  // wlan_intf_opcode_current_connection
            try
            {
                LastError = status;
                if (status != 0) return null;
                WlanConnection c = new WlanConnection();
                c.State = Marshal.ReadInt32(data, 0);
                c.Mode = Marshal.ReadInt32(data, 4);
                c.Profile = Marshal.PtrToStringUni(IntPtr.Add(data, 8));
                c.Ssid = ReadSsid(IntPtr.Add(data, 520));
                byte[] mac = new byte[6];
                Marshal.Copy(IntPtr.Add(data, 560), mac, 0, 6);
                c.Bssid = BitConverter.ToString(mac).Replace('-', ':').ToLowerInvariant();
                c.PhyType = Marshal.ReadInt32(data, 568);
                c.SignalQuality = Marshal.ReadInt32(data, 576);
                c.RxRateKbps = Marshal.ReadInt32(data, 580);
                c.TxRateKbps = Marshal.ReadInt32(data, 584);
                c.SecurityEnabled = Marshal.ReadInt32(data, 588) != 0;
                c.OneX = Marshal.ReadInt32(data, 592) != 0;
                c.Auth = Marshal.ReadInt32(data, 596);
                c.Cipher = Marshal.ReadInt32(data, 600);
                return c;
            }
            finally { if (status == 0) WlanFreeMemory(data); WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static WlanNetwork[] Networks(Guid adapter)
        {
            IntPtr handle = Open(); IntPtr list = IntPtr.Zero;
            try
            {
                uint status = WlanGetAvailableNetworkList(handle, ref adapter, 0, IntPtr.Zero, out list);
                LastError = status;
                if (status != 0) throw new Win32Exception((int)status);
                int count = Marshal.ReadInt32(list);
                WlanNetwork[] result = new WlanNetwork[count];
                for (int i = 0; i < count; i++)
                {
                    IntPtr entry = IntPtr.Add(list, 8 + i * 628);     // WLAN_AVAILABLE_NETWORK
                    WlanNetwork n = new WlanNetwork();
                    n.Profile = Marshal.PtrToStringUni(entry);
                    n.Ssid = ReadSsid(IntPtr.Add(entry, 512));
                    n.Connectable = Marshal.ReadInt32(entry, 556) != 0;
                    n.SignalQuality = Marshal.ReadInt32(entry, 604);
                    n.Secured = Marshal.ReadInt32(entry, 608) != 0;
                    n.Auth = Marshal.ReadInt32(entry, 612);
                    n.Flags = Marshal.ReadInt32(entry, 620);
                    result[i] = n;
                }
                return result;
            }
            finally
            {
                if (list != IntPtr.Zero) WlanFreeMemory(list);
                WlanCloseHandle(handle, IntPtr.Zero);
            }
        }

        public static uint Scan(Guid adapter)
        {
            IntPtr handle = Open();
            try { return WlanScan(handle, ref adapter, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero); }
            finally { WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static string[] Profiles(Guid adapter)
        {
            IntPtr handle = Open(); IntPtr list = IntPtr.Zero;
            try
            {
                uint status = WlanGetProfileList(handle, ref adapter, IntPtr.Zero, out list);
                if (status != 0) throw new Win32Exception((int)status);
                int count = Marshal.ReadInt32(list);
                string[] names = new string[count];
                for (int i = 0; i < count; i++) names[i] = Marshal.PtrToStringUni(IntPtr.Add(list, 8 + i * 516));
                return names;
            }
            finally
            {
                if (list != IntPtr.Zero) WlanFreeMemory(list);
                WlanCloseHandle(handle, IntPtr.Zero);
            }
        }

        public static WlanProfileXml GetProfile(Guid adapter, string name, bool plaintextKey)
        {
            IntPtr handle = Open(); IntPtr xml = IntPtr.Zero;
            try
            {
                uint flags = plaintextKey ? 4u : 0u; uint access;
                uint status = WlanGetProfile(handle, ref adapter, name, IntPtr.Zero, out xml, ref flags, out access);
                if (status != 0) throw new Win32Exception((int)status);
                WlanProfileXml result = new WlanProfileXml();
                result.Xml = Marshal.PtrToStringUni(xml);
                result.Flags = (int)flags;
                return result;
            }
            finally
            {
                if (xml != IntPtr.Zero) WlanFreeMemory(xml);
                WlanCloseHandle(handle, IntPtr.Zero);
            }
        }

        public static void SetProfile(Guid adapter, int flags, string xml)
        {
            IntPtr handle = Open();
            try
            {
                uint reason;
                uint status = WlanSetProfile(handle, ref adapter, (uint)flags, xml, null, true, IntPtr.Zero, out reason);
                if (status != 0) throw new Exception("WlanSetProfile failed (" + status + "): " + ReasonText(reason));
            }
            finally { WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static uint Connect(Guid adapter, string profile)
        {
            IntPtr handle = Open();
            try
            {
                ConnectionParameters p = new ConnectionParameters();
                p.Mode = 0; p.Profile = profile; p.BssType = 1;   // saved profile, infrastructure
                return WlanConnect(handle, ref adapter, ref p, IntPtr.Zero);
            }
            finally { WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static uint Disconnect(Guid adapter)
        {
            IntPtr handle = Open();
            try { return WlanDisconnect(handle, ref adapter, IntPtr.Zero); }
            finally { WlanCloseHandle(handle, IntPtr.Zero); }
        }

        public static string ReasonText(uint code)
        {
            StringBuilder sb = new StringBuilder(512);
            if (WlanReasonCodeToString(code, 512, sb, IntPtr.Zero) == 0) return sb.ToString();
            return "reason " + code;
        }
    }
}
'@
}

# ---------------------------------------------------------------------------------------------
# Configuration (the "connection profile", like an NM keyfile) and credentials
# ---------------------------------------------------------------------------------------------
function New-DefaultConfig {
    [ordered]@{
        version = 3
        ssid = 'PESU-EC-Campus'
        profile_name = ''
        adapter = ''
        probe_interval_seconds = 5
        # Ubuntu's NetworkManager connectivity check (network-manager-config-connectivity-ubuntu).
        probe_uri = 'http://connectivity-check.ubuntu.com/'
        probe_expected_header = 'X-NetworkManager-Status: online'
        probe_expected_body = ''
        portal = [ordered]@{
            mode = 'auto'                   # auto | sophos | form | browser | off
            login_url = ''
            username_field = ''
            password_field = ''
            extra_fields = [ordered]@{}
            keepalive_seconds = 90
            trust_portal_certificate = 'private-ip'   # private-ip | always | never
            open_browser_when_needed = $true
        }
        windows = [ordered]@{
            keep_real_mac_address = $true
            wifi_power_saving_off = $true
            prevent_adapter_power_off = $true
            less_aggressive_roaming = $true
            prefer_this_network = $true
        }
    }
}

function Get-Config {
    $raw = New-DefaultConfig
    $file = $null
    try { $file = Read-JsonFile $configPath }
    catch { Write-AgentLog "config.json is not valid JSON, using defaults: $($_.Exception.Message)" }
    if ($file -is [Collections.IDictionary]) {
        foreach ($key in @($file.Keys)) {
            if ($key -in @('portal', 'windows') -and $file[$key] -is [Collections.IDictionary]) {
                foreach ($inner in @($file[$key].Keys)) { $raw[$key][$inner] = $file[$key][$inner] }
            }
            elseif ($raw.Contains($key)) { $raw[$key] = $file[$key] }
        }
    }

    $ssid = [string]$raw.ssid
    if ([string]::IsNullOrWhiteSpace($ssid) -or $ssid.Length -gt 32 -or $ssid -match '[\x00-\x1f\x7f]') { $ssid = 'PESU-EC-Campus' }
    $profileName = [string]$raw.profile_name
    if ([string]::IsNullOrWhiteSpace($profileName) -or $profileName -match '[\x00-\x1f\x7f]') { $profileName = $ssid }

    $interval = 5
    if (-not [int]::TryParse([string]$raw.probe_interval_seconds, [ref]$interval)) { $interval = 5 }
    $fileVersion = 0
    [void][int]::TryParse([string]$raw.version, [ref]$fileVersion)
    if ($fileVersion -lt 3 -and $interval -eq 15) { $interval = 5 }      # 15 s was the old default
    $interval = [Math]::Min(120, [Math]::Max(5, $interval))

    $probeUri = Get-HttpUri ([string]$raw.probe_uri)
    if (-not $probeUri) { $probeUri = [uri]'http://connectivity-check.ubuntu.com/' }
    $header = [string]$raw.probe_expected_header
    if ($header -and $header -notmatch '^[A-Za-z0-9-]+:[ \t]*[^\r\n]+$') { $header = '' }
    $body = [string]$raw.probe_expected_body
    if ($probeUri.Host -ieq 'detectportal.firefox.com' -and -not $body -and -not $header) { $body = 'success' }

    $portal = $raw.portal
    $mode = ([string]$portal.mode).ToLowerInvariant()
    if ($mode -notin @('auto', 'sophos', 'form', 'browser', 'off')) { $mode = 'auto' }
    $keepalive = 90
    if (-not [int]::TryParse([string]$portal.keepalive_seconds, [ref]$keepalive)) { $keepalive = 90 }
    $keepalive = [Math]::Min(900, [Math]::Max(20, $keepalive))
    $trust = ([string]$portal.trust_portal_certificate).ToLowerInvariant()
    if ($trust -notin @('private-ip', 'always', 'never')) { $trust = 'private-ip' }
    $extra = [ordered]@{}
    if ($portal.extra_fields -is [Collections.IDictionary]) {
        foreach ($k in $portal.extra_fields.Keys) { $extra[[string]$k] = [string]$portal.extra_fields[$k] }
    }
    $windows = $raw.windows

    [pscustomobject]@{
        Ssid = $ssid
        ProfileName = $profileName
        Adapter = [string]$raw.adapter
        ProbeInterval = $interval
        ProbeUri = $probeUri
        ProbeHeader = $header
        ProbeBody = $body
        Portal = [pscustomobject]@{
            Mode = $mode
            LoginUrl = Get-HttpUri ([string]$portal.login_url)
            UsernameField = [string]$portal.username_field
            PasswordField = [string]$portal.password_field
            Extra = $extra
            Keepalive = $keepalive
            Trust = $trust
            OpenBrowser = $portal.open_browser_when_needed -ne $false
        }
        Windows = [pscustomobject]@{
            KeepRealMac = $windows.keep_real_mac_address -ne $false
            PowerSavingOff = $windows.wifi_power_saving_off -ne $false
            NoAdapterPowerOff = $windows.prevent_adapter_power_off -ne $false
            LowRoaming = $windows.less_aggressive_roaming -ne $false
            PreferNetwork = $windows.prefer_this_network -ne $false
        }
    }
}

function ConvertFrom-ProtectedString([string]$Value) {
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    $secure = ConvertTo-SecureString -String $Value       # DPAPI, current user
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Get-SavedCredential {
    $file = $null
    try { $file = Read-JsonFile $credPath } catch { return $null }
    if (-not $file) { return $null }
    $result = [pscustomobject]@{ Username = [string]$file.username; Password = ''; WifiPassword = '' }
    try { $result.Password = ConvertFrom-ProtectedString ([string]$file.password) }
    catch { Write-AgentLog 'Saved portal password could not be decrypted. Save it again in the app.' }
    try { $result.WifiPassword = ConvertFrom-ProtectedString ([string]$file.wifi_password) } catch { }
    return $result
}

function Import-LegacyConfig {
    # Carry settings over from the older watchdog's pop-profile.json, if this is the first run.
    if ([IO.File]::Exists($configPath)) { return }
    $candidates = @((Join-Path $legacyDir 'pop-profile.json'), (Join-Path $PSScriptRoot 'pop-profile.json'),
        (Join-Path $dataDir 'pop-profile.json'))
    $config = New-DefaultConfig
    foreach ($path in $candidates) {
        if (-not [IO.File]::Exists($path)) { continue }
        try {
            $old = Read-JsonFile $path
            if ($old.ssid) { $config.ssid = [string]$old.ssid }
            if ($old.profile_name) { $config.profile_name = [string]$old.profile_name }
            Write-Out "Imported SSID '$($config.ssid)' from $path"
            break
        }
        catch { }
    }
    Write-TextAtomic $configPath ($config | ConvertTo-Json -Depth 6)
}

# ---------------------------------------------------------------------------------------------
# Device state (what nmcli device show would print)
# ---------------------------------------------------------------------------------------------
function Get-WifiAdapters {
    Initialize-Wlan
    $netAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
    @(foreach ($iface in [Wifix.Wlan]::Interfaces()) {
        $net = $netAdapters | Where-Object { $_.InterfaceGuid -and ([guid]$_.InterfaceGuid) -eq $iface.Guid } | Select-Object -First 1
        [pscustomobject]@{
            Guid = $iface.Guid; Description = $iface.Description; State = $iface.State
            Name = if ($net) { $net.Name } else { '' }
            IfIndex = if ($net) { $net.ifIndex } else { 0 }
            Net = $net
        }
    })
}

function Test-IsCampus($Connection, $Config) {
    if (-not $Connection) { return $false }
    if ($Connection.Ssid -and $Connection.Ssid -ceq $Config.Ssid) { return $true }
    (Test-ProfileName $Connection.Profile $Config.ProfileName) -or (Test-ProfileName $Connection.Profile $Config.Ssid)
}

function Get-UsableAddresses([int]$IfIndex) {
    if (-not $IfIndex) { return , @() }
    $list = @(Get-NetIPAddress -InterfaceIndex $IfIndex -ErrorAction SilentlyContinue | Where-Object {
        $_.AddressState -eq 'Preferred' -and -not $_.SkipAsSource -and $_.IPAddress -notmatch '^(169\.254\.|0\.0\.0\.0$)'
    } | ForEach-Object {
        $ip = $null
        if ([Net.IPAddress]::TryParse(($_.IPAddress -replace '%.*$', ''), [ref]$ip)) { $ip }
    } | Where-Object { -not $_.IsIPv6LinkLocal -and -not [Net.IPAddress]::IsLoopback($_) })
    return , $list
}

function Get-ConnectionFallback($Adapter) {
    # Windows 11 24H2+ hides the SSID from desktop apps without location permission.
    # The WLAN event log (newest 8001 = connected) and the network profile name still tell us.
    $ssid = ''; $profileName = ''
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = $wlanLog; Id = @(8001, 8003) } -MaxEvents 20 -ErrorAction Stop)
        foreach ($record in $events) {
            [xml]$xml = $record.ToXml()
            $data = @{}
            foreach ($field in $xml.Event.EventData.Data) { $data[[string]$field.Name] = [string]$field.'#text' }
            $g = [guid]::Empty
            if ([guid]::TryParse($data['InterfaceGuid'], [ref]$g) -and $g -ne $Adapter.Guid) { continue }
            if ($record.Id -eq 8001) { $ssid = $data['SSID']; $profileName = $data['ProfileName'] }
            else { return $null }      # newest event is a disconnect: the connect event is still on its way
            break
        }
    }
    catch { }
    if (-not $ssid -and -not $profileName -and $Adapter.IfIndex) {
        try {
            $nla = Get-NetConnectionProfile -InterfaceIndex $Adapter.IfIndex -ErrorAction Stop | Select-Object -First 1
            if ($nla) { $profileName = [string]$nla.Name }
        }
        catch { }
    }
    if (-not $ssid -and -not $profileName) { return $null }
    $c = New-Object Wifix.WlanConnection
    $c.State = 1; $c.Ssid = [string]$ssid; $c.Profile = [string]$profileName; $c.Bssid = ''
    return $c
}

function Get-Snapshot($Config) {
    $snap = [pscustomobject]@{
        Guid = [guid]::Empty; Name = ''; IfIndex = 0; Description = ''; IfState = 0; RadioOn = $true
        Connection = $null; Campus = $false; Addresses = @(); Adapter = $null; LocationBlocked = $false
    }
    $adapters = @(Get-WifiAdapters)      # @() so one adapter is still an array (PS 5.1 has no .Count on single objects)
    if (-not $adapters.Count) { return $snap }
    $chosen = $null
    if ($Config.Adapter) {
        $chosen = $adapters | Where-Object { $_.Name -ieq $Config.Adapter -or $_.Description -ieq $Config.Adapter } | Select-Object -First 1
    }
    if (-not $chosen) {
        foreach ($a in $adapters) {
            if (Test-IsCampus ([Wifix.Wlan]::Connection($a.Guid)) $Config) { $chosen = $a; break }
        }
    }
    if (-not $chosen) { $chosen = $adapters | Where-Object Name | Select-Object -First 1 }
    if (-not $chosen) { $chosen = $adapters[0] }

    $snap.Adapter = $chosen
    $snap.Guid = $chosen.Guid
    $snap.Name = $chosen.Name
    $snap.IfIndex = $chosen.IfIndex
    $snap.Description = $chosen.Description
    $snap.IfState = [Wifix.Wlan]::InterfaceState($chosen.Guid)
    $snap.RadioOn = [Wifix.Wlan]::RadioOn($chosen.Guid)
    if ($snap.IfState -eq 1) {
        $snap.Connection = [Wifix.Wlan]::Connection($chosen.Guid)
        if (-not $snap.Connection -and [Wifix.Wlan]::LastError -eq 5) {
            $snap.LocationBlocked = $true
            $snap.Connection = Get-ConnectionFallback $chosen
        }
        if (-not $snap.Connection) { $snap.IfState = 5; return $snap }
        $snap.Campus = Test-IsCampus $snap.Connection $Config
        if ($snap.Campus) { $snap.Addresses = Get-UsableAddresses $chosen.IfIndex }
    }
    return $snap
}

function Get-SavedProfileName([guid]$Guid, $Config) {
    $names = @([Wifix.Wlan]::Profiles($Guid))
    foreach ($candidate in @($Config.ProfileName, $Config.Ssid) | Select-Object -Unique) {
        $exact = $names | Where-Object { $_ -ieq $candidate } | Select-Object -First 1
        if ($exact) { return $exact }
        $similar = @($names | Where-Object { Test-ProfileName $_ $candidate })
        if ($similar.Count -eq 1) { return $similar[0] }
    }
    return $null
}

function New-ProfileXml([string]$Name, [string]$Ssid, [string]$Auth, [string]$Encryption, [string]$Key) {
    $esc = { param($v) [Security.SecurityElement]::Escape($v) }
    $hex = -join ([Text.Encoding]::UTF8.GetBytes($Ssid) | ForEach-Object { $_.ToString('X2') })
    $sharedKey = ''
    if ($Key) {
        $sharedKey = "<sharedKey><keyType>passPhrase</keyType><protected>false</protected><keyMaterial>$(& $esc $Key)</keyMaterial></sharedKey>"
    }
    @"
<?xml version="1.0"?>
<WLANProfile xmlns="$nsProfileV1">
  <name>$(& $esc $Name)</name>
  <SSIDConfig><SSID><hex>$hex</hex><name>$(& $esc $Ssid)</name></SSID></SSIDConfig>
  <connectionType>ESS</connectionType>
  <connectionMode>auto</connectionMode>
  <autoSwitch>false</autoSwitch>
  <MSM><security>
    <authEncryption><authentication>$Auth</authentication><encryption>$Encryption</encryption><useOneX>false</useOneX></authEncryption>
    $sharedKey
  </security></MSM>
  <MacRandomization xmlns="$nsProfileV3"><enableRandomization>false</enableRandomization></MacRandomization>
</WLANProfile>
"@
}

function Get-VisibleNetworks([guid]$Guid) {
    $byName = @{}
    foreach ($n in [Wifix.Wlan]::Networks($Guid)) {
        if (-not $n.Ssid) { continue }
        if (-not $byName.ContainsKey($n.Ssid) -or $byName[$n.Ssid].SignalQuality -lt $n.SignalQuality) { $byName[$n.Ssid] = $n }
    }
    $byName.Values | Sort-Object SignalQuality -Descending
}

function Initialize-CampusProfile($Snap, $Config, $Cred) {
    # Like `nmcli dev wifi connect`: create the saved profile when the network is open or we know its key.
    $existing = Get-SavedProfileName $Snap.Guid $Config
    if ($existing) { return $existing }
    $network = @(Get-VisibleNetworks $Snap.Guid) | Where-Object { $_.Ssid -ceq $Config.Ssid } | Select-Object -First 1
    if (-not $network) { return $null }
    $key = if ($Cred) { $Cred.WifiPassword } else { '' }
    switch ($network.Auth) {
        1 { $xml = New-ProfileXml $Config.Ssid $Config.Ssid 'open' 'none' '' }
        4 { if (-not $key) { return $null }; $xml = New-ProfileXml $Config.Ssid $Config.Ssid 'WPAPSK' 'AES' $key }
        7 { if (-not $key) { return $null }; $xml = New-ProfileXml $Config.Ssid $Config.Ssid 'WPA2PSK' 'AES' $key }
        9 { if (-not $key) { return $null }; $xml = New-ProfileXml $Config.Ssid $Config.Ssid 'WPA3SAE' 'AES' $key }
        10 { $xml = New-ProfileXml $Config.Ssid $Config.Ssid 'OWE' 'AES' '' }
        default { return $null }   # enterprise (802.1X) networks must be joined once in Windows Settings
    }
    [Wifix.Wlan]::SetProfile($Snap.Guid, 0, $xml)
    Write-AgentLog "Created Windows Wi-Fi profile '$($Config.Ssid)'."
    return $Config.Ssid
}

# ---------------------------------------------------------------------------------------------
# HTTP through the Wi-Fi interface (Windows' own curl.exe, bound to the Wi-Fi source address)
# ---------------------------------------------------------------------------------------------
function Get-SourceAddress($Addresses, [uri]$Uri) {
    $wantV6 = $Uri.HostNameType -eq [UriHostNameType]::IPv6
    $v4 = $Addresses | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1
    $v6 = $Addresses | Where-Object AddressFamily -eq 'InterNetworkV6' | Select-Object -First 1
    if ($wantV6) { return $v6 }
    if ($Uri.HostNameType -eq [UriHostNameType]::IPv4) { return $v4 }
    if ($v4) { return $v4 }
    return $v6
}

function Test-PrivateHost([uri]$Uri) {
    $ip = $null
    if (-not [Net.IPAddress]::TryParse($Uri.Host.Trim('[', ']'), [ref]$ip)) { return $false }
    $b = $ip.GetAddressBytes()
    if ($ip.AddressFamily -eq 'InterNetwork') {
        return $b[0] -eq 10 -or ($b[0] -eq 172 -and $b[1] -ge 16 -and $b[1] -le 31) -or
            ($b[0] -eq 192 -and $b[1] -eq 168) -or ($b[0] -eq 100 -and $b[1] -ge 64 -and $b[1] -le 127)
    }
    return ($b[0] -band 0xfe) -eq 0xfc -or $ip.IsIPv6LinkLocal
}

function Split-HttpResponse([string]$Text) {
    # Strip every "HTTP/x nnn ... headers ... blank line" block that curl --include prints.
    $status = 0
    $headers = @{}
    while ($true) {
        $m = [regex]::Match($Text, '(?s)\AHTTP/\S+ ([0-9]{3})[^\r\n]*\r?\n((?:[^\r\n]+\r?\n)*)\r?\n')
        if (-not $m.Success) { break }
        $status = [int]$m.Groups[1].Value
        $headers = @{}
        foreach ($line in ($m.Groups[2].Value -split '\r?\n')) {
            $parts = $line.Split([char[]]':', 2)
            if ($parts.Count -eq 2) { $headers[$parts[0].Trim()] = $parts[1].Trim() }
        }
        $Text = $Text.Substring($m.Length)
    }
    [pscustomobject]@{ Status = $status; Headers = $headers; Body = $Text }
}

function Invoke-Http {
    param(
        [uri]$Uri, $Addresses, $Config,
        [string]$Method = 'GET', [string]$Body, [string]$Referer,
        [switch]$Follow, [switch]$Cookies, [int]$MaxTime = 10, [int]$MaxBytes = 4194304, [int]$ConnectTimeout = 4
    )
    $result = [pscustomobject]@{ Exit = -1; Status = 0; Url = $Uri; Headers = @{}; Body = ''; Error = '' }
    $source = Get-SourceAddress $Addresses $Uri
    if (-not $source) { $result.Error = 'no usable Wi-Fi address'; return $result }
    $insecure = $false
    for ($try = 0; $try -lt 2; $try++) {
        $arguments = [Collections.Generic.List[string]]::new()
        $arguments.AddRange([string[]]@('-q', '--silent', '--include', '--http1.1', '--noproxy', '*', '--globoff',
            '--proto', '=http,https', '--proto-redir', '=http,https', '--connect-timeout', [string]$ConnectTimeout,
            '--max-time', [string]$MaxTime, '--max-filesize', [string]$MaxBytes,
            '--user-agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) Wifix/3',
            '--interface', $source.ToString(),
            '--write-out', '\n<<CWMETA>>%{http_code}|%{url_effective}'))
        if ($source.AddressFamily -eq 'InterNetwork') { $arguments.Add('--ipv4') } else { $arguments.Add('--ipv6') }
        if ($Follow) { $arguments.AddRange([string[]]@('--location', '--max-redirs', '8')) }
        if ($Cookies) { $arguments.AddRange([string[]]@('--cookie', $cookiePath, '--cookie-jar', $cookiePath)) }
        if ($Referer) { $arguments.AddRange([string[]]@('--referer', $Referer)) }
        if ($insecure) { $arguments.Add('--insecure') }
        $stdin = $null
        if ($Method -eq 'POST') {
            $arguments.AddRange([string[]]@('--header', 'Content-Type: application/x-www-form-urlencoded', '--data-binary', '@-'))
            $stdin = [string]$Body
        }
        $arguments.AddRange([string[]]@('--url', $Uri.AbsoluteUri))
        try {
            if ($null -ne $stdin) { $run = Invoke-SystemProgram $curlExe $arguments.ToArray() ($MaxTime + 5) -StdIn $stdin -Utf8 }
            else { $run = Invoke-SystemProgram $curlExe $arguments.ToArray() ($MaxTime + 5) -Utf8 }
        }
        catch { $result.Error = 'Windows curl.exe could not be started'; return $result }
        $result.Exit = $run.Code
        $text = $run.Output
        $marker = $text.LastIndexOf('<<CWMETA>>')
        if ($marker -ge 0) {
            $meta = $text.Substring($marker + 10).Trim().Split([char[]]'|', 2)
            $text = $text.Substring(0, $marker)
            if ($text.EndsWith("`n")) { $text = $text.Substring(0, $text.Length - 1) }
            $final = if ($meta.Count -gt 1) { Get-HttpUri $meta[1] } else { $null }
            if ($final) { $result.Url = $final }
        }
        $parsed = Split-HttpResponse $text
        $result.Status = $parsed.Status
        $result.Headers = $parsed.Headers
        $result.Body = $parsed.Body
        # TLS problems on the portal's self-signed certificate (Fortinet :1003, Sophos :8090 https, ...)
        $tlsCodes = @(35, 51, 53, 58, 59, 60, 77, 80, 83, 90, 91)
        if (-not $insecure -and $run.Code -in $tlsCodes -and $Uri.Scheme -eq 'https' -and
            ($Config.Portal.Trust -eq 'always' -or ($Config.Portal.Trust -eq 'private-ip' -and (Test-PrivateHost $Uri)))) {
            $insecure = $true
            continue
        }
        break
    }
    if ($result.Exit -ne 0 -and -not $result.Error) { $result.Error = "curl exit $($result.Exit)" }
    return $result
}

function Get-HtmlRedirect([string]$Html, [uri]$Base) {
    if (-not $Html) { return $null }
    $patterns = @(
        '(?is)<meta[^>]+http-equiv\s*=\s*["'']?refresh["'']?[^>]*content\s*=\s*["''][^"'']*?url\s*=\s*["'']?([^"''>\s]+)',
        '(?is)<meta[^>]+content\s*=\s*["''][^"'']*?url\s*=\s*["'']?([^"''>\s]+)[^>]*http-equiv\s*=\s*["'']?refresh',
        '(?is)(?:window|document|top|self|parent)\.location(?:\.href)?\s*=\s*["'']([^"'']+)["'']',
        '(?is)\blocation\.(?:replace|assign)\(\s*["'']([^"'']+)["'']',
        '(?is)\blocation\.href\s*=\s*["'']([^"'']+)["'']'
    )
    foreach ($pattern in $patterns) {
        $m = [regex]::Match($Html, $pattern)
        if ($m.Success) {
            $uri = Get-HttpUri $m.Groups[1].Value $Base
            if ($uri) { return $uri }
        }
    }
    return $null
}

# ---------------------------------------------------------------------------------------------
# Connectivity checking (NM: full / portal / limited / none)
# ---------------------------------------------------------------------------------------------
function Test-HttpProbe($Addresses, $Config, [uri]$Uri, [string]$Body, [string]$Header, [switch]$AllFamilies) {
    $outcome = [pscustomobject]@{ Status = 'FAIL'; Detail = 'no usable Wi-Fi address'; PortalUri = $null; Injected = $false }
    $families = @('InterNetwork', 'InterNetworkV6')
    foreach ($family in $families) {
        $subset = @($Addresses | Where-Object AddressFamily -eq $family)
        if (-not $subset.Count) { continue }
        $r = Invoke-Http -Uri $Uri -Addresses $subset -Config $Config -MaxTime 3 -MaxBytes 65536 -ConnectTimeout 2
        $outcome = [pscustomobject]@{ Status = 'FAIL'; Detail = $r.Error; PortalUri = $null; Injected = $false }
        if ($r.Exit -eq 63 -and $r.Status -eq 0) {
            # The real check replies are 0-8 bytes; a reply over the size limit is a portal page.
            # (curl aborts before printing headers in this case, so there is no status code.)
            $outcome = [pscustomobject]@{ Status = 'PORTAL'; Detail = 'oversized reply (portal page)'; PortalUri = $Uri; Injected = $true }
        }
        elseif ($r.Status -gt 0) {
            $code = $r.Status
            $outcome.Detail = "HTTP $code"
            if ($code -in @(301, 302, 303, 307, 308, 511) -or ($code -ge 300 -and $code -lt 400 -and $r.Headers['Location'])) {
                $outcome.Status = 'PORTAL'
                $outcome.PortalUri = $Uri
                if ($r.Headers['Location']) {
                    $redirect = Get-HttpUri $r.Headers['Location'] $Uri
                    if ($redirect) { $outcome.PortalUri = $redirect }
                }
            }
            elseif ($code -ge 200 -and $code -lt 300) {
                $headerOk = $false
                if ($Header) {
                    $pair = $Header.Split([char[]]':', 2)
                    $headerOk = $r.Headers[$pair[0].Trim()] -ceq $pair[1].Trim()
                }
                $bodyOk = $false
                if ($r.Exit -eq 0) {
                    if ($Body) { $bodyOk = $r.Body.TrimEnd([char[]](13, 10)).StartsWith($Body, [StringComparison]::Ordinal) }
                    else { $bodyOk = $code -eq 204 -and $r.Body.Length -eq 0 }
                }
                if ($headerOk -or $bodyOk) { $outcome.Status = 'PASS' }
                elseif ($r.Exit -in @(0, 63)) {
                    # Answer injected by the portal (HTTP 200 login page instead of the expected reply).
                    $outcome.Status = 'PORTAL'
                    $outcome.Injected = $true
                    $outcome.Detail += ' with a portal page'
                    $outcome.PortalUri = Get-HtmlRedirect $r.Body $Uri
                    if (-not $outcome.PortalUri) { $outcome.PortalUri = $Uri }
                }
                else { $outcome.Detail += " incomplete (curl exit $($r.Exit))" }
            }
        }
        if ($outcome.Status -ne 'FAIL' -or -not $AllFamilies) { return $outcome }
    }
    return $outcome
}

function Test-TcpProbe($Addresses) {
    foreach ($target in @('1.1.1.1', '8.8.8.8', '2606:4700:4700::1111')) {
        $remote = [Net.IPAddress]::Parse($target)
        $source = $Addresses | Where-Object AddressFamily -eq $remote.AddressFamily | Select-Object -First 1
        if (-not $source) { continue }
        $client = $null
        try {
            $client = [Net.Sockets.TcpClient]::new([Net.IPEndPoint]::new($source, 0))
            $connect = $client.ConnectAsync($remote, 443)
            if ($connect.Wait(1500) -and $client.Connected) {
                return [pscustomobject]@{ Status = 'PASS'; Detail = "$target port 443 reachable" }
            }
        }
        catch { }
        finally { if ($client) { $client.Dispose() } }
    }
    [pscustomobject]@{ Status = 'FAIL'; Detail = 'public IPs unreachable on port 443' }
}

function Get-DefaultGateway([int]$IfIndex) {
    try {
        $route = Get-NetRoute -InterfaceIndex $IfIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | Sort-Object RouteMetric | Select-Object -First 1
        if ($route -and $route.NextHop -and $route.NextHop -ne '0.0.0.0') { return [string]$route.NextHop }
    }
    catch { }
    return $null
}

function Test-HostReachable([string]$Address, [int]$Port, $Source, [int]$TimeoutMs = 800) {
    # Port 0 = ICMP ping; otherwise a TCP connect from the Wi-Fi address.
    if (-not $Port) {
        $ping = [Net.NetworkInformation.Ping]::new()
        try { return ($ping.Send($Address, $TimeoutMs).Status -eq 'Success') } catch { return $false } finally { $ping.Dispose() }
    }
    $client = $null
    try {
        $client = if ($Source) { [Net.Sockets.TcpClient]::new([Net.IPEndPoint]::new($Source, 0)) } else { [Net.Sockets.TcpClient]::new() }
        $connect = $client.ConnectAsync($Address, $Port)
        return ($connect.Wait($TimeoutMs) -and $client.Connected)
    }
    catch { return $false }
    finally { if ($client) { $client.Dispose() } }
}

function Test-LinkAlive($Snap, $Config) {
    # Can we still reach anything on the campus network itself? If not, the Wi-Fi link has stalled
    # (associated but passing no traffic) and only reconnecting helps.
    $checked = $false
    if ($script:Ctx -and $script:Ctx.GatewayPingWorks) {
        $gateway = Get-DefaultGateway $Snap.IfIndex
        if ($gateway) {
            $checked = $true
            if (Test-HostReachable $gateway 0) { return [pscustomobject]@{ Alive = $true; Checked = $true } }
        }
    }
    $portal = $Config.Portal.LoginUrl
    if ($portal -and (Test-PrivateHost $portal)) {
        $checked = $true
        if (Test-HostReachable $portal.Host $portal.Port (Get-SourceAddress $Snap.Addresses $portal)) { return [pscustomobject]@{ Alive = $true; Checked = $true } }
    }
    [pscustomobject]@{ Alive = -not $checked; Checked = $checked }
}

function Get-Connectivity($Snap, $Config, [switch]$Thorough) {
    $v = [pscustomobject]@{ State = 'NONE'; PortalUri = $null; Primary = $null; Fallback = $null; Tcp = $null; Detail = ''; LinkDead = $false }
    if (-not $Snap.Addresses.Count) { $v.Detail = 'no IP address'; return $v }
    $v.Primary = Test-HttpProbe $Snap.Addresses $Config $Config.ProbeUri $Config.ProbeBody $Config.ProbeHeader -AllFamilies:$Thorough
    if (-not $Thorough -and $v.Primary.Status -eq 'FAIL') {
        $link = Test-LinkAlive $Snap $Config
        if ($link.Checked -and -not $link.Alive) {
            $v.State = 'LIMITED'; $v.LinkDead = $true
            $v.Detail = "Wi-Fi link stalled: campus gateway/portal not responding (check $($v.Primary.Detail))"
            return $v
        }
    }
    # A 200 page instead of the expected reply is usually a portal, but confirm with a second endpoint first.
    if ($Thorough -or $v.Primary.Status -eq 'FAIL' -or ($v.Primary.Status -eq 'PORTAL' -and $v.Primary.Injected)) {
        $v.Fallback = Test-HttpProbe $Snap.Addresses $Config ([uri]'http://detectportal.firefox.com/success.txt') 'success' '' -AllFamilies:$Thorough
    }
    $probes = @($v.Primary, $v.Fallback | Where-Object { $_ })
    if ($Thorough -or -not ($probes | Where-Object { $_.Status -ne 'FAIL' })) { $v.Tcp = Test-TcpProbe $Snap.Addresses }
    $pass = $probes | Where-Object Status -eq 'PASS' | Select-Object -First 1
    if ($pass) { $v.State = 'FULL'; $v.Detail = $pass.Detail; return $v }
    $portal = @($probes | Where-Object { $_.Status -eq 'PORTAL' -and -not $_.Injected }) + @($probes | Where-Object Status -eq 'PORTAL') | Select-Object -First 1
    if ($portal) { $v.State = 'PORTAL'; $v.PortalUri = $portal.PortalUri; $v.Detail = $portal.Detail; return $v }
    if ($v.Tcp.Status -eq 'PASS') { $v.State = 'FULL'; $v.Detail = 'HTTP checks failed but TCP works'; return $v }
    $v.State = 'LIMITED'
    $v.Detail = "check $($v.Primary.Detail); fallback $($v.Fallback.Detail); tcp $($v.Tcp.Status)"
    return $v
}

# ---------------------------------------------------------------------------------------------
# Captive portal sign-in (the NM dispatcher hook)
# ---------------------------------------------------------------------------------------------
function Get-HtmlAttributes([string]$Tag) {
    $attributes = @{}
    foreach ($m in [regex]::Matches($Tag, '([^\s=/<>"'']+)(?:\s*=\s*(?:"([^"]*)"|''([^'']*)''|([^\s>"'']+)))?')) {
        $name = $m.Groups[1].Value.ToLowerInvariant()
        $value = $m.Groups[2].Value + $m.Groups[3].Value + $m.Groups[4].Value
        if (-not $attributes.ContainsKey($name)) { $attributes[$name] = [Net.WebUtility]::HtmlDecode($value) }
    }
    return $attributes
}

function Find-LoginForm([string]$Html, [uri]$Base, $Config) {
    if (-not $Html) { return $null }
    $forms = @([regex]::Matches($Html, '(?is)<form\b([^>]*)>(.*?)</form\s*>') | ForEach-Object {
        [pscustomobject]@{ Attributes = Get-HtmlAttributes $_.Groups[1].Value; Body = $_.Groups[2].Value }
    })
    if (-not $forms.Count -and $Html -match '(?i)<input\b') {
        $forms = @([pscustomobject]@{ Attributes = @{}; Body = $Html })
    }
    $best = $null
    foreach ($form in $forms) {
        $fields = [Collections.Generic.List[object]]::new()
        foreach ($m in [regex]::Matches($form.Body, '(?is)<(input|button)\b([^>]*)>')) {
            $a = Get-HtmlAttributes $m.Groups[2].Value
            $type = if ($a['type']) { $a['type'].ToLowerInvariant() } elseif ($m.Groups[1].Value -ieq 'button') { 'submit' } else { 'text' }
            $fields.Add([pscustomobject]@{ Type = $type; Name = $a['name']; Value = [string]$a['value']; Checked = $a.ContainsKey('checked') })
        }
        foreach ($m in [regex]::Matches($form.Body, '(?is)<select\b([^>]*)>(.*?)</select\s*>')) {
            $a = Get-HtmlAttributes $m.Groups[1].Value
            $options = @([regex]::Matches($m.Groups[2].Value, '(?is)<option\b([^>]*)>([^<]*)'))
            $value = ''
            foreach ($o in $options) {
                $oa = Get-HtmlAttributes $o.Groups[1].Value
                $ov = if ($oa.ContainsKey('value')) { $oa['value'] } else { $o.Groups[2].Value.Trim() }
                if (-not $value) { $value = $ov }
                if ($oa.ContainsKey('selected')) { $value = $ov; break }
            }
            $fields.Add([pscustomobject]@{ Type = 'select'; Name = $a['name']; Value = $value; Checked = $false })
        }
        foreach ($m in [regex]::Matches($form.Body, '(?is)<textarea\b([^>]*)>(.*?)</textarea\s*>')) {
            $a = Get-HtmlAttributes $m.Groups[1].Value
            $fields.Add([pscustomobject]@{ Type = 'textarea'; Name = $a['name']; Value = [Net.WebUtility]::HtmlDecode($m.Groups[2].Value); Checked = $false })
        }
        $passwords = @($fields | Where-Object { $_.Type -eq 'password' -and $_.Name })
        $texts = @($fields | Where-Object { $_.Type -in @('text', 'email', 'tel', 'number', '') -and $_.Name })
        $kind = if ($passwords.Count) { 'password' } elseif ($fields | Where-Object { $_.Type -in @('submit', 'image', 'checkbox') }) { 'accept' } else { $null }
        if (-not $kind) { continue }

        $passField = if ($Config.Portal.PasswordField) { $Config.Portal.PasswordField } elseif ($passwords.Count) { $passwords[0].Name } else { '' }
        $userField = $Config.Portal.UsernameField
        if (-not $userField -and $kind -eq 'password') {
            $preferred = $texts | Where-Object { $_.Name -match '(?i)user|login|email|uid|account|srn|usn|roll|\bid\b|^id|name' } | Select-Object -First 1
            if (-not $preferred) { $preferred = $texts | Select-Object -First 1 }
            if ($preferred) { $userField = $preferred.Name }
        }
        $action = Get-HttpUri ([string]$form.Attributes['action']) $Base
        if (-not $action) { $action = $Base }
        $method = if ([string]$form.Attributes['method'] -match '(?i)^post$') { 'POST' } else { 'GET' }
        $candidate = [pscustomobject]@{ Kind = $kind; Action = $action; Method = $method; Fields = $fields; UserField = $userField; PassField = $passField }
        if ($kind -eq 'password') { return $candidate }
        if (-not $best) { $best = $candidate }
    }
    return $best
}

function ConvertTo-FormBody($Pairs) {
    (@($Pairs | ForEach-Object { [uri]::EscapeDataString($_[0]) + '=' + [uri]::EscapeDataString([string]$_[1]) })) -join '&'
}

function Build-FormPairs($Form, $Config, $Cred) {
    $pairs = [Collections.Generic.List[object]]::new()
    $submitted = $false
    foreach ($f in $Form.Fields) {
        if (-not $f.Name) { continue }
        switch ($f.Type) {
            'password' { $pairs.Add(@($f.Name, $(if ($Cred) { $Cred.Password } else { '' }))) }
            'checkbox' {
                if ($f.Checked -or $f.Name -match '(?i)accept|agree|terms|tos|policy|consent|aup') {
                    $pairs.Add(@($f.Name, $(if ($f.Value) { $f.Value } else { 'on' })))
                }
            }
            'radio' { if ($f.Checked) { $pairs.Add(@($f.Name, $f.Value)) } }
            { $_ -in @('submit', 'button') } { if (-not $submitted) { $pairs.Add(@($f.Name, $f.Value)); $submitted = $true } }
            'image' { if (-not $submitted) { $pairs.Add(@("$($f.Name).x", '1')); $pairs.Add(@("$($f.Name).y", '1')); $submitted = $true } }
            { $_ -in @('reset', 'file') } { }
            default {
                if ($Form.UserField -and $f.Name -eq $Form.UserField) { $pairs.Add(@($f.Name, $(if ($Cred) { $Cred.Username } else { '' }))) }
                else { $pairs.Add(@($f.Name, $f.Value)) }
            }
        }
    }
    if ($Form.UserField -and -not ($pairs | Where-Object { $_[0] -eq $Form.UserField }) -and $Cred) { $pairs.Add(@($Form.UserField, $Cred.Username)) }
    if ($Form.PassField -and -not ($pairs | Where-Object { $_[0] -eq $Form.PassField }) -and $Cred) { $pairs.Add(@($Form.PassField, $Cred.Password)) }
    foreach ($key in $Config.Portal.Extra.Keys) {
        $existing = $pairs | Where-Object { $_[0] -eq $key } | Select-Object -First 1
        if ($existing) { $existing[1] = $Config.Portal.Extra[$key] } else { $pairs.Add(@($key, $Config.Portal.Extra[$key])) }
    }
    return , $pairs
}

function Get-PortalPage($Snap, $Config, [uri]$StartUri) {
    $uri = $StartUri
    $page = $null
    for ($hop = 0; $hop -lt 4; $hop++) {
        $page = Invoke-Http -Uri $uri -Addresses $Snap.Addresses -Config $Config -Follow -Cookies -MaxTime 12
        if (-not $page.Body -and $page.Status -eq 0) { return $page }
        if ($page.Body -match '(?i)type\s*=\s*["'']?password|login\.xml') { return $page }
        $next = Get-HtmlRedirect $page.Body $page.Url
        if (-not $next -or $next.AbsoluteUri -eq $page.Url.AbsoluteUri) { return $page }
        $uri = $next
    }
    return $page
}

function Get-PortalKind($Page, $Config) {
    if ($Config.Portal.Mode -in @('sophos', 'form')) { return $Config.Portal.Mode }
    if ($Page.Url.Port -eq 8090 -or $Page.Body -match '(?i)login\.xml|httpclient\.html|cyberoam|sophos') { return 'sophos' }
    if (Find-LoginForm $Page.Body $Page.Url $Config) { return 'form' }
    return 'unknown'
}

function Get-XmlValue([string]$Xml, [string]$Tag) {
    $m = [regex]::Match($Xml, "(?is)<$Tag>\s*(?:<!\[CDATA\[)?(.*?)(?:\]\]>)?\s*</$Tag>")
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ''
}

function Get-UnixMs { [long]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) }

function Invoke-SophosLogin($Snap, $Config, $Cred, [uri]$PortalUri) {
    $baseUri = if ($Config.Portal.LoginUrl) { $Config.Portal.LoginUrl } else { $PortalUri }
    $base = '{0}://{1}' -f $baseUri.Scheme, $baseUri.Authority
    $body = ConvertTo-FormBody @(@('mode', '191'), @('username', $Cred.Username), @('password', $Cred.Password),
        @('a', [string](Get-UnixMs)), @('producttype', '0'))
    $r = Invoke-Http -Uri ([uri]"$base/login.xml") -Addresses $Snap.Addresses -Config $Config -Method POST -Body $body -Cookies -MaxTime 12
    if ($r.Status -eq 0) { return [pscustomobject]@{ Result = 'error'; Detail = "Sophos login.xml unreachable ($($r.Error))"; Keepalive = $null } }
    $status = Get-XmlValue $r.Body 'status'
    $message = Get-XmlValue $r.Body 'message'
    $message = $message -replace '\{username\}', $Cred.Username
    $keepalive = [pscustomobject]@{ Kind = 'sophos'; Base = $base; Username = $Cred.Username }
    if ($status -match '(?i)live' -or $message -match '(?i)signed in|logged in|login success') {
        return [pscustomobject]@{ Result = 'submitted'; Detail = "Sophos: $message"; Keepalive = $keepalive }
    }
    if ($message -match '(?i)maximum|limit|exceed|already') { return [pscustomobject]@{ Result = 'limit'; Detail = "Sophos: $message"; Keepalive = $null } }
    if ($message -match '(?i)invalid|incorrect|wrong|fail|not\s+(allowed|valid|authori)|denied|expired') {
        return [pscustomobject]@{ Result = 'rejected'; Detail = "Sophos: $message"; Keepalive = $null }
    }
    return [pscustomobject]@{ Result = 'submitted'; Detail = "Sophos replied: $($message, $status -join ' ')"; Keepalive = $keepalive }
}

function Invoke-FormLogin($Snap, $Config, $Cred, $Page) {
    $form = Find-LoginForm $Page.Body $Page.Url $Config
    if (-not $form) { return [pscustomobject]@{ Result = 'unsupported'; Detail = 'no login form on the portal page (JavaScript-only portal?)'; Keepalive = $null } }
    if ($form.Kind -eq 'password' -and (-not $Cred -or -not $Cred.Username)) {
        return [pscustomobject]@{ Result = 'no-credentials'; Detail = 'portal asks for a username and password'; Keepalive = $null }
    }
    $pairs = Build-FormPairs $form $Config $Cred
    $body = ConvertTo-FormBody $pairs
    $target = $form.Action
    $method = $form.Method
    if ($method -eq 'GET') {
        $joiner = if ($target.Query) { '&' } else { '?' }
        $target = [uri]($target.AbsoluteUri + $joiner + $body)
        $r = Invoke-Http -Uri $target -Addresses $Snap.Addresses -Config $Config -Follow -Cookies -Referer $Page.Url.AbsoluteUri -MaxTime 15
    }
    else {
        $r = Invoke-Http -Uri $target -Addresses $Snap.Addresses -Config $Config -Method POST -Body $body -Follow -Cookies -Referer $Page.Url.AbsoluteUri -MaxTime 15
    }
    if ($r.Status -eq 0) { return [pscustomobject]@{ Result = 'error'; Detail = "form submit failed ($($r.Error))"; Keepalive = $null } }

    # Fortinet and similar gateways hand out a keepalive URL that must be refreshed.
    $keepalive = $null
    $k = [regex]::Match($r.Body, '(?i)(https?://[^\s"''<>]+/keepalive\?[^\s"''<>]*)')
    if (-not $k.Success) { $k = [regex]::Match($r.Body, '(?i)["''](/?keepalive\?[^"'']*)["'']') }
    if ($k.Success) {
        $kUri = Get-HttpUri $k.Groups[1].Value $r.Url
        if ($kUri) { $keepalive = [pscustomobject]@{ Kind = 'url'; Uri = $kUri } }
    }
    $again = Find-LoginForm $r.Body $r.Url $Config
    if ($again -and $again.Kind -eq 'password' -and $r.Body -match '(?i)invalid|incorrect|wrong|fail|denied|not\s+valid|try again') {
        return [pscustomobject]@{ Result = 'rejected'; Detail = 'portal rejected the username or password'; Keepalive = $null }
    }
    if ($r.Body -match '(?i)maximum (number of )?(devices|logins|sessions)|login limit|already logged in') {
        return [pscustomobject]@{ Result = 'limit'; Detail = 'portal reports a device/login limit'; Keepalive = $null }
    }
    return [pscustomobject]@{ Result = 'submitted'; Detail = "submitted $($form.Kind) form to $($target.GetLeftPart([UriPartial]::Path)) (HTTP $($r.Status))"; Keepalive = $keepalive }
}

function Invoke-PortalLogin($Snap, $Config, $Cred, [uri]$PortalUri) {
    # Returns Result: submitted | rejected | limit | no-credentials | unsupported | error
    $start = if ($Config.Portal.LoginUrl) { $Config.Portal.LoginUrl } else { $PortalUri }
    if (-not $start) { return [pscustomobject]@{ Result = 'unsupported'; Detail = 'portal address unknown'; Keepalive = $null; Kind = 'unknown' } }
    $page = Get-PortalPage $Snap $Config $start
    if ($page.Status -eq 0 -and -not $page.Body) {
        return [pscustomobject]@{ Result = 'error'; Detail = "portal page unreachable ($($page.Error))"; Keepalive = $null; Kind = 'unknown' }
    }
    $kind = Get-PortalKind $page $Config
    if ($kind -eq 'sophos') {
        if (-not $Cred -or -not $Cred.Username) { $r = [pscustomobject]@{ Result = 'no-credentials'; Detail = 'Sophos portal needs a username and password'; Keepalive = $null } }
        else { $r = Invoke-SophosLogin $Snap $Config $Cred $page.Url }
    }
    elseif ($kind -eq 'form') { $r = Invoke-FormLogin $Snap $Config $Cred $page }
    else { $r = [pscustomobject]@{ Result = 'unsupported'; Detail = "unrecognised portal at $($page.Url.GetLeftPart([UriPartial]::Path))"; Keepalive = $null } }
    $r | Add-Member -NotePropertyName Kind -NotePropertyValue $kind -Force
    $r | Add-Member -NotePropertyName PageUri -NotePropertyValue $page.Url -Force
    return $r
}

function Get-ConfiguredKeepalive($Config, $Cred) {
    # A Sophos portal set in the app (port 8090 or httpclient.html) can be kept alive even when you signed in yourself.
    $url = $Config.Portal.LoginUrl
    if (-not $url -or -not $Cred -or -not $Cred.Username) { return $null }
    if ($Config.Portal.Mode -eq 'sophos' -or $url.Port -eq 8090 -or $url.AbsolutePath -match '(?i)httpclient\.html') {
        return [pscustomobject]@{ Kind = 'sophos'; Base = ('{0}://{1}' -f $url.Scheme, $url.Authority); Username = $Cred.Username }
    }
    return $null
}

function Invoke-PortalKeepalive($Snap, $Config, $Keepalive) {
    if ($Keepalive.Kind -eq 'sophos') {
        $query = ConvertTo-FormBody @(@('mode', '192'), @('username', $Keepalive.Username), @('a', [string](Get-UnixMs)), @('producttype', '0'))
        $uri = [uri]"$($Keepalive.Base)/live?$query"
    }
    else { $uri = $Keepalive.Uri }
    $r = Invoke-Http -Uri $uri -Addresses $Snap.Addresses -Config $Config -Cookies -MaxTime 8 -MaxBytes 65536
    return ($r.Status -ge 200 -and $r.Status -lt 400)
}

function Open-InBrowser([uri]$Uri) {
    # explorer.exe hands the URL to the signed-in shell, so the browser does not inherit admin rights.
    $safe = Get-HttpUri $Uri.AbsoluteUri
    if (-not $safe) { return }
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe') -ArgumentList (ConvertTo-NativeArgument $safe.AbsoluteUri)
}

# ---------------------------------------------------------------------------------------------
# Windows tuning: give Windows the link behaviour NetworkManager has by default
# ---------------------------------------------------------------------------------------------
function Read-Backup {
    $b = $null
    try { $b = Read-JsonFile $backupPath } catch { }
    if ($b -isnot [Collections.IDictionary]) { $b = [ordered]@{} }
    foreach ($key in @('power', 'advanced')) { if (-not $b.Contains($key)) { $b[$key] = @() } }
    return $b
}

function Save-Backup($Backup) {
    [void][IO.Directory]::CreateDirectory($backupDir)
    Write-TextAtomic $backupPath ($Backup | ConvertTo-Json -Depth 6)
}

function Set-XmlChild($Root, [string]$Name, $Value, [string[]]$After, [string]$Namespace) {
    $node = $null
    foreach ($child in $Root.ChildNodes) { if ($child.LocalName -eq $Name) { $node = $child; break } }
    if ($null -eq $Value) {
        if ($node) { [void]$Root.RemoveChild($node) }
        return
    }
    if (-not $node) {
        $node = $Root.OwnerDocument.CreateElement($Name, $Namespace)
        $anchor = $null
        foreach ($child in $Root.ChildNodes) { if ($child.LocalName -in $After) { $anchor = $child } }
        if ($anchor) { [void]$Root.InsertAfter($node, $anchor) } else { [void]$Root.AppendChild($node) }
    }
    $node.InnerText = [string]$Value
}

function Get-ProfileSettings([guid]$Guid, [string]$Name) {
    $p = [Wifix.Wlan]::GetProfile($Guid, $Name, $false)
    [xml]$x = $p.Xml
    $root = $x.DocumentElement
    $get = { param($n) foreach ($c in $root.ChildNodes) { if ($c.LocalName -eq $n) { return $c } } }
    $mode = & $get 'connectionMode'
    $switch = & $get 'autoSwitch'
    $mac = & $get 'MacRandomization'
    $macEnabled = $null
    if ($mac) { foreach ($c in $mac.ChildNodes) { if ($c.LocalName -eq 'enableRandomization') { $macEnabled = $c.InnerText } } }
    [pscustomobject]@{
        ConnectionMode = if ($mode) { $mode.InnerText } else { 'auto' }
        AutoSwitch = if ($switch) { $switch.InnerText } else { 'false' }
        MacRandomization = if ($null -ne $macEnabled) { $macEnabled } else { 'system default' }
        OneX = $p.Xml -match '<useOneX>\s*true'
        GroupPolicy = ($p.Flags -band 1) -ne 0
    }
}

function Set-ProfileTuning($Snap, $Config, $Backup, [switch]$Restore) {
    $changes = [Collections.Generic.List[string]]::new()
    $saved = $Backup['profile']
    $name = if ($Restore -and $saved) { [string]$saved.name } else { Get-SavedProfileName $Snap.Guid $Config }
    if (-not $name) { return , $changes }
    try { $p = [Wifix.Wlan]::GetProfile($Snap.Guid, $name, $true) }
    catch { $changes.Add("Could not read Wi-Fi profile '$name': $($_.Exception.Message)"); return , $changes }
    if (($p.Flags -band 1) -ne 0) { $changes.Add("Profile '$name' is managed by Group Policy; left unchanged."); return , $changes }
    [xml]$x = $p.Xml
    $root = $x.DocumentElement
    $find = { param($n) foreach ($c in $root.ChildNodes) { if ($c.LocalName -eq $n) { return $c } } }
    $oneX = $p.Xml -match '<useOneX>\s*true'
    $before = $x.OuterXml

    if ($Restore) {
        if (-not $saved) { return , $changes }
        Set-XmlChild $root 'connectionMode' $saved.connectionMode @('connectionType') $nsProfileV1
        Set-XmlChild $root 'autoSwitch' $saved.autoSwitch @('connectionMode') $nsProfileV1
        $mac = & $find 'MacRandomization'
        if ($mac) { [void]$root.RemoveChild($mac) }
        if ($saved.macRandomization) {
            $fragment = $x.CreateDocumentFragment()
            $fragment.InnerXml = [string]$saved.macRandomization
            [void]$root.AppendChild($fragment)
        }
    }
    else {
        if (-not $saved) {
            $modeNode = & $find 'connectionMode'
            $switchNode = & $find 'autoSwitch'
            $macNode = & $find 'MacRandomization'
            $order = @([Wifix.Wlan]::Profiles($Snap.Guid))
            $Backup['profile'] = [ordered]@{
                name = $name
                connectionMode = if ($modeNode) { $modeNode.InnerText } else { $null }
                autoSwitch = if ($switchNode) { $switchNode.InnerText } else { $null }
                macRandomization = if ($macNode) { $macNode.OuterXml } else { '' }
                priority = [Array]::IndexOf($order, $name) + 1
                adapter = $Snap.Name
            }
        }
        if ($Config.Windows.PreferNetwork) {
            Set-XmlChild $root 'connectionMode' 'auto' @('connectionType') $nsProfileV1
            Set-XmlChild $root 'autoSwitch' 'false' @('connectionMode') $nsProfileV1
        }
        if ($Config.Windows.KeepRealMac -and -not $oneX) {
            $mac = & $find 'MacRandomization'
            if (-not $mac) {
                $mac = $x.CreateElement('MacRandomization', $nsProfileV3)
                $anchor = $null
                foreach ($c in $root.ChildNodes) { if ($c.LocalName -in @('MSM', 'IHV', 'autoSwitch', 'connectionMode')) { $anchor = $c } }
                if ($anchor) { [void]$root.InsertAfter($mac, $anchor) } else { [void]$root.AppendChild($mac) }
            }
            $enable = $null
            foreach ($c in $mac.ChildNodes) { if ($c.LocalName -eq 'enableRandomization') { $enable = $c } }
            if (-not $enable) {
                $enable = $x.CreateElement('enableRandomization', $nsProfileV3)
                [void]$mac.PrependChild($enable)
            }
            $enable.InnerText = 'false'
            foreach ($c in @($mac.ChildNodes)) { if ($c.LocalName -eq 'randomizeEveryday') { [void]$mac.RemoveChild($c) } }
        }
        elseif ($Config.Windows.KeepRealMac -and $oneX) {
            $changes.Add("Profile '$name' uses 802.1X; turn off Random hardware addresses for it in Settings > Wi-Fi.")
        }
    }

    if ($x.OuterXml -ne $before) {
        [Wifix.Wlan]::SetProfile($Snap.Guid, ($p.Flags -band 2), $x.OuterXml)
        if ($Restore) { $changes.Add("Restored Wi-Fi profile '$name' settings.") }
        else { $changes.Add("Wi-Fi profile '$name': real MAC address, connect automatically, no switching to other networks.") }
    }

    $alias = if ($Snap.Name) { $Snap.Name } elseif ($saved) { [string]$saved.adapter } else { '' }
    if ($alias) {
        $priority = 0
        if ($Restore -and $saved -and [int]$saved.priority -gt 1) { $priority = [int]$saved.priority }
        elseif (-not $Restore -and $Config.Windows.PreferNetwork) {
            $order = @([Wifix.Wlan]::Profiles($Snap.Guid))
            if ($order.Count -and $order[0] -ne $name) { $priority = 1 }
        }
        if ($priority) {
            $run = Invoke-SystemProgram (Join-Path $systemDir 'netsh.exe') @('wlan', 'set', 'profileorder', "name=$name", "interface=$alias", "priority=$priority") 15
            if ($run.Code -eq 0) { $changes.Add("Profile '$name' priority set to $priority.") }
        }
    }
    return , $changes
}

function Get-PowerValues([string]$Scheme) {
    $run = Invoke-SystemProgram (Join-Path $systemDir 'powercfg.exe') @('/q', $Scheme, $wifiPowerSubgroup, $wifiPowerSetting) 15
    if ($run.Code -ne 0) { return $null }
    $hex = @([regex]::Matches($run.Output, '0x([0-9a-fA-F]{8})') | ForEach-Object { [Convert]::ToInt32($_.Groups[1].Value, 16) })
    if ($hex.Count -lt 2) { return $null }
    [pscustomobject]@{ Ac = $hex[$hex.Count - 2]; Dc = $hex[$hex.Count - 1] }
}

function Get-PowerSchemes {
    $run = Invoke-SystemProgram (Join-Path $systemDir 'powercfg.exe') @('/list') 15
    @([regex]::Matches($run.Output, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') |
        ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)
}

function Get-ActivePowerScheme {
    $run = Invoke-SystemProgram (Join-Path $systemDir 'powercfg.exe') @('/getactivescheme') 15
    $m = [regex]::Match($run.Output, '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}')
    if ($m.Success) { return $m.Value.ToLowerInvariant() }
    return $null
}

function Set-PowerTuning($Backup, [switch]$Restore) {
    $changes = [Collections.Generic.List[string]]::new()
    $powercfg = Join-Path $systemDir 'powercfg.exe'
    $changed = $false
    if ($Restore) {
        foreach ($entry in @($Backup['power'])) {
            if (-not $entry) { continue }
            [void](Invoke-SystemProgram $powercfg @('/setacvalueindex', [string]$entry.scheme, $wifiPowerSubgroup, $wifiPowerSetting, [string]$entry.ac) 15)
            [void](Invoke-SystemProgram $powercfg @('/setdcvalueindex', [string]$entry.scheme, $wifiPowerSubgroup, $wifiPowerSetting, [string]$entry.dc) 15)
            $changed = $true
        }
        if ($changed) { $changes.Add('Restored Wi-Fi power saving in your power plans.') }
    }
    else {
        $known = @($Backup['power'] | ForEach-Object { [string]$_.scheme })
        foreach ($scheme in Get-PowerSchemes) {
            $values = Get-PowerValues $scheme
            if (-not $values) { continue }
            if ($values.Ac -eq 0 -and $values.Dc -eq 0) { continue }
            if ($scheme -notin $known) { $Backup['power'] = @($Backup['power']) + @([ordered]@{ scheme = $scheme; ac = $values.Ac; dc = $values.Dc }) }
            [void](Invoke-SystemProgram $powercfg @('/setacvalueindex', $scheme, $wifiPowerSubgroup, $wifiPowerSetting, '0') 15)
            [void](Invoke-SystemProgram $powercfg @('/setdcvalueindex', $scheme, $wifiPowerSubgroup, $wifiPowerSetting, '0') 15)
            $changed = $true
        }
        if ($changed) { $changes.Add('Wi-Fi power saving set to Maximum Performance (plugged in and on battery).') }
    }
    if ($changed) {
        $active = Get-ActivePowerScheme
        if ($active) { [void](Invoke-SystemProgram $powercfg @('/setactive', $active) 15) }
    }
    return , $changes
}

function Get-AdapterClassKey($Snap) {
    $classRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}'
    $target = '{' + $Snap.Guid.ToString().ToUpperInvariant() + '}'
    foreach ($key in @(Get-ChildItem -LiteralPath $classRoot -ErrorAction SilentlyContinue)) {
        $id = (Get-ItemProperty -LiteralPath $key.PSPath -Name 'NetCfgInstanceId' -ErrorAction SilentlyContinue).NetCfgInstanceId
        if ($id -and $id.ToUpperInvariant() -eq $target) { return $key.PSPath }
    }
    return $null
}

function Set-AdapterPowerTuning($Snap, $Backup, [switch]$Restore) {
    $changes = [Collections.Generic.List[string]]::new()
    $restart = $false
    $setCommand = Get-Command Set-NetAdapterPowerManagement -ErrorAction SilentlyContinue
    if ($Restore) {
        $saved = $Backup['adapterPower']
        if ($saved -and $setCommand) {
            foreach ($prop in @('AllowComputerToTurnOffDevice', 'DeviceSleepOnDisconnect', 'SelectiveSuspend')) {
                if ($saved.Contains($prop) -and $setCommand.Parameters.ContainsKey($prop)) {
                    $params = @{ Name = [string]$saved.adapter; NoRestart = $true; ErrorAction = 'Stop' }
                    $params[$prop] = [string]$saved[$prop]
                    try { Set-NetAdapterPowerManagement @params; $restart = $true } catch { }
                }
            }
        }
        $pnp = $Backup['pnpCapabilities']
        if ($pnp -and $pnp.key) {
            try {
                if ($null -eq $pnp.value) { Remove-ItemProperty -LiteralPath $pnp.key -Name 'PnPCapabilities' -ErrorAction SilentlyContinue }
                else { New-ItemProperty -LiteralPath $pnp.key -Name 'PnPCapabilities' -Value ([int]$pnp.value) -PropertyType DWord -Force | Out-Null }
                $restart = $true
            }
            catch { }
        }
        if ($restart) { $changes.Add('Restored adapter power management.') }
        return [pscustomobject]@{ Changes = $changes; Restart = $restart }
    }

    if (-not $Snap.Name) { return [pscustomobject]@{ Changes = $changes; Restart = $false } }
    $pm = $null
    try { $pm = Get-NetAdapterPowerManagement -Name $Snap.Name -ErrorAction Stop } catch { }
    $handledTurnOff = $false
    if ($pm -and $setCommand) {
        $saved = $Backup['adapterPower']
        if (-not $saved) { $saved = [ordered]@{ adapter = $Snap.Name }; $Backup['adapterPower'] = $saved }
        foreach ($prop in @('AllowComputerToTurnOffDevice', 'DeviceSleepOnDisconnect', 'SelectiveSuspend')) {
            if (-not $pm.PSObject.Properties[$prop] -or -not $setCommand.Parameters.ContainsKey($prop)) { continue }
            if ($prop -eq 'AllowComputerToTurnOffDevice') { $handledTurnOff = $true }
            $current = [string]$pm.$prop
            if ($current -ne 'Enabled') { continue }
            if (-not $saved.Contains($prop)) { $saved[$prop] = $current }
            $params = @{ Name = $Snap.Name; NoRestart = $true; ErrorAction = 'Stop' }
            $params[$prop] = 'Disabled'
            try { Set-NetAdapterPowerManagement @params; $restart = $true; $changes.Add("Adapter power management: $prop disabled.") }
            catch { $changes.Add("Could not disable $prop`: $($_.Exception.Message)") }
        }
    }
    if (-not $handledTurnOff) {
        # Older builds: "Allow the computer to turn off this device to save power" lives in PnPCapabilities.
        $key = Get-AdapterClassKey $Snap
        if ($key) {
            $current = (Get-ItemProperty -LiteralPath $key -Name 'PnPCapabilities' -ErrorAction SilentlyContinue).PnPCapabilities
            if ($current -ne 24) {
                if (-not $Backup['pnpCapabilities']) { $Backup['pnpCapabilities'] = [ordered]@{ key = $key; value = $current } }
                New-ItemProperty -LiteralPath $key -Name 'PnPCapabilities' -Value 24 -PropertyType DWord -Force | Out-Null
                $restart = $true
                $changes.Add('Windows may no longer turn the Wi-Fi adapter off to save power.')
            }
        }
    }
    return [pscustomobject]@{ Changes = $changes; Restart = $restart }
}

$advancedRules = @(
    @{ Name = '(?i)roam(ing)?\s*(aggress|sensitiv|tendency|trigger)'; Want = @('(?i)lowest', '(?i)^\s*\d*\.?\s*low\s*$') },
    @{ Name = '(?i)mimo\s*power\s*sav'; Want = @('(?i)no\s*smps', '(?i)^\s*disabled?\s*$') },
    @{ Name = '(?i)^\s*(wi-?fi\s*|wlan\s*)?power\s*sav(e|ing)(\s*mode)?\s*$'; Want = @('(?i)^\s*disabled?\s*$', '(?i)^\s*off\s*$', '(?i)maximum\s*performance') }
)

function Set-AdvancedTuning($Snap, $Backup, [switch]$Restore) {
    $changes = [Collections.Generic.List[string]]::new()
    $restart = $false
    if ($Restore) {
        foreach ($entry in @($Backup['advanced'])) {
            if (-not $entry) { continue }
            try {
                Set-NetAdapterAdvancedProperty -Name ([string]$entry.adapter) -RegistryKeyword ([string]$entry.keyword) -DisplayValue ([string]$entry.display) -NoRestart -ErrorAction Stop
                $restart = $true
                $changes.Add("Restored adapter setting '$($entry.displayName)' to '$($entry.display)'.")
            }
            catch { }
        }
        return [pscustomobject]@{ Changes = $changes; Restart = $restart }
    }
    if (-not $Snap.Name) { return [pscustomobject]@{ Changes = $changes; Restart = $false } }
    $props = @(Get-NetAdapterAdvancedProperty -Name $Snap.Name -ErrorAction SilentlyContinue)
    foreach ($prop in $props) {
        foreach ($rule in $advancedRules) {
            if ($prop.DisplayName -notmatch $rule.Name) { continue }
            $pick = $null
            foreach ($want in $rule.Want) {
                $pick = @($prop.ValidDisplayValues) | Where-Object { $_ -match $want } | Select-Object -First 1
                if ($pick) { break }
            }
            if (-not $pick -or $pick -eq $prop.DisplayValue) { break }
            if (-not (@($Backup['advanced']) | Where-Object { $_.keyword -eq $prop.RegistryKeyword })) {
                $Backup['advanced'] = @($Backup['advanced']) + @([ordered]@{
                    adapter = $Snap.Name; keyword = $prop.RegistryKeyword; displayName = $prop.DisplayName; display = $prop.DisplayValue
                })
            }
            $before = [string]$prop.DisplayValue
            try {
                Set-NetAdapterAdvancedProperty -Name $Snap.Name -RegistryKeyword $prop.RegistryKeyword -DisplayValue $pick -NoRestart -ErrorAction Stop
                $restart = $true
                $changes.Add("Adapter setting '$($prop.DisplayName)': '$before' -> '$pick'.")
            }
            catch { $changes.Add("Could not change '$($prop.DisplayName)': $($_.Exception.Message)") }
            break
        }
    }
    return [pscustomobject]@{ Changes = $changes; Restart = $restart }
}

function Invoke-WindowsTuning($Config, [switch]$Restore, [switch]$AllowRestart) {
    # Every original value is recorded once in ProgramData before it is changed, so -Uninstall can put it back.
    $changes = [Collections.Generic.List[string]]::new()
    Initialize-Wlan
    $backup = Read-Backup
    $snap = Get-Snapshot $Config
    $restart = $false
    $steps = @(
        @{ Enabled = $Restore -or $Config.Windows.KeepRealMac -or $Config.Windows.PreferNetwork; Run = {
                if ($snap.Guid -ne [guid]::Empty) { Set-ProfileTuning $snap $Config $backup -Restore:$Restore } } },
        @{ Enabled = $Restore -or $Config.Windows.PowerSavingOff; Run = { Set-PowerTuning $backup -Restore:$Restore } },
        @{ Enabled = $Restore -or $Config.Windows.NoAdapterPowerOff; Run = { Set-AdapterPowerTuning $snap $backup -Restore:$Restore } },
        @{ Enabled = $Restore -or $Config.Windows.LowRoaming; Run = { Set-AdvancedTuning $snap $backup -Restore:$Restore } }
    )
    foreach ($step in $steps) {
        if (-not $step.Enabled) { continue }
        try {
            $result = & $step.Run
            if ($null -eq $result) { continue }
            if ($result.PSObject.Properties['Changes']) {
                foreach ($c in $result.Changes) { $changes.Add($c) }
                if ($result.Restart) { $restart = $true }
            }
            else { foreach ($c in @($result)) { if ($c) { $changes.Add([string]$c) } } }
        }
        catch { $changes.Add("Tuning step failed: $($_.Exception.Message)") }
        if (-not $Restore) { try { Save-Backup $backup } catch { } }
    }
    if ($Restore) { [IO.File]::Delete($backupPath) }
    if ($restart -and $AllowRestart) {
        $alias = if ($snap.Name) { $snap.Name } elseif ($backup['adapterPower']) { [string]$backup['adapterPower'].adapter } else { '' }
        if ($alias) {
            try { Restart-NetAdapter -Name $alias -Confirm:$false; $changes.Add("Restarted adapter '$alias' so the changes take effect (Wi-Fi drops for a few seconds).") }
            catch { $changes.Add('Restart Windows to finish applying adapter changes.') }
        }
    }
    elseif ($restart) { $changes.Add('Some adapter changes apply after the next adapter restart or reboot.') }
    return , $changes
}

# ---------------------------------------------------------------------------------------------
# The agent (NetworkManager-style state machine)
# ---------------------------------------------------------------------------------------------
function New-AgentContext {
    [pscustomobject]@{
        Config = $null; ConfigStamp = -1; Cred = $null; CredStamp = -1
        Device = 'unknown'; Connectivity = 'unknown'; Summary = ''; Detail = ''
        Ssid = ''; Bssid = ''; Signal = 0; AdapterName = ''; Guid = [guid]::Empty; Ip = ''
        WasCampus = $false; NewAssociation = $false; AssocAt = $utcMin; Renewed = $false
        DropAt = $utcMin; ConnectAttempts = 0; NextConnectAt = $utcMin; ConnectingSince = $utcMin
        GatewayPingWorks = $null; NextStallFixAt = $utcMin
        LastScan = $utcMin; Networks = @(); NetworksAt = $utcMin
        Paused = $false; Blocked = $false; SelfActionUntil = $utcMin; ForceReconnect = $false; LoginRequested = $false
        LocationBlocked = $false; NetworksBlocked = $false
        NextProbeAt = $utcMin; LastProbeAt = $utcMin; Limited = 0; Online = $false
        PortalUri = $null; LoginState = 'none'; LoginDetail = ''; LoginAttempts = 0; NextLoginAt = $utcMin
        RejectedCredStamp = -1; BrowserOpenedAt = $utcMin; BrowserAssoc = $utcMin
        Keepalive = $null; KeepaliveNext = $utcMin
        AdapterRestarts = [Collections.Generic.List[datetime]]::new(); LastAdapterRestart = $utcMin
        LastAction = ''; LastError = ''; NoAdminWarned = $false
        StatsDay = [datetime]::UtcNow.Date; Drops = 0; Recoveries = 0; Logins = 0
        LastStatusJson = ''; LastStatusAt = $utcMin
    }
}

function Set-Device([string]$Device, [string]$Summary) {
    $c = $script:Ctx
    $c.Device = $Device
    if ($c.Summary -ne $Summary) {
        Write-AgentLog $Summary
        $c.Summary = $Summary
    }
}

function Set-Action([string]$Text) {
    $script:Ctx.LastAction = '{0:HH:mm:ss} {1}' -f (Get-Date), $Text
    Write-AgentLog $Text
}

function Update-AgentInputs {
    $c = $script:Ctx
    $stamp = Get-FileStamp $configPath
    if ($stamp -ne $c.ConfigStamp) {
        $first = $c.ConfigStamp -eq -1
        $c.ConfigStamp = $stamp
        $c.Config = Get-Config
        if (-not $first) { Write-AgentLog "Settings reloaded (SSID '$($c.Config.Ssid)', portal mode $($c.Config.Portal.Mode))." }
        $c.NextProbeAt = [datetime]::UtcNow
    }
    $stamp = Get-FileStamp $credPath
    if ($stamp -ne $c.CredStamp) {
        $first = $c.CredStamp -eq -1
        $c.CredStamp = $stamp
        $c.Cred = Get-SavedCredential
        if (-not $first) {
            Write-AgentLog 'Portal credentials updated.'
            if ($c.LoginState -in @('rejected', 'no-credentials', 'failed')) { $c.LoginState = 'none'; $c.NextLoginAt = $utcMin; $c.LoginAttempts = 0 }
            $c.NextProbeAt = [datetime]::UtcNow
        }
    }
}

function Read-AgentRequest {
    $c = $script:Ctx
    if (-not [IO.File]::Exists($requestPath)) { return }
    $request = $null
    try { $request = Read-JsonFile $requestPath } catch { }
    try { [IO.File]::Delete($requestPath) } catch { }
    if (-not $request) { return }
    switch ([string]$request.action) {
        'login' {
            Write-AgentLog 'Sign-in requested from the app.'
            $c.LoginState = 'none'; $c.LoginAttempts = 0; $c.NextLoginAt = $utcMin; $c.NextProbeAt = $utcMin; $c.RejectedCredStamp = -1
            $c.LoginRequested = $true; $c.Blocked = $false
            $c.NextConnectAt = $utcMin; $c.LastScan = $utcMin; $c.NetworksAt = $utcMin
        }
        'reconnect' { Write-AgentLog 'Reconnect requested from the app.'; $c.ForceReconnect = $true; $c.Paused = $false; $c.Blocked = $false }
        'pause' { Write-AgentLog 'Paused from the app: automatic management is off until you resume.'; $c.Paused = $true }
        'resume' { Write-AgentLog 'Resumed from the app.'; $c.Paused = $false; $c.Blocked = $false; $c.NextProbeAt = $utcMin; $c.NextConnectAt = $utcMin }
        'reload' { $c.ConfigStamp = -2; $c.CredStamp = -2 }
    }
}

function Reset-Association {
    $c = $script:Ctx
    # The portal keepalive is kept: portal sessions usually survive a reconnect, and letting the
    # keepalive lapse is what gets you logged out ten minutes later.
    $c.PortalUri = $null; $c.LoginAttempts = 0; $c.NextLoginAt = $utcMin
    $c.Limited = 0; $c.Renewed = $false; $c.Online = $false; $c.Connectivity = 'none'
    if ($c.LoginState -notin @('rejected', 'ok')) { $c.LoginState = 'none' }
    try { if ([IO.File]::Exists($cookiePath)) { [IO.File]::Delete($cookiePath) } } catch { }
}

function Test-AdapterRestartAllowed {
    $c = $script:Ctx
    $hourAgo = [datetime]::UtcNow.AddHours(-1)
    [void]$c.AdapterRestarts.RemoveAll([Predicate[datetime]] { param($t) $t -lt $hourAgo })
    $isAdmin -and $c.AdapterRestarts.Count -lt 3
}

function Invoke-AdapterRestart($Snap, [string]$Why) {
    $c = $script:Ctx
    if (-not (Test-AdapterRestartAllowed)) { Write-AgentLog "Adapter restart skipped ($Why): limit of 3 per hour reached or no admin rights."; return }
    Set-Action "Restarting Wi-Fi adapter '$($Snap.Name)' ($Why)."
    $c.AdapterRestarts.Add([datetime]::UtcNow)
    $c.LastAdapterRestart = [datetime]::UtcNow
    $c.SelfActionUntil = [datetime]::UtcNow.AddSeconds(40)
    $c.Recoveries++
    try { Restart-NetAdapter -Name $Snap.Name -Confirm:$false }
    catch { $c.LastError = "Adapter restart failed: $($_.Exception.Message)"; Write-AgentLog $c.LastError }
}

function Invoke-DhcpRenew($Snap, [string]$Why) {
    $c = $script:Ctx
    if (-not $isAdmin) { return }
    if ($Snap.Name -match '[*?]') { return }
    Set-Action "Renewing DHCP lease and flushing DNS ($Why)."
    $c.Recoveries++
    $ipconfig = Join-Path $systemDir 'ipconfig.exe'
    $renew = Invoke-SystemProgram $ipconfig @('/renew', $Snap.Name) 12
    [void](Invoke-SystemProgram $ipconfig @('/flushdns') 10)
    if ($renew.Code -ne 0) { Write-AgentLog "DHCP renew exit $($renew.Code)." }
}

function Invoke-Reassociate($Snap, [string]$Why) {
    $c = $script:Ctx
    $name = Get-SavedProfileName $Snap.Guid $c.Config
    if (-not $name) { return }
    Set-Action "Reconnecting to '$name' ($Why)."
    $c.SelfActionUntil = [datetime]::UtcNow.AddSeconds(20)
    $c.Recoveries++
    [void][Wifix.Wlan]::Disconnect($Snap.Guid)
    Start-Sleep -Milliseconds 1200
    $code = [Wifix.Wlan]::Connect($Snap.Guid, $name)
    if ($code -ne 0) { $c.LastError = "WlanConnect error $code"; Write-AgentLog $c.LastError }
}

function Get-LastDisconnect([guid]$Guid) {
    $info = [pscustomobject]@{ Reason = 'reason not recorded'; Code = ''; UserInitiated = $false }
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = $wlanLog; Id = 8003; StartTime = (Get-Date).AddMinutes(-3) } -MaxEvents 6 -ErrorAction Stop)
        foreach ($record in $events) {
            [xml]$xml = $record.ToXml()
            $data = @{}
            foreach ($field in $xml.Event.EventData.Data) { $data[[string]$field.Name] = [string]$field.'#text' }
            $g = [guid]::Empty
            if ([guid]::TryParse($data['InterfaceGuid'], [ref]$g) -and $g -ne $Guid) { continue }
            if ($data['Reason']) { $info.Reason = $data['Reason'] }
            if ($data['ReasonCode']) { $info.Code = $data['ReasonCode'] }
            $info.UserInitiated = $info.Reason -match '(?i)by the user|user (initiated|requested)|explicitly disconnected'
            break
        }
    }
    catch { }
    return $info
}

function Invoke-ConnectedStep($Snap, [string[]]$Reasons) {
    $c = $script:Ctx
    $now = [datetime]::UtcNow
    $cfg = $c.Config
    if (-not $c.WasCampus -or $c.NewAssociation) {
        if ($c.DropAt -ne $utcMin) {
            Write-AgentLog ('Back on {0} after {1:n0} s.' -f $cfg.Ssid, ($now - $c.DropAt).TotalSeconds)
            $c.DropAt = $utcMin
        }
        Reset-Association
        $c.AssocAt = $now
        $c.GatewayPingWorks = $null
        $c.ConnectAttempts = 0
        $c.NextProbeAt = $now
        $c.Blocked = $false
    }
    $c.WasCampus = $true
    $c.NewAssociation = $false
    $c.Ssid = $Snap.Connection.Ssid
    $c.Bssid = $Snap.Connection.Bssid
    $c.Signal = $Snap.Connection.SignalQuality
    $c.Ip = (@($Snap.Addresses | ForEach-Object { $_.ToString() }) -join ', ')

    if ($c.ForceReconnect) { $c.ForceReconnect = $false; Invoke-Reassociate $Snap 'requested from the app'; return 2 }

    if (-not $Snap.Addresses.Count) {
        $wait = ($now - $c.AssocAt).TotalSeconds
        Set-Device 'ip-config' "Connected to $($cfg.Ssid), waiting for an IP address."
        if ($wait -ge 8 -and -not $c.Renewed) { $c.Renewed = $true; Invoke-DhcpRenew $Snap 'no address after 8 s'; return 1 }
        if ($wait -ge 35) { Invoke-Reassociate $Snap 'no IP address after 35 s'; $c.AssocAt = $now; $c.Renewed = $false; return 3 }
        return 2
    }

    if ($c.Keepalive -and $now -ge $c.KeepaliveNext) {
        $c.KeepaliveNext = $now.AddSeconds($cfg.Portal.Keepalive)
        if (-not (Invoke-PortalKeepalive $Snap $cfg $c.Keepalive)) {
            Write-AgentLog 'Portal keepalive failed; re-checking connectivity.'
            $c.NextProbeAt = $now
        }
    }

    $eventWake = ($Reasons | Where-Object { $_ -in @('network', 'wlan', 'resume', 'request') }) -and ($now - $c.LastProbeAt).TotalSeconds -ge 3
    if ($now -lt $c.NextProbeAt -and -not $eventWake) {
        return [Math]::Max(1, [Math]::Ceiling(($c.NextProbeAt - $now).TotalSeconds))
    }

    $v = Get-Connectivity $Snap $cfg
    $c.LastProbeAt = [datetime]::UtcNow
    $now = $c.LastProbeAt
    if ($c.LoginRequested) {
        $c.LoginRequested = $false
        if ($v.State -eq 'FULL') { Set-Action 'Sign-in requested: already online, nothing to sign in to.' }
        elseif ($v.State -eq 'PORTAL') { Write-AgentLog 'Sign-in requested: portal detected, signing in now.' }
        elseif ($cfg.Portal.LoginUrl -and $cfg.Portal.Mode -notin @('off', 'browser')) {
            # No redirect seen (e.g. the portal hides DNS before sign-in): go straight to the configured portal page.
            Write-AgentLog "Sign-in requested: no portal redirect seen, trying $($cfg.Portal.LoginUrl.AbsoluteUri)."
            $v.State = 'PORTAL'; $v.PortalUri = $cfg.Portal.LoginUrl
        }
        else { Set-Action 'Sign-in requested, but no captive portal was detected. Set the portal address in the app if your campus hides it.' }
    }
    switch ($v.State) {
        'FULL' {
            if (-not $c.Online) { Write-AgentLog "Connectivity: full ($($v.Detail))." }
            $c.Online = $true
            $c.Connectivity = 'full'
            $c.Limited = 0
            if ($c.LoginState -eq 'submitted') { $c.LoginState = 'ok' }
            $c.LastError = ''
            if (-not $c.Keepalive) {
                $c.Keepalive = Get-ConfiguredKeepalive $cfg $c.Cred
                if ($c.Keepalive) { $c.KeepaliveNext = $now.AddSeconds($cfg.Portal.Keepalive); Write-AgentLog 'Keeping the portal session alive (Sophos keepalive).' }
            }
            if ($null -eq $c.GatewayPingWorks) {
                $gateway = Get-DefaultGateway $Snap.IfIndex
                $c.GatewayPingWorks = [bool]($gateway -and (Test-HostReachable $gateway 0))
            }
            Set-Device 'activated' "Online on $($cfg.Ssid)"
            $c.NextProbeAt = $now.AddSeconds($cfg.ProbeInterval)
        }
        'PORTAL' {
            $c.Online = $false
            $c.Connectivity = 'portal'
            $c.Limited = 0
            if ($v.PortalUri) { $c.PortalUri = $v.PortalUri }
            Invoke-PortalStep $Snap
            $c.NextProbeAt = [datetime]::UtcNow.AddSeconds(4)
        }
        default {
            $c.Online = $false
            $c.Connectivity = 'limited'
            Invoke-LimitedStep $Snap $v
        }
    }
    $wait = ($c.NextProbeAt - [datetime]::UtcNow).TotalSeconds
    if ($c.Keepalive) { $wait = [Math]::Min($wait, ($c.KeepaliveNext - [datetime]::UtcNow).TotalSeconds) }
    return [Math]::Max(1, [Math]::Ceiling($wait))
}

function Invoke-PortalStep($Snap) {
    $c = $script:Ctx
    $cfg = $c.Config
    $now = [datetime]::UtcNow
    $openBrowser = {
        param([string]$Why)
        if (-not $cfg.Portal.OpenBrowser -or -not $c.PortalUri) { return }
        if ($c.BrowserAssoc -eq $c.AssocAt -and ($now - $c.BrowserOpenedAt).TotalMinutes -lt 10) { return }
        $c.BrowserAssoc = $c.AssocAt
        $c.BrowserOpenedAt = $now
        Set-Action "Opening the portal in your browser ($Why)."
        try { Open-InBrowser $c.PortalUri } catch { Write-AgentLog "Could not open browser: $($_.Exception.Message)" }
    }
    switch ($cfg.Portal.Mode) {
        'off' { Set-Device 'activated' 'Captive portal detected (automatic sign-in is off).'; return }
        'browser' { Set-Device 'activated' 'Captive portal detected. Sign in in your browser.'; & $openBrowser 'browser mode'; return }
    }
    if ($c.LoginState -eq 'rejected' -and $c.RejectedCredStamp -eq $c.CredStamp) {
        Set-Device 'activated' 'Portal rejected your username or password. Fix them in the app.'
        & $openBrowser 'credentials rejected'
        return
    }
    if ($now -lt $c.NextLoginAt) {
        if ($c.LoginState -eq 'no-credentials') { Set-Device 'activated' 'Captive portal: add your portal username and password in the app.' }
        else { Set-Device 'activated' 'Captive portal: waiting to retry sign-in.' }
        return
    }

    Set-Device 'activated' 'Captive portal detected, signing in...'
    $c.LoginAttempts++
    $r = $null
    try { $r = Invoke-PortalLogin $Snap $cfg $c.Cred $c.PortalUri }
    catch { $r = [pscustomobject]@{ Result = 'error'; Detail = $_.Exception.Message; Keepalive = $null; Kind = 'unknown' } }
    $c.LoginDetail = $r.Detail
    $backoff = @(5, 15, 30, 60, 120, 300)
    $delay = $backoff[[Math]::Min($c.LoginAttempts - 1, $backoff.Count - 1)]
    switch ($r.Result) {
        'submitted' {
            $online = $false
            for ($i = 0; $i -lt 4 -and -not $online; $i++) {
                Start-Sleep -Milliseconds 1500
                $v = Get-Connectivity $Snap $cfg
                $online = $v.State -eq 'FULL'
            }
            if ($online) {
                $c.LoginState = 'ok'; $c.LoginAttempts = 0; $c.Logins++
                $c.Keepalive = $r.Keepalive
                $c.KeepaliveNext = [datetime]::UtcNow.AddSeconds($cfg.Portal.Keepalive)
                $c.Online = $true; $c.Connectivity = 'full'
                Set-Action "Signed in to the captive portal ($($r.Kind)). $($r.Detail)"
                Set-Device 'activated' "Online on $($cfg.Ssid)"
                $c.NextProbeAt = [datetime]::UtcNow.AddSeconds($cfg.ProbeInterval)
            }
            else {
                $c.LoginState = 'failed'
                $c.NextLoginAt = [datetime]::UtcNow.AddSeconds($delay)
                $c.LastError = "Portal sign-in did not bring the internet up ($($r.Detail))."
                Write-AgentLog $c.LastError
                if ($c.LoginAttempts -ge 3) { & $openBrowser 'automatic sign-in is not working' }
            }
        }
        'rejected' {
            $c.LoginState = 'rejected'; $c.RejectedCredStamp = $c.CredStamp
            $c.LastError = "Portal rejected the credentials: $($r.Detail)"
            Write-AgentLog $c.LastError
            & $openBrowser 'credentials rejected'
        }
        'limit' {
            $c.LoginState = 'limit'; $c.NextLoginAt = [datetime]::UtcNow.AddMinutes(2)
            $c.LastError = $r.Detail; Write-AgentLog "Portal: $($r.Detail)"
            & $openBrowser 'device limit reached'
        }
        'no-credentials' {
            $c.LoginState = 'no-credentials'; $c.NextLoginAt = [datetime]::UtcNow.AddMinutes(1)
            & $openBrowser 'no saved credentials'
        }
        'unsupported' {
            $c.LoginState = 'unsupported'; $c.NextLoginAt = [datetime]::UtcNow.AddMinutes(5)
            $c.LastError = "Automatic sign-in unsupported: $($r.Detail)"; Write-AgentLog $c.LastError
            & $openBrowser 'portal type not supported for automatic sign-in'
        }
        default {
            $c.LoginState = 'failed'; $c.NextLoginAt = [datetime]::UtcNow.AddSeconds($delay)
            $c.LastError = "Portal sign-in error: $($r.Detail)"; Write-AgentLog $c.LastError
        }
    }
}

function Invoke-LimitedStep($Snap, $Verdict) {
    $c = $script:Ctx
    $cfg = $c.Config
    $c.Limited++
    $c.Detail = $Verdict.Detail
    if ($c.Limited -eq 1) { Write-AgentLog "No internet: $($Verdict.Detail)" }
    Set-Device 'activated' "Connected to $($cfg.Ssid) but no internet. Recovering..."

    if ($Verdict.LinkDead) {
        # Confirm once (a 1-2 s blip is not a stall), then reconnect straight away: a DHCP renew or
        # portal login cannot work over a link that carries no traffic.
        Start-Sleep -Milliseconds 1500
        $again = Test-LinkAlive $Snap $cfg
        if (-not $again.Alive -and [datetime]::UtcNow -ge $c.NextStallFixAt) {
            Invoke-Reassociate $Snap 'Wi-Fi link stalled: campus gateway and portal stopped responding'
            $c.NextStallFixAt = [datetime]::UtcNow.AddSeconds(45)
            $c.Limited = [Math]::Max($c.Limited, 5)
            $c.NextProbeAt = [datetime]::UtcNow.AddSeconds(3)
            return
        }
        if ($again.Alive) { $Verdict.LinkDead = $false }
    }

    # A portal that hides DNS before sign-in looks "limited"; try the configured login page first.
    if ($c.Limited -eq 1 -and -not $Verdict.LinkDead -and $cfg.Portal.LoginUrl -and $cfg.Portal.Mode -notin @('off', 'browser')) {
        $c.PortalUri = $cfg.Portal.LoginUrl
        Invoke-PortalStep $Snap
        if ($c.Online) { return }
    }
    switch ($c.Limited) {
        3 { if (-not $Verdict.LinkDead) { Invoke-DhcpRenew $Snap 'no internet' } }
        5 { Invoke-Reassociate $Snap 'still no internet' }
        8 { Invoke-AdapterRestart $Snap 'still no internet after reconnecting' }
    }
    if ($c.Limited -ge 20) { $c.Limited = 2 }      # repeat the ladder about every 6 minutes
    $interval = if ($c.Limited -lt 8) { 3 } else { 30 }
    $c.NextProbeAt = [datetime]::UtcNow.AddSeconds($interval)
}

function Invoke-DisconnectedStep($Snap) {
    $c = $script:Ctx
    $cfg = $c.Config
    $now = [datetime]::UtcNow
    if ($c.WasCampus) {
        $c.WasCampus = $false
        $c.DropAt = $now
        $c.ConnectAttempts = 0
        $c.NextConnectAt = $now.AddSeconds(2)    # give Windows' own autoconnect a moment
        Reset-Association
        $selfCaused = $now -lt $c.SelfActionUntil
        $last = Get-LastDisconnect $Snap.Guid
        if (-not $selfCaused) { $c.Drops++ }
        Write-AgentLog ("{0} dropped: {1}{2}" -f $cfg.Ssid, $last.Reason, $(if ($selfCaused) { ' (caused by recovery)' } else { '' }))
        if ($last.UserInitiated -and -not $selfCaused) {
            $c.Blocked = $true
        }
    }
    if ($c.LoginRequested) {
        $c.LoginRequested = $false
        Set-Action "Sign-in requested, but not connected to $($cfg.Ssid) yet. Connecting first; sign-in follows automatically."
    }
    if ($c.Blocked) { Set-Device 'disconnected' 'You disconnected from campus Wi-Fi; waiting until you connect again.'; return 15 }

    if ($Snap.IfState -in @(5, 6, 7)) {
        if ($c.ConnectingSince -eq $utcMin) { $c.ConnectingSince = $now }
        if (($now - $c.ConnectingSince).TotalSeconds -lt 15) { Set-Device 'connecting' 'Windows is connecting...'; return 1 }
    }
    else { $c.ConnectingSince = $utcMin }

    $recent = $c.DropAt -ne $utcMin -and ($now - $c.DropAt).TotalMinutes -lt 30
    if (($now - $c.NetworksAt).TotalSeconds -ge 3) {
        $c.NetworksBlocked = $false
        try { $c.Networks = @(Get-VisibleNetworks $Snap.Guid) }
        catch { $c.Networks = @(); if ([Wifix.Wlan]::LastError -eq 5) { $c.NetworksBlocked = $true } }
        $c.NetworksAt = $now
    }
    $visible = $c.Networks | Where-Object { $_.Ssid -ceq $cfg.Ssid } | Select-Object -First 1
    if (-not $visible -and $c.NetworksBlocked) {
        # Windows hides the network list (location permission off), so we cannot tell if campus is in range:
        # just try the saved profile on the normal backoff. A failed attempt is harmless.
        $visible = [pscustomobject]@{ Ssid = $cfg.Ssid; SignalQuality = '?' }
    }
    if (-not $visible) {
        Set-Device 'disconnected' "$($cfg.Ssid) is not in range."
        $scanEvery = if ($recent) { 5 } else { 10 }
        if (($now - $c.LastScan).TotalSeconds -ge $scanEvery) {
            [void][Wifix.Wlan]::Scan($Snap.Guid)
            $c.LastScan = $now
            $c.NetworksAt = $utcMin          # re-read the list once the scan has had time to finish
            return 4
        }
        return [Math]::Max(1, [Math]::Ceiling($scanEvery - ($now - $c.LastScan).TotalSeconds))
    }
    if ($now -lt $c.NextConnectAt) {
        Set-Device 'connecting' "Reconnecting to $($cfg.Ssid)..."
        return [Math]::Max(1, [Math]::Ceiling(($c.NextConnectAt - $now).TotalSeconds))
    }
    $name = $null
    try {
        if ($isAdmin) { $name = Initialize-CampusProfile $Snap $cfg $c.Cred }
        else { $name = Get-SavedProfileName $Snap.Guid $cfg }
    }
    catch { Write-AgentLog "Profile check failed: $($_.Exception.Message)" }
    if (-not $name) {
        Set-Device 'disconnected' "No saved Windows profile for $($cfg.Ssid). Connect once from the Wi-Fi menu, or add the Wi-Fi password in the app."
        $c.NextConnectAt = $now.AddSeconds(30)
        return 15
    }
    $c.ConnectAttempts++
    $delays = @(3, 5, 10, 20, 30)
    $c.NextConnectAt = $now.AddSeconds($delays[[Math]::Min($c.ConnectAttempts - 1, $delays.Count - 1)])
    if ($c.ConnectAttempts -eq 5 -and (-not $c.NetworksBlocked -or $recent)) {
        Invoke-AdapterRestart $Snap 'five reconnect attempts failed'
        return 5
    }
    Set-Action "Connecting to '$name' (attempt $($c.ConnectAttempts), signal $($visible.SignalQuality)%)."
    $c.SelfActionUntil = $now.AddSeconds(10)
    $c.Recoveries++
    $code = [Wifix.Wlan]::Connect($Snap.Guid, $name)
    if ($code -ne 0) { $c.LastError = "WlanConnect error $code"; Write-AgentLog $c.LastError }
    Set-Device 'connecting' "Reconnecting to $($cfg.Ssid)..."
    return 1
}

function Invoke-AgentTick([string[]]$Reasons) {
    $c = $script:Ctx
    $now = [datetime]::UtcNow
    Read-AgentRequest
    Update-AgentInputs
    if ($now.Date -ne $c.StatsDay) { $c.StatsDay = $now.Date; $c.Drops = 0; $c.Recoveries = 0; $c.Logins = 0 }
    if ($Reasons -contains 'resume') {
        Write-AgentLog 'Resumed from sleep: checking the link now.'
        $c.NextProbeAt = $now; $c.NextConnectAt = $now.AddSeconds(2); $c.ConnectAttempts = 0; $c.LastScan = $utcMin
    }
    if ($c.Paused) {
        if ($c.LoginRequested) { $c.LoginRequested = $false; Set-Action 'Sign-in requested while paused: click Resume first.' }
        Set-Device 'paused' 'Paused: Wifix is not managing the connection.'
        return 15
    }

    $snap = Get-Snapshot $c.Config
    if ($snap.Guid -eq [guid]::Empty) {
        $c.LastScan = $utcMin; $c.NetworksAt = $utcMin
        Set-Device 'unavailable' 'No Wi-Fi adapter found (turned off in Device Manager, or driver missing).'
        if ($c.AdapterName -and ($now - $c.LastAdapterRestart).TotalMinutes -lt 3 -and $isAdmin) {
            try { Enable-NetAdapter -Name $c.AdapterName -Confirm:$false; Write-AgentLog "Re-enabled adapter '$($c.AdapterName)' after restart." } catch { }
        }
        return 10
    }
    $c.AdapterName = $snap.Name
    $c.Guid = $snap.Guid
    $blocked = $snap.LocationBlocked -or $c.NetworksBlocked
    if ($blocked -and -not $c.LocationBlocked) {
        Write-AgentLog 'Windows is hiding Wi-Fi names from desktop apps (Location permission is off). Working from the Wi-Fi event log instead; turn on Location for desktop apps for full detail.'
    }
    $c.LocationBlocked = $blocked
    if (-not $snap.RadioOn) { $c.WasCampus = $false; Reset-Association; Set-Device 'unavailable' 'Wi-Fi is turned off.'; return 15 }

    if ($snap.IfState -eq 1 -and -not $snap.Campus) {
        $otherName = if ($snap.Connection.Ssid) { $snap.Connection.Ssid } elseif ($snap.Connection.Profile) { $snap.Connection.Profile } else { 'another network' }
        if ($c.WasCampus) { Write-AgentLog "Switched to another network ($otherName)." }
        $c.WasCampus = $false
        Reset-Association
        $c.Ssid = $otherName
        Set-Device 'other' "Connected to $otherName, not campus Wi-Fi. Not managing."
        return 20
    }
    if ($snap.IfState -eq 1) { return (Invoke-ConnectedStep $snap $Reasons) }
    return (Invoke-DisconnectedStep $snap)
}

function Save-AgentStatus {
    $c = $script:Ctx
    $status = [ordered]@{
        version = $Version; agent_pid = $PID; admin = $isAdmin
        device = $c.Device; connectivity = $c.Connectivity; summary = $c.Summary
        ssid = $c.Ssid; bssid = $c.Bssid; signal = $c.Signal; adapter = $c.AdapterName; ip = $c.Ip
        portal = if ($c.PortalUri) { $c.PortalUri.AbsoluteUri } else { '' }
        login_state = $c.LoginState; login_detail = $c.LoginDetail
        paused = $c.Paused; last_action = $c.LastAction; last_error = $c.LastError; location_blocked = $c.LocationBlocked
        drops_today = $c.Drops; recoveries_today = $c.Recoveries; logins_today = $c.Logins
    }
    $json = $status | ConvertTo-Json -Compress
    $now = [datetime]::UtcNow
    if ($json -eq $c.LastStatusJson -and ($now - $c.LastStatusAt).TotalSeconds -lt 15) { return }
    $c.LastStatusJson = $json
    $c.LastStatusAt = $now
    $status['updated'] = $now.ToString('o')
    try { Write-TextAtomic $statusPath ($status | ConvertTo-Json) } catch { }
}

function Start-Agent {
    [void][IO.Directory]::CreateDirectory($dataDir)
    $mutex = [Threading.Mutex]::new($false, "Global\WifixAgent-$userSid")
    $held = $false
    try { $held = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (-not $held) { $mutex.Dispose(); return 0 }
    $subscriptions = [Collections.Generic.List[object]]::new()
    try {
        Initialize-Wlan
        $script:Ctx = New-AgentContext
        Update-AgentInputs
        Write-AgentLog "Wifix agent $Version started (admin: $isAdmin, SSID '$($script:Ctx.Config.Ssid)')."
        if (-not $isAdmin) { Write-AgentLog 'Running without admin rights: DHCP renew, adapter restart and Windows tuning are disabled.' }

        # Re-assert Windows tuning quietly (driver updates and feature updates reset some of it).
        if ($isAdmin) {
            try { foreach ($line in (Invoke-WindowsTuning $script:Ctx.Config)) { Write-AgentLog "Tuning: $line" } }
            catch { Write-AgentLog "Tuning check failed: $($_.Exception.Message)" }
        }

        # Event sources, so the loop reacts within a second instead of polling.
        $wlanQuery = [Diagnostics.Eventing.Reader.EventLogQuery]::new($wlanLog, [Diagnostics.Eventing.Reader.PathType]::LogName,
            '*[System[(EventID=8001 or EventID=8002 or EventID=8003)]]')
        $wlanWatcher = [Diagnostics.Eventing.Reader.EventLogWatcher]::new($wlanQuery)
        $subscriptions.Add($wlanWatcher)
        [void](Register-ObjectEvent -InputObject $wlanWatcher -EventName EventRecordWritten -SourceIdentifier 'cw.wlan')
        $wlanWatcher.Enabled = $true
        try {
            $powerQuery = [Diagnostics.Eventing.Reader.EventLogQuery]::new('System', [Diagnostics.Eventing.Reader.PathType]::LogName,
                "*[System[(Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1) or (Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=507)]]")
            $powerWatcher = [Diagnostics.Eventing.Reader.EventLogWatcher]::new($powerQuery)
            $subscriptions.Add($powerWatcher)
            [void](Register-ObjectEvent -InputObject $powerWatcher -EventName EventRecordWritten -SourceIdentifier 'cw.power')
            $powerWatcher.Enabled = $true
        }
        catch { Write-AgentLog "Resume events unavailable: $($_.Exception.Message)" }
        try { [void](Register-ObjectEvent -InputObject ([Net.NetworkInformation.NetworkChange]) -EventName NetworkAddressChanged -SourceIdentifier 'cw.net') }
        catch { Write-AgentLog "Address-change events unavailable: $($_.Exception.Message)" }
        foreach ($name in @('config.json', 'credentials.json', 'request.json')) {
            $fsw = [IO.FileSystemWatcher]::new($dataDir, $name)
            $fsw.NotifyFilter = [IO.NotifyFilters]'FileName, LastWrite'
            $subscriptions.Add($fsw)
            foreach ($evt in @('Changed', 'Created', 'Renamed')) {
                [void](Register-ObjectEvent -InputObject $fsw -EventName $evt -SourceIdentifier "cw.file.$name.$evt")
            }
            $fsw.EnableRaisingEvents = $true
        }

        $reasons = @('start')
        $errors = 0
        while ($true) {
            $sleep = 5
            try {
                $sleep = [int](@(Invoke-AgentTick $reasons) | Where-Object { $_ -is [ValueType] } | Select-Object -Last 1)
                if ($sleep -le 0) { $sleep = 5 }
                $errors = 0
            }
            catch {
                $errors++
                $script:Ctx.LastError = $_.Exception.Message
                Write-AgentLog "Agent error: $($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
                $sleep = [Math]::Min(30, 3 * $errors)
            }
            Save-AgentStatus
            $sleep = [Math]::Min(15, [Math]::Max(1, $sleep))
            $reasons = @('timer')
            $first = Wait-Event -Timeout $sleep
            if ($first) {
                Start-Sleep -Milliseconds 300     # let bursts of events arrive together
                $reasons = @(foreach ($e in @(Get-Event -ErrorAction SilentlyContinue)) {
                    $id = [string]$e.SourceIdentifier
                    if ($id -eq 'cw.wlan') {
                        $record = $e.SourceEventArgs.EventRecord
                        if ($record -and $record.Id -eq 8001) {
                            try {
                                [xml]$xml = $record.ToXml()
                                $ssid = ($xml.Event.EventData.Data | Where-Object Name -eq 'SSID').'#text'
                                if ($ssid -ceq $script:Ctx.Config.Ssid) { $script:Ctx.NewAssociation = $true }
                            }
                            catch { }
                        }
                        'wlan'
                    }
                    elseif ($id -eq 'cw.power') { 'resume' }
                    elseif ($id -eq 'cw.net') { 'network' }
                    elseif ($id -like 'cw.file.*') { 'request' }
                    Remove-Event -EventIdentifier $e.EventIdentifier -ErrorAction SilentlyContinue
                }) | Select-Object -Unique
                if (-not $reasons) { $reasons = @('timer') }
            }
        }
    }
    finally {
        foreach ($id in @(Get-EventSubscriber -ErrorAction SilentlyContinue | Where-Object SourceIdentifier -like 'cw.*')) {
            Unregister-Event -SubscriptionId $id.SubscriptionId -ErrorAction SilentlyContinue
        }
        foreach ($s in $subscriptions) { try { $s.Dispose() } catch { } }
        if ($held) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
}

# ---------------------------------------------------------------------------------------------
# Install / uninstall
# ---------------------------------------------------------------------------------------------
function Get-ReportPath([string]$Id) {
    if ($Id -notmatch '^[a-f0-9]{32}$') { throw 'Invalid run ID.' }
    Join-Path ([IO.Path]::GetTempPath()) "WifixSetup-$Id.txt"
}

function Invoke-SelfElevated([string]$Mode) {
    $id = [guid]::NewGuid().ToString('N')
    $report = Get-ReportPath $id
    $arguments = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, $Mode,
        '-ExpectedUserSid', $userSid, '-RunId', $id)
    if ($Purge) { $arguments += '-Purge' }
    $commandLine = ($arguments | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
    try {
        $process = Start-Process -FilePath $psExe -Verb RunAs -ArgumentList $commandLine -WindowStyle Hidden -Wait -PassThru
        if ([IO.File]::Exists($report)) { Write-Host ([IO.File]::ReadAllText($report)) }
        elseif ($process.ExitCode -ne 0) { Write-Host 'Setup failed during elevation.' }
        return $process.ExitCode
    }
    catch {
        Write-Host "Administrator approval was not given ($($_.Exception.Message))."
        return 1223
    }
    finally { if ([IO.File]::Exists($report)) { [IO.File]::Delete($report) } }
}

function Get-OwnedTask([string]$Path, [string]$Name) {
    try { $task = Get-ScheduledTask -TaskPath $Path -TaskName $Name -ErrorAction Stop }
    catch { return $null }
    if ($task.Principal.UserId -eq $userSid) { return $task }
    try {
        $sid = ([Security.Principal.NTAccount]::new($task.Principal.UserId)).Translate([Security.Principal.SecurityIdentifier]).Value
        if ($sid -eq $userSid) { return $task }
    }
    catch { }
    return $null
}

function Remove-LegacyInstall {
    $legacy = Get-OwnedTask '\' $legacyTaskName
    if ($legacy) {
        if ($legacy.State -eq 'Running') { Stop-ScheduledTask -InputObject $legacy | Out-Null }
        Unregister-ScheduledTask -InputObject $legacy -Confirm:$false | Out-Null
        Write-Out "Removed the old 'CampusWifiWatchdog' task."
    }
    if ([IO.Directory]::Exists($legacyDir)) {
        Remove-Item -LiteralPath $legacyDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Out "Removed the old watchdog files from $legacyDir."
    }
    $oldHistory = Join-Path $previousDataDir 'recovery.json'
    if ([IO.File]::Exists($oldHistory)) { [IO.File]::Delete($oldHistory) }
}

function Move-PreviousVersion {
    # Releases up to 3.1 were installed as "CampusWifi": stop that agent and carry its settings,
    # saved password and Windows-settings backup over, so nothing has to be re-entered or is lost on uninstall.
    $old = Get-OwnedTask $previousTaskPath $taskName
    if ($old) {
        if ($old.State -eq 'Running') { Stop-ScheduledTask -InputObject $old | Out-Null }
        Unregister-ScheduledTask -InputObject $old -Confirm:$false | Out-Null
        Write-Out 'Removed the previous version (CampusWifi) background task.'
    }
    try {
        $scheduler = New-Object -ComObject Schedule.Service; $scheduler.Connect()
        $folder = $scheduler.GetFolder('\CampusWifi')
        if ($folder.GetTasks(1).Count -eq 0) { $scheduler.GetFolder('\').DeleteFolder('CampusWifi', 0) }
    }
    catch { }
    $moved = 0
    if ([IO.Directory]::Exists($previousDataDir)) {
        [void][IO.Directory]::CreateDirectory($dataDir)
        foreach ($file in @('config.json', 'credentials.json')) {
            $from = Join-Path $previousDataDir $file
            $to = Join-Path $dataDir $file
            if ([IO.File]::Exists($from) -and -not [IO.File]::Exists($to)) { Copy-Item -LiteralPath $from -Destination $to; $moved++ }
        }
    }
    if ($moved) { Write-Out 'Moved your settings and saved password over from the previous version.' }
    if ([IO.File]::Exists($previousBackupPath) -and -not [IO.File]::Exists($backupPath)) {
        [void][IO.Directory]::CreateDirectory($backupDir)
        Copy-Item -LiteralPath $previousBackupPath -Destination $backupPath
        Write-Out 'Kept the backup of your original Windows settings from the previous version.'
    }
}

function Remove-PreviousFiles {
    foreach ($dir in @($previousProgramDir, $previousDataDir)) {
        if ([IO.Directory]::Exists($dir)) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ([IO.File]::Exists($previousBackupPath) -and [IO.File]::Exists($backupPath)) { [IO.File]::Delete($previousBackupPath) }
    if ([IO.Directory]::Exists($previousBackupDir) -and -not @(Get-ChildItem -LiteralPath $previousBackupDir -Force -ErrorAction SilentlyContinue).Count) {
        Remove-Item -LiteralPath $previousBackupDir -Force -ErrorAction SilentlyContinue
    }
    $oldLink = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)) $previousShortcut
    if ([IO.File]::Exists($oldLink)) { [IO.File]::Delete($oldLink) }
}

function Get-TaskXml {
    $esc = { param($v) [Security.SecurityElement]::Escape($v) }
    $arguments = '-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File ' +
        (ConvertTo-NativeArgument $installedEngine) + ' -Agent'
    $wlanQuery = "<QueryList><Query Id='0' Path='$wlanLog'><Select Path='$wlanLog'>*[System[(EventID=8001 or EventID=8003)]]</Select></Query></QueryList>"
    $resumeQuery = "<QueryList><Query Id='0' Path='System'><Select Path='System'>*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]</Select></Query></QueryList>"
    @"
<Task version="1.4" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Wifix ${Version}: NetworkManager-style Wi-Fi and captive portal agent</Description>
  </RegistrationInfo>
  <Triggers>
    <LogonTrigger><UserId>$userSid</UserId></LogonTrigger>
    <EventTrigger><Subscription>$(& $esc $wlanQuery)</Subscription></EventTrigger>
    <EventTrigger><Subscription>$(& $esc $resumeQuery)</Subscription></EventTrigger>
  </Triggers>
  <Principals>
    <Principal id="CampusUser">
      <UserId>$userSid</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <StartWhenAvailable>true</StartWhenAvailable>
    <AllowHardTerminate>true</AllowHardTerminate>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <Priority>5</Priority>
    <IdleSettings><StopOnIdleEnd>false</StopOnIdleEnd><RestartOnIdle>false</RestartOnIdle></IdleSettings>
    <RestartOnFailure><Interval>PT1M</Interval><Count>99</Count></RestartOnFailure>
  </Settings>
  <Actions Context="CampusUser">
    <Exec>
      <Command>$(& $esc $psExe)</Command>
      <Arguments>$(& $esc $arguments)</Arguments>
      <WorkingDirectory>$(& $esc $programDir)</WorkingDirectory>
    </Exec>
  </Actions>
</Task>
"@
}

function New-AppShortcut {
    $programs = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
    $link = Join-Path $programs 'Wifix.lnk'
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($link)
    $shortcut.TargetPath = $psExe
    $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File ' + (ConvertTo-NativeArgument $installedApp)
    $shortcut.WorkingDirectory = $programDir
    $shortcut.IconLocation = (Join-Path $systemDir 'shell32.dll') + ',18'
    $shortcut.Description = 'Wifix status and settings'
    $shortcut.Save()
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    return $link
}

function Assert-SameUser {
    if ($ExpectedUserSid -and $ExpectedUserSid -ne $userSid) {
        throw 'The administrator prompt switched to a different Windows account. Sign in with an administrator account and run setup from it, so settings and the agent belong to the same user.'
    }
}

function Invoke-Install {
    if (-not $isAdmin) { return (Invoke-SelfElevated '-Install') }
    Assert-SameUser
    Write-Out "Wifix $Version setup"
    [void][IO.Directory]::CreateDirectory($dataDir)
    Move-PreviousVersion
    Import-LegacyConfig
    $config = Get-Config
    Remove-LegacyInstall
    Remove-PreviousFiles

    # 1. Files (Program Files: only administrators can change what the elevated agent runs)
    [void][IO.Directory]::CreateDirectory($programDir)
    foreach ($file in @('Wifix.ps1', 'WifixApp.ps1', 'README.md')) {
        $src = Join-Path $PSScriptRoot $file
        $dst = Join-Path $programDir $file
        if ([IO.File]::Exists($src) -and $src -ne $dst) { Copy-Item -LiteralPath $src -Destination $dst -Force }
        if ([IO.File]::Exists($dst)) { Unblock-File -LiteralPath $dst -ErrorAction SilentlyContinue }
    }
    if (-not [IO.File]::Exists($installedEngine)) { throw "Could not copy the agent to $programDir." }
    Write-Out "Installed files in $programDir"

    # 2. Saved Wi-Fi profile
    Initialize-Wlan
    $snap = Get-Snapshot $config
    if ($snap.Guid -eq [guid]::Empty) { Write-Out 'No Wi-Fi adapter found right now; the agent will wait for one.' }
    else {
        try {
            $name = Initialize-CampusProfile $snap $config (Get-SavedCredential)
            if ($name) { Write-Out "Windows Wi-Fi profile: $name" }
            else { Write-Out "No Windows profile for '$($config.Ssid)' yet. It is created automatically when the network is in range (open networks), or connect once from the Wi-Fi menu." }
        }
        catch { Write-Out "Could not prepare the Wi-Fi profile: $($_.Exception.Message)" }
    }

    # 3. Windows tuning (NetworkManager-like link behaviour)
    foreach ($line in (Invoke-WindowsTuning $config -AllowRestart)) { Write-Out "  - $line" }

    # 4. Background agent
    $existing = Get-OwnedTask $taskPath $taskName
    if ($existing -and $existing.State -eq 'Running') { Stop-ScheduledTask -InputObject $existing | Out-Null }
    $null = Register-ScheduledTask -TaskPath $taskPath -TaskName $taskName -Xml (Get-TaskXml) -Force
    Start-ScheduledTask -TaskPath $taskPath -TaskName $taskName | Out-Null
    Write-Out 'Background agent registered (starts at sign-in, on Wi-Fi events and on resume) and started.'

    try { $link = New-AppShortcut; Write-Out "Start menu shortcut: $link" } catch { Write-Out "Could not create the Start menu shortcut: $($_.Exception.Message)" }
    Write-Out 'Setup complete.'
    return 0
}

function Invoke-Uninstall {
    if (-not $isAdmin) { return (Invoke-SelfElevated '-Uninstall') }
    Assert-SameUser
    Write-Out "Removing Wifix $Version"
    $task = Get-OwnedTask $taskPath $taskName
    if ($task) {
        if ($task.State -eq 'Running') { Stop-ScheduledTask -InputObject $task | Out-Null }
        Unregister-ScheduledTask -InputObject $task -Confirm:$false | Out-Null
        Write-Out 'Removed the background agent task.'
    }
    try { $folder = (New-Object -ComObject Schedule.Service); $folder.Connect(); $f = $folder.GetFolder('\Wifix'); if ($f.GetTasks(1).Count -eq 0) { $folder.GetFolder('\').DeleteFolder('Wifix', 0) } } catch { }
    Move-PreviousVersion
    Remove-LegacyInstall
    Remove-PreviousFiles
    if ([IO.File]::Exists($backupPath)) {
        foreach ($line in (Invoke-WindowsTuning (Get-Config) -Restore -AllowRestart)) { Write-Out "  - $line" }
        Write-Out 'Windows settings restored to what they were before Wifix.'
    }
    else { Write-Out 'No recorded Windows changes to undo.' }
    $link = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)) 'Wifix.lnk'
    if ([IO.File]::Exists($link)) { [IO.File]::Delete($link) }
    if ([IO.Directory]::Exists($programDir)) {
        Remove-Item -LiteralPath $programDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Out "Removed $programDir"
    }
    if ($Purge -and [IO.Directory]::Exists($dataDir)) {
        Remove-Item -LiteralPath $dataDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Out "Removed settings, saved credentials and logs ($dataDir)."
    }
    elseif ([IO.Directory]::Exists($dataDir)) { Write-Out "Kept your settings and logs in $dataDir (use -Purge to delete them)." }
    Write-Out 'Uninstall complete. The Windows Wi-Fi profile itself was kept.'
    return 0
}

# ---------------------------------------------------------------------------------------------
# Client commands for the app
# ---------------------------------------------------------------------------------------------
function Send-AgentRequest([string]$Action) {
    [void][IO.Directory]::CreateDirectory($dataDir)
    Write-TextAtomic $requestPath (@{ action = $Action; at = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress)
    $status = $null
    try { $status = Read-JsonFile $statusPath } catch { }
    $alive = $status -and $status.updated -and ([datetime]::UtcNow - [datetime]::Parse($status.updated).ToUniversalTime()).TotalSeconds -lt 60
    if ($alive) { Write-Host "Sent '$Action' to the agent." ; return 0 }
    Write-Host "Request saved, but the agent does not seem to be running. Install it first."
    return 2
}

function Invoke-ListNetworks {
    Initialize-Wlan
    $config = Get-Config
    $snap = Get-Snapshot $config
    if ($snap.Guid -eq [guid]::Empty) { [Console]::Out.WriteLine('{"adapter":"","connected":"","networks":[]}'); return 0 }
    [void][Wifix.Wlan]::Scan($snap.Guid)
    Start-Sleep -Milliseconds 2500
    $found = @()
    try { $found = @(Get-VisibleNetworks $snap.Guid) }
    catch {
        if ([Wifix.Wlan]::LastError -eq 5) {
            $connectedName = if ($snap.Connection) { "$($snap.Connection.Ssid)$(if (-not $snap.Connection.Ssid) { $snap.Connection.Profile })" } else { '' }
            [Console]::Out.WriteLine((@{ adapter = $snap.Name; connected = $connectedName; networks = @(); error = 'location' } | ConvertTo-Json -Compress))
            return 0
        }
        throw
    }
    $list = @($found | ForEach-Object {
        [ordered]@{ ssid = $_.Ssid; signal = $_.SignalQuality; secured = $_.Secured; auth = $_.Auth; saved = [bool]$_.Profile }
    })
    $connected = if ($snap.Connection) { $snap.Connection.Ssid } else { '' }
    [Console]::Out.WriteLine((@{ adapter = $snap.Name; connected = $connected; networks = $list } | ConvertTo-Json -Depth 4 -Compress))
    return 0
}

# ---------------------------------------------------------------------------------------------
# Diagnostics (nmcli general / device show / connection show, in one report)
# ---------------------------------------------------------------------------------------------
function Write-Row([string]$Label, [string]$Value, [string]$Mark = '') {
    $prefix = switch ($Mark) { 'ok' { '[ OK ]' } 'bad' { '[FAIL]' } 'warn' { '[WARN]' } default { '      ' } }
    Write-Out ('{0} {1,-22} {2}' -f $prefix, $Label, $Value)
}

function Invoke-Doctor {
    Write-Out "Wifix $Version diagnostics | Windows $([Environment]::OSVersion.Version) | PowerShell $($PSVersionTable.PSVersion) | admin: $isAdmin"
    Write-Out ''
    $config = Get-Config
    $cred = Get-SavedCredential
    Write-Out '-- Settings'
    Write-Row 'Campus SSID' $config.Ssid
    Write-Row 'Portal mode' $config.Portal.Mode
    Write-Row 'Portal username' $(if ($cred -and $cred.Username) { $cred.Username } else { '(none saved)' }) $(if ($cred -and $cred.Username) { 'ok' } else { 'warn' })
    Write-Row 'Connectivity check' $config.ProbeUri.AbsoluteUri

    Write-Out ''
    Write-Out '-- Agent'
    $task = Get-OwnedTask $taskPath $taskName
    if ($task) {
        $info = Get-ScheduledTaskInfo -InputObject $task -ErrorAction SilentlyContinue
        Write-Row 'Scheduled task' ("{0} (last result 0x{1:X8})" -f $task.State, [uint32]$info.LastTaskResult) $(if ($task.State -eq 'Running') { 'ok' } else { 'bad' })
    }
    else { Write-Row 'Scheduled task' 'not installed' 'bad' }
    if (Get-OwnedTask '\' $legacyTaskName) { Write-Row 'Older watchdog' 'still installed (run setup to remove it)' 'warn' }
    if ((Get-OwnedTask $previousTaskPath $taskName) -or [IO.Directory]::Exists($previousProgramDir)) { Write-Row 'Previous version' 'CampusWifi is still installed (run setup to replace it)' 'warn' }
    $status = $null
    try { $status = Read-JsonFile $statusPath } catch { }
    if ($status -and $status.updated) {
        $age = ([datetime]::UtcNow - [datetime]::Parse($status.updated).ToUniversalTime()).TotalSeconds
        Write-Row 'Agent heartbeat' ('{0:n0} s ago: {1}' -f $age, $status.summary) $(if ($age -lt 60) { 'ok' } else { 'bad' })
        Write-Row 'Today' "drops $($status.drops_today), recoveries $($status.recoveries_today), portal sign-ins $($status.logins_today)"
    }
    else { Write-Row 'Agent heartbeat' 'no status yet' 'warn' }

    Write-Out ''
    Write-Out '-- Device'
    Initialize-Wlan
    $snap = Get-Snapshot $config
    if ($snap.Guid -eq [guid]::Empty) { Write-Row 'Wi-Fi adapter' 'not found' 'bad' }
    else {
        $net = $snap.Adapter.Net
        Write-Row 'Wi-Fi adapter' "$($snap.Name): $($snap.Description)" 'ok'
        if ($net) { Write-Row 'Driver' "$($net.DriverVersion) ($($net.DriverDate))" }
        $stateNames = @{ 0 = 'not ready'; 1 = 'connected'; 2 = 'ad hoc'; 3 = 'disconnecting'; 4 = 'disconnected'; 5 = 'associating'; 6 = 'discovering'; 7 = 'authenticating' }
        Write-Row 'Radio' $(if ($snap.RadioOn) { 'on' } else { 'off' }) $(if ($snap.RadioOn) { 'ok' } else { 'bad' })
        $locationOk = $true
        try { [void][Wifix.Wlan]::Networks($snap.Guid) } catch { if ([Wifix.Wlan]::LastError -eq 5) { $locationOk = $false } }
        if ($snap.LocationBlocked) { $locationOk = $false }
        if ($locationOk) { Write-Row 'Location access' 'allowed (Wi-Fi names and network list visible)' 'ok' }
        else { Write-Row 'Location access' 'OFF: Windows hides Wi-Fi names and nearby networks from desktop apps. Fallback mode works; for full detail turn on Settings > Privacy & security > Location > Location services AND "Let desktop apps access your location", then reboot.' 'warn' }
        Write-Row 'State' $stateNames[$snap.IfState]
        if ($snap.Connection) {
            $phy = @{ 4 = '802.11a'; 5 = '802.11b'; 6 = '802.11g'; 7 = '802.11n'; 8 = '802.11ac'; 10 = '802.11ax'; 11 = '802.11be' }
            Write-Row 'Network' "$($snap.Connection.Ssid) (profile $($snap.Connection.Profile))" $(if ($snap.Campus) { 'ok' } else { 'warn' })
            if ($snap.Connection.Bssid) { Write-Row 'Access point' ("{0}, signal {1}%, {2}, {3:n0} Mbps" -f $snap.Connection.Bssid, $snap.Connection.SignalQuality, $phy[$snap.Connection.PhyType], ($snap.Connection.RxRateKbps / 1000)) }
            else { Write-Row 'Access point' 'hidden by Windows (Location access is off)' }
        }
        $profileName = Get-SavedProfileName $snap.Guid $config
        if ($profileName) {
            $ps = Get-ProfileSettings $snap.Guid $profileName
            Write-Row 'Saved profile' $profileName 'ok'
            Write-Row '  connect mode' $ps.ConnectionMode $(if ($ps.ConnectionMode -eq 'auto') { 'ok' } else { 'warn' })
            Write-Row '  auto-switch' $ps.AutoSwitch $(if ($ps.AutoSwitch -eq 'false') { 'ok' } else { 'warn' })
            Write-Row '  random MAC' $ps.MacRandomization $(if ($ps.MacRandomization -eq 'false') { 'ok' } else { 'warn' })
        }
        else { Write-Row 'Saved profile' "none for $($config.Ssid)" 'warn' }

        $active = Get-ActivePowerScheme
        if ($active) {
            $pv = Get-PowerValues $active
            if ($pv) { Write-Row 'Wi-Fi power saving' "plugged in $($pv.Ac), battery $($pv.Dc) (0 = max performance)" $(if ($pv.Ac -eq 0 -and $pv.Dc -eq 0) { 'ok' } else { 'warn' }) }
        }
        if ($snap.Name) {
            try {
                $pm = Get-NetAdapterPowerManagement -Name $snap.Name -ErrorAction Stop
                if ($pm.PSObject.Properties['AllowComputerToTurnOffDevice']) {
                    Write-Row 'Adapter power-off' $pm.AllowComputerToTurnOffDevice $(if ($pm.AllowComputerToTurnOffDevice -ne 'Enabled') { 'ok' } else { 'warn' })
                }
            }
            catch { }
            foreach ($prop in @(Get-NetAdapterAdvancedProperty -Name $snap.Name -ErrorAction SilentlyContinue)) {
                foreach ($rule in $advancedRules) { if ($prop.DisplayName -match $rule.Name) { Write-Row $prop.DisplayName $prop.DisplayValue } }
            }
        }
        if ($snap.Campus) {
            Write-Row 'IP address' $((@($snap.Addresses) | ForEach-Object { $_.ToString() }) -join ', ') $(if ($snap.Addresses.Count) { 'ok' } else { 'bad' })
            try {
                $ipc = Get-NetIPConfiguration -InterfaceIndex $snap.IfIndex -ErrorAction Stop
                Write-Row 'Gateway' ((@($ipc.IPv4DefaultGateway.NextHop) + @($ipc.IPv6DefaultGateway.NextHop) | Where-Object { $_ }) -join ', ')
                Write-Row 'DNS' ((@($ipc.DNSServer.ServerAddresses) | Where-Object { $_ }) -join ', ')
            }
            catch { }
        }
    }

    Write-Out ''
    Write-Out '-- Connectivity'
    if ($snap.Campus -and $snap.Addresses.Count) {
        $v = Get-Connectivity $snap $config -Thorough
        Write-Row 'Primary check' "$($v.Primary.Status) | $($v.Primary.Detail)" $(if ($v.Primary.Status -eq 'PASS') { 'ok' } else { 'warn' })
        Write-Row 'Firefox check' "$($v.Fallback.Status) | $($v.Fallback.Detail)"
        Write-Row 'TCP 443' "$($v.Tcp.Status) | $($v.Tcp.Detail)"
        Write-Row 'Verdict' $v.State $(if ($v.State -eq 'FULL') { 'ok' } elseif ($v.State -eq 'PORTAL') { 'warn' } else { 'bad' })
        if ($v.State -eq 'PORTAL' -and $v.PortalUri) {
            Write-Row 'Portal address' $v.PortalUri.AbsoluteUri
            try {
                $page = Get-PortalPage $snap $config $(if ($config.Portal.LoginUrl) { $config.Portal.LoginUrl } else { $v.PortalUri })
                $kind = Get-PortalKind $page $config
                $form = Find-LoginForm $page.Body $page.Url $config
                $formText = if ($form) { "form '$($form.Kind)' -> $($form.Action.GetLeftPart([UriPartial]::Path)), user field '$($form.UserField)', password field '$($form.PassField)'" } else { 'no HTML form' }
                Write-Row 'Portal type' "$kind; $formText" $(if ($kind -ne 'unknown') { 'ok' } else { 'warn' })
            }
            catch { Write-Row 'Portal type' "could not read: $($_.Exception.Message)" 'warn' }
        }
    }
    else { Write-Row 'Checks' 'skipped: not connected to campus Wi-Fi with an IP address' }

    Write-Out ''
    Write-Out '-- Disconnects in the last 24 h (Windows WLAN log)'
    try {
        $drops = @(Get-WinEvent -FilterHashtable @{ LogName = $wlanLog; Id = 8003; StartTime = (Get-Date).AddDays(-1) } -ErrorAction Stop | ForEach-Object {
            [xml]$xml = $_.ToXml()
            $data = @{}
            foreach ($field in $xml.Event.EventData.Data) { $data[[string]$field.Name] = [string]$field.'#text' }
            if ($data['SSID'] -ceq $config.Ssid -or (Test-ProfileName $data['ProfileName'] $config.ProfileName)) { $data['Reason'] }
        })
        if (-not $drops.Count) { Write-Row 'Disconnects' 'none' 'ok' }
        else { $drops | Group-Object | Sort-Object Count -Descending | Select-Object -First 6 | ForEach-Object { Write-Row ("{0} x" -f $_.Count) $_.Name } }
    }
    catch { Write-Row 'Disconnects' 'none recorded' }

    Write-Out ''
    Write-Out '-- Recent agent log'
    if ([IO.File]::Exists($logPath)) { Get-Content -LiteralPath $logPath -Tail 15 -Encoding UTF8 | ForEach-Object { Write-Out "   $_" } }
    else { Write-Out '   (no log yet)' }
    return 0
}

# ---------------------------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------------------------
$exitCode = 1
try {
    switch ($PSCmdlet.ParameterSetName) {
        'Agent' { $exitCode = Start-Agent }
        'Install' { $exitCode = Invoke-Install }
        'Uninstall' { $exitCode = Invoke-Uninstall }
        'LoginNow' { $exitCode = Send-AgentRequest 'login' }
        'Reconnect' { $exitCode = Send-AgentRequest 'reconnect' }
        'Pause' { $exitCode = Send-AgentRequest 'pause' }
        'Resume' { $exitCode = Send-AgentRequest 'resume' }
        'ListNetworks' { $exitCode = Invoke-ListNetworks }
        default { $exitCode = Invoke-Doctor }
    }
}
catch {
    $text = "Wifix: $($_.Exception.Message)"
    Write-Out $text
    if ($Agent) { Write-AgentLog "Fatal: $($_.Exception.Message)" }
}
finally {
    if ($RunId) {
        try {
            $stream = [IO.File]::Open((Get-ReportPath $RunId), [IO.FileMode]::CreateNew)
            try {
                $buffer = [Text.Encoding]::UTF8.GetBytes(($messages -join [Environment]::NewLine))
                $stream.Write($buffer, 0, $buffer.Length)
            }
            finally { $stream.Dispose() }
        }
        catch { }
    }
}
$final = @($exitCode) | Where-Object { $_ -is [int] -or $_ -is [long] } | Select-Object -Last 1
if ($null -eq $final) { $final = 1 }
exit ([int]$final)
