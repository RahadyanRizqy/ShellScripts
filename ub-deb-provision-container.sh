#!/usr/bin/env bash
set -euo pipefail
# =============================================================================
# Ubuntu / Debian Universal One-Shot Provisioning Script (Container & VPS)
# =============================================================================
# Aman dijalankan sebagai root maupun user non-root (otomatis pakai sudo),
# baik di lingkungan container/sandbox (Docker, Podman, LXC, proot/Altare tanpa
# systemd) maupun VPS/bare-metal Ubuntu/Debian penuh.
#
# Eksekusi langsung via curl atau wget:
#   curl -fsSL <RAW_URL>/ub-deb-provision-container.sh | bash
#   wget -qO-  <RAW_URL>/ub-deb-provision-container.sh | bash
#
# Dengan opsi / environment variables:
#   curl -fsSL <RAW_URL>/ub-deb-provision-container.sh | bash -s -- --tz Asia/Jakarta --with-ttyd
#   curl -fsSL <RAW_URL>/ub-deb-provision-container.sh | TZ_NAME=UTC SKIP_UNMINIMIZE=1 bash
#   curl -fsSL <RAW_URL>/ub-deb-provision-container.sh | sudo env TZ_NAME=UTC bash
#
# Dokumentasi arsitektur & komponen proyek lainnya: lihat PROVISION.md.
# =============================================================================

SUDO=()
IS_CONTAINER=0
CONTAINER_TYPE="host"
HAS_SYSTEMD=0

main() {
  case ":${PATH:-}:" in
    *:/usr/sbin:*) ;;
    *) export PATH="${PATH:-/usr/local/bin:/usr/bin:/bin}:/usr/local/sbin:/usr/sbin:/sbin" ;;
  esac

  export DEBIAN_FRONTEND=noninteractive
  export NEEDRESTART_MODE=a

  # ---------------------------------------------------------------------------
  # Defaults (dapat di-override via env var atau argumen CLI)
  # ---------------------------------------------------------------------------
  TZ_NAME="${TZ_NAME:-Asia/Jakarta}"
  LOCALE_PRIMARY="${LOCALE_PRIMARY:-en_US.UTF-8}"
  LOCALE_EXTRA="${LOCALE_EXTRA:-id_ID.UTF-8}"
  PROVISION_HOSTNAME="${PROVISION_HOSTNAME:-}"
  SSH_KEY="${SSH_KEY:-${SSH_KEYS:-}}"
  INSTALL_TTYD="${INSTALL_TTYD:-0}"
  SKIP_UPGRADE="${SKIP_UPGRADE:-0}"
  SKIP_UNMINIMIZE="${SKIP_UNMINIMIZE:-0}"
  SKIP_CLEANUP="${SKIP_CLEANUP:-0}"
  SKIP_VERIFY="${SKIP_VERIFY:-0}"

  parse_args "$@"

  log_header "Ubuntu / Debian Universal Provisioning (UBCT)"
  setup_privilege_helper
  detect_environment
  check_prereqs

  install_packages
  configure_locale
  configure_timezone
  configure_hostname
  configure_users
  configure_shell_and_aliases
  configure_editor_and_git
  configure_ssh
  configure_services
  configure_vps_system
  configure_runtime_fixes
  configure_motd
  run_unminimize
  write_provision_summary
  cleanup_apt

  if [[ "$SKIP_VERIFY" != "1" ]]; then
    run_verification
  fi

  log_header "PROVISIONING SELESAI"
  log "Environment : ${CONTAINER_TYPE} (container=${IS_CONTAINER}, systemd=${HAS_SYSTEMD})"
  log "Ringkasan   : /root/PROVISIONED.md"
  log "Buka shell baru atau jalankan: source /etc/profile"
}

# -----------------------------------------------------------------------------
# Helpers (Logging, Privilege / sudo, Non-Interactive APT, File I/O)
# -----------------------------------------------------------------------------
log()        { printf '[provision] %s\n' "$*"; }
log_warn()   { printf '[provision] WARNING: %s\n' "$*" >&2; }
log_err()    { printf '[provision] ERROR: %s\n' "$*" >&2; }
log_header() { printf '\n=== %s ===\n' "$*"; }

setup_privilege_helper() {
  if [[ "$(id -u)" -eq 0 ]]; then
    SUDO=()
    log "Hak akses: berjalan sebagai root (tanpa sudo)"
  else
    if ! command -v sudo >/dev/null 2>&1; then
      log_err "Script dijalankan sebagai non-root ($(id -un)), tetapi 'sudo' tidak ditemukan. Jalankan sebagai root atau pasang sudo."
      exit 1
    fi
    SUDO=(sudo)
    log "Hak akses: non-root ($(id -un)); memverifikasi akses sudo..."
    if ! sudo -v </dev/null 2>/dev/null; then
      sudo -v || { log_err "Akses sudo gagal / ditolak."; exit 1; }
    fi
  fi
}

run_root() {
  if [[ "${#SUDO[@]}" -gt 0 ]]; then
    "${SUDO[@]}" "$@"
  else
    "$@"
  fi
}

apt_run() {
  run_root env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get "$@"
}

write_root_file() {
  local target="$1" mode="${2:-0644}"
  run_root tee "$target" >/dev/null
  run_root chmod "$mode" "$target"
}

