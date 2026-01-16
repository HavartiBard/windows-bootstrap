# Windows WSL2 + Docker Engine Bootstrap

A production-ready bootstrap solution for Windows 10/11 Home desktops that sets up WSL2 with Docker Engine (inside WSL, not Docker Desktop), SSH with key-based authentication, and optional NVIDIA GPU support.

## Overview

This solution provides:
- **WSL2 with Ubuntu 24.04 LTS** - Modern, stable Linux environment
- **Docker Engine inside WSL** - Full Docker functionality without Docker Desktop overhead
- **SSH Server with portproxy** - Secure remote access from LAN via Windows port forwarding
- **Optional NVIDIA GPU support** - GPU-accelerated containers with NVIDIA Container Toolkit
- **Systemd support** - Modern service management inside WSL
- **Scheduled Tasks** - Automatic service recovery and portproxy rule refresh on IP changes
- **Security-first configuration** - No password SSH, strict firewall rules, limited user access
- **Idempotent scripts** - Safe to run multiple times without breaking existing setup
- **Comprehensive logging** - Full audit trail on Windows and Linux sides

## Prerequisites

- **Windows 10** (build 19041 or later) or **Windows 11**
- **Administrator access**
- **WSL2 support** - Requires CPU with virtualization enabled
- **4GB+ RAM** - Recommended 8GB for Docker workloads
- **GPU (optional)** - NVIDIA GPU with WSL2 GPU support (Windows 11 or recent Windows 10)
- **SSH public key (ed25519 recommended)** - For key-based authentication

## Quick Start

### 1. Prepare Your Environment

```powershell
# Open PowerShell as Administrator
# Navigate to script directory
cd C:\path\to\bootstrap

# Verify both scripts are present
ls *.ps1, *.sh
```

### 2. Configure Script Parameters

Edit `Bootstrap-WslEngine.ps1` and set the configuration at the top of the file:

```powershell
param(
    [string]$DistroName = "Ubuntu-24.04",          # WSL2 distro to install
    [string]$LinuxUser = "llmops",                 # Non-root Linux user
    [int]$SshPort = 2222,                          # SSH port (Windows side)
    [string]$SshPubKey = "C:\Users\YourName\.ssh\id_ed25519.pub",  # Path to public key
    [bool]$EnableGpu = $false,                     # Enable NVIDIA GPU support
    [bool]$DisableDockerDesktopAutostart = $true,  # Disable Docker Desktop autostart
    [string]$LanCidr = "192.168.1.0/24"            # Restrict firewall to this subnet (optional)
)
```

**Configuration Details:**

| Parameter | Default | Description |
|-----------|---------|-------------|
| `$DistroName` | `Ubuntu-24.04` | WSL2 distro (Ubuntu-22.04 or Ubuntu-24.04) |
| `$LinuxUser` | `llmops` | Non-root user created in WSL |
| `$SshPort` | `2222` | Listening port on Windows (forwarded to WSL SSH) |
| `$SshPubKey` | `""` | Path to ed25519 public key file or key content |
| `$EnableGpu` | `$false` | Install NVIDIA Container Toolkit |
| `$DisableDockerDesktopAutostart` | `$true` | Remove Docker Desktop from Windows autostart |
| `$LanCidr` | `""` | Restrict SSH inbound to this subnet (e.g., "192.168.1.0/24"); leave blank for any source |

### 3. Generate SSH Key (if needed)

```powershell
# Generate ed25519 key (recommended)
ssh-keygen -t ed25519 -f $env:USERPROFILE\.ssh\id_ed25519 -N ""

# Display public key content
Get-Content "$env:USERPROFILE\.ssh\id_ed25519.pub"
```

### 4. Run Bootstrap Script

```powershell
# Run as Administrator
Set-ExecutionPolicy -ExecutionPolicy Bypass -Scope Process
.\Bootstrap-WslEngine.ps1
```

