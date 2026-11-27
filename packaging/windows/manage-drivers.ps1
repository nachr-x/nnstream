param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("InstallZakoVDD", "UninstallZakoVDD", "InstallViGEmBus", "ConfigureFirewall", "RemoveFirewall")]
    [string]$Action,

    [Parameter(Mandatory = $false)]
    [string]$InstallDir = $PSScriptRoot
)

$ErrorActionPreference = "Stop"

$LogDir = Join-Path $env:ProgramData "nnStream"
if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
}
$LogFile = Join-Path $LogDir "installer.log"

function Write-Log {
    param([string]$Message)
    $ts = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    $line = "[$ts] [$Action] $Message"
    # Never use Write-Output here: in PowerShell stdout pollutes caller function return values.
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
}

function Select-BestGpuFriendlyName {
    try {
        $gpus = Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop
    } catch {
        Write-Log "Win32_VideoController query failed: $($_.Exception.Message); falling back to 'default'"
        return "default"
    }

    $candidates = @()
    foreach ($g in $gpus) {
        $name = [string]$g.Name
        $pnp  = [string]$g.PNPDeviceID
        if ([string]::IsNullOrWhiteSpace($name)) { continue }

        # Skip software, basic, and virtual display adapters.
        if ($name -match 'Microsoft Basic|Remote Display|Parsec|Zako|Virtual|VDD|IddSample|Meta|Oray|GameViewer|QEMU|Red Hat|VMware|VirtualBox|Citrix|DameWare') {
            continue
        }
        if ($pnp -notmatch '^PCI\\') {
            continue
        }

        $score = 0
        $isNvidia = ($pnp -match 'VEN_10DE') -or ($name -match 'NVIDIA')
        $isAmd    = ($pnp -match 'VEN_1002') -or ($name -match 'AMD|Radeon')
        $isIntel  = ($pnp -match 'VEN_8086') -or ($name -match 'Intel')

        # Known NVIDIA MX-series GPUs physically lack NVENC; deprioritize below Intel/AMD iGPU.
        $isNonNvencMx = $isNvidia -and ($name -match 'GeForce MX(110|130|150|230|250|330|350|450|550)\b')

        if ($isNonNvencMx) {
            $score += 10
        } elseif ($isNvidia -or $isAmd) {
            $score += 100
        } elseif ($isIntel) {
            if ($name -match '\bArc\b') {
                $score += 95
            } else {
                $score += 60
            }
        } else {
            $score += 20
        }

        [int64]$vramBytes = 0
        if ($g.AdapterRAM) { $vramBytes = [int64]$g.AdapterRAM }
        if ($vramBytes -ge 2147483648) { $score += 15 }

        $candidates += [PSCustomObject]@{
            Name  = $name.Trim()
            Score = $score
            Vram  = $vramBytes
        }
    }

    if ($candidates.Count -eq 0) {
        Write-Log "No PCI hardware GPU detected; using 'default'"
        return "default"
    }

    $best = $candidates | Sort-Object -Property Score, Vram -Descending | Select-Object -First 1
    Write-Log ("Selected ZakoVDD GPU binding: '{0}' (score={1}, candidates={2})" -f $best.Name, $best.Score, $candidates.Count)
    return $best.Name
}

function Add-CatalogCertToTrustedStores {
    param([string]$CatPath)

    if (-not (Test-Path $CatPath)) {
        throw "Catalog file not found: $CatPath"
    }
    $sig = Get-AuthenticodeSignature -FilePath $CatPath
    if (-not $sig -or -not $sig.SignerCertificate) {
        throw "No signer certificate found in $CatPath"
    }
    $cert = $sig.SignerCertificate
    Write-Log ("ZakoVDD catalog signer: Subject='{0}', Thumbprint={1}" -f $cert.Subject, $cert.Thumbprint)

    foreach ($storeName in @("Root", "TrustedPublisher")) {
        $store = New-Object System.Security.Cryptography.X509Certificates.X509Store($storeName, "LocalMachine")
        try {
            $store.Open([System.Security.Cryptography.X509Certificates.OpenFlags]::ReadWrite)
            $existing = $store.Certificates.Find(
                [System.Security.Cryptography.X509Certificates.X509FindType]::FindByThumbprint,
                $cert.Thumbprint,
                $false
            )
            if ($existing.Count -eq 0) {
                $store.Add($cert)
                Write-Log "Imported ZakoVDD certificate into LocalMachine\$storeName"
            } else {
                Write-Log "ZakoVDD certificate already present in LocalMachine\$storeName"
            }
        } finally {
            $store.Close()
        }
    }
}