append_root_file() {
  local target="$1"
  run_root tee -a "$target" >/dev/null
}

# -----------------------------------------------------------------------------
# Deteksi Environment (Container/Sandbox vs VPS/Host & PID 1 systemd)
# -----------------------------------------------------------------------------
detect_environment() {
  IS_CONTAINER=0
  CONTAINER_TYPE="host"
  HAS_SYSTEMD=0

  local virt="" pid1_comm=""
  if command -v systemd-detect-virt >/dev/null 2>&1; then
    virt="$(systemd-detect-virt -c 2>/dev/null || true)"
    if [[ -n "$virt" && "$virt" != "none" ]]; then
      IS_CONTAINER=1
      CONTAINER_TYPE="$virt"
    fi
  fi

  if [[ "$IS_CONTAINER" -eq 0 ]]; then
    if [[ -f /.dockerenv ]]; then
      IS_CONTAINER=1
      CONTAINER_TYPE="docker"
    elif [[ -f /run/.containerenv ]]; then
      IS_CONTAINER=1
      CONTAINER_TYPE="podman"
    elif [[ -r /proc/1/cgroup ]] && grep -Eqi '(docker|containerd|kubepods|lxc|podman|libpod)' /proc/1/cgroup 2>/dev/null; then
      IS_CONTAINER=1
      CONTAINER_TYPE="container-cgroup"
    elif [[ -r /proc/1/environ ]] && tr '\0' '\n' < /proc/1/environ 2>/dev/null | grep -Eq '^container='; then
      IS_CONTAINER=1
      CONTAINER_TYPE="$(tr '\0' '\n' < /proc/1/environ 2>/dev/null | awk -F= '/^container=/{print $2; exit}' || echo 'container')"
    fi
  fi

  pid1_comm="$(ps -p 1 -o comm= 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ "$IS_CONTAINER" -eq 0 ]]; then
    case "$pid1_comm" in
      tini|dumb-init|proot|bash|sh|sleep|docker-init)
        IS_CONTAINER=1
        CONTAINER_TYPE="sandbox/${pid1_comm}"
        ;;
    esac
  fi

  if [[ -d /run/systemd/system && "$pid1_comm" == "systemd" ]]; then
    HAS_SYSTEMD=1
  fi

  log "Terdeteksi environment: type=${CONTAINER_TYPE}, is_container=${IS_CONTAINER}, systemd=${HAS_SYSTEMD} (PID 1=${pid1_comm:-unknown})"
}

usage() {
  cat <<'EOF'
Penggunaan:
  curl -fsSL <URL>/ub-deb-provision-container.sh | bash
  wget -qO-  <URL>/ub-deb-provision-container.sh | bash
  curl -fsSL <URL>/ub-deb-provision-container.sh | bash -s -- [OPSI]
  curl -fsSL <URL>/ub-deb-provision-container.sh | sudo env TZ_NAME=UTC bash

Opsi CLI:
  --tz <TIMEZONE>        Set timezone (default: Asia/Jakarta)
  --locale <LOCALE>      Set locale utama (default: en_US.UTF-8)
  --hostname <NAME>      Set /etc/hostname dan /etc/hosts (opsional)
  --with-ttyd            Pasang juga ttyd & tini (jika tersedia di apt)
  --skip-upgrade         Lewati apt full-upgrade
  --skip-unminimize      Lewati unminimize (man pages tambahan)
  --skip-cleanup         Lewati pembersihan cache apt
  --skip-verify          Lewati tahap verifikasi akhir
  -h, --help             Tampilkan bantuan ini

Environment Variables yang didukung:
  TZ_NAME, LOCALE_PRIMARY, LOCALE_EXTRA, PROVISION_HOSTNAME,
  SSH_KEY / SSH_KEYS, INSTALL_TTYD=1, SKIP_UPGRADE=1,
  SKIP_UNMINIMIZE=1, SKIP_CLEANUP=1, SKIP_VERIFY=1
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --tz)
        [[ $# -ge 2 ]] || { log_err "--tz membutuhkan nilai"; exit 1; }
        TZ_NAME="$2"; shift 2 ;;
      --locale)
        [[ $# -ge 2 ]] || { log_err "--locale membutuhkan nilai"; exit 1; }
        LOCALE_PRIMARY="$2"; shift 2 ;;
      --hostname)
        [[ $# -ge 2 ]] || { log_err "--hostname membutuhkan nilai"; exit 1; }
        PROVISION_HOSTNAME="$2"; shift 2 ;;
      --with-ttyd)
        INSTALL_TTYD=1; shift ;;
      --skip-upgrade)
        SKIP_UPGRADE=1; shift ;;
      --skip-unminimize)
        SKIP_UNMINIMIZE=1; shift ;;
      --skip-cleanup)
        SKIP_CLEANUP=1; shift ;;
      --skip-verify)
        SKIP_VERIFY=1; shift ;;
      -h|--help)
        usage; exit 0 ;;
      *)
        log_err "Opsi tidak dikenal: $1"
        usage >&2
        exit 1 ;;
    esac
  done
}

