# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

**windows-bootstrap** is a production-ready bootstrap solution for Windows 10/11 Home desktops. It sets up a fully containerized Linux environment inside WSL2 with Docker Engine (not Docker Desktop), SSH with key-based authentication, optional NVIDIA GPU support, and automatic service recovery via Windows Scheduled Tasks.

**Target machines:** 3 Windows desktops (NVIDIA GPUs: 2080, 3080, 5080)

## Architecture

### Two-Phase Bootstrap Process

1. **PowerShell Phase (Windows-side)**: `Bootstrap-WslEngine.ps1`
   - Enables Windows features (WSL, VirtualMachinePlatform)
   - Installs/updates WSL2 kernel and Ubuntu distro
   - Initializes WSL distro and creates non-root Linux user
   - **Configures portproxy**: Windows listens on port 2222 and forwards to WSL IP:2222
   - Creates Scheduled Task `Refresh-WSL-PortProxy` that runs every 5 minutes + at startup/logon to keep portproxy rule in sync when WSL IP changes
   - Creates Windows Firewall rule for SSH inbound
   - Installs user's ed25519 SSH public key
   - Logs all actions to `C:\Logs\wsl-bootstrap\`

2. **Bash Phase (WSL-side)**: `provision.sh`
   - Runs inside WSL as root
   - Installs Docker Engine (official repo) + docker compose plugin
   - Enables systemd in `/etc/wsl.conf` for reliable service startup
   - Configures sshd with hardened config (public-key only, no passwords, rate limiting)
   - Optional: Detects and installs NVIDIA Container Toolkit for GPU containers
   - Creates `/opt/{stacks,models,data,logs,bootstrap}` directory structure
   - Logs all actions to `/var/log/wsl-bootstrap.log`

### WSL2 Networking Challenge & Solution

**Problem:** WSL2 uses NAT, so its IP is unreachable from the LAN. Standard portproxy rules become stale when WSL IP changes on restart.

**Solution:**
- Windows portproxy rule: `0.0.0.0:2222 → WSL_IP:2222`
- Scheduled Task that runs every 5 minutes to refresh the rule:
  1. Query current WSL IP via `wsl.exe -d Ubuntu-24.04 -- hostname -I`
  2. Delete and recreate portproxy rule with current IP
  3. Log changes to `C:\Logs\wsl-bootstrap\portproxy-refresh.log`
- Firewall rule allows inbound TCP 2222 (optionally restricted to LAN CIDR)

This ensures SSH access persists across WSL restarts and IP changes without manual intervention.

## Configuration Parameters

Both scripts are idempotent and accept configuration via PowerShell parameters in `Bootstrap-WslEngine.ps1`:

| Parameter | Type | Default | Meaning |
|-----------|------|---------|---------|
| `$DistroName` | string | `Ubuntu-24.04` | WSL distro to install (also supports 22.04) |
| `$LinuxUser` | string | `llmops` | Non-root user created in WSL; used for Docker access |
| `$SshPort` | int | `2222` | SSH listening port on Windows (forwarded to WSL) |
| `$SshPubKey` | string | `""` | Path to ed25519 public key file or raw key content |
| `$EnableGpu` | bool | `$false` | Install NVIDIA Container Toolkit when GPU detected |
| `$DisableDockerDesktopAutostart` | bool | `$true` | Remove Docker Desktop from Windows autostart |
| `$LanCidr` | string | `""` | Restrict firewall to this subnet (e.g., "192.168.1.0/24"); blank = allow all |

These are passed to `provision.sh` via environment variables.

## Key Design Decisions

1. **Ubuntu 24.04 LTS** (not 22.04): Latest LTS, better systemd support, modern packages
2. **Systemd enabled**: Modern service management in WSL; requires first-time restart via `wsl.exe --terminate`
3. **Docker Engine inside WSL** (not Desktop): Lighter, no UI, hidden from Windows
4. **Port 2222**: Standard WSL SSH convention, avoids conflicts
5. **ed25519 keys**: Modern, secure; RSA not recommended
6. **Scheduled Task refresh every 5 minutes**: Catches IP changes quickly, handles reboots
7. **SSH public-key only**: No password auth, strong sshd hardening
8. **No TCP Docker socket**: Only Unix socket; prevents accidental exposure of Docker API

## How to Extend or Modify

### Adding Another SSH Key
Manually append to `~/.ssh/authorized_keys` in WSL:
```bash
ssh -p 2222 llmops@<hostname> "echo 'ssh-ed25519 AAAA...' >> ~/.ssh/authorized_keys"
```

### Changing SSH Port After Bootstrap
1. Edit `$SshPort` parameter and re-run bootstrap (idempotent)
2. Or manually:
   - Update `Port` in WSL `/etc/ssh/sshd_config` and restart sshd
   - Delete old portproxy rule: `netsh interface portproxy delete v4tov4 listenport=2222 listenaddress=0.0.0.0`
   - Create new rule: `netsh interface portproxy add v4tov4 listenport=2223 listenaddress=0.0.0.0 connectport=2223 connectaddress=<wsl-ip>`
   - Update firewall rule

### Adding GPU Support Post-Bootstrap
1. Ensure NVIDIA drivers installed on Windows host
2. Verify GPU visible in WSL: `nvidia-smi`
3. Re-run bootstrap with `$EnableGpu = $true`
4. Or manually in WSL:
   ```bash
   sudo apt-get install -y nvidia-container-toolkit
   nvidia-ctk runtime configure --runtime=docker --config=/etc/docker/daemon.json
   sudo systemctl restart docker
   ```

### Enabling Docker Rootless Mode
From WSL:
```bash
dockerd-rootless-setuptool.sh install
```

## Common Operations

### View Bootstrap Logs
```powershell
# Windows bootstrap logs
Get-Content "C:\Logs\wsl-bootstrap\bootstrap-*.log" -Tail 50

