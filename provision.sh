#!/bin/bash
# provision.sh - Provision Linux environment inside WSL2 for Docker + SSH + optional GPU
set -e

# ============================================================================
# Configuration & Setup
# ============================================================================
DISTRO_NAME="${DISTRO_NAME:-Ubuntu-24.04}"
LINUX_USER="${LINUX_USER:-llmops}"
SSH_PORT="${SSH_PORT:-2222}"
ENABLE_GPU="${ENABLE_GPU:-false}"
LOG_DIR="${LOG_DIR:-/var/log}"
LOG_FILE="${LOG_DIR}/wsl-bootstrap.log"

# Create log file
mkdir -p "$LOG_DIR"
touch "$LOG_FILE"
chmod 644 "$LOG_FILE"

function log_msg {
    local level="$1"
    shift
    local message="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "[$timestamp] [$level] $message" | tee -a "$LOG_FILE"
}

function log_info {
    log_msg "INFO" "$@"
}

function log_warn {
    log_msg "WARN" "$@"
}

function log_err {
    log_msg "ERROR" "$@"
}

function log_success {
    log_msg "SUCCESS" "$@"
}

# ============================================================================
# System Setup
# ============================================================================
log_info "WSL2 Provisioning Starting"
log_info "Timestamp: $(date)"
log_info "User: $(whoami)"
log_info "Distro: $DISTRO_NAME"
log_info "Linux User: $LINUX_USER"
log_info "SSH Port: $SSH_PORT"
log_info "GPU Support: $ENABLE_GPU"

# Update package list
log_info "Updating package list"
apt-get update -qq
apt-get dist-upgrade -qq -y

# Install required packages
log_info "Installing base packages"
PACKAGES="openssh-server curl wget git jq rsync ca-certificates gnupg lsb-release \
    apt-transport-https software-properties-common systemd sudo nano vim net-tools iputils-ping"

apt-get install -y -qq $PACKAGES 2>&1 | grep -v "^Reading\|^Building\|^Selecting" || true

log_success "Base packages installed"

# ============================================================================
# Systemd Configuration
# ============================================================================
log_info "Configuring systemd in WSL"

# Check if systemd is already enabled
if ! grep -q "^\[interop\]" /etc/wsl.conf 2>/dev/null; then
    log_info "Enabling systemd in /etc/wsl.conf"
    mkdir -p /etc/wsl.conf
    cat > /etc/wsl.conf << 'EOF'
[interop]
enabled = true
appendWindowsPath = true

[systemd]
enabled = true
EOF
    log_warn "Systemd has been enabled. WSL must be restarted for changes to take effect."
    log_warn "User should run 'wsl.exe --terminate $DISTRO_NAME' and reconnect."
else
    log_info "Systemd already configured"
fi

# Wait for systemd to be ready (with timeout)
log_info "Waiting for systemd to be ready..."
for i in {1..30}; do
    if systemctl is-system-running &>/dev/null; then
        log_success "Systemd is ready"
        break
    fi
    if [ $i -eq 30 ]; then
        log_warn "Systemd not fully ready, but continuing (some services may not auto-start)"
    fi
    sleep 1
done

# ============================================================================
# Docker Installation
# ============================================================================
log_info "Installing Docker Engine"

# Add Docker GPG key
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /usr/share/keyrings/docker-archive-keyring.gpg 2>&1 | tee -a "$LOG_FILE"

# Add Docker repository
UBUNTU_VERSION=$(lsb_release -cs)
echo "deb [arch=amd64 signed-by=/usr/share/keyrings/docker-archive-keyring.gpg] https://download.docker.com/linux/ubuntu $UBUNTU_VERSION stable" | \
    tee /etc/apt/sources.list.d/docker.list > /dev/null

apt-get update -qq

# Install Docker and compose plugin
log_info "Installing docker-ce, docker-ce-cli, and docker compose"
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin 2>&1 | grep -v "^Reading\|^Building\|^Selecting" || true

log_success "Docker installed"

# Verify Docker installation
DOCKER_VERSION=$(docker --version)
log_success "Docker version: $DOCKER_VERSION"

COMPOSE_VERSION=$(docker compose version)
log_success "Docker Compose version: $COMPOSE_VERSION"

