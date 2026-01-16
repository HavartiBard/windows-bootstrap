<#
.SYNOPSIS
    Bootstrap Windows 10/11 Home with WSL2, Docker Engine, SSH, and GPU support.
.DESCRIPTION
    Sets up WSL2 with Ubuntu, Docker Engine inside WSL, SSH server with portproxy,
    and optional NVIDIA GPU support. All actions are logged and the script is idempotent.
.NOTES
    Requires: Windows 10 (build 19041+) or Windows 11
    Must run as Administrator
#>

param(
    [string]$DistroName = "Ubuntu-24.04",
    [string]$LinuxUser = "llmops",
    [int]$SshPort = 2222,
    [string]$SshPubKey = "",  # Path to public key file or key content
    [bool]$EnableGpu = $false,
    [bool]$DisableDockerDesktopAutostart = $true,
    [string]$LanCidr = ""  # e.g., "192.168.1.0/24" for firewall; "" means allow all
)

# ============================================================================
# Configuration & Setup
# ============================================================================
$ErrorActionPreference = "Stop"
$LogDir = "C:\Logs\wsl-bootstrap"
$LogFile = Join-Path $LogDir "bootstrap-$(Get-Date -Format 'yyyyMMdd-HHmmss').log"
$ProvisionScriptPath = "C:\Scripts\provision.sh"
$RefreshTaskScriptPath = "C:\Scripts\RefreshWslPortProxy.ps1"
$ConfigFile = "/opt/bootstrap/config.env"

# Create log directory
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logMessage = "[$timestamp] [$Level] $Message"
    Add-Content -Path $LogFile -Value $logMessage
    Write-Host $logMessage
}

