#!/usr/bin/env bash
set -euo pipefail

# ─────────────────────────────────────────
# Colors
# ─────────────────────────────────────────
GREEN="\033[92m"; RED="\033[91m"; YELLOW="\033[93m"
CYAN="\033[96m"; BOLD="\033[1m"; RESET="\033[0m"

ok()   { echo -e "${GREEN}✓${RESET} $*"; }
err()  { echo -e "${RED}✗${RESET} $*"; }
info() { echo -e "${CYAN}→${RESET} $*"; }
warn() { echo -e "${YELLOW}⚠${RESET} $*"; }
bold() { echo -e "${BOLD}$*${RESET}"; }

# ─────────────────────────────────────────
# Detect OS
# ─────────────────────────────────────────
detect_os() {
    case "$(uname -s)" in
        Darwin)  echo "mac" ;;
        Linux)
            if grep -qi microsoft /proc/version 2>/dev/null; then
                echo "wsl"
            else
                echo "linux"
            fi
            ;;
        MINGW*|MSYS*|CYGWIN*) echo "windows" ;;
        *) echo "unknown" ;;
    esac
}

OS=$(detect_os)

bold "\n=== Redis Cluster Tool — Dependency Installer ===\n"

case "$OS" in
    mac)     ok "Detected OS: macOS" ;;
    linux)   ok "Detected OS: Linux" ;;
    wsl)     ok "Detected OS: Windows (WSL)" ;;
    windows) ok "Detected OS: Windows (Git Bash / MSYS2)" ;;
    *)       err "Unknown OS. Exiting."; exit 1 ;;
esac
echo ""

# ─────────────────────────────────────────
# Check helper — returns 0 if found
# ─────────────────────────────────────────
is_installed() { command -v "$1" &>/dev/null; }

# ─────────────────────────────────────────
# Scan dependencies
# ─────────────────────────────────────────
bold "=== Checking Dependencies ===\n"

MISSING=()

check_dep() {
    local cmd="$1" label="$2"
    if is_installed "$cmd"; then
        local ver
        ver=$("$cmd" --version 2>&1 | head -1)
        ok "${label}: ${ver}"
    else
        err "${label}: NOT FOUND"
        MISSING+=("$cmd")
    fi
}

# Container runtime — accept either podman or docker
RUNTIME_FOUND=false
for rt in podman docker; do
    if is_installed "$rt"; then
        ver=$("$rt" --version 2>&1 | head -1)
        ok "Container runtime (${rt}): ${ver}"
        RUNTIME_FOUND=true
        break
    fi
done
$RUNTIME_FOUND || { err "Container runtime: NOT FOUND (need Podman or Docker)"; MISSING+=("podman"); }

check_dep python3      "Python3"
check_dep ansible      "Ansible"
check_dep ansible-playbook "ansible-playbook"

echo ""

# ─────────────────────────────────────────
# Nothing missing → done
# ─────────────────────────────────────────
if [ ${#MISSING[@]} -eq 0 ]; then
    bold "All dependencies are already installed. Nothing to do."
    exit 0
fi

# ─────────────────────────────────────────
# List what will be installed
# ─────────────────────────────────────────
bold "=== Missing Dependencies ==="
for dep in "${MISSING[@]}"; do
    warn "  - $dep"
done
echo ""

read -rp "$(echo -e "${YELLOW}Install missing dependencies now? [y/N]: ${RESET}")" answer
answer="${answer,,}"   # lowercase
if [[ "$answer" != "y" && "$answer" != "yes" ]]; then
    echo -e "\n${RED}Aborted. Run this script again when ready.${RESET}"
    exit 1
fi
echo ""

# ─────────────────────────────────────────
# macOS installer
# ─────────────────────────────────────────
install_mac() {
    bold "=== Installing on macOS ===\n"

    # Homebrew
    if ! is_installed brew; then
        info "Installing Homebrew..."
        /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        # Add brew to PATH for Apple Silicon
        eval "$(/opt/homebrew/bin/brew shellenv 2>/dev/null || true)"
    else
        ok "Homebrew already installed"
    fi

    for dep in "${MISSING[@]}"; do
        case "$dep" in
            podman)
                info "Installing Podman..."
                brew install podman
                podman machine init 2>/dev/null || true
                podman machine start 2>/dev/null || true
                ok "Podman installed"
                ;;
            python3)
                info "Installing Python3..."
                brew install python3
                ok "Python3 installed"
                ;;
            ansible|ansible-playbook)
                if ! is_installed ansible; then
                    info "Installing Ansible..."
                    brew install ansible
                    ok "Ansible installed"
                fi
                ;;
        esac
    done
}

