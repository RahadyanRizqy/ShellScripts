#!/usr/bin/env bash
# =============================================================================
# Ubuntu 24.04 LTS One-Shot Provisioning Script (UBCT / Sandbox / Container)
# =============================================================================
# Dirancang agar aman dijalankan langsung via curl atau wget:
#   curl -fsSL <RAW_URL>/provision.sh | bash
#   wget -qO-  <RAW_URL>/provision.sh | bash
#
# Dengan opsi / environment variables:
#   curl -fsSL <RAW_URL>/provision.sh | bash -s -- --tz Asia/Jakarta --with-ttyd
#   curl -fsSL <RAW_URL>/provision.sh | TZ_NAME=UTC SKIP_UNMINIMIZE=1 bash
#   curl -fsSL <RAW_URL>/provision.sh | sudo env TZ_NAME=UTC bash
# =============================================================================

main() {
  set -euo pipefail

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

  log_header "Ubuntu 24.04 Provisioning (UBCT)"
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
  configure_runtime_fixes
  configure_motd
  run_unminimize
  write_provision_summary
  cleanup_apt

  if [[ "$SKIP_VERIFY" != "1" ]]; then
    run_verification
  fi

  log_header "PROVISIONING SELESAI"
  log "Ringkasan tersimpan di /root/PROVISIONED.md"
  log "Buka shell baru atau jalankan: source /etc/profile"
}

# -----------------------------------------------------------------------------
# Helpers
# -----------------------------------------------------------------------------
log()        { printf '[provision] %s\n' "$*"; }
log_warn()   { printf '[provision] WARNING: %s\n' "$*" >&2; }
log_err()    { printf '[provision] ERROR: %s\n' "$*" >&2; }
log_header() { printf '\n=== %s ===\n' "$*"; }