check_prereqs() {
  if ! command -v apt-get >/dev/null 2>&1; then
    log_err "apt-get tidak ditemukan. Script ini hanya untuk sistem berbasis Ubuntu/Debian."
    exit 1
  fi

  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    log "Terdeteksi OS: ${PRETTY_NAME:-unknown}"
    if [[ "${ID:-}" != "ubuntu" && "${ID:-}" != "debian" ]]; then
      log_warn "Script dioptimalkan untuk Ubuntu/Debian; tetap melanjutkan..."
    fi
  fi
}

has_apt_candidate() {
  local pkg="$1" cand
  cand="$(apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
  [[ -n "$cand" && "$cand" != "(none)" ]]
}

# -----------------------------------------------------------------------------
# 1. Paket Sistem & Toolset (non-interaktif)
# -----------------------------------------------------------------------------
install_packages() {
  log_header "[1/12] Update & Instalasi Paket"
  apt_run update </dev/null

  if [[ "$SKIP_UPGRADE" != "1" ]]; then
    log "Menjalankan apt-get full-upgrade..."
    apt_run -y \
      -o Dpkg::Options::=--force-confdef \
      -o Dpkg::Options::=--force-confold \
      full-upgrade </dev/null
  else
    log "Melewati apt-get full-upgrade (SKIP_UPGRADE=1)"
  fi

  local pkgs=(
    # Core CLI & utilitas dasar
    apt-utils ca-certificates curl wget gnupg lsb-release
    apt-transport-https
    bash-completion command-not-found file less
    man-db manpages manpages-dev tree bc jq pv moreutils dos2unix
    vim nano tmux screen sudo tzdata locales
    # Layanan dasar
    cron logrotate at
    # Arsip & sinkronisasi
    tar zip unzip xz-utils bzip2 p7zip-full unrar-free lz4 zstd rsync
    # Version control
    git git-lfs
    # SSH (+ dropbear fallback untuk runtime container tanpa chroot)
    openssh-client openssh-server dropbear-bin
    # Monitoring & sistem
    htop procps psmisc lsof strace sysstat ncdu iotop-c time
    # Jaringan & troubleshooting
    iproute2 iputils-ping iputils-tracepath net-tools
    netcat-openbsd socat tcpdump nmap mtr-tiny whois telnet
    traceroute iperf3 iftop aria2
    # Dev & build toolchain
    build-essential python3 python3-pip python3-venv python3-dev pipx
    pkg-config cmake gdb sqlite3 libssl-dev zlib1g-dev libffi-dev shellcheck
  )

  # Paket yang namanya berbeda / opsional antar rilis Ubuntu & Debian
  if has_apt_candidate bind9-dnsutils; then
    pkgs+=(bind9-dnsutils)
  elif has_apt_candidate dnsutils; then
    pkgs+=(dnsutils)
  fi

  if has_apt_candidate software-properties-common; then
    pkgs+=(software-properties-common)
  fi

  if [[ "$INSTALL_TTYD" == "1" ]]; then
    for p in ttyd tini; do
      has_apt_candidate "$p" && pkgs+=("$p")
    done
  fi

  log "Memasang ${#pkgs[@]} paket..."
  apt_run install -y \
    -o Dpkg::Options::=--force-confdef \
    -o Dpkg::Options::=--force-confold \
    "${pkgs[@]}" </dev/null
}

# -----------------------------------------------------------------------------
# 2. Locale
# -----------------------------------------------------------------------------
enable_locale_entry() {
  local loc="$1"
  [[ -n "$loc" ]] && run_root test -f /etc/locale.gen || return 0
  if run_root grep -Eq "^#?[[:space:]]*${loc}[[:space:]]+UTF-8" /etc/locale.gen; then
    run_root sed -i -E "s|^#?[[:space:]]*(${loc}[[:space:]]+UTF-8)|\1|" /etc/locale.gen
  elif ! run_root grep -Eq "^${loc}([[:space:]]|\$)" /etc/locale.gen; then
    printf '%s UTF-8\n' "$loc" | append_root_file /etc/locale.gen
  fi
}

configure_locale() {
  log_header "[2/12] Konfigurasi Locale (${LOCALE_PRIMARY})"
  local lang_short="${LOCALE_PRIMARY%%.*}"
  local lang_code="${lang_short%%_*}"

  enable_locale_entry "${LOCALE_PRIMARY}"
  enable_locale_entry "${LOCALE_EXTRA}"
  run_root locale-gen >/dev/null 2>&1 || run_root locale-gen "${LOCALE_PRIMARY}" "${LOCALE_EXTRA}" >/dev/null 2>&1 || true
  run_root update-locale "LANG=${LOCALE_PRIMARY}" "LANGUAGE=${lang_short}:${lang_code}" >/dev/null 2>&1 || true

  write_root_file /etc/profile.d/99-locale.sh 0644 <<EOF
export LANG=${LOCALE_PRIMARY}
export LANGUAGE=${lang_short}:${lang_code}
unset LC_ALL
EOF
}

# -----------------------------------------------------------------------------
# 3. Timezone
# -----------------------------------------------------------------------------
configure_timezone() {
  log_header "[3/12] Konfigurasi Timezone (${TZ_NAME})"
  if [[ -f "/usr/share/zoneinfo/${TZ_NAME}" ]]; then
    if [[ "$HAS_SYSTEMD" -eq 1 ]] && command -v timedatectl >/dev/null 2>&1; then
      run_root timedatectl set-timezone "$TZ_NAME" >/dev/null 2>&1 || true
    fi
    run_root ln -sf "/usr/share/zoneinfo/${TZ_NAME}" /etc/localtime
    printf '%s\n' "${TZ_NAME}" | write_root_file /etc/timezone 0644
    run_root env DEBIAN_FRONTEND=noninteractive dpkg-reconfigure -f noninteractive tzdata </dev/null >/dev/null 2>&1 || true
  else
    log_warn "Zoneinfo '/usr/share/zoneinfo/${TZ_NAME}' tidak ditemukan; timezone dilewati."
  fi
}