**What it does:**
- Enables Windows features (WSL, VirtualMachinePlatform)
- Updates WSL2 kernel
- Installs Ubuntu distro
- Creates Linux user
- Runs `provision.sh` inside WSL as root
- Configures portproxy (Windows → WSL SSH forwarding)
- Creates Windows Firewall rule
- Sets up Scheduled Tasks for automatic recovery
- Disables Docker Desktop autostart (if flag enabled)

**Expected output:**
```
[2025-01-16 14:22:30] [INFO] Windows WSL2 + Docker Bootstrap Starting
[2025-01-16 14:22:31] [INFO] Running with Administrator privilege
[2025-01-16 14:22:32] [INFO] Checking Windows feature: Microsoft-Windows-Subsystem-Linux
...
[2025-01-16 14:35:15] [SUCCESS] Bootstrap completed successfully
==================================================================
Bootstrap Summary
==================================================================
Distro: Ubuntu-24.04
Linux User: llmops
SSH Port: 2222 (via Windows portproxy)
GPU Support: False
Log File: C:\Logs\wsl-bootstrap\bootstrap-20250116-143515.log
...
```

### 5. First-Time WSL Configuration (if systemd was enabled)

If the provisioning script enabled systemd for the first time, restart WSL:

```powershell
# From PowerShell (admin)
wsl.exe --terminate Ubuntu-24.04

# Reconnect (WSL auto-launches on next access)
wsl.exe -d Ubuntu-24.04
```

## Understanding the Architecture

### WSL2 Network Isolation

WSL2 runs as a lightweight virtual machine with **NAT networking**:
- WSL has its own internal IP (e.g., 172.31.x.x)
- Windows host cannot directly receive inbound connections to WSL
- WSL cannot easily access external networks through Windows

**Solution: Port Proxy**

Windows `portproxy` forwards traffic from Windows ports to WSL:

```
LAN Host → Windows (0.0.0.0:2222) → portproxy → WSL (172.31.x.x:2222)
```

### Refresh Mechanism

Because WSL's IP changes on restart or network changes, we need automatic refresh:

1. **Scheduled Task** `Refresh-WSL-PortProxy`:
   - Runs at startup
   - Runs at user logon
   - Runs every 5 minutes
   - Queries current WSL IP via `wsl.exe -d Ubuntu-24.04 -- hostname -I`
   - Updates portproxy rule if IP has changed
   - Logged to `C:\Logs\wsl-bootstrap\portproxy-refresh.log`

2. **Firewall Rule** `WSL-SSH-Port-2222`:
   - Allows inbound TCP on port 2222
   - Optionally restricted to LAN subnet (if `$LanCidr` is set)

## Verification

### Test SSH from Windows

```powershell
# From PowerShell on Windows host
Test-NetConnection -ComputerName localhost -Port 2222

# Should output:
# ComputerName     : localhost
# RemoteAddress    : 127.0.0.1
# RemotePort       : 2222
# TcpTestSucceeded : True
```

### Test SSH from LAN Host

```bash
# From another machine on the network
ssh -p 2222 llmops@<windows-hostname>
# or
ssh -p 2222 llmops@192.168.1.100

# First connection should accept the host key
# Subsequent connections should authenticate via public key
```

### Test Docker

```bash
# Inside WSL
docker --version
docker compose version
docker ps

# Test Docker build and run
docker run --rm hello-world
```

### Test GPU (if enabled)

```bash
# Check GPU visibility in WSL
nvidia-smi

# Test GPU in container
docker run --rm --runtime=nvidia nvidia/cuda:12.0.0-runtime nvidia-smi
```

### Check Portproxy Configuration

```powershell
# View current portproxy rules
netsh interface portproxy show v4tov4

# Expected output:
# Listen on ipv4:             Connect to ipv4:
# Address         Port        Address         Port
# -----------     ----------  -----------     ----------
# 0.0.0.0         2222        172.31.32.5     2222
```

### Check Firewall Rule

```powershell
Get-NetFirewallRule -DisplayName "WSL-SSH-Port-2222"
Get-NetFirewallRule -DisplayName "WSL-SSH-Port-2222" | Get-NetFirewallRuleAdvancedSetting
```