# Windows portproxy refresh logs
Get-Content "C:\Logs\wsl-bootstrap\portproxy-refresh.log" -Tail 30

# WSL provisioning logs
wsl -d Ubuntu-24.04 -- tail -f /var/log/wsl-bootstrap.log

# WSL SSH auth logs
wsl -d Ubuntu-24.04 -- sudo tail -f /var/log/auth.log | grep sshd
```

### Test SSH Connectivity
```powershell
# From Windows
Test-NetConnection -ComputerName localhost -Port 2222

# From LAN host
ssh -p 2222 llmops@<windows-hostname>
```

### Check Portproxy Status
```powershell
netsh interface portproxy show v4tov4
```

### Check Docker Status
```bash
wsl -d Ubuntu-24.04 -- docker ps
wsl -d Ubuntu-24.04 -- docker system df
```

### Manually Refresh Portproxy (if needed)
```powershell
$wslIp = (wsl -d Ubuntu-24.04 -- hostname -I).Split()[0]
netsh interface portproxy delete v4tov4 listenport=2222 listenaddress=0.0.0.0
netsh interface portproxy add v4tov4 listenport=2222 listenaddress=0.0.0.0 connectport=2222 connectaddress=$wslIp
```

### First-Time WSL Systemd Activation
If `provision.sh` enables systemd for first time, manually restart:
```powershell
wsl.exe --terminate Ubuntu-24.04
wsl.exe -d Ubuntu-24.04 -- whoami  # Reconnects and systemd auto-starts
```

## Testing Checklist

When modifying scripts, verify:
1. `Bootstrap-WslEngine.ps1` runs as Administrator without errors
2. Provisioning completes without exit code errors
3. WSL can be queried: `wsl -d Ubuntu-24.04 -- whoami` returns `root`
4. SSH accessible: `Test-NetConnection localhost -Port 2222` returns `$true`
5. Docker works: `wsl -d Ubuntu-24.04 -- docker info` returns daemon info
6. Portproxy rule exists: `netsh interface portproxy show v4tov4` shows the rule
7. Firewall rule exists: `Get-NetFirewallRule -DisplayName "WSL-SSH-Port-2222"` returns rule
8. From another LAN host: `ssh -p 2222 llmops@<hostname>` connects without password
9. If GPU enabled: `wsl -d Ubuntu-24.04 -- nvidia-smi` shows GPU, and `docker run --rm --runtime=nvidia nvidia/cuda:12.0.0-runtime nvidia-smi` works

## Security Notes

- **SSH**: Hardened sshd_config (public-key only, no root, rate limiting, no X11 forwarding)
- **Docker**: Unix socket only, user-group access via docker group, no TCP exposure
- **Firewall**: Optional LAN CIDR restriction to prevent remote access from outside LAN
- **SSH keys**: ed25519 recommended; RSA supported but not recommended
- **Portproxy refresh**: Logged to file; monitor if changes occur unexpectedly

## Idempotency Guarantees

Both scripts are fully idempotent and safe to re-run multiple times:

- PowerShell script checks for existing components before installing/enabling
- Portproxy rules are deleted and recreated each time (not additive)
- Firewall rules are deleted and recreated each time
- SSH keys are appended to `authorized_keys` (safe to run multiple times)
- systemd config is written once; subsequent runs skip if already enabled
- User creation skips if user already exists
- All logging is append-only with timestamps

## File Locations

**Windows:**
- Bootstrap logs: `C:\Logs\wsl-bootstrap\`
- Scheduled Task script: `C:\Scripts\RefreshWslPortProxy.ps1`
- Scheduled Task: `Task Scheduler → WSL-Bootstrap → Refresh-WSL-PortProxy`

**WSL Linux:**
- Provisioning logs: `/var/log/wsl-bootstrap.log`
- SSH config: `/etc/ssh/sshd_config` (backup at `/etc/ssh/sshd_config.bak`)
- Application directories: `/opt/{stacks,models,data,logs,bootstrap}`
- User SSH keys: `/home/llmops/.ssh/authorized_keys`
- systemd config: `/etc/wsl.conf`

## Troubleshooting Entry Points

See README.md "Troubleshooting" section for detailed diagnostic steps for:
- SSH Connection Refused
- SSH Server Not Running
- Docker Permission Denied
- Firewall Blocking SSH
- WSL Distro Not Launching
- Systemd Not Running
- GPU Not Visible
- Port Already in Use

## Repository Structure

```
windows-bootstrap/
├── Bootstrap-WslEngine.ps1    # Main Windows bootstrap (663 lines)
├── provision.sh               # Main WSL provisioning (392 lines)
├── README.md                  # Full user documentation
├── CLAUDE.md                  # This file
├── .gitignore                 # Ignore logs, keys, IDE files
└── ssh-keys/
    └── authorized_keys        # Pre-populated with homelab-deploy ed25519 key
```

## Notes for Future Changes

- Always maintain **idempotency** — scripts must be safe to re-run
- Always add **logging** — Windows scripts log to `C:\Logs\wsl-bootstrap\`, WSL scripts to `/var/log/wsl-bootstrap.log`
- Always verify **portproxy refresh logic** — this is the critical component for persistent SSH access
- **Firewall rules**: Use display names for readability in PowerShell
- **SSH config**: Keep sshd_config hardened; test with `sshd -T` in WSL
- **Docker daemon config**: Changes via `nvidia-ctk` are idempotent (overwrites)
- **Test on multiple machines**: Windows 10 Home, Windows 11 Home, and with/without GPU