function Test-AdminPrivilege {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-WslInstalled {
    $wslPath = "$env:SystemRoot\System32\wsl.exe"
    return (Test-Path $wslPath)
}

function Get-WslVersion {
    try {
        $output = & wsl.exe --version 2>&1
        if ($output -match "WSL version") {
            return $true
        }
    } catch {
        return $false
    }
}

function Enable-WindowsFeature {
    param([string]$FeatureName)
    Write-Log "Checking Windows feature: $FeatureName"
    $feature = Get-WindowsOptionalFeature -Online -FeatureName $FeatureName
    if ($feature.State -ne "Enabled") {
        Write-Log "Enabling Windows feature: $FeatureName"
        Enable-WindowsOptionalFeature -Online -FeatureName $FeatureName -NoRestart -ErrorAction Stop | Out-Null
        Write-Log "Feature enabled: $FeatureName"
    } else {
        Write-Log "Feature already enabled: $FeatureName"
    }
}

function Update-WslKernel {
    Write-Log "Updating WSL2 kernel"
    try {
        $output = & wsl.exe --update 2>&1
        Write-Log "WSL2 update output: $output"
    } catch {
        Write-Log "WSL2 update (may not be critical): $_" "WARN"
    }
}

function Install-DistroIfMissing {
    Write-Log "Checking if distro is installed: $DistroName"
    $distros = & wsl.exe --list --quiet
    if ($distros -contains $DistroName) {
        Write-Log "Distro already installed: $DistroName"
        return $true
    }

    Write-Log "Installing distro: $DistroName (this may take several minutes)"
    try {
        & wsl.exe --install --distribution $DistroName --no-launch 2>&1 | ForEach-Object { Write-Log $_ }
        Start-Sleep -Seconds 2
        Write-Log "Distro installed: $DistroName"
        return $true
    } catch {
        Write-Log "Failed to install distro: $_" "ERROR"
        return $false
    }
}

function Set-WslDefaultVersion {
    Write-Log "Setting WSL2 as default version"
    try {
        & wsl.exe --set-default-version 2 2>&1 | ForEach-Object { Write-Log $_ }
        # Ensure distro uses version 2
        & wsl.exe --set-version $DistroName 2 2>&1 | ForEach-Object { Write-Log $_ }
        Write-Log "WSL default version set to 2"
    } catch {
        Write-Log "Failed to set WSL version: $_" "ERROR"
        throw $_
    }
}

function Initialize-WslDistro {
    Write-Log "Initializing distro and creating user: $LinuxUser"

    # Check if distro is running
    try {
        $testOutput = & wsl.exe -d $DistroName -- whoami 2>&1
        if ($testOutput -eq "root") {
            Write-Log "Distro is running and initialized"
        }
    } catch {
        Write-Log "Distro needs initialization, launching..." "WARN"
        # Launch WSL to trigger init
        & wsl.exe -d $DistroName -- echo "Initialization" 2>&1 | Out-Null
        Start-Sleep -Seconds 2
    }

    # Create Linux user with sudo access
    Write-Log "Setting up Linux user: $LinuxUser"
    $userCreateCmd = @"
set -e
id -u $LinuxUser 2>/dev/null && echo 'User $LinuxUser exists' && exit 0
useradd -m -s /bin/bash -G sudo $LinuxUser
echo 'User $LinuxUser created'
"@
    & wsl.exe -d $DistroName -- bash -c $userCreateCmd 2>&1 | ForEach-Object { Write-Log $_ }
}

function Get-WslIp {
    Write-Log "Getting WSL IP address"
    try {
        $ipOutput = & wsl.exe -d $DistroName -- hostname -I 2>&1
        $ips = $ipOutput -split '\s+' | Where-Object { $_ -ne "" }
        if ($ips.Count -gt 0) {
            $ip = $ips[0]
            Write-Log "WSL IP: $ip"
            return $ip
        } else {
            Write-Log "No IP address found for WSL" "ERROR"
            return $null
        }
    } catch {
        Write-Log "Failed to get WSL IP: $_" "ERROR"
        return $null
    }
}

function Ensure-PortProxy {
    param([string]$ListenPort, [string]$ConnectIp, [string]$ConnectPort)

    Write-Log "Managing portproxy for port $ListenPort -> $ConnectIp:$ConnectPort"

    try {
        # Delete existing rule if it exists
        $existingRules = & netsh interface portproxy show v4tov4 2>&1
        if ($existingRules -match "listenport.*$ListenPort") {
            Write-Log "Removing existing portproxy rule for port $ListenPort"
            & netsh interface portproxy delete v4tov4 listenport=$ListenPort listenaddress=0.0.0.0 2>&1 | Out-Null
        }

        # Create new rule
        Write-Log "Creating portproxy rule: 0.0.0.0:$ListenPort -> $ConnectIp:$ConnectPort"
        & netsh interface portproxy add v4tov4 listenport=$ListenPort listenaddress=0.0.0.0 `
            connectport=$ConnectPort connectaddress=$ConnectIp 2>&1 | Out-Null
        Write-Log "Portproxy rule created successfully"
    } catch {
        Write-Log "Failed to manage portproxy: $_" "ERROR"
        throw $_
    }
}

function Ensure-FirewallRule {
    param([string]$Port, [string]$LanCidr = "")

    $ruleName = "WSL-SSH-Port-$Port"
    Write-Log "Configuring firewall rule: $ruleName"

    try {
        # Remove existing rule
        $existing = Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue
        if ($existing) {
            Write-Log "Removing existing firewall rule: $ruleName"
            Remove-NetFirewallRule -DisplayName $ruleName -Confirm:$false | Out-Null
        }

        # Create new rule
        if ([string]::IsNullOrWhiteSpace($LanCidr)) {
            Write-Log "Creating firewall rule for port $Port (all sources)"
            New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow `
                -Protocol TCP -LocalPort $Port -Profile Any | Out-Null
        } else {
            Write-Log "Creating firewall rule for port $Port (restricted to $LanCidr)"
            New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Action Allow `
                -Protocol TCP -LocalPort $Port -RemoteAddress $LanCidr -Profile Any | Out-Null
        }

        Write-Log "Firewall rule created successfully"
    } catch {
        Write-Log "Failed to create firewall rule: $_" "ERROR"
        throw $_
    }
}

function New-ProvisionScript {
    Write-Log "Creating provision script at: $ProvisionScriptPath"

    New-Item -ItemType Directory -Force -Path (Split-Path $ProvisionScriptPath) | Out-Null

    # Embed provision.sh content (will be provided as separate file)
    # For now, create a placeholder that will be replaced
    @'
#!/bin/bash
# Will be populated by separate provision.sh content
echo "Provision script template"
'@ | Set-Content -Path $ProvisionScriptPath -Encoding ASCII
}

function Copy-ProvisionScriptToWsl {
    # Create the provision.sh script in WSL
    Write-Log "Creating provision.sh in WSL"

    # Read provision.sh (should be in same directory as bootstrap script)
    $bootstrapDir = Split-Path -Parent $PSCommandPath
    $provisionSrc = Join-Path $bootstrapDir "provision.sh"

    if (-not (Test-Path $provisionSrc)) {
        Write-Log "provision.sh not found at $provisionSrc, will create stub" "WARN"
        # Create a basic one for now - this will be replaced with full content
        return
    }

    # Copy to WSL via wsl.exe (convert Windows path to WSL path)
    Write-Log "Copying provision.sh to WSL: /opt/bootstrap/"

    $createDirCmd = "mkdir -p /opt/bootstrap && chmod 755 /opt/bootstrap"
    & wsl.exe -d $DistroName -- bash -c $createDirCmd 2>&1 | ForEach-Object { Write-Log $_ }

    # Use wsl.exe to copy file
    & wsl.exe -d $DistroName -- bash -c "cat > /opt/bootstrap/provision.sh" < $provisionSrc 2>&1 | Out-Null

    # Make it executable
    & wsl.exe -d $DistroName -- bash -c "chmod +x /opt/bootstrap/provision.sh" 2>&1 | Out-Null
    Write-Log "provision.sh copied and made executable"
}

function New-ConfigFile {
    Write-Log "Creating config file: $ConfigFile"

    $configContent = @"
# WSL Bootstrap Configuration
LINUX_USER=$LinuxUser
SSH_PORT=$SshPort
ENABLE_GPU=$EnableGpu
DISTRO_NAME=$DistroName
LOG_DIR=/var/log
"@

    $createCmd = @"
mkdir -p /opt/bootstrap
cat > $ConfigFile << 'CONFIGEOF'
$configContent
CONFIGEOF
"@

    & wsl.exe -d $DistroName -- bash -c $createCmd 2>&1 | ForEach-Object { Write-Log $_ }
    Write-Log "Config file created in WSL"
}

function Install-ProvisioningScript {
    param([string]$ProvisionContent)

    Write-Log "Installing provisioning script in WSL"

    # Create /opt/bootstrap directory
    & wsl.exe -d $DistroName -- bash -c "mkdir -p /opt/bootstrap" 2>&1 | Out-Null

    # Write provision.sh via heredoc
    $writeCmd = @"
cat > /opt/bootstrap/provision.sh << 'PROVISIONEOF'
$ProvisionContent
PROVISIONEOF
chmod +x /opt/bootstrap/provision.sh
"@

    & wsl.exe -d $DistroName -- bash -c $writeCmd 2>&1 | ForEach-Object { Write-Log $_ }
    Write-Log "Provisioning script installed"
}

function Run-Provisioning {
    Write-Log "Running provisioning script in WSL as root"

    $runCmd = "bash -x /opt/bootstrap/provision.sh 2>&1 | tee -a /var/log/wsl-bootstrap.log"

    try {
        & wsl.exe -d $DistroName -- bash -c $runCmd 2>&1 | ForEach-Object { Write-Log "WSL: $_" }
        Write-Log "Provisioning script completed"
    } catch {
        Write-Log "Provisioning script failed: $_" "ERROR"
        throw $_
    }
}

function Install-SshPublicKey {
    param([string]$PubKeyInput)

    if ([string]::IsNullOrWhiteSpace($PubKeyInput)) {
        Write-Log "No SSH public key provided, skipping key installation" "WARN"
        return
    }

    Write-Log "Installing SSH public key for user: $LinuxUser"

    # Determine if input is a file path or key content
    if (Test-Path $PubKeyInput) {
        $pubKey = Get-Content $PubKeyInput -Raw
        Write-Log "SSH public key loaded from file: $PubKeyInput"
    } else {
        $pubKey = $PubKeyInput
        Write-Log "SSH public key provided as content"
    }

    # Install key in WSL
    $installCmd = @"
mkdir -p /home/$LinuxUser/.ssh
cat >> /home/$LinuxUser/.ssh/authorized_keys << 'KEYEOF'
$pubKey
KEYEOF
chmod 700 /home/$LinuxUser/.ssh
chmod 600 /home/$LinuxUser/.ssh/authorized_keys
chown -R $LinuxUser:$LinuxUser /home/$LinuxUser/.ssh
"@

    & wsl.exe -d $DistroName -- bash -c $installCmd 2>&1 | ForEach-Object { Write-Log $_ }
    Write-Log "SSH public key installed"
}

function Disable-DockerDesktopAutostart {
    Write-Log "Checking Docker Desktop installation"

    $dockerDesktopPath = "C:\Program Files\Docker\Docker\Docker.exe"
    if (-not (Test-Path $dockerDesktopPath)) {
        Write-Log "Docker Desktop not found, no action needed"
        return
    }

    if (-not $DisableDockerDesktopAutostart) {
        Write-Log "Docker Desktop autostart disable flag is false, keeping as-is"
        return
    }

    Write-Log "Disabling Docker Desktop autostart"

    try {
        # Remove from Run registry key for current user
        $regPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        $regName = "Docker Desktop"

        $existing = Get-ItemProperty -Path $regPath -Name $regName -ErrorAction SilentlyContinue
        if ($existing) {
            Remove-ItemProperty -Path $regPath -Name $regName -Confirm:$false
            Write-Log "Docker Desktop autostart disabled"
        }
    } catch {
        Write-Log "Could not disable Docker Desktop autostart: $_" "WARN"
    }
}

function New-RefreshPortProxyTask {
    Write-Log "Creating RefreshWslPortProxy scheduled task"

    # Create helper script for scheduled task
    $helperScript = @"
# RefreshWslPortProxy.ps1
# Refreshes portproxy rule when WSL IP changes

`$DistroName = "$DistroName"
`$SshPort = $SshPort
`$LinuxUser = "$LinuxUser"
`$LogFile = "C:\Logs\wsl-bootstrap\portproxy-refresh.log"

function Write-Log {
    param([string]`$Message)
    `$timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    `$logMessage = "[`$timestamp] `$Message"
    Add-Content -Path `$LogFile -Value `$logMessage -Force
    Write-Host `$logMessage
}

function Get-WslIp {
    try {
        `$output = & wsl.exe -d `$DistroName -- hostname -I 2>&1
        `$ips = `$output -split '\s+' | Where-Object { `$_ -ne "" }
        if (`$ips.Count -gt 0) {
            return `$ips[0]
        }
    } catch {
        Write-Log "Error getting WSL IP: `$_"
    }
    return `$null
}

function Ensure-PortProxy {
    param([string]`$ListenPort, [string]`$ConnectIp, [string]`$ConnectPort)

    try {
        `$existingRules = & netsh interface portproxy show v4tov4 2>&1
        if (`$existingRules -match "listenport.*`$ListenPort") {
            Write-Log "Removing existing rule for port `$ListenPort"
            & netsh interface portproxy delete v4tov4 listenport=`$ListenPort listenaddress=0.0.0.0 2>&1 | Out-Null
        }

        Write-Log "Creating portproxy: 0.0.0.0:`$ListenPort -> `$ConnectIp:`$ConnectPort"
        & netsh interface portproxy add v4tov4 listenport=`$ListenPort listenaddress=0.0.0.0 `
            connectport=`$ConnectPort connectaddress=`$ConnectIp 2>&1 | Out-Null
        Write-Log "Portproxy rule updated"
    } catch {
        Write-Log "Error updating portproxy: `$_"
    }
}