### View Logs

**Windows Bootstrap Log:**
```powershell
Get-Content "C:\Logs\wsl-bootstrap\bootstrap-*.log" -Tail 50
```

**Windows Portproxy Refresh Log:**
```powershell
Get-Content "C:\Logs\wsl-bootstrap\portproxy-refresh.log" -Tail 30
```

**WSL Provisioning Log:**
```bash
wsl -d Ubuntu-24.04 -- tail -f /var/log/wsl-bootstrap.log
```

**WSL SSH Log:**
```bash
wsl -d Ubuntu-24.04 -- sudo tail -f /var/log/auth.log | grep sshd
```

## Directory Structure

After bootstrap, the following directories are created inside WSL:

```
/opt/
├── stacks/          # Docker Compose projects (e.g., /opt/stacks/project1/)
├── models/          # ML/LLM model files
├── data/            # Datasets and working data
├── logs/            # Application logs
└── bootstrap/       # Bootstrap configuration and scripts
```

Directories are owned by the Linux user (default: `llmops`) with full permissions.

## Troubleshooting

### SSH Connection Refused

**Symptom:** `ssh: connect to host 127.0.0.1 port 2222: Connection refused`

**Diagnosis:**
```powershell
# Check if portproxy rule exists
netsh interface portproxy show v4tov4

# Check if SSH is running inside WSL
wsl -d Ubuntu-24.04 -- sudo systemctl status ssh

# Check WSL IP hasn't changed
wsl -d Ubuntu-24.04 -- hostname -I
```

**Solutions:**
1. Restart the portproxy refresh task:
   ```powershell
   Start-ScheduledTask -TaskName "Refresh-WSL-PortProxy" -TaskPath "\WSL-Bootstrap\"
   ```

2. Manually refresh portproxy:
   ```powershell
   # Get current WSL IP
   $wslIp = (wsl -d Ubuntu-24.04 -- hostname -I).Split()[0]

   # Delete and recreate rule
   netsh interface portproxy delete v4tov4 listenport=2222 listenaddress=0.0.0.0
   netsh interface portproxy add v4tov4 listenport=2222 listenaddress=0.0.0.0 `
       connectport=2222 connectaddress=$wslIp
   ```

3. Restart WSL:
   ```powershell
   wsl.exe --terminate Ubuntu-24.04
   wsl.exe -d Ubuntu-24.04 -- whoami  # Reconnect
   ```

### SSH Server Not Running

**Symptom:** SSH port is not responding, even though portproxy rule exists

```bash
# Inside WSL
sudo systemctl status ssh
sudo systemctl restart ssh

# Check SSH listening
sudo netstat -tuln | grep 2222
# or
sudo ss -tuln | grep 2222
```

### Docker Commands Fail with Permission Denied

**Symptom:** `permission denied while trying to connect to the Docker daemon`

```bash
# Your Linux user must be in the docker group
groups $USER

# If docker group is not listed, restart WSL
wsl.exe --terminate Ubuntu-24.04

# Or manually add user to group and log back in
sudo usermod -aG docker $USER
newgrp docker
```

### Firewall Blocking SSH

**Symptom:** SSH works from localhost, but not from LAN hosts

```powershell
# Check firewall rule
Get-NetFirewallRule -DisplayName "WSL-SSH-Port-2222"

# If rule doesn't exist, recreate it
# Re-run the Bootstrap-WslEngine.ps1 script or manually create rule:
New-NetFirewallRule -DisplayName "WSL-SSH-Port-2222" -Direction Inbound `
    -Action Allow -Protocol TCP -LocalPort 2222
```

### WSL Distro Not Launching

**Symptom:** `Error: 0x80370102: The virtual machine could not be started because a required feature is not installed`

**Solution:**
- Ensure Hyper-V is enabled: Settings → Apps → Programs and Features → "Turn Windows features on or off" → Check "Hyper-V"
- Restart Windows
- Re-run Bootstrap-WslEngine.ps1

### Systemd Not Running in WSL

**Symptom:** `systemctl status` says systemd is not running