# ─────────────────────────────────────────
# Linux / WSL installer
# ─────────────────────────────────────────
install_linux() {
    bold "=== Installing on Linux / WSL ===\n"

    # Detect package manager
    if is_installed apt-get; then
        PKG="apt"
        info "Using apt..."
        sudo apt-get update -qq
    elif is_installed dnf; then
        PKG="dnf"
    elif is_installed yum; then
        PKG="yum"
    else
        err "No supported package manager found (apt/dnf/yum)."
        exit 1
    fi

    pkg_install() {
        case "$PKG" in
            apt) sudo apt-get install -y "$@" ;;
            dnf) sudo dnf install -y "$@" ;;
            yum) sudo yum install -y "$@" ;;
        esac
    }

    for dep in "${MISSING[@]}"; do
        case "$dep" in
            podman)
                info "Installing Podman..."
                case "$PKG" in
                    apt)
                        pkg_install podman
                        ;;
                    dnf|yum)
                        pkg_install podman
                        ;;
                esac
                ok "Podman installed"
                ;;
            python3)
                info "Installing Python3..."
                pkg_install python3 python3-pip
                ok "Python3 installed"
                ;;
            ansible|ansible-playbook)
                if ! is_installed ansible; then
                    info "Installing Ansible via pip..."
                    python3 -m pip install --user ansible
                    ok "Ansible installed"
                fi
                ;;
        esac
    done
}

# ─────────────────────────────────────────
# Windows (Git Bash / MSYS2) installer
# ─────────────────────────────────────────
install_windows() {
    bold "=== Installing on Windows ===\n"
    warn "Automatic install on native Windows is limited."
    warn "Recommended: Use WSL2 (Windows Subsystem for Linux) for full support.\n"

    for dep in "${MISSING[@]}"; do
        case "$dep" in
            podman)
                info "Download Podman Desktop: https://podman-desktop.io/downloads"
                info "Or run in PowerShell (admin): winget install RedHat.Podman"
                ;;
            python3)
                info "Download Python: https://www.python.org/downloads/windows/"
                info "Or run in PowerShell (admin): winget install Python.Python.3"
                ;;
            ansible|ansible-playbook)
                info "Ansible on Windows requires WSL2."
                info "After WSL2 setup: pip install ansible"
                ;;
        esac
    done

    echo ""
    warn "Please install the above manually, then re-run: ./redis-tool provision ..."
    exit 0
}

# ─────────────────────────────────────────
# Dispatch
# ─────────────────────────────────────────
case "$OS" in
    mac)             install_mac ;;
    linux|wsl)       install_linux ;;
    windows)         install_windows ;;
esac

# ─────────────────────────────────────────
# Final verification
# ─────────────────────────────────────────
echo ""
bold "=== Verifying Installation ===\n"
STILL_MISSING=()
for dep in "${MISSING[@]}"; do
    if [[ "$dep" == "podman" ]]; then
        is_installed podman || is_installed docker || STILL_MISSING+=("container-runtime")
    else
        is_installed "$dep" || STILL_MISSING+=("$dep")
    fi
done

if [ ${#STILL_MISSING[@]} -eq 0 ]; then
    echo -e "${GREEN}${BOLD}All dependencies installed successfully!${RESET}"
    echo -e "\nYou can now run:"
    echo -e "  ${CYAN}./redis-tool provision --version 7.0.15 --masters 3 --replicas-per-master 1${RESET}\n"
else
    err "Still missing: ${STILL_MISSING[*]}"
    warn "Please install them manually and re-run this script."
    exit 1
fi