function Ensure-RootDeviceHelperType {
    if ("NNStream.RootDeviceInstaller" -as [type]) {
        return
    }
    Add-Type -TypeDefinition @"
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

namespace NNStream {
    public static class RootDeviceInstaller {
        private const int MAX_CLASS_NAME_LEN = 32;
        private const uint DICD_GENERATE_ID = 0x00000001;
        private const uint SPDRP_HARDWAREID = 0x00000001;
        private const uint DIF_REGISTERDEVICE = 0x00000019;
        private const uint INSTALLFLAG_FORCE = 0x00000001;

        [StructLayout(LayoutKind.Sequential)]
        private struct SP_DEVINFO_DATA {
            public uint cbSize;
            public Guid ClassGuid;
            public uint DevInst;
            public IntPtr Reserved;
        }

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiGetINFClassW(
            string InfName,
            out Guid ClassGuid,
            StringBuilder ClassName,
            uint ClassNameSize,
            out uint RequiredSize);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern IntPtr SetupDiCreateDeviceInfoList(
            ref Guid ClassGuid,
            IntPtr hwndParent);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiCreateDeviceInfoW(
            IntPtr DeviceInfoSet,
            string DeviceName,
            ref Guid ClassGuid,
            string DeviceDescription,
            IntPtr hwndParent,
            uint CreationFlags,
            ref SP_DEVINFO_DATA DeviceInfoData);

        [DllImport("setupapi.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool SetupDiSetDeviceRegistryPropertyW(
            IntPtr DeviceInfoSet,
            ref SP_DEVINFO_DATA DeviceInfoData,
            uint Property,
            byte[] PropertyBuffer,
            uint PropertyBufferSize);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern bool SetupDiCallClassInstaller(
            uint InstallFunction,
            IntPtr DeviceInfoSet,
            ref SP_DEVINFO_DATA DeviceInfoData);

        [DllImport("setupapi.dll", SetLastError = true)]
        private static extern bool SetupDiDestroyDeviceInfoList(IntPtr DeviceInfoSet);

        [DllImport("newdev.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool UpdateDriverForPlugAndPlayDevicesW(
            IntPtr hwndParent,
            string HardwareId,
            string FullInfPath,
            uint InstallFlags,
            out bool bRebootRequired);

        public static bool InstallRootDevice(string infPath, string hardwareId, out bool rebootRequired) {
            Guid classGuid;
            var className = new StringBuilder(MAX_CLASS_NAME_LEN);
            uint reqSize;
            if (!SetupDiGetINFClassW(infPath, out classGuid, className, (uint)className.Capacity, out reqSize)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiGetINFClassW failed");
            }

            IntPtr devInfoSet = SetupDiCreateDeviceInfoList(ref classGuid, IntPtr.Zero);
            if (devInfoSet == IntPtr.Zero || devInfoSet == new IntPtr(-1)) {
                throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCreateDeviceInfoList failed");
            }

            try {
                var devInfoData = new SP_DEVINFO_DATA();
                devInfoData.cbSize = (uint)Marshal.SizeOf(typeof(SP_DEVINFO_DATA));

                if (!SetupDiCreateDeviceInfoW(
                        devInfoSet,
                        className.ToString(),
                        ref classGuid,
                        null,
                        IntPtr.Zero,
                        DICD_GENERATE_ID,
                        ref devInfoData)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCreateDeviceInfoW failed");
                }

                // REG_MULTI_SZ requires double null terminator in UTF-16LE.
                byte[] hwIdBytes = Encoding.Unicode.GetBytes(hardwareId + "\0\0");
                if (!SetupDiSetDeviceRegistryPropertyW(
                        devInfoSet,
                        ref devInfoData,
                        SPDRP_HARDWAREID,
                        hwIdBytes,
                        (uint)hwIdBytes.Length)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiSetDeviceRegistryPropertyW failed");
                }

                if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, devInfoSet, ref devInfoData)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "SetupDiCallClassInstaller(DIF_REGISTERDEVICE) failed");
                }

                if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, hardwareId, infPath, INSTALLFLAG_FORCE, out rebootRequired)) {
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "UpdateDriverForPlugAndPlayDevicesW failed");
                }
                return true;
            } finally {
                SetupDiDestroyDeviceInfoList(devInfoSet);
            }
        }
    }
}
"@
}