# -----------------------------------------------------------------------------
# 4. Hostname / /etc/hosts
# -----------------------------------------------------------------------------
configure_hostname() {
  log_header "[4/12] Konfigurasi Hostname & /etc/hosts"
  local current_host
  current_host="$(hostname 2>/dev/null || true)"

  if [[ -n "$PROVISION_HOSTNAME" ]]; then
    if [[ "$IS_CONTAINER" -eq 0 && "$HAS_SYSTEMD" -eq 1 ]] && command -v hostnamectl >/dev/null 2>&1; then
      run_root hostnamectl set-hostname "$PROVISION_HOSTNAME" >/dev/null 2>&1 || true
    fi
    printf '%s\n' "$PROVISION_HOSTNAME" | write_root_file /etc/hostname 0644
    if ! run_root grep -Eq "^127\.0\.1\.1[[:space:]]+${PROVISION_HOSTNAME}(\$|[[:space:]])" /etc/hosts 2>/dev/null; then
      printf '127.0.1.1 %s\n' "$PROVISION_HOSTNAME" | append_root_file /etc/hosts
    fi
    log "/etc/hostname diatur ke '${PROVISION_HOSTNAME}'"
  fi

  if [[ -n "$current_host" ]] && ! run_root grep -Eq "[[:space:]]${current_host}(\$|[[:space:]])" /etc/hosts 2>/dev/null; then
    printf '127.0.0.1 %s\n' "$current_host" | append_root_file /etc/hosts
    log "Menambahkan '${current_host}' ke /etc/hosts"
  fi
}

# -----------------------------------------------------------------------------
# 5. User ubuntu & sudo
# -----------------------------------------------------------------------------
configure_users() {
  log_header "[5/12] Konfigurasi User & sudo"
  getent group sudo >/dev/null 2>&1 || run_root groupadd sudo

  if id -u ubuntu >/dev/null 2>&1; then
    run_root mkdir -p /home/ubuntu
    if [[ -d /etc/skel ]]; then
      run_root cp -an /etc/skel/. /home/ubuntu/ 2>/dev/null || true
    fi
    run_root usermod -aG sudo ubuntu 2>/dev/null || true
    run_root usermod -s /bin/bash ubuntu 2>/dev/null || true
    run_root chown -R ubuntu:ubuntu /home/ubuntu 2>/dev/null || true
    log "User 'ubuntu' dikonfigurasi (grup sudo, shell /bin/bash)"
  else
    log "User 'ubuntu' tidak ada di sistem ini; dilewati."
  fi
}