# Create non-root user and add to docker group
log_info "Configuring Docker user access"
if id "$LINUX_USER" &>/dev/null; then
    log_info "User $LINUX_USER exists, adding to docker group"
    usermod -aG docker "$LINUX_USER" || log_warn "Could not add user to docker group"
else
    log_warn "User $LINUX_USER not found, skipping group assignment"
fi

# Enable Docker daemon
log_info "Enabling Docker daemon"
if systemctl is-active --quiet docker; then
    log_success "Docker daemon is already running"
else
    systemctl enable docker --now 2>&1 | tee -a "$LOG_FILE"
    log_success "Docker daemon enabled and started"
fi

# Wait for docker daemon to be ready
log_info "Waiting for Docker daemon..."
for i in {1..30}; do
    if docker info &>/dev/null; then
        log_success "Docker daemon is responding"
        break
    fi
    if [ $i -eq 30 ]; then
        log_err "Docker daemon not responding after 30 seconds"
        exit 1
    fi
    sleep 1
done

# ============================================================================
# NVIDIA GPU Support (Optional)
# ============================================================================
if [ "$ENABLE_GPU" = "true" ]; then
    log_info "GPU Support Enabled - Installing NVIDIA Container Toolkit"

    # Check for nvidia-smi
    if command -v nvidia-smi &> /dev/null; then
        NVIDIA_GPU_COUNT=$(nvidia-smi --list-gpus 2>/dev/null | wc -l)
        log_success "NVIDIA GPU detected (count: $NVIDIA_GPU_COUNT)"

        # Add NVIDIA GPG key
        curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg 2>&1 | tee -a "$LOG_FILE"

        # Add NVIDIA repository
        DIST=$(. /etc/os-release; echo $ID$VERSION_ID)
        curl -s -L https://nvidia.github.io/libnvidia-container/$(. /etc/os-release; echo $ID$VERSION_ID)/libnvidia-container.list | \
            sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
            tee /etc/apt/sources.list.d/nvidia-container-toolkit.list > /dev/null

        apt-get update -qq
        apt-get install -y -qq nvidia-container-toolkit 2>&1 | grep -v "^Reading\|^Building\|^Selecting" || true

        # Configure Docker daemon for NVIDIA runtime
        log_info "Configuring Docker daemon for NVIDIA runtime"
        nvidia-ctk runtime configure --runtime=docker --config=/etc/docker/daemon.json --cdi.enabled=true 2>&1 | tee -a "$LOG_FILE"

        # Restart Docker daemon
        systemctl restart docker

        log_success "NVIDIA Container Toolkit installed and configured"

        # Verify GPU access in container
        log_info "Testing GPU access in container (this may take a moment)"
        docker run --rm --runtime=nvidia nvidia/cuda:12.0.0-runtime nvidia-smi 2>&1 | tee -a "$LOG_FILE" || \
            log_warn "GPU test container failed (may need to check nvidia-ctk configuration)"
    else
        log_warn "nvidia-smi not found in WSL - GPU support may not be available"
        log_warn "Please ensure NVIDIA drivers are installed on Windows host"
    fi
else
    log_info "GPU support disabled (ENABLE_GPU=$ENABLE_GPU)"
fi

# ============================================================================
# SSH Server Configuration
# ============================================================================
log_info "Configuring SSH Server"

# Create SSH key directory if needed
mkdir -p /run/sshd

# Backup original sshd_config
if [ ! -f /etc/ssh/sshd_config.bak ]; then
    cp /etc/ssh/sshd_config /etc/ssh/sshd_config.bak
fi

# Harden sshd_config
log_info "Hardening SSH configuration"
cat > /etc/ssh/sshd_config << EOF
Port $SSH_PORT
AddressFamily inet
ListenAddress 0.0.0.0

Protocol 2
HostKey /etc/ssh/ssh_host_rsa_key
HostKey /etc/ssh/ssh_host_ed25519_key

# Authentication
PubkeyAuthentication yes
AuthorizedKeysFile .ssh/authorized_keys .ssh/authorized_keys2
PasswordAuthentication no
PermitEmptyPasswords no
ChallengeResponseAuthentication no
UsePAM yes

# User restrictions
AllowUsers $LINUX_USER
PermitRootLogin no
DenyUsers root

# Security hardening
X11Forwarding no
PrintMotd no
PrintLastLog yes
TCPKeepAlive yes
PermitUserEnvironment no
Compression delayed
ClientAliveInterval 300
ClientAliveCountMax 2
MaxAuthTries 3
MaxSessions 10
LoginGraceTime 30s