function Find-ExistingZakoDevice {
    $devs = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object {
        $_.FriendlyName -match 'Zako' -or $_.InstanceId -match 'ZAKOVDD'
    }
    return $devs
}

function Invoke-InstallZakoVDD {
    $zakoDir = Join-Path $InstallDir "drivers\ZakoVDD"
    $infPath = Join-Path $zakoDir "ZakoVDD.inf"
    $catPath = Join-Path $zakoDir "ZakoVDD.cat"
    $tplPath = Join-Path $zakoDir "vdd_settings.template.xml"
    $xmlPath = Join-Path $zakoDir "vdd_settings.xml"

    if (-not (Test-Path $infPath)) {
        throw "ZakoVDD.inf not found at $infPath"
    }

    # 1. Preserve existing ZakoVDD installation & config if already present (e.g. Sunshine/previous install),
    #    unless it is a previously corrupted nnStream XML containing log text.
    $regPath = "HKLM:\SOFTWARE\ZakoTech\ZakoDisplayAdapter"
    $existingReg = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
    $existingVddPath = if ($existingReg) { [string]$existingReg.VDDPATH } else { "" }
    $existingXmlFile = if (-not [string]::IsNullOrWhiteSpace($existingVddPath)) { Join-Path $existingVddPath "vdd_settings.xml" } else { "" }
    $hasValidExistingXml = $false
    if ($existingXmlFile -and (Test-Path $existingXmlFile)) {
        $existingContent = Get-Content -Path $existingXmlFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($existingContent -and ($existingContent -notmatch '\[InstallZakoVDD\]')) {
            $hasValidExistingXml = $true
        }
    }

    if ($hasValidExistingXml) {
        Write-Log "Existing ZakoVDD configuration found at '$existingVddPath'; preserving user config."
    } else {
        $gpuName = ([string](Select-BestGpuFriendlyName)).Trim()
        $xmlContent = (Get-Content -Path $tplPath -Raw -Encoding UTF8).Replace("__GPU_NAME__", [System.Security.SecurityElement]::Escape($gpuName))
        [System.IO.File]::WriteAllText($xmlPath, $xmlContent, (New-Object System.Text.UTF8Encoding($false)))
        if (-not (Test-Path $regPath)) {
            New-Item -Path $regPath -Force | Out-Null
        }
        Set-ItemProperty -Path $regPath -Name "VDDPATH" -Value $zakoDir -Type String
        Write-Log "Wrote '$xmlPath' (GPU='$gpuName') and set VDDPATH='$zakoDir'"
    }

    # 2. Check if Zako Display Adapter PnP device is already installed and healthy.
    $existingDev = Find-ExistingZakoDevice
    if ($existingDev) {
        Write-Log ("ZakoVDD device already installed: {0} (Status={1}); skipping driver install." -f $existingDev[0].InstanceId, $existingDev[0].Status)
        return
    }

    # 3. Trust ZakoVDD signing certificate into LocalMachine Root + TrustedPublisher (no Test Signing Mode!).
    Add-CatalogCertToTrustedStores -CatPath $catPath

    # 4. Add driver package into DriverStore.
    Write-Log "Staging ZakoVDD driver package via pnputil..."
    $pnpOut = & pnputil.exe /add-driver "$infPath" /install 2>&1
    Write-Log ("pnputil /add-driver exit={0}: {1}" -f $LASTEXITCODE, ($pnpOut -join " | "))

    # 5. Create root-enumerated Root\ZakoVDD device node and bind driver.
    Ensure-RootDeviceHelperType
    $reboot = $false
    Write-Log "Creating Root\ZakoVDD device node and binding ZakoVDD.inf..."
    [NNStream.RootDeviceInstaller]::InstallRootDevice($infPath, "Root\ZakoVDD", [ref]$reboot) | Out-Null
    Write-Log ("InstallRootDevice succeeded (rebootRequired={0})" -f $reboot)

    Start-Sleep -Seconds 1
    $check = Find-ExistingZakoDevice
    if ($check) {
        Write-Log ("Verified ZakoVDD device active: {0} (Status={1})" -f $check[0].InstanceId, $check[0].Status)
    } else {
        Write-Log "WARNING: ZakoVDD device not immediately visible via Get-PnpDevice; check Device Manager."
    }
}