# -----------------------------------------------------------------------------
# 6. Shell, Aliases & Bash Completion
# -----------------------------------------------------------------------------
add_bash_completion_block() {
  local target_file="$1"
  run_root test -f "$target_file" || return 0
  if run_root grep -q "provisioning: bash completion" "$target_file"; then
    return 0
  fi
  append_root_file "$target_file" <<'EOF'

# >>> provisioning: bash completion >>>
if ! shopt -oq posix; then
  if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
  elif [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
  fi
fi
# <<< provisioning: bash completion <<<
EOF
}

configure_shell_and_aliases() {
  log_header "[6/12] Konfigurasi Shell, Alias & Bash Completion"
  write_root_file /etc/profile.d/98-aliases.sh 0644 <<'EOF'
export EDITOR=vim
export VISUAL=vim
export PAGER=less
alias ll='ls -alF'
alias la='ls -A'
alias l='ls -CF'
alias grep='grep --color=auto'
alias egrep='egrep --color=auto'
alias df='df -h'
alias free='free -h'
EOF

  add_bash_completion_block /root/.bashrc
  add_bash_completion_block /etc/skel/.bashrc
  add_bash_completion_block /home/ubuntu/.bashrc
}

# -----------------------------------------------------------------------------
# 7. Editor Default & Git System Config
# -----------------------------------------------------------------------------
configure_editor_and_git() {
  log_header "[7/12] Konfigurasi Editor (vim) & Git System-wide"
  if [[ -x /usr/bin/vim.basic ]]; then
    run_root update-alternatives --set editor /usr/bin/vim.basic >/dev/null 2>&1 || true
    run_root update-alternatives --set vi /usr/bin/vim.basic >/dev/null 2>&1 || true
  fi

  run_root git config --system init.defaultBranch main
  run_root git config --system core.editor vim
  run_root git config --system color.ui auto
  run_root git config --system pull.rebase false
  run_root git config --system credential.helper store
  if ! git config --system --get-all safe.directory 2>/dev/null | grep -qxF '*'; then
    run_root git config --system --add safe.directory '*'
  fi
  run_root git lfs install --system >/dev/null 2>&1 || true
}

# -----------------------------------------------------------------------------
# 8. SSH Hardening (+ Optional Authorized Keys)
# -----------------------------------------------------------------------------
set_sshd_directive() {
  local key="$1" val="$2" cfg="/etc/ssh/sshd_config"
  run_root test -f "$cfg" || return 0
  if run_root grep -Eq "^#?[[:space:]]*${key}[[:space:]]+" "$cfg"; then
    run_root sed -i -E "s|^#?[[:space:]]*${key}[[:space:]]+.*|${key} ${val}|" "$cfg"
  else
    printf '%s %s\n' "$key" "$val" | append_root_file "$cfg"
  fi
}

install_ssh_keys_from_env() {
  [[ -n "$SSH_KEY" ]] || return 0

  run_root install -d -m 0700 /root/.ssh
  run_root touch /root/.ssh/authorized_keys
  local added=0 seen=0 line cleaned key_type fingerprint
  local raw_keys="${SSH_KEY#$'\xEF\xBB\xBF'}"

  while IFS= read -r line; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    seen=$((seen + 1))

    cleaned="${line#[\"\']}"
    cleaned="${cleaned%[\"\']}"
    cleaned="${cleaned#"${cleaned%%[![:space:]]*}"}"
    cleaned="${cleaned%"${cleaned##*[![:space:]]}"}"
    line="$cleaned"

    if [[ ! "$line" =~ ^(ssh-(rsa|dss|ed25519)|ecdsa-sha2-[a-z0-9-]+|sk-[a-z0-9@.-]+)[[:space:]]+AAAA[0-9A-Za-z+/]+=* ]]; then
      log_warn "SSH_KEY entri #${seen} bukan public key OpenSSH yang valid; dilewati"
      continue
    fi

    key_type="${line%% *}"
    fingerprint="$(printf '%s\n' "$line" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' || true)"
    fingerprint="${fingerprint:-unknown}"

    if run_root grep -qxF -- "$line" /root/.ssh/authorized_keys; then
      log "SSH key sudah ada: ${key_type} ${fingerprint}"
    else
      printf '%s\n' "$line" | append_root_file /root/.ssh/authorized_keys
      added=$((added + 1))
      log "SSH key terpasang: ${key_type} ${fingerprint}"
    fi
  done < <(printf '%s\n' "$raw_keys" | sed 's/\\n/\n/g')

  run_root chmod 0600 /root/.ssh/authorized_keys
  run_root chown -R root:root /root/.ssh
  log "authorized_keys diperbarui (+${added} key baru)"
}

configure_ssh() {
  log_header "[8/12] Konfigurasi SSH Hardening"
  run_root mkdir -p /run/sshd
  run_root chmod 0755 /run/sshd
  run_root ssh-keygen -A >/dev/null 2>&1 || true
  run_root install -d -m 0700 /root/.ssh

  set_sshd_directive "PermitRootLogin" "prohibit-password"
  set_sshd_directive "PasswordAuthentication" "no"
  set_sshd_directive "PubkeyAuthentication" "yes"

  install_ssh_keys_from_env

  if [[ -x /usr/sbin/sshd ]]; then
    if run_root /usr/sbin/sshd -t >/dev/null 2>&1; then
      log "Validasi sshd -t: OK"
      if [[ "$HAS_SYSTEMD" -eq 1 && "$IS_CONTAINER" -eq 0 ]]; then
        # Pada VPS penuh, hanya reload sshd jika ada authorized_keys agar tidak mengunci sesi password.
        if run_root test -s /root/.ssh/authorized_keys || { [[ -n "${SUDO_USER:-}" ]] && run_root test -s "/home/${SUDO_USER}/.ssh/authorized_keys"; }; then
          run_root systemctl enable ssh >/dev/null 2>&1 || run_root systemctl enable sshd >/dev/null 2>&1 || true
          run_root systemctl reload ssh >/dev/null 2>&1 || run_root systemctl reload sshd >/dev/null 2>&1 || true
          log "systemd ssh service di-enable & di-reload"
        else
          log_warn "Tidak ada authorized_keys ditemukan; skip reload sshd otomatis agar tidak mengunci akses VPS."
        fi
      else
        log "Container / tanpa systemd: melewati systemctl enable/reload ssh"
      fi
    else
      log_warn "Validasi sshd -t gagal; periksa /etc/ssh/sshd_config"
    fi
  fi
}

# -----------------------------------------------------------------------------
# 9. Services (systemd pada VPS vs profile.d hook pada container tanpa systemd)
# -----------------------------------------------------------------------------
configure_services() {
  log_header "[9/12] Konfigurasi Layanan (cron & atd)"
  if [[ "$HAS_SYSTEMD" -eq 1 ]]; then
    log "PID 1 = systemd; mengaktifkan cron & atd via systemctl"
    run_root systemctl enable --now cron >/dev/null 2>&1 || true
    run_root systemctl enable --now atd  >/dev/null 2>&1 || true
  else
    log "PID 1 bukan systemd (${CONTAINER_TYPE}); melewati systemctl enable/restart dan memasang hook /etc/profile.d/00-services.sh"
    write_root_file /etc/profile.d/00-services.sh 0644 <<'EOF'
# No init system in this image/sandbox: start essential services on root login.
if [ "$(id -u)" -eq 0 ]; then
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x cron >/dev/null 2>&1 || { /etc/init.d/cron start >/dev/null 2>&1 || /usr/sbin/cron >/dev/null 2>&1 || true; }
    pgrep -x atd  >/dev/null 2>&1 || { /etc/init.d/atd  start >/dev/null 2>&1 || true; }
  fi
fi
EOF
    pgrep -x cron >/dev/null 2>&1 || { run_root /etc/init.d/cron start >/dev/null 2>&1 || run_root /usr/sbin/cron >/dev/null 2>&1 || true; }
    pgrep -x atd  >/dev/null 2>&1 || { run_root /etc/init.d/atd  start >/dev/null 2>&1 || true; }
  fi
}

# -----------------------------------------------------------------------------
# 10. Langkah Khusus VPS/Host (dilewati aman saat berjalan di container)
# -----------------------------------------------------------------------------
configure_vps_system() {
  log_header "[10/12] Konfigurasi Khusus VPS / Host (sysctl & firewall)"
  if [[ "$IS_CONTAINER" -eq 1 || "$HAS_SYSTEMD" -eq 0 ]]; then
    log "Environment container/sandbox (${CONTAINER_TYPE}) terdeteksi: melewati modifikasi kernel/sysctl dan ufw/firewall."
    return 0
  fi

  # Tuning sysctl dasar yang aman pada VPS/bare-metal (hanya jika /proc/sys writable)
  if [[ -w /proc/sys/net/ipv4/tcp_syncookies ]] || run_root test -w /proc/sys/net/ipv4/tcp_syncookies 2>/dev/null; then
    write_root_file /etc/sysctl.d/99-provision.conf 0644 <<'EOF'
# Managed by ub-deb-provision-container.sh (VPS/host only)
net.ipv4.tcp_syncookies = 1
fs.inotify.max_user_watches = 524288
EOF
    run_root sysctl -p /etc/sysctl.d/99-provision.conf >/dev/null 2>&1 || log_warn "Gagal menerapkan sysctl; dilewati."
    log "Tuning sysctl dasar diterapkan (/etc/sysctl.d/99-provision.conf)"
  else
    log "Kernel /proc/sys read-only; melewati tuning sysctl."
  fi

  # Firewall: hanya pastikan rule SSH tidak terblokir jika ufw sudah terpasang & aktif
  if command -v ufw >/dev/null 2>&1; then
    if run_root ufw status 2>/dev/null | grep -qi '^Status: active'; then
      run_root ufw allow OpenSSH >/dev/null 2>&1 || true
      log "ufw aktif: memastikan rule OpenSSH diizinkan"
    else
      log "ufw terpasang tetapi tidak aktif; tidak mengaktifkan otomatis agar tidak memutus port SSH kustom."
    fi
  else
    log "ufw tidak terpasang; melewati konfigurasi firewall."
  fi
}

# -----------------------------------------------------------------------------
# 11. Runtime Fixes (Container/Proot: Ctrl+C SIGINT & GNU screen ulimit)
# -----------------------------------------------------------------------------
configure_runtime_fixes() {
  log_header "[11/12] Runtime Fixes & Tuning GNU screen"

  # Tuning /etc/screenrc aman dan berguna di container maupun VPS
  if run_root test -f /etc/screenrc && ! run_root grep -q "provisioning: screen tuning" /etc/screenrc; then
    append_root_file /etc/screenrc <<'EOF'

# >>> provisioning: screen tuning >>>
deflogin off
vbell off
startup_message off
defutf8 on
defscrollback 10000
# <<< provisioning: screen tuning <<<
EOF
  fi

  if [[ "$IS_CONTAINER" -eq 0 && "$HAS_SYSTEMD" -eq 1 ]]; then
    log "Berjalan di VPS/host dengan systemd; melewati workaround container/proot (sigfix-exec & screen nofile wrapper)."
    return 0
  fi

  # 1) Compile helper native /usr/local/bin/sigfix-exec (reset SIGINT/SIGQUIT/job signals ke SIG_DFL)
  if command -v gcc >/dev/null 2>&1; then
    local tmp_c
    tmp_c="$(mktemp /tmp/sigfix-exec.XXXXXX.c)"
    cat > "$tmp_c" <<'EOF'
#include <signal.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        return 1;
    }
    sigset_t empty;
    sigemptyset(&empty);
    sigprocmask(SIG_SETMASK, &empty, NULL);
    signal(SIGINT, SIG_DFL);
    signal(SIGQUIT, SIG_DFL);
    signal(SIGTSTP, SIG_DFL);
    signal(SIGTTIN, SIG_DFL);
    signal(SIGTTOU, SIG_DFL);
    signal(SIGPIPE, SIG_DFL);
    execvp(argv[1], &argv[1]);
    return 127;
}
EOF
    if run_root gcc -O2 -Wall -o /usr/local/bin/sigfix-exec "$tmp_c"; then
      run_root chmod 0755 /usr/local/bin/sigfix-exec
      log "Helper /usr/local/bin/sigfix-exec berhasil dikompilasi"
    else
      log_warn "Gagal kompilasi sigfix-exec; fallback Python akan digunakan"
    fi
    rm -f "$tmp_c"
  fi

  # 2) /etc/profile.d/00-runtime-fix.sh: clamp RLIMIT_NOFILE & auto-reset inherited SIGINT=SIG_IGN
  write_root_file /etc/profile.d/00-runtime-fix.sh 0644 <<'EOF'
# Runtime fixes for container / proot environments (e.g. Altare):
# 1) Clamp huge RLIMIT_NOFILE (e.g. 1073741816) so GNU screen and similar tools
#    don't stall iterating close(3..NOFILE) under proot.
_ubct_nofile="$(ulimit -Sn 2>/dev/null || true)"
case "$_ubct_nofile" in
  ''|*[!0-9]*) ;;
  *)
    if [ "$_ubct_nofile" -gt 65536 ] 2>/dev/null; then
      ulimit -Sn 65536 2>/dev/null || true
    fi
    ;;