try {
    Write-Log "Starting portproxy refresh task"
    `$wslIp = Get-WslIp
    if (`$wslIp) {
        Ensure-PortProxy -ListenPort `$SshPort -ConnectIp `$wslIp -ConnectPort `$SshPort
    } else {
        Write-Log "Failed to get WSL IP, skipping update"
    }
} catch {
    Write-Log "Task failed: `$_"
    exit 1
}
"@

    New-Item -ItemType Directory -Force -Path (Split-Path $RefreshTaskScriptPath) | Out-Null
    Set-Content -Path $RefreshTaskScriptPath -Value $helperScript -Encoding ASCII
    Write-Log "RefreshWslPortProxy.ps1 created at $RefreshTaskScriptPath"

    # Create scheduled task
    $taskName = "Refresh-WSL-PortProxy"
    $taskPath = "\WSL-Bootstrap\"

    # Remove task if exists
    $existingTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction SilentlyContinue
    if ($existingTask) {
        Write-Log "Removing existing scheduled task: $taskName"
        Unregister-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Confirm:$false | Out-Null
    }

    # Create task actions
    $action = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$RefreshTaskScriptPath`""

    # Create task triggers: at startup, at logon, and every 5 minutes
    $triggerStartup = New-ScheduledTaskTrigger -AtStartup
    $triggerLogon = New-ScheduledTaskTrigger -AtLogOn
    $triggerInterval = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 365)

    # Create task settings
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -StartWhenAvailable -RunOnlyIfNetworkAvailable -MultipleInstancesPolicy IgnoreNew

    # Create principal (run as SYSTEM with highest privilege)
    $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -RunLevel Highest

    # Register task
    Write-Log "Registering scheduled task: $taskName"
    Register-ScheduledTask -TaskName $taskName -TaskPath $taskPath -Action $action `
        -Trigger @($triggerStartup, $triggerLogon, $triggerInterval) -Settings $settings `
        -Principal $principal -Description "Refresh WSL portproxy rule when IP changes" | Out-Null

    Write-Log "Scheduled task created successfully"
}

function Test-SshConnectivity {
    Write-Log "Testing SSH connectivity on localhost:$SshPort"

    Start-Sleep -Seconds 3  # Give services time to start

    try {
        $result = Test-NetConnection -ComputerName localhost -Port $SshPort -WarningAction SilentlyContinue
        if ($result.TcpTestSucceeded) {
            Write-Log "SSH port is accessible: localhost:$SshPort" "SUCCESS"
            return $true
        } else {
            Write-Log "SSH port test failed" "WARN"
            return $false
        }
    } catch {
        Write-Log "Error testing SSH connectivity: $_" "WARN"
        return $false
    }
}

function Test-DockerInstalled {
    Write-Log "Testing Docker installation in WSL"

    try {
        $output = & wsl.exe -d $DistroName -- docker --version 2>&1
        Write-Log "Docker version: $output" "SUCCESS"
        return $true
    } catch {
        Write-Log "Docker not found or test failed: $_" "WARN"
        return $false
    }
}

function Test-SshServer {
    Write-Log "Testing SSH server in WSL"

    try {
        $output = & wsl.exe -d $DistroName -- sudo systemctl status ssh 2>&1
        if ($output -match "active \(running\)") {
            Write-Log "SSH server is running" "SUCCESS"
            return $true
        } else {
            Write-Log "SSH server status: $output" "WARN"
            return $false
        }
    } catch {
        Write-Log "SSH server test failed: $_" "WARN"
        return $false
    }
}

function Print-Summary {
    Write-Log "=================================================================="
    Write-Log "Bootstrap Summary"
    Write-Log "=================================================================="
    Write-Log "Distro: $DistroName"
    Write-Log "Linux User: $LinuxUser"
    Write-Log "SSH Port: $SshPort (via Windows portproxy)"
    Write-Log "GPU Support: $EnableGpu"
    Write-Log "Log File: $LogFile"
    Write-Log ""
    Write-Log "Next Steps:"
    Write-Log "1. From another machine on LAN, test SSH:"
    Write-Log "   ssh -p $SshPort $LinuxUser@<windows-hostname>"
    Write-Log ""
    Write-Log "2. Check status:"
    Write-Log "   wsl.exe -d $DistroName -- docker ps"
    Write-Log "   wsl.exe -d $DistroName -- sudo systemctl status ssh"
    Write-Log ""
    Write-Log "3. View WSL logs:"
    Write-Log "   wsl.exe -d $DistroName -- tail -f /var/log/wsl-bootstrap.log"
    Write-Log "=================================================================="
}

# ============================================================================
# Main Bootstrap Flow
# ============================================================================

Write-Log "Windows WSL2 + Docker Bootstrap Starting"
Write-Log "Timestamp: $(Get-Date)"

# Check prerequisites
if (-not (Test-AdminPrivilege)) {
    Write-Log "ERROR: This script must run as Administrator" "ERROR"
    exit 1
}

Write-Log "Running with Administrator privilege"

try {
    # Enable Windows features
    Enable-WindowsFeature "Microsoft-Windows-Subsystem-Linux"
    Enable-WindowsFeature "VirtualMachinePlatform"

    # Update WSL
    if (Test-WslInstalled) {
        Update-WslKernel
    } else {
        Write-Log "WSL not found, installing..." "WARN"
    }

    # Install distro
    if (-not (Install-DistroIfMissing)) {
        throw "Failed to install distro"
    }

    # Set default version
    Set-WslDefaultVersion

    # Initialize distro and user
    Initialize-WslDistro

    # Create config file in WSL
    New-ConfigFile

    # Install provisioning script (this will be the full provision.sh content)
    # For now, create a placeholder that gets the actual script
    Write-Log "Reading provision.sh from script directory"
    $bootstrapDir = Split-Path -Parent $PSCommandPath
    $provisionSrc = Join-Path $bootstrapDir "provision.sh"

    if (Test-Path $provisionSrc) {
        $provisionContent = Get-Content $provisionSrc -Raw
        Install-ProvisioningScript -ProvisionContent $provisionContent

        # Run provisioning
        Run-Provisioning
    } else {
        Write-Log "provision.sh not found at $provisionSrc" "WARN"
        Write-Log "Please ensure provision.sh is in the same directory as this script"
    }

    # Install SSH public key if provided
    if (-not [string]::IsNullOrWhiteSpace($SshPubKey)) {
        Install-SshPublicKey -PubKeyInput $SshPubKey
    }

    # Get WSL IP and set up portproxy
    Start-Sleep -Seconds 2
    $wslIp = Get-WslIp
    if ($null -eq $wslIp) {
        throw "Failed to get WSL IP address"
    }

    Ensure-PortProxy -ListenPort $SshPort -ConnectIp $wslIp -ConnectPort $SshPort
    Ensure-FirewallRule -Port $SshPort -LanCidr $LanCidr

    # Create refresh task
    New-RefreshPortProxyTask

    # Disable Docker Desktop autostart if requested
    if ($DisableDockerDesktopAutostart) {
        Disable-DockerDesktopAutostart
    }

    # Test connectivity
    Test-SshServer
    Test-DockerInstalled
    Test-SshConnectivity

    # Print summary
    Print-Summary

    Write-Log "Bootstrap completed successfully" "SUCCESS"

} catch {
    Write-Log "Bootstrap failed: $_" "ERROR"
    Write-Log $_.ScriptStackTrace "ERROR"
    exit 1
}