**Diagnosis:**
```bash
ps -p 1 -o comm=
# Should output: systemd
```

**Solution:**
1. The `provision.sh` script enables systemd via `/etc/wsl.conf`
2. You must restart WSL for changes to take effect:
   ```powershell
   wsl.exe --terminate Ubuntu-24.04
   ```

### GPU Not Visible in Container

**Symptom:** `docker run --rm --runtime=nvidia nvidia/cuda:12.0.0-runtime nvidia-smi` fails

**Diagnosis:**
```bash
# Check GPU is visible in WSL
nvidia-smi

# Check nvidia-container-toolkit is installed
nvidia-ctk --version

# Check Docker is configured for NVIDIA runtime
docker info | grep nvidia
```

**Solutions:**
1. Ensure GPU is enabled in Windows: Settings → System → Graphics settings → "GPU preferences"
2. Verify NVIDIA drivers on Windows:
   ```powershell
   nvidia-smi  # On Windows, if available
   ```
3. Check Docker daemon configuration:
   ```bash
   cat /etc/docker/daemon.json | grep -i nvidia
   ```
4. Restart Docker:
   ```bash
   sudo systemctl restart docker
   ```

### Port 2222 Already in Use

**Symptom:** Portproxy creation fails with "The specified port is in use"

**Solution:**
1. Change the SSH port in configuration:
   ```powershell
   $SshPort = 2223  # Change to different port
   ```

2. Or disable the conflicting service:
   ```powershell
   # Find what's using port 2222
   netstat -ano | findstr :2222

   # Get-Process -Id <PID>
   ```

## Uninstall / Rollback

### Remove Bootstrap Components (Keep WSL)

```powershell
# Remove Scheduled Tasks
Remove-ScheduledTask -TaskName "Refresh-WSL-PortProxy" -TaskPath "\WSL-Bootstrap\" -Confirm:$false

# Remove Firewall Rule
Remove-NetFirewallRule -DisplayName "WSL-SSH-Port-2222" -Confirm:$false

# Remove Portproxy Rule
netsh interface portproxy delete v4tov4 listenport=2222 listenaddress=0.0.0.0

# Remove scripts
Remove-Item -Path "C:\Scripts\RefreshWslPortProxy.ps1" -Force -Confirm:$false
Remove-Item -Path "C:\Scripts\provision.sh" -Force -Confirm:$false

# Remove logs (optional)
# Remove-Item -Path "C:\Logs\wsl-bootstrap" -Recurse -Force
```

### Completely Remove WSL Distro

```powershell
# List installed distros
wsl --list

# Uninstall distro
wsl --uninstall --distribution Ubuntu-24.04

# Or from Settings → Apps → Apps and features → search "Ubuntu" → Uninstall
```

### Disable WSL Completely (Windows features)

```powershell
# As Administrator
Disable-WindowsOptionalFeature -Online -FeatureName Microsoft-Windows-Subsystem-Linux -NoRestart
Disable-WindowsOptionalFeature -Online -FeatureName VirtualMachinePlatform -NoRestart

# Restart Windows
```

## Security Considerations

### SSH Hardening

The `provision.sh` script configures sshd with security best practices:

- ✅ **Public key authentication only** - No password login
- ✅ **No root login** - SSH access limited to non-root user
- ✅ **Rate limiting** - Max 3 auth attempts, 30s grace period
- ✅ **No X11 forwarding** - Reduces attack surface
- ✅ **Ed25519 keys recommended** - Modern, secure key type
- ✅ **Firewall restricted** - Optional LAN subnet restriction

### Docker Daemon Security

- ✅ **No TCP socket exposure** - Only Unix socket, no 2375/2376 exposure
- ✅ **User group access** - Non-root user access via docker group
- ✅ **Rootless mode available** - Can be enabled for additional hardening

To enable Docker rootless mode:
```bash
dockerd-rootless-setuptool.sh install
```

### Network Security

- ✅ **Portproxy only** - WSL2 NAT prevents direct access
- ✅ **Windows Firewall rules** - Inbound SSH restricted by default
- ✅ **LAN restriction** - Optional CIDR block for even stricter access