esac
unset _ubct_nofile

# 2) Reset inherited SIGINT=SIG_IGN (e.g. from altare-sshd) so Ctrl+C works
#    reliably for foreground programs in interactive login shells.
case "$-" in
  *i*)
    if [ -t 0 ] && [ -z "${_UBCT_SIGFIX:-}" ] && [ -n "${BASH_VERSION:-}" ]; then
      _ubct_sigign="$(awk '/^SigIgn:/ {print $2; exit}' /proc/self/status 2>/dev/null || true)"
      _ubct_low="${_ubct_sigign#"${_ubct_sigign%??}"}"
      if [ -n "$_ubct_low" ] && [ $(( 0x$_ubct_low & 2 )) -ne 0 ]; then
        stty isig intr '^C' 2>/dev/null || true
        export _UBCT_SIGFIX=1
        if [ -x /usr/local/bin/sigfix-exec ]; then
          exec /usr/local/bin/sigfix-exec "${BASH:-/bin/bash}" -l
        elif command -v python3 >/dev/null 2>&1; then
          exec python3 -c 'import os,signal,sys; signal.pthread_sigmask(signal.SIG_SETMASK,set()); [signal.signal(s,signal.SIG_DFL) for s in (signal.SIGINT,signal.SIGQUIT,signal.SIGTSTP,signal.SIGTTIN,signal.SIGTTOU,signal.SIGPIPE)]; os.execvp(sys.argv[1], sys.argv[1:])' "${BASH:-/bin/bash}" -l
        fi
      fi
      unset _ubct_sigign _ubct_low
    fi
    ;;
