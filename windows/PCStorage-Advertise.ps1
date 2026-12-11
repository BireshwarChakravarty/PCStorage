<#
.SYNOPSIS
    Advertises this PC's Windows file sharing (SMB) over Bonjour / mDNS so a Mac
    can find it automatically (Finder sidebar "Network" and the PC Storage app).

.DESCRIPTION
    Windows does not advertise SMB over Bonjour by itself. Windows 10 (1903+) and
    Windows 11 include a built-in mDNS responder with the DnsServiceRegister API,
    so no extra software (like Apple's Bonjour for Windows) is needed.

    Registrations live only as long as this process, so the setup script installs it
    as a scheduled task that starts with Windows (as SYSTEM) and restarts on failure.

    Pure ASCII on purpose (Windows PowerShell 5.1).
#>
$ErrorActionPreference = 'Stop'

$appDir = Join-Path $env:ProgramData 'PCStorage'
if (-not (Test-Path $appDir)) { New-Item -ItemType Directory -Path $appDir -Force | Out-Null }
$logPath = Join-Path $appDir 'advertise.log'

function Write-Log([string]$Message) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message
    try {
        if ((Test-Path $logPath) -and ((Get-Item $logPath).Length -gt 256KB)) { Remove-Item $logPath -Force }
        Add-Content -Path $logPath -Value $line -Encoding UTF8
    } catch { }
}

$source = @'
using System;
using System.Runtime.InteropServices;

public static class PcsDnsSd
{
    [StructLayout(LayoutKind.Sequential)]
    public struct DNS_SERVICE_REGISTER_REQUEST
    {
        public uint Version;                    // DNS_QUERY_REQUEST_VERSION1 = 1
        public uint InterfaceIndex;             // 0 = all interfaces
        public IntPtr pServiceInstance;         // PDNS_SERVICE_INSTANCE
        public IntPtr pRegisterCompletionCallback;
        public IntPtr pQueryContext;
        public IntPtr hCredentials;
        public int unicastEnabled;              // BOOL
    }

    [UnmanagedFunctionPointer(CallingConvention.StdCall)]
    public delegate void RegisterComplete(uint status, IntPtr context, IntPtr instance);

    [DllImport("dnsapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
    private static extern IntPtr DnsServiceConstructInstance(
        string pServiceName,
        string pHostName,
        IntPtr pIp4,
        IntPtr pIp6,
        ushort wPort,
        ushort wPriority,
        ushort wWeight,
        uint dwPropertiesCount,
        [MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.LPWStr)] string[] keys,
        [MarshalAs(UnmanagedType.LPArray, ArraySubType = UnmanagedType.LPWStr)] string[] values);

    [DllImport("dnsapi.dll", ExactSpelling = true)]
    private static extern uint DnsServiceRegister(IntPtr pRequest, IntPtr pCancel);

    private const uint DNS_REQUEST_PENDING = 9506;

    // Kept in static fields so the garbage collector never frees memory the OS still uses.
    private static readonly RegisterComplete Callback = OnComplete;
    private static readonly System.Collections.Generic.List<IntPtr> Instances = new System.Collections.Generic.List<IntPtr>();
    private static readonly System.Collections.Generic.List<IntPtr> Requests = new System.Collections.Generic.List<IntPtr>();
    private static readonly System.Collections.Concurrent.ConcurrentQueue<string> Events = new System.Collections.Concurrent.ConcurrentQueue<string>();

    private static void OnComplete(uint status, IntPtr context, IntPtr instance)
    {
        Events.Enqueue("registration " + context.ToInt64() + " completed with status " + status + (status == 0 ? " (ok)" : " (error)"));
    }

    public static string NextEvent()
    {
        string e;
        return Events.TryDequeue(out e) ? e : null;
    }

    // Returns 0 when the request was accepted (completion arrives via NextEvent).
    public static uint Register(int id, string instanceName, string serviceType, string hostName, ushort port, string[] keys, string[] values)
    {
        string fullName = instanceName + "." + serviceType + ".local";
        string fullHost = hostName + ".local";
        uint count = keys == null ? 0u : (uint)keys.Length;
        IntPtr instance = DnsServiceConstructInstance(fullName, fullHost, IntPtr.Zero, IntPtr.Zero, port, 0, 0, count, keys, values);
        if (instance == IntPtr.Zero) { return 0xFFFFFFFF; }

        DNS_SERVICE_REGISTER_REQUEST request = new DNS_SERVICE_REGISTER_REQUEST();
        request.Version = 1;
        request.InterfaceIndex = 0;
        request.pServiceInstance = instance;
        request.pRegisterCompletionCallback = Marshal.GetFunctionPointerForDelegate(Callback);
        request.pQueryContext = new IntPtr(id);
        request.hCredentials = IntPtr.Zero;
        request.unicastEnabled = 0;

        // The request lives in unmanaged memory for the life of the process, because the
        // OS may refer to it after DnsServiceRegister returns.
        IntPtr pRequest = Marshal.AllocHGlobal(Marshal.SizeOf(typeof(DNS_SERVICE_REGISTER_REQUEST)));
        Marshal.StructureToPtr(request, pRequest, false);
        uint result = DnsServiceRegister(pRequest, IntPtr.Zero);
        Instances.Add(instance);
        Requests.Add(pRequest);
        return result == DNS_REQUEST_PENDING ? 0u : result;
    }
}
'@

try {
    Add-Type -TypeDefinition $source -Language CSharp
} catch {
    Write-Log "Could not load the Windows DNS-SD API: $($_.Exception.Message)"
    exit 1
}

$hostName = [System.Net.Dns]::GetHostName()
Write-Log "Starting. Advertising '$hostName' (SMB on port 445)."

# 1) The file-sharing service itself. This is what Finder and the Mac app browse for.
$r1 = [PcsDnsSd]::Register(1, $hostName, '_smb._tcp', $hostName, 445, $null, $null)
if ($r1 -ne 0) { Write-Log "SMB advertisement failed to start (code $r1)." } else { Write-Log 'SMB advertisement requested.' }

# 2) Optional: device info so Finder shows a server icon instead of a generic one.
#    The port of this record is not used; some Windows builds reject port 0.
$r2 = [PcsDnsSd]::Register(2, $hostName, '_device-info._tcp', $hostName, 0, [string[]]@('model'), [string[]]@('RackMac'))
if ($r2 -ne 0) {
    $r2 = [PcsDnsSd]::Register(3, $hostName, '_device-info._tcp', $hostName, 445, [string[]]@('model'), [string[]]@('RackMac'))
}
if ($r2 -ne 0) { Write-Log "Device-info advertisement not started (code $r2); harmless (only affects the icon)." }

# Keep the process alive: registrations end when it exits.
while ($true) {
    $e = [PcsDnsSd]::NextEvent()
    while ($null -ne $e) { Write-Log $e; $e = [PcsDnsSd]::NextEvent() }
    Start-Sleep -Seconds 5
}