function Invoke-UninstallZakoVDD {
    $regPath = "HKLM:\SOFTWARE\ZakoTech\ZakoDisplayAdapter"
    $existingReg = Get-ItemProperty -Path $regPath -ErrorAction SilentlyContinue
    $existingVddPath = if ($existingReg) { [string]$existingReg.VDDPATH } else { "" }

    $devs = Find-ExistingZakoDevice
    foreach ($d in $devs) {
        Write-Log "Removing PnP device $($d.InstanceId)..."
        $out = & pnputil.exe /remove-device "$($d.InstanceId)" 2>&1
        Write-Log ("pnputil /remove-device exit={0}: {1}" -f $LASTEXITCODE, ($out -join " | "))
    }

    # Clean up VDDPATH registry entry only if it points to our installation directory.
    if ($existingVddPath -and $existingVddPath.TrimEnd('\').StartsWith($InstallDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        Remove-ItemProperty -Path $regPath -Name "VDDPATH" -ErrorAction SilentlyContinue
        Write-Log "Cleared nnStream VDDPATH registry entry."
    }
}

function Invoke-InstallViGEmBus {
    $svc = Get-Service -Name "ViGEmBus" -ErrorAction SilentlyContinue
    if ($svc) {
        Write-Log "ViGEmBus service already installed (Status=$($svc.Status)); skipping."
        return
    }
    $dev = Get-PnpDevice -ErrorAction SilentlyContinue | Where-Object { $_.FriendlyName -match 'Nefarius Virtual Gamepad Emulation Bus|ViGEm' }
    if ($dev) {
        Write-Log "ViGEmBus PnP device already present ($($dev[0].InstanceId)); skipping."
        return
    }

    $installer = Join-Path $InstallDir "drivers\ViGEmBus\ViGEmBus_1.22.0_x64_x86_arm64.exe"
    if (-not (Test-Path $installer)) {
        Write-Log "ViGEmBus installer not found at $installer; skipping."
        return
    }

    Write-Log "Installing ViGEmBus silently (/exenoui /qn /norestart)..."
    $proc = Start-Process -FilePath $installer -ArgumentList "/exenoui /qn /norestart" -Wait -PassThru
    Write-Log "ViGEmBus installer exited with code $($proc.ExitCode)"
    # 0 = success, 3010 = success reboot recommended, 1638 = newer version already installed
    if ($proc.ExitCode -notin @(0, 3010, 1638)) {
        throw "ViGEmBus installer failed with exit code $($proc.ExitCode)"
    }
}

function Invoke-ConfigureFirewall {
    $exePath = Join-Path $InstallDir "nnstream-host.exe"
    Write-Log "Configuring Windows Firewall rules for $exePath (TCP 48990 / UDP 48991)..."
    & netsh.exe advfirewall firewall delete rule name="nnStream Control (TCP 48990)" 2>$null | Out-Null
    & netsh.exe advfirewall firewall delete rule name="nnStream Media (UDP 48991)" 2>$null | Out-Null
    & netsh.exe advfirewall firewall add rule name="nnStream Control (TCP 48990)" dir=in action=allow protocol=TCP localport=48990 program="$exePath" enable=yes profile=any | Out-Null
    & netsh.exe advfirewall firewall add rule name="nnStream Media (UDP 48991)" dir=in action=allow protocol=UDP localport=48991 program="$exePath" enable=yes profile=any | Out-Null
    Write-Log "Firewall rules configured."
}

function Invoke-RemoveFirewall {
    Write-Log "Removing nnStream Windows Firewall rules..."
    & netsh.exe advfirewall firewall delete rule name="nnStream Control (TCP 48990)" 2>$null | Out-Null
    & netsh.exe advfirewall firewall delete rule name="nnStream Media (UDP 48991)" 2>$null | Out-Null
    Write-Log "Firewall rules removed."
}

try {
    switch ($Action) {
        "InstallZakoVDD"    { Invoke-InstallZakoVDD }
        "UninstallZakoVDD"  { Invoke-UninstallZakoVDD }
        "InstallViGEmBus"   { Invoke-InstallViGEmBus }
        "ConfigureFirewall" { Invoke-ConfigureFirewall }
        "RemoveFirewall"    { Invoke-RemoveFirewall }
    }
    exit 0
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    Write-Error $_.Exception.Message
    exit 1
}