esac
EOF

  # 3) Clamp ulimit -Sn juga di /etc/bash.bashrc untuk non-login interactive shells
  if run_root test -f /etc/bash.bashrc && ! run_root grep -q "provisioning: nofile clamp" /etc/bash.bashrc; then
    append_root_file /etc/bash.bashrc <<'EOF'

# >>> provisioning: nofile clamp >>>
_ubct_nofile="$(ulimit -Sn 2>/dev/null || true)"
case "$_ubct_nofile" in
  ''|*[!0-9]*) ;;
  *)
    if [ "$_ubct_nofile" -gt 65536 ] 2>/dev/null; then
      ulimit -Sn 65536 2>/dev/null || true
    fi
    ;;
esac
unset _ubct_nofile
# <<< provisioning: nofile clamp <<<
EOF
  fi

  # 4) Wrapper /usr/local/bin/screen agar screen selalu cepat & Ctrl+C aktif (termasuk non-interaktif)
  if [[ -x /usr/bin/screen ]]; then
    write_root_file /usr/local/bin/screen 0755 <<'EOF'
#!/bin/sh
# Wrapper to prevent GNU screen from freezing on huge container RLIMIT_NOFILE
# (e.g. 1073741816) under proot, and ensure SIGINT is not ignored inside screen.
_nofile="$(ulimit -Sn 2>/dev/null || true)"
case "$_nofile" in
  ''|*[!0-9]*) ;;
  *)
    if [ "$_nofile" -gt 65536 ] 2>/dev/null; then
      ulimit -Sn 65536 2>/dev/null || true
    fi
    ;;
esac
if [ -x /usr/local/bin/sigfix-exec ]; then
  exec /usr/local/bin/sigfix-exec /usr/bin/screen "$@"
fi
exec /usr/bin/screen "$@"
EOF
  fi
}

configure_motd() {
  local pretty_os
  pretty_os="$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || echo 'Linux')"
  write_root_file /etc/motd 0644 <<EOF
${pretty_os} (provisioned — ${CONTAINER_TYPE})
Timezone: ${TZ_NAME}   Locale: ${LOCALE_PRIMARY}
EOF
}

# -----------------------------------------------------------------------------
# 12. Unminimize, Ringkasan & Cleanup
# -----------------------------------------------------------------------------
run_unminimize() {
  log_header "[12/12] Dokumentasi (unminimize), Ringkasan & Cleanup"
  if [[ "$SKIP_UNMINIMIZE" == "1" ]]; then
    log "Melewati unminimize (SKIP_UNMINIMIZE=1)"
    return 0
  fi

  if ! command -v unminimize >/dev/null 2>&1 && has_apt_candidate unminimize; then
    apt_run install -y unminimize </dev/null >/dev/null 2>&1 || true
  fi
  if command -v unminimize >/dev/null 2>&1; then
    log "Menjalankan unminimize untuk mengembalikan man pages..."
    (set +o pipefail; yes | run_root env DEBIAN_FRONTEND=noninteractive unminimize >/dev/null 2>&1) || true
  else
    log "unminimize tidak tersedia pada distro ini; dilewati."
  fi
}