# Logging
SyslogFacility AUTH
LogLevel INFO

# Subsystems
Subsystem sftp	/usr/lib/openssh/sftp-server

# Strict mode
StrictModes yes
EOF

log_success "SSH configuration updated"

# Generate host keys if missing
log_info "Ensuring SSH host keys exist"
ssh-keygen -A 2>&1 | tee -a "$LOG_FILE"

# Enable and start SSH service
log_info "Enabling SSH service"
systemctl enable ssh --now 2>&1 | tee -a "$LOG_FILE"

# Verify SSH is running
if systemctl is-active --quiet ssh; then
    log_success "SSH service is running on port $SSH_PORT"
else
    log_err "SSH service failed to start"
    systemctl status ssh 2>&1 | tee -a "$LOG_FILE"
    exit 1
fi

# ============================================================================
# Directory Structure
# ============================================================================
log_info "Creating application directory structure"

DIRECTORIES="/opt/stacks /opt/models /opt/data /opt/logs /opt/bootstrap"
for dir in $DIRECTORIES; do
    mkdir -p "$dir"
    chmod 755 "$dir"
    log_info "Created directory: $dir"
done

# Set proper ownership
if id "$LINUX_USER" &>/dev/null; then
    for dir in /opt/stacks /opt/models /opt/data /opt/logs; do
        chown "$LINUX_USER:$LINUX_USER" "$dir"
    done
    log_success "Directory ownership set to $LINUX_USER"
fi

# ============================================================================
# User SSH Key Setup
# ============================================================================
log_info "Setting up SSH for user $LINUX_USER"

if id "$LINUX_USER" &>/dev/null; then
    USER_HOME=$(eval echo "~$LINUX_USER")
    SSH_DIR="$USER_HOME/.ssh"

    mkdir -p "$SSH_DIR"
    chmod 700 "$SSH_DIR"

    # Create empty authorized_keys if it doesn't exist
    if [ ! -f "$SSH_DIR/authorized_keys" ]; then
        touch "$SSH_DIR/authorized_keys"
    fi
    chmod 600 "$SSH_DIR/authorized_keys"

    # Set ownership
    chown -R "$LINUX_USER:$LINUX_USER" "$SSH_DIR"

    log_success "SSH directory configured for $LINUX_USER"
    log_info "Public keys should be added to: $SSH_DIR/authorized_keys"
else
    log_warn "User $LINUX_USER not found, skipping SSH setup"
fi

# ============================================================================
# Verification
# ============================================================================
log_info "Running verification checks"

# Docker check
if docker info &>/dev/null; then
    DOCKER_STATUS=$(docker info | grep "Server Version" | awk -F': ' '{print $2}')
    log_success "Docker is working (Server: $DOCKER_STATUS)"
else
    log_err "Docker verification failed"
    exit 1
fi

# Docker Compose check
if docker compose version &>/dev/null; then
    log_success "Docker Compose is working"
else
    log_err "Docker Compose verification failed"
    exit 1
fi

# SSH check
if netstat -tuln 2>/dev/null | grep -q ":$SSH_PORT "; then
    log_success "SSH is listening on port $SSH_PORT"
else
    log_warn "SSH may not be listening on port $SSH_PORT"
fi

# ============================================================================
# Finalization
# ============================================================================
log_info "==================================================================="
log_success "Provisioning completed successfully"
log_info "==================================================================="
log_info ""
log_info "SSH Configuration:"
log_info "  Port: $SSH_PORT"
log_info "  User: $LINUX_USER"
log_info "  PasswordAuthentication: no"
log_info "  PubkeyAuthentication: yes"
log_info ""
log_info "Docker:"
log_info "  Docker Compose: $(docker compose version | awk '{print $3, $4}')"
log_info "  User group: docker (add $LINUX_USER to sudoers for Docker access)"
log_info ""
if [ "$ENABLE_GPU" = "true" ]; then
    log_info "GPU Support:"
    if command -v nvidia-smi &> /dev/null; then
        nvidia-smi 2>&1 | head -5 | tee -a "$LOG_FILE"
    fi
    log_info ""
fi
log_info "Log file: $LOG_FILE"
log_info "==================================================================="

exit 0