### Key Rotation

Keep SSH keys secure:

```bash
# On your management machine, rotate keys periodically
ssh-keygen -t ed25519 -f ~/.ssh/id_ed25519_new

# Add new key to authorized_keys in WSL
ssh -p 2222 llmops@windows-host \
    "echo '$(cat ~/.ssh/id_ed25519_new.pub)' >> ~/.ssh/authorized_keys"

# Remove old key
ssh -p 2222 llmops@windows-host "grep -v 'old_key_comment' ~/.ssh/authorized_keys > /tmp/ak && mv /tmp/ak ~/.ssh/authorized_keys"
```

## Maintenance

### Regular Updates

```bash
# Inside WSL, periodically update packages
wsl -d Ubuntu-24.04 -- sudo apt update
wsl -d Ubuntu-24.04 -- sudo apt upgrade -y
```

### Backup Directory Structure

```powershell
# Backup Docker Compose projects and models
robocopy "\\wsl$\Ubuntu-24.04\opt\stacks" "D:\Backup\stacks" /E /XO /XF
robocopy "\\wsl$\Ubuntu-24.04\opt\models" "D:\Backup\models" /E /XO /XF
```

### Monitor Disk Usage

```bash
# Check WSL disk usage
wsl -d Ubuntu-24.04 -- df -h

# Check Docker disk usage
wsl -d Ubuntu-24.04 -- docker system df
```

### Scheduled System Maintenance

The `Refresh-WSL-PortProxy` Scheduled Task runs every 5 minutes, ensuring:
- Portproxy rule is always correct
- SSH is accessible after WSL IP changes
- No manual intervention needed for typical scenarios

## FAQ

**Q: Can I use this on Windows 10 Home?**
A: Yes, WSL2 is supported on Windows 10 Home (build 19041+). Windows 11 Home is also fully supported.

**Q: What if I don't have an NVIDIA GPU?**
A: Set `$EnableGpu = $false`. The script is fully functional without GPU support. CPU containers work normally.

**Q: Can I use Docker Desktop alongside this?**
A: Not recommended, as both compete for resources. The bootstrap script can optionally disable Docker Desktop autostart if installed.

**Q: How do I add more SSH public keys?**
A: SSH into WSL and manually add keys to `~/.ssh/authorized_keys`:
```bash
echo 'ssh-ed25519 AAAA...' >> ~/.ssh/authorized_keys
```

**Q: Can I change SSH port after bootstrap?**
A: Yes, but you'll need to manually update:
1. Edit `$SshPort` in WSL config
2. Update sshd_config in WSL: `sudo nano /etc/ssh/sshd_config`
3. Update portproxy rule via PowerShell
4. Update Firewall rule
5. Update Scheduled Task script

**Q: Is it safe to re-run the bootstrap script?**
A: Yes, it's fully idempotent. Re-running will:
- Skip already-installed components
- Update existing configurations safely
- Refresh portproxy rules
- Log all actions

**Q: Where are the logs stored?**
A: Logs are stored in two places:
- **Windows**: `C:\Logs\wsl-bootstrap\`
- **WSL Linux**: `/var/log/wsl-bootstrap.log`

**Q: Can I use a different Ubuntu version?**
A: Yes, set `$DistroName = "Ubuntu-22.04"` for LTS or `"Ubuntu-24.04"` for latest LTS.

## Support & Contributing

For issues, suggestions, or improvements:
1. Check the **Troubleshooting** section above
2. Review logs in `C:\Logs\wsl-bootstrap\`
3. Verify all prerequisites are met
4. Try re-running the bootstrap script (it's idempotent)

## License

This bootstrap solution is provided as-is for Windows 10/11 Home WSL2 environments. Modify as needed for your security and operational requirements.

---

**Last Updated**: January 2025
**Tested On**: Windows 10 Home (build 19044), Windows 11 Home
**WSL2 Distro**: Ubuntu 22.04 LTS, Ubuntu 24.04 LTS
