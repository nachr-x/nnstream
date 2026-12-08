param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("InstallZakoVDD", "UninstallZakoVDD", "InstallViGEmBus", "EnableLocalSteamAudio", "ConfigureFirewall", "RemoveFirewall")]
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

function Get-WindowsBuildNumber {
    try {
        $cv = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction Stop
        if ($cv.CurrentBuildNumber) {
            return [int]$cv.CurrentBuildNumber
        }
    } catch {}
    return [Environment]::OSVersion.Version.Build
}

function Find-ExistingZakoDevice {
    $devs = Get-PnpDevice -Class Display -ErrorAction SilentlyContinue | Where-Object {
        $_.FriendlyName -match 'Zako' -or $_.InstanceId -match 'ZAKOVDD'
    }
    return @($devs)
}

function Get-DevicePropertyData {
    param(
        [string]$InstanceId,
        [string]$KeyName
    )
    try {
        $prop = Get-PnpDeviceProperty -InstanceId $InstanceId -KeyName $KeyName -ErrorAction Stop
        return $prop.Data
    } catch {
        return $null
    }
}

function Remove-IncompatibleWin10ZakoPackages {
    param([string[]]$ExtraInfNames = @())

    $oemInfs = New-Object System.Collections.Generic.HashSet[string]([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $ExtraInfNames) {
        if (-not [string]::IsNullOrWhiteSpace($n) -and $n -match '^oem\d+\.inf$') {
            $oemInfs.Add($n.Trim()) | Out-Null
        }
    }

    # Scan DriverStore for any staged ZakoVDD oem*.inf packages using the Win11 99.x/100.x DriverVer namespace.
    try {
        $infFiles = Get-ChildItem -Path "$env:SystemRoot\INF\oem*.inf" -ErrorAction SilentlyContinue
        foreach ($f in $infFiles) {
            $raw = Get-Content -Path $f.FullName -Raw -ErrorAction SilentlyContinue
            if (-not $raw) { continue }
            if ($raw -match 'Root\\ZakoVDD' -and $raw -match 'DriverVer\s*=\s*[^,\r\n]+,\s*(99|100)\.') {
                $oemInfs.Add($f.Name) | Out-Null
            }
        }
    } catch {
        Write-Log "Warning: failed to scan oem*.inf for Win11 ZakoVDD packages: $($_.Exception.Message)"
    }

    foreach ($oem in $oemInfs) {
        Write-Log "Removing incompatible Win11 ZakoVDD package '$oem' from DriverStore..."
        $delOut = & pnputil.exe /delete-driver "$oem" /uninstall /force 2>&1
        Write-Log ("pnputil /delete-driver {0} exit={1}: {2}" -f $oem, $LASTEXITCODE, ($delOut -join " | "))
    }
}

function Remove-ExtraZakoDevices {
    param([object[]]$Devices)
    if (-not $Devices -or $Devices.Count -le 1) {
        return
    }
    for ($i = 1; $i -lt $Devices.Count; $i++) {
        $extraId = $Devices[$i].InstanceId
        Write-Log "Removing duplicate ZakoVDD device $extraId..."
        $rmOut = & pnputil.exe /remove-device "$extraId" 2>&1
        Write-Log ("pnputil /remove-device {0} exit={1}: {2}" -f $extraId, $LASTEXITCODE, ($rmOut -join " | "))
    }
    # Restart surviving device so the shared ZakoVDDGroup WUDFHost reinitializes its global device context cleanly.
    $keepId = $Devices[0].InstanceId
    $rstOut = & pnputil.exe /restart-device "$keepId" 2>&1
    Write-Log ("pnputil /restart-device {0} exit={1}: {2}" -f $keepId, $LASTEXITCODE, ($rstOut -join " | "))
}

function Invoke-InstallZakoVDD {
    $osBuild = Get-WindowsBuildNumber
    $isWin10 = ($osBuild -lt 22000)

    $configDir = Join-Path $InstallDir "drivers\ZakoVDD"
    $win10Dir  = Join-Path $InstallDir "drivers\ZakoVDD-win10"
    $driverDir = if ($isWin10 -and (Test-Path (Join-Path $win10Dir "ZakoVDD.inf"))) { $win10Dir } else { $configDir }
    $infPath   = Join-Path $driverDir "ZakoVDD.inf"
    $catPath   = Join-Path $driverDir "ZakoVDD.cat"
    $tplPath   = Join-Path $configDir "vdd_settings.template.xml"
    $xmlPath   = Join-Path $configDir "vdd_settings.xml"

    Write-Log ("Detected Windows build {0} ({1}); using ZakoVDD package at '{2}'" -f $osBuild, $(if ($isWin10) { "Windows 10" } else { "Windows 11+" }), $driverDir)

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
        Set-ItemProperty -Path $regPath -Name "VDDPATH" -Value $configDir -Type String
        Write-Log "Wrote '$xmlPath' (GPU='$gpuName') and set VDDPATH='$configDir'"
    }

    # 2. Check if Zako Display Adapter PnP device is already installed and healthy.
    #    On Windows 10, replace any previously installed Win11 99.x/100.x ZakoVDD package or broken stack
    #    missing IndirectKmd, otherwise Windows driver ranking keeps loading the incompatible 100.x driver.
    $existingDevs = Find-ExistingZakoDevice
    if ($existingDevs.Count -gt 0) {
        $needWin10Replace = $false
        $oldInfs = @()
        if ($isWin10) {
            foreach ($dev in $existingDevs) {
                $verStr = [string](Get-DevicePropertyData -InstanceId $dev.InstanceId -KeyName "DEVPKEY_Device_DriverVersion")
                $infStr = [string](Get-DevicePropertyData -InstanceId $dev.InstanceId -KeyName "DEVPKEY_Device_DriverInfPath")
                $stack  = @(Get-DevicePropertyData -InstanceId $dev.InstanceId -KeyName "DEVPKEY_Device_Stack")
                $hasIndirectKmd = ($stack -join ";") -match 'IndirectKmd'
                $isWin11Version = ($verStr -match '^(99|100)\.')
                if ($isWin11Version -or (-not $hasIndirectKmd)) {
                    Write-Log ("Detected incompatible/unattached ZakoVDD on Win10: {0} (ver='{1}', inf='{2}', stack='{3}'); replacing with Win10 driver..." -f $dev.InstanceId, $verStr, $infStr, ($stack -join ","))
                    $needWin10Replace = $true
                    if ($infStr) { $oldInfs += $infStr }
                }
            }
        }

        if (-not $needWin10Replace) {
            Remove-ExtraZakoDevices -Devices $existingDevs
            Write-Log ("ZakoVDD device already installed: {0} (Status={1}); skipping driver install." -f $existingDevs[0].InstanceId, $existingDevs[0].Status)
            return
        }

        foreach ($dev in $existingDevs) {
            Write-Log "Removing incompatible PnP device $($dev.InstanceId)..."
            $rmOut = & pnputil.exe /remove-device "$($dev.InstanceId)" 2>&1
            Write-Log ("pnputil /remove-device exit={0}: {1}" -f $LASTEXITCODE, ($rmOut -join " | "))
        }
        Remove-IncompatibleWin10ZakoPackages -ExtraInfNames $oldInfs
        Start-Sleep -Seconds 1
    } elseif ($isWin10) {
        # Even if no device node exists yet, purge any leftover 99.x/100.x ZakoVDD packages so driver ranking picks 15.x.
        Remove-IncompatibleWin10ZakoPackages
    }

    # 3. Trust ZakoVDD signing certificate into LocalMachine Root + TrustedPublisher (no Test Signing Mode!).
    Add-CatalogCertToTrustedStores -CatPath $catPath

    # 4. Add driver package into DriverStore.
    Write-Log "Staging ZakoVDD driver package via pnputil..."
    $pnpOut = & pnputil.exe /add-driver "$infPath" /install 2>&1
    Write-Log ("pnputil /add-driver exit={0}: {1}" -f $LASTEXITCODE, ($pnpOut -join " | "))

    # 5. Create root-enumerated Root\ZakoVDD device node only if pnputil did not already bind one.
    Start-Sleep -Milliseconds 500
    $boundDevs = Find-ExistingZakoDevice
    if ($boundDevs.Count -gt 0) {
        Write-Log ("pnputil bound existing ZakoVDD device(s): {0}; skipping InstallRootDevice." -f (($boundDevs | ForEach-Object { $_.InstanceId }) -join ", "))
        Remove-ExtraZakoDevices -Devices $boundDevs
    } else {
        Ensure-RootDeviceHelperType
        $reboot = $false
        Write-Log "Creating Root\ZakoVDD device node and binding ZakoVDD.inf..."
        [NNStream.RootDeviceInstaller]::InstallRootDevice($infPath, "Root\ZakoVDD", [ref]$reboot) | Out-Null
        Write-Log ("InstallRootDevice succeeded (rebootRequired={0})" -f $reboot)
    }

    Start-Sleep -Seconds 1
    $check = Find-ExistingZakoDevice
    if ($check.Count -gt 0) {
        Remove-ExtraZakoDevices -Devices $check
        $verAfter = [string](Get-DevicePropertyData -InstanceId $check[0].InstanceId -KeyName "DEVPKEY_Device_DriverVersion")
        $stackAfter = @(Get-DevicePropertyData -InstanceId $check[0].InstanceId -KeyName "DEVPKEY_Device_Stack")
        Write-Log ("Verified ZakoVDD device active: {0} (Status={1}, Version={2}, Stack={3})" -f $check[0].InstanceId, $check[0].Status, $verAfter, ($stackAfter -join ","))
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

function Invoke-EnableLocalSteamAudio {
    # Never bundle Valve binaries; only register Steam's locally installed WHQL-signed
    # SteamStreamingSpeakers.inf if Steam is already present on this machine.
    try {
        $existing = @(Get-PnpDevice -Class MEDIA -ErrorAction SilentlyContinue | Where-Object {
            ($_.InstanceId -match 'STEAMSTREAMINGSPEAKERS') -or ($_.FriendlyName -match 'Steam Streaming Speakers')
        })
        if ($existing.Count -gt 0) {
            Write-Log ("Steam Streaming Speakers already registered ({0}, Status={1}); skipping." -f $existing[0].InstanceId, $existing[0].Status)
            return
        }

        $candidates = New-Object System.Collections.Generic.List[string]
        $candidates.Add("C:\Program Files (x86)\Common Files\Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf")
        $candidates.Add("C:\Program Files\Common Files\Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf")
        if (${env:CommonProgramFiles(x86)}) {
            $candidates.Add((Join-Path ${env:CommonProgramFiles(x86)} "Steam\drivers\Windows10\x64\SteamStreamingSpeakers.inf"))
        }
        $steamReg = Get-ItemProperty -Path "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam" -ErrorAction SilentlyContinue
        if ($steamReg -and $steamReg.InstallPath) {
            $candidates.Add((Join-Path $steamReg.InstallPath "drivers\SteamStreamingSpeakers.inf"))
        }

        $infPath = $null
        foreach ($cand in $candidates) {
            if ($cand -and (Test-Path $cand)) {
                $infPath = $cand
                break
            }
        }
        if (-not $infPath) {
            Write-Log "Local Steam virtual audio INF not found (Steam not installed); skipping."
            return
        }

        Write-Log "Found local Steam audio INF: $infPath"
        $pnpOut = & pnputil.exe /add-driver "$infPath" /install 2>&1
        Write-Log ("pnputil /add-driver exit={0}: {1}" -f $LASTEXITCODE, ($pnpOut -join " | "))

        Start-Sleep -Milliseconds 400
        $afterStage = @(Get-PnpDevice -Class MEDIA -ErrorAction SilentlyContinue | Where-Object {
            ($_.InstanceId -match 'STEAMSTREAMINGSPEAKERS') -or ($_.FriendlyName -match 'Steam Streaming Speakers')
        })
        if ($afterStage.Count -eq 0) {
            Ensure-RootDeviceHelperType
            $reboot = $false
            Write-Log "Creating ROOT\SteamStreamingSpeakers device node from local Steam INF..."
            [NNStream.RootDeviceInstaller]::InstallRootDevice($infPath, "ROOT\SteamStreamingSpeakers", [ref]$reboot) | Out-Null
            Write-Log ("Steam virtual audio InstallRootDevice succeeded (rebootRequired={0})" -f $reboot)
        }

        Start-Sleep -Milliseconds 600
        $verified = @(Get-PnpDevice -Class MEDIA -ErrorAction SilentlyContinue | Where-Object {
            ($_.InstanceId -match 'STEAMSTREAMINGSPEAKERS') -or ($_.FriendlyName -match 'Steam Streaming Speakers')
        })
        if ($verified.Count -gt 0) {
            Write-Log ("Verified Steam Streaming Speakers active: {0} (Status={1})" -f $verified[0].InstanceId, $verified[0].Status)
        } else {
            Write-Log "WARNING: Steam Streaming Speakers device not immediately visible after registration."
        }
    } catch {
        # Best-effort optional enhancement: never abort nnStream Host installation.
        Write-Log "WARNING: EnableLocalSteamAudio failed (non-fatal): $($_.Exception.Message)"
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
        "InstallZakoVDD"        { Invoke-InstallZakoVDD }
        "UninstallZakoVDD"      { Invoke-UninstallZakoVDD }
        "InstallViGEmBus"       { Invoke-InstallViGEmBus }
        "EnableLocalSteamAudio" { Invoke-EnableLocalSteamAudio }
        "ConfigureFirewall"     { Invoke-ConfigureFirewall }
        "RemoveFirewall"        { Invoke-RemoveFirewall }
    }
    exit 0
} catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    Write-Error $_.Exception.Message
    exit 1
}