usage() {
  cat <<'EOF'
Penggunaan:
  curl -fsSL <URL>/provision.sh | bash
  wget -qO-  <URL>/provision.sh | bash
  curl -fsSL <URL>/provision.sh | bash -s -- [OPSI]

Opsi CLI:
  --tz <TIMEZONE>        Set timezone (default: Asia/Jakarta)
  --locale <LOCALE>      Set locale utama (default: en_US.UTF-8)
  --hostname <NAME>      Set /etc/hostname dan /etc/hosts (opsional)
  --with-ttyd            Pasang juga ttyd (WebTTY)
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
  if [[ "$(id -u)" -ne 0 ]]; then
    log_err "Script harus dijalankan sebagai root (gunakan: curl -fsSL <URL>/provision.sh | sudo bash)."
    exit 1
  fi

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
# 1. Paket Sistem & Toolset
# -----------------------------------------------------------------------------
install_packages() {
  log_header "[1/10] Update & Instalasi Paket"
  apt-get update </dev/null

  if [[ "$SKIP_UPGRADE" != "1" ]]; then
    log "Menjalankan apt-get full-upgrade..."
    apt-get -y \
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
    # Layanan (tanpa systemd)
    cron logrotate at
    # Arsip & sinkronisasi
    tar zip unzip xz-utils bzip2 p7zip-full unrar-free lz4 zstd rsync
    # Version control
    git git-lfs
    # SSH (+ dropbear fallback untuk runtime tanpa chroot)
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
  apt-get install -y "${pkgs[@]}" </dev/null
}

# -----------------------------------------------------------------------------
# 2. Locale
# -----------------------------------------------------------------------------
enable_locale_entry() {
  local loc="$1"
  [[ -n "$loc" && -f /etc/locale.gen ]] || return 0
  if grep -Eq "^#?[[:space:]]*${loc}[[:space:]]+UTF-8" /etc/locale.gen; then
    sed -i -E "s|^#?[[:space:]]*(${loc}[[:space:]]+UTF-8)|\1|" /etc/locale.gen
  elif ! grep -Eq "^${loc}([[:space:]]|\$)" /etc/locale.gen; then
    printf '%s UTF-8\n' "$loc" >> /etc/locale.gen
  fi
}

configure_locale() {
  log_header "[2/10] Konfigurasi Locale (${LOCALE_PRIMARY})"
  local lang_short="${LOCALE_PRIMARY%%.*}"
  local lang_code="${lang_short%%_*}"

  enable_locale_entry "${LOCALE_PRIMARY}"
  enable_locale_entry "${LOCALE_EXTRA}"
  locale-gen >/dev/null 2>&1 || locale-gen "${LOCALE_PRIMARY}" "${LOCALE_EXTRA}" >/dev/null 2>&1 || true
  update-locale "LANG=${LOCALE_PRIMARY}" "LANGUAGE=${lang_short}:${lang_code}" >/dev/null 2>&1 || true

  cat > /etc/profile.d/99-locale.sh <<EOF
export LANG=${LOCALE_PRIMARY}
export LANGUAGE=${lang_short}:${lang_code}
unset LC_ALL
EOF
  chmod 0644 /etc/profile.d/99-locale.sh
}

# -----------------------------------------------------------------------------
# 3. Timezone
# -----------------------------------------------------------------------------
configure_timezone() {
  log_header "[3/10] Konfigurasi Timezone (${TZ_NAME})"
  if [[ -f "/usr/share/zoneinfo/${TZ_NAME}" ]]; then
    ln -sf "/usr/share/zoneinfo/${TZ_NAME}" /etc/localtime
    printf '%s\n' "${TZ_NAME}" > /etc/timezone
    dpkg-reconfigure -f noninteractive tzdata </dev/null >/dev/null 2>&1 || true
  else
    log_warn "Zoneinfo '/usr/share/zoneinfo/${TZ_NAME}' tidak ditemukan; timezone dilewati."
  fi
}

# -----------------------------------------------------------------------------
# 4. Hostname / /etc/hosts
# -----------------------------------------------------------------------------
configure_hostname() {
  log_header "[4/10] Konfigurasi Hostname & /etc/hosts"
  local current_host
  current_host="$(hostname 2>/dev/null || true)"

  if [[ -n "$PROVISION_HOSTNAME" ]]; then
    printf '%s\n' "$PROVISION_HOSTNAME" > /etc/hostname
    if ! grep -Eq "^127\.0\.1\.1[[:space:]]+${PROVISION_HOSTNAME}(\$|[[:space:]])" /etc/hosts 2>/dev/null; then
      printf '127.0.1.1 %s\n' "$PROVISION_HOSTNAME" >> /etc/hosts
    fi
    log "/etc/hostname diatur ke '${PROVISION_HOSTNAME}'"
  fi

  if [[ -n "$current_host" ]] && ! grep -Eq "[[:space:]]${current_host}(\$|[[:space:]])" /etc/hosts 2>/dev/null; then
    printf '127.0.0.1 %s\n' "$current_host" >> /etc/hosts
    log "Menambahkan '${current_host}' ke /etc/hosts"
  fi
}

# -----------------------------------------------------------------------------
# 5. User ubuntu & sudo
# -----------------------------------------------------------------------------
configure_users() {
  log_header "[5/10] Konfigurasi User & sudo"
  getent group sudo >/dev/null 2>&1 || groupadd sudo

  if id -u ubuntu >/dev/null 2>&1; then
    mkdir -p /home/ubuntu
    if [[ -d /etc/skel ]]; then
      cp -an /etc/skel/. /home/ubuntu/ 2>/dev/null || true
    fi
    usermod -aG sudo ubuntu 2>/dev/null || true
    usermod -s /bin/bash ubuntu 2>/dev/null || true
    chown -R ubuntu:ubuntu /home/ubuntu 2>/dev/null || true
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
  [[ -f "$target_file" ]] || return 0
  if grep -q "provisioning: bash completion" "$target_file"; then
    return 0
  fi
  cat >> "$target_file" <<'EOF'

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
  log_header "[6/10] Konfigurasi Shell, Alias & Bash Completion"
  cat > /etc/profile.d/98-aliases.sh <<'EOF'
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
  chmod 0644 /etc/profile.d/98-aliases.sh

  add_bash_completion_block /root/.bashrc
  add_bash_completion_block /etc/skel/.bashrc
  add_bash_completion_block /home/ubuntu/.bashrc
}

# -----------------------------------------------------------------------------
# 7. Editor Default & Git System Config
# -----------------------------------------------------------------------------
configure_editor_and_git() {
  log_header "[7/10] Konfigurasi Editor (vim) & Git System-wide"
  if [[ -x /usr/bin/vim.basic ]]; then
    update-alternatives --set editor /usr/bin/vim.basic >/dev/null 2>&1 || true
    update-alternatives --set vi /usr/bin/vim.basic >/dev/null 2>&1 || true
  fi

  git config --system init.defaultBranch main
  git config --system core.editor vim
  git config --system color.ui auto
  git config --system pull.rebase false
  git config --system credential.helper store
  if ! git config --system --get-all safe.directory 2>/dev/null | grep -qxF '*'; then
    git config --system --add safe.directory '*'
  fi
  git lfs install --system >/dev/null 2>&1 || true
}

# -----------------------------------------------------------------------------
# 8. SSH Hardening (+ Optional Authorized Keys)
# -----------------------------------------------------------------------------
install_ssh_keys_from_env() {
  [[ -n "$SSH_KEY" ]] || return 0

  install -d -m 0700 /root/.ssh
  touch /root/.ssh/authorized_keys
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

    if grep -qxF -- "$line" /root/.ssh/authorized_keys; then
      log "SSH key sudah ada: ${key_type} ${fingerprint}"
    else
      printf '%s\n' "$line" >> /root/.ssh/authorized_keys
      added=$((added + 1))
      log "SSH key terpasang: ${key_type} ${fingerprint}"
    fi
  done < <(printf '%s\n' "$raw_keys" | sed 's/\\n/\n/g')

  chmod 0600 /root/.ssh/authorized_keys
  chown -R root:root /root/.ssh
  log "authorized_keys diperbarui (+${added} key baru)"
}

configure_ssh() {
  log_header "[8/10] Konfigurasi SSH Hardening"
  mkdir -p /run/sshd
  chmod 0755 /run/sshd
  ssh-keygen -A >/dev/null 2>&1 || true
  install -d -m 0700 /root/.ssh

  if [[ -f /etc/ssh/sshd_config ]]; then
    sed -i 's/^#*PermitRootLogin.*/PermitRootLogin prohibit-password/' /etc/ssh/sshd_config
    sed -i 's/^#*PasswordAuthentication.*/PasswordAuthentication no/' /etc/ssh/sshd_config
    sed -i 's/^#*PubkeyAuthentication.*/PubkeyAuthentication yes/' /etc/ssh/sshd_config
  fi

  install_ssh_keys_from_env

  if [[ -x /usr/sbin/sshd ]]; then
    if /usr/sbin/sshd -t >/dev/null 2>&1; then
      log "Validasi sshd -t: OK"
    else
      log_warn "Validasi sshd -t gagal; periksa /etc/ssh/sshd_config"
    fi
  fi
}

# -----------------------------------------------------------------------------
# 9. Services Hook (tanpa systemd) & MOTD
# -----------------------------------------------------------------------------
configure_services() {
  log_header "[9/10] Konfigurasi Layanan (cron & atd tanpa systemd)"
  cat > /etc/profile.d/00-services.sh <<'EOF'
# No init system in this image/sandbox: start essential services on root login.
if [ "$(id -u)" -eq 0 ]; then
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -x cron >/dev/null 2>&1 || { /etc/init.d/cron start >/dev/null 2>&1 || /usr/sbin/cron >/dev/null 2>&1 || true; }
    pgrep -x atd  >/dev/null 2>&1 || { /etc/init.d/atd  start >/dev/null 2>&1 || true; }
  fi
fi
EOF
  chmod 0644 /etc/profile.d/00-services.sh

  pgrep -x cron >/dev/null 2>&1 || { /etc/init.d/cron start >/dev/null 2>&1 || /usr/sbin/cron >/dev/null 2>&1 || true; }
  pgrep -x atd  >/dev/null 2>&1 || { /etc/init.d/atd  start >/dev/null 2>&1 || true; }
}

configure_runtime_fixes() {
  log_header "[9b/10] Runtime Fixes (Ctrl+C SIGINT & GNU screen ulimit)"

  # 1) Compile helper native /usr/local/bin/sigfix-exec (reset SIGINT/SIGQUIT/job signals ke SIG_DFL)
  if command -v gcc >/dev/null 2>&1; then
    local tmp_c="/tmp/sigfix-exec.$$.c"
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
    if gcc -O2 -Wall -o /usr/local/bin/sigfix-exec "$tmp_c"; then
      chmod 0755 /usr/local/bin/sigfix-exec
      log "Helper /usr/local/bin/sigfix-exec berhasil dikompilasi"
    else
      log_warn "Gagal kompilasi sigfix-exec; fallback Python akan digunakan"
    fi
    rm -f "$tmp_c"
  fi

  # 2) /etc/profile.d/00-runtime-fix.sh: clamp RLIMIT_NOFILE & auto-reset inherited SIGINT=SIG_IGN
  cat > /etc/profile.d/00-runtime-fix.sh <<'EOF'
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
  chmod 0644 /etc/profile.d/00-runtime-fix.sh

  # 3) Clamp ulimit -Sn juga di /etc/bash.bashrc untuk non-login interactive shells
  if [[ -f /etc/bash.bashrc ]] && ! grep -q "provisioning: nofile clamp" /etc/bash.bashrc; then
    cat >> /etc/bash.bashrc <<'EOF'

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
    cat > /usr/local/bin/screen <<'EOF'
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
    chmod 0755 /usr/local/bin/screen
  fi

  # 5) Tuning /etc/screenrc untuk container/proot
  if [[ -f /etc/screenrc ]] && ! grep -q "provisioning: screen tuning" /etc/screenrc; then
    cat >> /etc/screenrc <<'EOF'

# >>> provisioning: screen tuning >>>
deflogin off
vbell off
startup_message off
defutf8 on
defscrollback 10000
# <<< provisioning: screen tuning <<<
EOF
  fi
}

configure_motd() {
  local pretty_os
  pretty_os="$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || echo 'Linux')"
  cat > /etc/motd <<EOF
${pretty_os} (provisioned)
Timezone: ${TZ_NAME}   Locale: ${LOCALE_PRIMARY}
EOF
  chmod 0644 /etc/motd
}

# -----------------------------------------------------------------------------
# 10. Unminimize, Ringkasan & Cleanup
# -----------------------------------------------------------------------------
run_unminimize() {
  log_header "[10/10] Dokumentasi (unminimize) & Cleanup"
  if [[ "$SKIP_UNMINIMIZE" == "1" ]]; then
    log "Melewati unminimize (SKIP_UNMINIMIZE=1)"
    return 0
  fi

  if ! command -v unminimize >/dev/null 2>&1 && has_apt_candidate unminimize; then
    apt-get install -y unminimize </dev/null >/dev/null 2>&1 || true
  fi
  if command -v unminimize >/dev/null 2>&1; then
    log "Menjalankan unminimize untuk mengembalikan man pages..."
    (set +o pipefail; yes | unminimize >/dev/null 2>&1) || true
  else
    log "unminimize tidak tersedia pada distro ini; dilewati."
  fi
}

write_provision_summary() {
  mkdir -p /root/provisioning
  local now_date pretty_os
  now_date="$(date '+%Y-%m-%d %H:%M:%S %Z')"
  pretty_os="$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"' || echo 'Linux')"

  cat > /root/provisioning/README.md <<EOF
# Provisioning ${pretty_os} (UBCT)

Tanggal  : ${now_date}
OS       : ${pretty_os}
Timezone : ${TZ_NAME}
Locale   : ${LOCALE_PRIMARY} (+ ${LOCALE_EXTRA})

## Komponen Terpasang
- Core CLI   : curl, wget, git, git-lfs, vim, nano, less, man-db, manpages, tree,
               bc, jq, pv, moreutils, dos2unix, file, tmux, screen, sudo, bash-completion
- Arsip      : tar, zip, unzip, xz-utils, bzip2, 7z, unrar-free, lz4, zstd, rsync
- Monitoring : htop, procps, psmisc, lsof, strace, sysstat, ncdu, iotop-c, time
- Network    : iproute2, iputils, net-tools, dnsutils, netcat-openbsd, socat,
               tcpdump, nmap, mtr-tiny, whois, telnet, traceroute, iperf3, iftop, aria2
- Dev        : build-essential, python3 + pip + venv + pipx, cmake, gdb, sqlite3,
               libssl-dev, zlib1g-dev, libffi-dev, pkg-config, shellcheck
- SSH        : openssh-client, openssh-server, dropbear-bin (fallback non-chroot)
- Services   : cron, atd, logrotate (auto-start via /etc/profile.d/00-services.sh)

## Konfigurasi
- Locale     : /etc/profile.d/99-locale.sh
- Alias/ENV  : /etc/profile.d/98-aliases.sh (EDITOR=vim, ll, la, l, grep, df, free)
- Git system : init.defaultBranch=main, core.editor=vim, credential.helper=store, safe.directory=*
- SSH        : PermitRootLogin prohibit-password, PasswordAuthentication no, PubkeyAuthentication yes
- Runtime Fix: /etc/profile.d/00-runtime-fix.sh + /usr/local/bin/sigfix-exec (reset SIGINT=SIG_IGN agar Ctrl+C normal)
- Screen Fix : ulimit -Sn <= 65536 + wrapper /usr/local/bin/screen + tuning /etc/screenrc (cegah freeze RLIMIT_NOFILE=1G di proot)

## Update Rutin
  apt-get update && apt-get full-upgrade -y && apt-get autoremove -y
EOF

  ln -sf /root/provisioning/README.md /root/PROVISIONED.md
}

cleanup_apt() {
  if [[ "$SKIP_CLEANUP" == "1" ]]; then
    log "Melewati cleanup apt (SKIP_CLEANUP=1)"
    return 0
  fi

  log "Membersihkan cache apt..."
  apt-get -y autoremove --purge >/dev/null 2>&1 || true
  apt-get -y clean >/dev/null 2>&1 || true
  rm -rf /var/lib/apt/lists/*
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