write_provision_summary() {
  run_root mkdir -p /root/provisioning
  local now_date pretty_os host_label dns_pkg webtty_note svc_note runtime_note
  now_date="$(date '+%Y-%m-%d %H:%M:%S %Z')"
  pretty_os="$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || echo 'Linux')"
  host_label="${PROVISION_HOSTNAME:-$(hostname 2>/dev/null || echo 'unknown')}"

  if dpkg-query -W -f='${Status}\n' bind9-dnsutils 2>/dev/null | grep -q 'install ok installed'; then
    dns_pkg="bind9-dnsutils"
  else
    dns_pkg="dnsutils"
  fi

  webtty_note="tidak dipasang"
  if command -v ttyd >/dev/null 2>&1; then
    webtty_note="ttyd$(command -v tini >/dev/null 2>&1 && echo ' + tini' || true)"
  fi

  if [[ "$HAS_SYSTEMD" -eq 1 ]]; then
    svc_note="\`systemd\` (\`cron\`, \`atd\`)"
  else
    svc_note="\`/etc/profile.d/00-services.sh\` (\`cron\`, \`atd\` tanpa systemd)"
  fi

  if [[ "$IS_CONTAINER" -eq 1 || "$HAS_SYSTEMD" -eq 0 ]]; then
    runtime_note="\`/etc/profile.d/00-runtime-fix.sh\`, \`/usr/local/bin/sigfix-exec\`, \`/usr/local/bin/screen\`, \`/etc/screenrc\`"
  else
    runtime_note="\`/etc/screenrc\`, \`/etc/sysctl.d/99-provision.conf\` (mode VPS/host)"
  fi

  write_root_file /root/provisioning/README.md 0644 <<EOF
# Provisioning Receipt — ${pretty_os}

- **Script**      : \`ub-deb-provision-container.sh\`
- **Tanggal**     : ${now_date}
- **OS**          : ${pretty_os}
- **Environment** : ${CONTAINER_TYPE} (container=${IS_CONTAINER}, systemd=${HAS_SYSTEMD})
- **Hostname**    : ${host_label}
- **Timezone**    : ${TZ_NAME}
- **Locale**      : ${LOCALE_PRIMARY} (extra: ${LOCALE_EXTRA})
- **DNS Tool**    : ${dns_pkg}
- **WebTTY**      : ${webtty_note}

## Konfigurasi Aktif di Host Ini
- Locale & ENV : \`/etc/profile.d/99-locale.sh\`, \`/etc/profile.d/98-aliases.sh\`
- Services     : ${svc_note}
- Runtime/Host : ${runtime_note}
- Git System   : \`init.defaultBranch=main\`, \`core.editor=vim\`, \`credential.helper=store\`, \`safe.directory=*\`, Git LFS
- SSH          : \`PermitRootLogin prohibit-password\`, \`PasswordAuthentication no\`, \`PubkeyAuthentication yes\` (+ \`dropbear-bin\`)

## Pemeliharaan Singkat
\`\`\`bash
apt-get update && apt-get full-upgrade -y && apt-get autoremove -y
dpkg-reconfigure tzdata
\`\`\`
EOF

  run_root ln -sf /root/provisioning/README.md /root/PROVISIONED.md
}

cleanup_apt() {
  if [[ "$SKIP_CLEANUP" == "1" ]]; then
    log "Melewati cleanup apt (SKIP_CLEANUP=1)"
    return 0
  fi

  log "Membersihkan cache apt..."
  apt_run -y autoremove --purge >/dev/null 2>&1 || true
  apt_run -y clean >/dev/null 2>&1 || true
  run_root rm -rf /var/lib/apt/lists/*
}

# -----------------------------------------------------------------------------
# Verifikasi Akhir
# -----------------------------------------------------------------------------
run_verification() {
  log_header "Verifikasi Hasil Provisioning"
  local missing=0 cmd
  local check_cmds=(
    git curl wget vim nano htop tmux screen jq tree ncdu unzip 7z rsync sudo
    python3 pip3 pipx gcc g++ make cmake gdb sqlite3 nmap tcpdump mtr whois
    dig nc socat ip ss netstat traceroute ping iftop iperf3 strace lsof
    pstree shellcheck aria2c at crontab logrotate man dropbear
  )

  for cmd in "${check_cmds[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      log_warn "Tool tidak ditemukan: $cmd"
      missing=$((missing + 1))
    fi
  done

  if [[ "$missing" -eq 0 ]]; then
    log "Semua ${#check_cmds[@]} tool utama tersedia."
  else
    log_warn "${missing} tool tidak ditemukan."
  fi

  local pkg_count disk_usage cron_st atd_st
  pkg_count="$(dpkg-query -f '${Status}\n' -W 2>/dev/null | grep -c 'install ok installed' || true)"
  disk_usage="$(df -h / 2>/dev/null | awk 'NR==2{print $3" / "$2" ("$5")"}' || echo 'n/a')"
  cron_st="$(pgrep -x cron >/dev/null 2>&1 && echo running || echo stopped)"
  atd_st="$(pgrep -x atd >/dev/null 2>&1 && echo running || echo stopped)"

  log "Waktu    : $(date)"
  log "Paket    : ${pkg_count} terpasang"
  log "Disk (/) : ${disk_usage}"
  log "Services : cron=${cron_st}, atd=${atd_st}"
}

main "$@"
