#!/usr/bin/env bash
# =============================================================================
#  ERPNext 15 installer v10 - OS-aware Ubuntu LTS (fresh OS, self-signed HTTPS)
#
#  PRE-FLIGHT  sudo + inputs (site name, passwords)
#  STEP 1      Hardware check
#  STEP 2      OS check + FULL system update
#  STEP 3      ERPNext requirement check (network, DNS, locale, time, ports, locks)
#  STEP 4      Install required software ("$PYTHON_BIN", MariaDB, Redis, Node, ...)
#  STEP 5      Install ERPNext (bench, site, apps, production, health checks)
#  STEP 6      Reboot + automatic post-reboot verification
#  LOGS        everything saved to ~/erpnext-install-logs/   (send me latest.log)
#
#  Usage   bash erpnext-installer-v10.sh           # install (as sudo user, NOT root)
#          bash erpnext-installer-v10.sh verify    # health check
#          bash erpnext-installer-v10.sh diag      # dump diagnostics into a log
#  Env     SITE_NAME DB_ROOT_PASS ADMIN_PASS TIMEZONE SSL_MODE=selfsigned|none NO_REBOOT=yes
#          STOP_AFTER=2|4  stop cleanly after that step (for Hyper-V checkpoints)
#
#  RULE    a STEP must fully PASS before the next STEP starts.
#          inside a step: CHECK -> (fail) FIX -> RE-CHECK. Still failing = STOP,
#          diagnostics are appended to the log, and you send me the log.
# =============================================================================
MODE="${1:-install}"
set -o pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8

### ---------------- CONFIG ----------------
BENCH_NAME="${BENCH_NAME:-frappe-bench}"
FRAPPE_BRANCH="${FRAPPE_BRANCH:-version-15}"
SITE_NAME="${SITE_NAME:-}"
DB_ROOT_PASS="${DB_ROOT_PASS:-}"
ADMIN_PASS="${ADMIN_PASS:-}"
TIMEZONE="${TIMEZONE:-Asia/Qatar}"
SSL_MODE="${SSL_MODE:-selfsigned}" # selfsigned = local HTTPS; none = HTTP only
NO_REBOOT="${NO_REBOOT:-no}"
# hardware limits: below MIN = STOP, below REC = warning
MIN_CPU=2;   REC_CPU=4
MIN_RAM_MB=3500; REC_RAM_MB=7500
MIN_DISK_GB=40;  REC_DISK_GB=100; MIN_FREE_GB=25
MIN_SWAP_MB=2000
SSL_DIR="/etc/ssl/erpnext"
SSL_CERT=""
SSL_KEY=""

### ---------------- PATHS ----------------
SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null)"
RUN_USER="${ERP_USER:-$(id -un)}"
USER_HOME="$(getent passwd "$RUN_USER" | cut -d: -f6)"
BENCH_DIR="$USER_HOME/$BENCH_NAME"
LOG_DIR="$USER_HOME/erpnext-install-logs"
CONF_FILE="$LOG_DIR/install.conf"
CRED_FILE="$USER_HOME/erpnext-credentials.txt"
CPU="$(nproc)"
RAM_MB="$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)"
BUF_MB=$(( RAM_MB * 38 / 100 ))
TS="$(date +%F_%H%M%S)"

if [ "$MODE" = install ] && [ "$EUID" -eq 0 ]; then
  echo "Run as a normal sudo user (e.g. xadmin), not root."; exit 1
fi
case "$MODE" in
  install) LOG="$LOG_DIR/erpnext-install-$TS.log" ;;
  verify)  LOG="$LOG_DIR/post-reboot-verify-$TS.log" ;;
  diag)    LOG="$LOG_DIR/diagnostics-$TS.log" ;;
  *) echo "usage: $0 [install|verify|diag]"; exit 2 ;;
esac
mkdir -p "$LOG_DIR"; : > "$LOG"; ln -sf "$LOG" "$LOG_DIR/latest.log"
# everything printed goes to screen AND to the log (ANSI colours stripped in the log)
exec > >(tee >(sed -u -r 's/\x1b\[[0-9;?]*[A-Za-z]//g' >>"$LOG")) 2>&1

### ---------------- FRAMEWORK ----------------
APT="sudo env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -y -o DPkg::Lock::Timeout=300 -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef"
G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; B=$'\e[36m'; N=$'\e[0m'
declare -a SUMMARY
STAGE=""; STAGE_FAILS=0; STEPNO=0; KEEPALIVE=""

log()   { echo "[$(date -u '+%F %TZ')] $*"; }
die()   { echo "${R}$*${N}"; exit 1; }
# run: log the command (passwords masked) then execute it
run()   { local c="$*"; [ -n "$DB_ROOT_PASS" ] && c="${c//"$DB_ROOT_PASS"/***}"; [ -n "$ADMIN_PASS" ] && c="${c//"$ADMIN_PASS"/***}"; log "+ $c"; "$@"; }
# as_user: run a shell snippet as the ERPNext user (works from root/systemd too)
as_user() { if [ "$(id -un)" = "$RUN_USER" ]; then bash -c "$*"; else sudo -u "$RUN_USER" -H bash -c "$*"; fi; }

on_exit() {
  [ -n "$KEEPALIVE" ] && kill "$KEEPALIVE" 2>/dev/null
  [ "$EUID" -eq 0 ] && chown -R "$RUN_USER": "$LOG_DIR" 2>/dev/null
  echo; echo "LOG FILE: $LOG"
  sleep 1
}
trap on_exit EXIT
trap 'die "Interrupted by user."' INT TERM

print_summary() {
  echo; echo "================ SUMMARY ($MODE) ================"
  printf '%-6s | %-7s | %s\n' STATE STEP CHECK
  local s st rest
  for s in "${SUMMARY[@]}"; do
    st="${s%%|*}"; rest="${s#*|}"
    case "$st" in
      PASS|FIXED) printf '%s%-6s%s | %-7s | %s\n' "$G" "$st" "$N" "${rest%%|*}" "${rest#*|}";;
      WARN)       printf '%s%-6s%s | %-7s | %s\n' "$Y" "$st" "$N" "${rest%%|*}" "${rest#*|}";;
      *)          printf '%s%-6s%s | %-7s | %s\n' "$R" "$st" "$N" "${rest%%|*}" "${rest#*|}";;
    esac
  done
}

collect_diag() {
  echo; echo "================ DIAGNOSTICS ($(date -u '+%F %TZ')) ================"
  local c f
  for c in "uptime" "free -h" "df -hT -x tmpfs -x devtmpfs" "ip -br addr" \
           "systemctl --failed --no-pager" \
           "systemctl is-active mariadb nginx supervisor redis-server" \
           "sudo supervisorctl status" "sudo ss -ltnp" "sudo nginx -t" \
           "ls -la $BENCH_DIR/sites" "cat $BENCH_DIR/sites/common_site_config.json" "ls -la $BENCH_DIR/config" "ls -la /etc/supervisor/conf.d /etc/nginx/conf.d" \
           ""$PYTHON_BIN" --version" "node -v" "yarn -v" "mariadb --version" "redis-server -v" "bench --version" \
           "sudo journalctl -u mariadb -n 40 --no-pager" "sudo journalctl -u supervisor -n 30 --no-pager" \
           "tail -n 60 /var/log/apt/term.log | tr '\\r' '\\n' | tail -n 30"; do
    echo; echo "--- \$ $c"; bash -c "$c" 2>&1 | head -n 80
  done
  for f in "$BENCH_DIR/logs/web.error.log" "$BENCH_DIR/logs/web.log" "$BENCH_DIR/logs/worker.error.log" \
           "$BENCH_DIR/logs/schedule.error.log" "$BENCH_DIR/logs/redis-cache.error.log" \
           "$BENCH_DIR/logs/redis-queue.error.log" /var/log/nginx/error.log /var/log/mysql/error.log; do
    [ -e "$f" ] && { echo; echo "--- tail $f"; sudo tail -n 40 "$f" 2>&1; }
  done
}

stage_begin() { STAGE="$1"; STAGE_FAILS=0; STEPNO=0; echo; echo "${B}######## $1 ########${N}"; log "BEGIN $1"; }
stage_end() {
  if [ "$STAGE_FAILS" -gt 0 ]; then
    print_summary; collect_diag
    die "$STAGE FAILED ($STAGE_FAILS check(s)). Setup STOPPED. Send me this log: $LOG"
  fi
  log "$STAGE: ALL PASSED"
  if [ -n "${STOP_AFTER:-}" ] && [ "$STOP_AFTER" = "$STAGE_ID" ]; then
    print_summary
    echo; echo "${G}STOP_AFTER=$STOP_AFTER reached.${N} Take your Hyper-V checkpoint now."
    echo "Continue later with: bash $(basename "$0")   (finished steps just PASS again)"
    exit 0
  fi
}

# step "Label" check_fn fix_fn [hard|soft]
#   hard (default): still failing after fix -> counts as FAIL -> stage stops
#   soft          : still failing after fix -> WARN only
step() {
  local label=$1 chk=$2 fix=$3 sev=${4:-hard} out rc state t0=$SECONDS
  STEPNO=$((STEPNO + 1))
  log "[$STAGE_ID.$STEPNO] CHECK: $label"
  out=$("$chk" 2>&1); rc=$?
  if [ $rc -eq 0 ]; then
    state=PASS
    [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/     | /'
  else
    [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/     | /'
    if [ -n "$fix" ]; then
      log "   check failed -> running fix"
      "$fix"; log "   fix finished (exit $?) -> re-checking"
      out=$("$chk" 2>&1); rc=$?
      [ -n "$out" ] && printf '%s\n' "$out" | sed 's/^/     | /'
    fi
    if [ $rc -eq 0 ]; then state=FIXED
    elif [ "$sev" = soft ]; then state=WARN
    else state=FAIL; STAGE_FAILS=$((STAGE_FAILS + 1)); fi
  fi
  log "   result: $state in $((SECONDS - t0))s"
  SUMMARY+=("$state|$STAGE_ID.$STEPNO|$label")
  case $state in
    PASS|FIXED) echo "   ${G}[$state]${N} $label";;
    WARN)       echo "   ${Y}[WARN]${N} $label (continuing)";;
    FAIL)       echo "   ${R}[FAIL]${N} $label";;
  esac
}
# ==== END FRAMEWORK ====

########################################################################
# STEP 1 - HARDWARE
########################################################################
inventory() {
  log "----- SYSTEM INVENTORY -----"
  ( . /etc/os-release; echo "OS: $PRETTY_NAME" )
  echo "Kernel: $(uname -r) | Arch: $(uname -m) | Host: $(hostname) | User: $RUN_USER"
  lscpu | grep -E '^(Model name|CPU\(s\)|Hypervisor vendor)'
  free -h; df -hT -x tmpfs -x devtmpfs; lsblk; ip -br addr
}
disk_total() { df -BG --output=size  / | tail -1 | tr -dc 0-9; }
disk_free()  { df -BG --output=avail / | tail -1 | tr -dc 0-9; }
swap_mb()    { awk '/SwapTotal/{print int($2/1024)}' /proc/meminfo; }

chk_arch()     { echo "arch=$(uname -m)"; case "$(uname -m)" in x86_64|aarch64) true;; *) false;; esac; }
chk_cpu_min()  { echo "CPU cores=$(nproc) (min $MIN_CPU)"; [ "$(nproc)" -ge "$MIN_CPU" ]; }
chk_cpu_rec()  { echo "CPU cores=$(nproc) (recommended $REC_CPU)"; [ "$(nproc)" -ge "$REC_CPU" ]; }
chk_ram_min()  { local m; m=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo); echo "RAM=${m}MB (min $MIN_RAM_MB)"; [ "$m" -ge "$MIN_RAM_MB" ]; }
chk_ram_rec()  { local m; m=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo); echo "RAM=${m}MB (recommended $REC_RAM_MB)"; [ "$m" -ge "$REC_RAM_MB" ]; }
fix_hw()       { echo "Cannot be fixed inside the OS - raise vCPU/RAM on the hypervisor."; }
chk_swap()     { echo "swap=$(swap_mb)MB (min $MIN_SWAP_MB)"; [ "$(swap_mb)" -ge "$MIN_SWAP_MB" ]; }
fix_swap() {
  if [ ! -f /swapfile ]; then
    run sudo fallocate -l 4G /swapfile && run sudo chmod 600 /swapfile && run sudo mkswap /swapfile
  fi
  run sudo swapon /swapfile
  grep -q '^/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
}
chk_disk_rec() { echo "root size=$(disk_total)G free=$(disk_free)G (recommended ${REC_DISK_GB}G)"; [ "$(disk_total)" -ge "$REC_DISK_GB" ]; }
chk_disk_min() { echo "root size=$(disk_total)G free=$(disk_free)G (min ${MIN_DISK_GB}G, ${MIN_FREE_GB}G free)"; [ "$(disk_total)" -ge "$MIN_DISK_GB" ] && [ "$(disk_free)" -ge "$MIN_FREE_GB" ]; }
fix_disk() {
  local src pv disk part
  src=$(findmnt -no SOURCE /)
  if sudo lvs "$src" >/dev/null 2>&1; then
    run $APT install cloud-guest-utils
    for pv in $(sudo pvs --noheadings -o pv_name | tr -d ' '); do
      disk="/dev/$(lsblk -no pkname "$pv")"
      part=$(cat "/sys/class/block/$(basename "$pv")/partition" 2>/dev/null)
      [ -n "$part" ] && { run sudo growpart "$disk" "$part" || true; }
      run sudo pvresize "$pv" || true
    done
    run sudo lvextend -r -l +100%FREE "$src" || true
  else
    echo "Root is not on LVM - grow the partition manually (growpart + resize2fs)."
  fi
}

########################################################################
# STEP 2 - OS + FULL UPDATE
########################################################################
OS_ID=""; OS_VERSION=""; OS_CODENAME=""
load_os() { . /etc/os-release; OS_ID="$ID"; OS_VERSION="$VERSION_ID"; OS_CODENAME="${VERSION_CODENAME:-unknown}"; }
chk_os() {
  load_os
  echo "Detected: ${PRETTY_NAME:-unknown} | ID=$OS_ID | VERSION=$OS_VERSION | CODENAME=$OS_CODENAME"
  [ "$OS_ID" = ubuntu ] && { [ "$OS_VERSION" = "22.04" ] || [ "$OS_VERSION" = "24.04" ]; }
}
fix_os() {
  load_os
  if [ "$OS_ID" != ubuntu ]; then echo "Unsupported distribution: $OS_ID. Ubuntu LTS only."
  elif [ "$OS_VERSION" = "26.04" ]; then echo "Ubuntu 26.04 detected. ERPNext/Frappe v15 stack is not certified by this v10 build; use Ubuntu 24.04 LTS."
  else echo "Unsupported Ubuntu release $OS_VERSION. Supported: 22.04 and 24.04 LTS."; fi
}
preflight_os_or_exit() {
  if ! chk_os; then fix_os; exit 1; fi
  case "$(uname -m)" in x86_64|aarch64) ;; *) echo "Unsupported CPU architecture: $(uname -m)"; exit 1;; esac
}
chk_aptupdate(){ sudo apt-get update -o DPkg::Lock::Timeout=300 2>&1 | tail -n 5; [ "${PIPESTATUS[0]}" -eq 0 ]; }
fix_aptupdate(){ echo "apt update failed - check network/DNS/proxy/mirrors:"; head -n 15 /etc/apt/sources.list; cat /etc/resolv.conf; }
chk_tz()       { echo "timezone=$(timedatectl show -p Timezone --value) (want $TIMEZONE)"; [ "$(timedatectl show -p Timezone --value)" = "$TIMEZONE" ]; }
fix_tz()       { run sudo timedatectl set-timezone "$TIMEZONE"; }
chk_fullupg()  { local n; n=$(apt-get -s full-upgrade 2>/dev/null | grep -c '^Inst'); echo "pending package updates: $n"; [ "$n" -eq 0 ]; }
fix_fullupg()  {
  run $APT update
  run $APT -o APT::Get::Always-Include-Phased-Updates=true full-upgrade
  run $APT autoremove --purge
}
chk_reboot_pending() { [ ! -f /var/run/reboot-required ] || { echo "reboot required (kernel/libs updated) - will reboot at STEP 6"; false; }; }
fix_reboot_pending() { echo "Deferred: server is rebooted at the end (STEP 6)."; }

########################################################################
# STEP 3 - ERPNEXT REQUIREMENTS (checks)
########################################################################
chk_net() {
  local h code bad=0
  for h in archive.ubuntu.com ppa.launchpadcontent.net github.com pypi.org files.pythonhosted.org \
           registry.npmjs.org registry.yarnpkg.com deb.nodesource.com; do
    code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "https://$h/")
    echo "$h -> HTTP $code"; [ "$code" != 000 ] || bad=1
  done
  return $bad
}
fix_net()      { echo "Unreachable host(s): check gateway, DNS, proxy, firewall."; cat /etc/resolv.conf; run sudo systemctl restart systemd-resolved; sleep 3; }
chk_hostres()  { echo "hostname=$(hostname)"; getent hosts "$(hostname)"; }
fix_hostres()  { echo "127.0.1.1 $(hostname)" | sudo tee -a /etc/hosts; }
chk_locale()   { grep -hE '^(LANG|LC_ALL)=.*[Uu][Tt][Ff]-?8' /etc/default/locale; }
fix_locale()   { run sudo update-locale LANG=C.UTF-8; }
chk_timesync() { echo "NTPSynchronized=$(timedatectl show -p NTPSynchronized --value)"; [ "$(timedatectl show -p NTPSynchronized --value)" = yes ]; }
fix_timesync() { run sudo timedatectl set-ntp true; local i; for i in 1 2 3 4 5 6; do [ "$(timedatectl show -p NTPSynchronized --value)" = yes ] && break; sleep 5; done; }
chk_aptlock() {
  sudo python3 - <<'PY'
import fcntl, sys
bad = []
for p in ("/var/lib/dpkg/lock-frontend", "/var/lib/dpkg/lock", "/var/lib/apt/lists/lock", "/var/cache/apt/archives/lock"):
    try:
        f = open(p, "a")
        fcntl.lockf(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.lockf(f, fcntl.LOCK_UN)
        f.close()
    except OSError:
        bad.append(p)
if bad:
    print("locked:", ", ".join(bad)); sys.exit(1)
print("apt/dpkg locks free")
PY
}
fix_aptlock()  { local i; log "apt/dpkg is locked by another process - waiting (max 5 min)"; for i in $(seq 60); do chk_aptlock >/dev/null 2>&1 && return 0; sleep 5; done; }
chk_ports() {
  local p out bad=0
  for p in 80 443 8000 9000 11000 12000 13000; do
    out=$(sudo ss -ltnpH "sport = :$p")
    if [ -n "$out" ] && ! echo "$out" | grep -qE '"(nginx|gunicorn|python[0-9.]*|node|redis-server)"'; then
      echo "port $p busy: $out"; bad=1
    fi
  done
  [ $bad -eq 0 ] && echo "ports 80 443 8000 9000 11000 12000 13000 free (or used by ERPNext stack)"
  return $bad
}
fix_ports()    { run sudo systemctl disable --now apache2 2>/dev/null; true; }
chk_conflicts() {
  if dpkg -s mysql-server 2>/dev/null | grep -q 'Status: install ok installed'; then echo "mysql-server installed (conflicts with MariaDB)"; return 1; fi
  if systemctl is-active --quiet apache2; then echo "apache2 running (conflicts with nginx)"; return 1; fi
  echo "no conflicting mysql-server/apache2"
}
fix_conflicts(){ run sudo systemctl disable --now apache2 2>/dev/null; true; }

########################################################################
# STEP 4 - INSTALL REQUIRED SOFTWARE
########################################################################
BASE_PKGS="curl wget git ca-certificates gnupg openssl software-properties-common build-essential cron \
libffi-dev libssl-dev pkg-config python3-venv xvfb libfontconfig1 cloud-guest-utils ufw"
chk_base()   { dpkg -s $BASE_PKGS >/dev/null 2>&1; }
fix_base()   { run $APT update; run $APT install $BASE_PKGS; }
PYTHON_BIN=""
UV_BIN="$USER_HOME/.local/bin/uv"
chk_py311() {
  [ -x "$UV_BIN" ] || return 1
  "$UV_BIN" python find 3.11 >/dev/null 2>&1 || return 1
  PYTHON_BIN="$("$UV_BIN" python find 3.11)"
  "$PYTHON_BIN" -c "import sys, venv, ensurepip; print(sys.version.split()[0], 'venv+ensurepip OK')" &&
    echo "Frappe v15 Python selected: $PYTHON_BIN"
}
fix_py311() {
  if [ ! -x "$UV_BIN" ]; then curl -LsSf https://astral.sh/uv/install.sh | sh || return 1; fi
  "$UV_BIN" python install 3.11 || return 1
  PYTHON_BIN="$("$UV_BIN" python find 3.11)" || return 1
  "$PYTHON_BIN" -c "import sys, venv, ensurepip; print(sys.version)"
}
chk_redis()  { command -v redis-server && command -v redis-cli; }
fix_redis()  { run $APT install redis-server redis-tools; }
chk_mdb()    { command -v mariadb && systemctl is-active mariadb; }
chk_mdbver() {
  local v
  v=$(mariadb --version | sed -nE 's/.*Distrib ([0-9]+\.[0-9]+\.[0-9]+).*/\1/p')
  echo "MariaDB version=$v (minimum 10.6.6)"
  [ -n "$v" ] && dpkg --compare-versions "$v" ge "10.6.6"
}
fix_mdb()    { run $APT install mariadb-server mariadb-client libmariadb-dev && run sudo systemctl enable --now mariadb; }
chk_mdbcnf() { grep -qs "innodb_buffer_pool_size = ${BUF_MB}M" /etc/mysql/mariadb.conf.d/99-frappe.cnf && systemctl is-active --quiet mariadb; }
fix_mdbcnf() {
  log "writing /etc/mysql/mariadb.conf.d/99-frappe.cnf (buffer pool ${BUF_MB}M)"
  sudo tee /etc/mysql/mariadb.conf.d/99-frappe.cnf >/dev/null <<EOF
[mysqld]
character-set-client-handshake = FALSE
character-set-server = utf8mb4
collation-server = utf8mb4_unicode_ci
innodb_buffer_pool_size = ${BUF_MB}M
innodb_log_file_size = 512M
max_connections = 200
tmp_table_size = 64M
max_heap_table_size = 64M

[mysql]
default-character-set = utf8mb4
EOF
  run sudo systemctl restart mariadb
}
chk_mdbroot(){ MYSQL_PWD="$DB_ROOT_PASS" mysql -uroot -e "select 1" >/dev/null 2>&1 && echo "root login with password OK"; }
fix_mdbroot(){
  log "+ setting MariaDB root password (hidden), removing anonymous users and test db"
  sudo mariadb <<SQL
ALTER USER 'root'@'localhost' IDENTIFIED VIA mysql_native_password USING PASSWORD('${DB_ROOT_PASS}');
DROP USER IF EXISTS ''@'localhost';
DROP DATABASE IF EXISTS test;
FLUSH PRIVILEGES;
SQL
}
chk_mdbcs()  { local v; v=$(MYSQL_PWD="$DB_ROOT_PASS" mysql -uroot -Nse "select @@character_set_server, @@collation_server" 2>&1); echo "$v"; echo "$v" | grep -q utf8mb4; }
fix_mdbcs()  { run sudo systemctl restart mariadb; }
chk_wk()     { wkhtmltopdf --version 2>&1 | tee /dev/stderr | grep -qi 'with patched qt'; }
fix_wk() {
  local arch f=/tmp/wkhtmltox.deb
  arch=$(dpkg --print-architecture)
  case "$arch" in amd64|arm64) ;; *) echo "Unsupported wkhtmltopdf architecture: $arch"; return 1;; esac
  if [ "$OS_VERSION" = "22.04" ]; then
    run $APT install fontconfig xfonts-75dpi xfonts-base libxrender1 libxext6 xfonts-encodings libssl3 libpng16-16
  else
    run $APT install fontconfig xfonts-75dpi xfonts-base libxrender1 libxext6 xfonts-encodings libssl3t64 libpng16-16t64
  fi
  run curl -fL -o "$f" "https://github.com/wkhtmltopdf/packaging/releases/download/0.12.6.1-3/wkhtmltox_0.12.6.1-2.jammy_${arch}.deb" || return 1
  run $APT install "$f"
  command -v wkhtmltopdf
  wkhtmltopdf --version | grep -qi 'with patched qt'
}
chk_node()   { command -v node >/dev/null || return 1; node -v; local m; m=$(node -p 'process.versions.node.split(".")[0]'); [ "$m" -ge 18 ] && [ "$m" -le 22 ]; }
fix_node() {
  curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash - && run $APT install nodejs
  chk_node >/dev/null 2>&1 || { log "Node 20 repo failed - trying Node 22"; curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash - && run $APT install nodejs; }
}
chk_yarn()   { yarn -v; }
fix_yarn()   { run sudo npm install -g yarn; }
chk_web()    { dpkg -s supervisor nginx >/dev/null 2>&1 && systemctl is-active supervisor nginx; }
fix_web()    { run $APT install supervisor nginx && run sudo systemctl enable --now supervisor nginx; }
chk_bench()  { bench --version; }
fix_bench()  {
  run sudo python3 -m venv /opt/frappe-bench-cli || return 1
  run sudo /opt/frappe-bench-cli/bin/pip install --upgrade pip frappe-bench || return 1
  run sudo ln -sfn /opt/frappe-bench-cli/bin/bench /usr/local/bin/bench
}
chk_ufw()    { sudo ufw status | grep -q inactive && { echo "ufw inactive"; return 0; }; sudo ufw status | grep -q '80/tcp' && echo "ufw allows 80/tcp"; }
fix_ufw()    { run sudo ufw allow 80/tcp; run sudo ufw allow 443/tcp; }
chk_versions() {
  "$PYTHON_BIN" --version && node -v && yarn -v && mariadb --version && redis-server -v && nginx -v 2>&1 \
    && bench --version && wkhtmltopdf --version && git --version
}

########################################################################
# STEP 5 - INSTALL ERPNEXT
########################################################################
redis_ports() { compgen -G "$BENCH_DIR/config/redis_*.conf" >/dev/null || return 0; awk '/^port[[:space:]]/{print $2}' "$BENCH_DIR"/config/redis_*.conf; }
stop_bench_redis() { local p; for p in $(redis_ports); do redis-cli -p "$p" shutdown nosave 2>/dev/null; done; sleep 2; }

chk_init()    { [ -x "$BENCH_DIR/env/bin/python" ] && [ -d "$BENCH_DIR/apps/frappe" ] && echo "bench dir: $BENCH_DIR"; }
fix_init() {
  cd "$USER_HOME" || return 1
  [ -n "$PYTHON_BIN" ] || PYTHON_BIN="$("$UV_BIN" python find 3.11)" || return 1
  [ -d "$BENCH_DIR" ] && mv "$BENCH_DIR" "$BENCH_DIR.failed-$(date +%s)"
  run bench init "$BENCH_NAME" --frappe-branch "$FRAPPE_BRANCH" --python "$PYTHON_BIN"
}
chk_workers() { grep -s gunicorn_workers "$BENCH_DIR/sites/common_site_config.json"; }
fix_workers() { ( cd "$BENCH_DIR" && run bench config set-common-config -c gunicorn_workers $((CPU + 1)) ); }
chk_redisup() {
  local p ports; ports=$(redis_ports); [ -n "$ports" ] || { echo "no bench redis config yet"; return 1; }
  for p in $ports; do redis-cli -p "$p" ping | grep -q PONG || { echo "redis :$p down"; return 1; }; done
  echo "bench redis up on ports: $(echo $ports)"
}
fix_redisup() {
  compgen -G "$BENCH_DIR/config/redis_*.conf" >/dev/null || ( cd "$BENCH_DIR" && run bench setup redis )
  local f; for f in "$BENCH_DIR"/config/redis_*.conf; do run redis-server "$f" --daemonize yes; done
  sleep 3
}
chk_site() {
  [ -f "$BENCH_DIR/sites/$SITE_NAME/site_config.json" ] && as_user "cd '$BENCH_DIR' && bench --site '$SITE_NAME' list-apps"
}
fix_site() {
  local force=""; [ -d "$BENCH_DIR/sites/$SITE_NAME" ] && force="--force"
  ( cd "$BENCH_DIR" && run bench new-site "$SITE_NAME" $force --mariadb-root-password "$DB_ROOT_PASS" --admin-password "$ADMIN_PASS" )
}
chk_getpay()  { [ -d "$BENCH_DIR/apps/payments" ] && echo "apps/payments present"; }
fix_getpay()  { ( cd "$BENCH_DIR" && run bench get-app payments --branch "$FRAPPE_BRANCH" ); }
chk_geterp()  { [ -d "$BENCH_DIR/apps/erpnext" ] && echo "apps/erpnext present"; }
fix_geterp()  { ( cd "$BENCH_DIR" && run bench get-app erpnext --branch "$FRAPPE_BRANCH" ); }
chk_instapp() { local o; o=$(as_user "cd '$BENCH_DIR' && bench --site '$SITE_NAME' list-apps" 2>&1); echo "$o"; echo "$o" | grep -q erpnext; }
fix_instapp() { ( cd "$BENCH_DIR" && run bench --site "$SITE_NAME" install-app erpnext ); }
chk_use() {
  local configured
  configured=$(jq -r '.default_site // empty' "$BENCH_DIR/sites/common_site_config.json" 2>/dev/null)
  echo "default_site=$configured"
  [ "$configured" = "$SITE_NAME" ] && [ -f "$BENCH_DIR/sites/$SITE_NAME/site_config.json" ]
}
fix_use() {
  (
    cd "$BENCH_DIR" &&
    run bench --site "$SITE_NAME" enable-scheduler &&
    run bench --site "$SITE_NAME" set-maintenance-mode off &&
    run bench config set-common-config -c default_site "$SITE_NAME"
  )
}
fix_perms() {
  log "permissions: nginx needs to read the bench dir; secrets are re-tightened"
  chmod o+x "$USER_HOME"
  chmod -R o+rX "$BENCH_DIR"
  chmod -R o-rwx "$BENCH_DIR"/sites/*/private "$BENCH_DIR"/sites/*/site_config.json \
                 "$BENCH_DIR"/sites/common_site_config.json "$BENCH_DIR"/config 2>/dev/null
  chmod o+x "$BENCH_DIR/config" 2>/dev/null
  chmod 600 "$CRED_FILE" 2>/dev/null
  true
}
chk_prod() {
  [ -s "$BENCH_DIR/config/supervisor.conf" ] &&
    [ -s "$BENCH_DIR/config/nginx.conf" ] &&
    [ -e "/etc/supervisor/conf.d/${BENCH_NAME}.conf" ] &&
    [ -e "/etc/nginx/conf.d/${BENCH_NAME}.conf" ] &&
    [ -s /etc/nginx/conf.d/00-frappe-log-format.conf ] &&
    sudo nginx -t 2>&1 &&
    echo "generated Supervisor and Nginx configs are linked"
}
fix_prod() {
  log "stopping temporary bench Redis; Supervisor will manage bench Redis"
  stop_bench_redis
  fix_perms

  # Let Bench install/configure production prerequisites and permissions.
  ( cd "$BENCH_DIR" && run sudo bench setup production "$RUN_USER" --yes ) || return 1

  # Explicitly generate and link both configs. This avoids relying on
  # version-dependent automatic linking by `bench setup production`.
  as_user "cd '$BENCH_DIR' && bench setup supervisor" || return 1
  as_user "cd '$BENCH_DIR' && bench setup nginx" || return 1
  [ -s "$BENCH_DIR/config/supervisor.conf" ] || { echo "Supervisor config was not generated"; return 1; }
  [ -s "$BENCH_DIR/config/nginx.conf" ] || { echo "Nginx config was not generated"; return 1; }

  run sudo ln -sfn "$BENCH_DIR/config/supervisor.conf" "/etc/supervisor/conf.d/${BENCH_NAME}.conf"
  run sudo ln -sfn "$BENCH_DIR/config/nginx.conf" "/etc/nginx/conf.d/${BENCH_NAME}.conf"
  run sudo rm -f /etc/nginx/sites-enabled/default

  # Frappe's generated Nginx vhost uses access_log ... main;.
  # Ubuntu's stock nginx.conf does not define this named format on every
  # image, so define it in conf.d (included from the http context) first.
  run sudo tee /etc/nginx/conf.d/00-frappe-log-format.conf >/dev/null <<'NGINXLOG'
log_format main '$remote_addr - $remote_user [$time_local] "$request" '
                '$status $body_bytes_sent "$http_referer" '
                '"$http_user_agent" "$http_x_forwarded_for"';
NGINXLOG

  run sudo nginx -t || return 1
  run sudo systemctl enable supervisor nginx
  run sudo systemctl restart supervisor
  run sudo supervisorctl reread
  run sudo supervisorctl update
  run sudo systemctl restart nginx
  sleep 5
  sudo supervisorctl status
}
chk_sup() {
  local s i
  for i in 1 2 3 4 5 6; do
    s=$(sudo supervisorctl status 2>&1)
    if [ -n "$s" ] && ! echo "$s" | grep -qvE 'RUNNING'; then
      echo "$s"; return 0
    fi
    sleep 10
  done
  echo "$s"; return 1
}
fix_sup() { run sudo supervisorctl reread; run sudo supervisorctl update; run sudo supervisorctl restart all; sleep 20; }
chk_http() {
  local i c8 c80 ping
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    c8=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Host: $SITE_NAME" http://127.0.0.1:8000/)
    c80=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -H "Host: $SITE_NAME" http://127.0.0.1/)
    if [ "$SSL_MODE" = selfsigned ]; then
      ping=$(curl -k -sS -L -m 15 --resolve "$SITE_NAME:443:127.0.0.1" "https://$SITE_NAME/api/method/ping")
    else
      ping=$(curl -s -m 10 -H "Host: $SITE_NAME" http://127.0.0.1/api/method/ping)
    fi
    echo "try $i: gunicorn:8000=$c8 nginx:80=$c80 ping=$ping"
    [[ $c8 =~ ^[23] ]] && [[ $c80 =~ ^[23] ]] && [[ $ping == *pong* ]] && return 0
    sleep 5
  done
  return 1
}
fix_http() { run sudo supervisorctl restart all; run sudo systemctl restart nginx; sleep 30; }

# Self-signed certificate for private/internal deployments. The certificate
# includes both the site DNS name and the VM's current primary IPv4 address.
chk_ssl() {
  [ "$SSL_MODE" = selfsigned ] || return 0
  local code
  # SSL_DIR is intentionally root-only (0700), so xadmin cannot stat these
  # files directly. Check them through sudo, matching Nginx's access context.
  sudo test -s "$SSL_CERT" || { echo "SSL certificate missing or unreadable by root: $SSL_CERT"; return 1; }
  sudo test -s "$SSL_KEY" || { echo "SSL private key missing or unreadable by root: $SSL_KEY"; return 1; }
  sudo openssl x509 -in "$SSL_CERT" -noout -checkend 0 >/dev/null || {
    echo "SSL certificate is invalid or expired: $SSL_CERT"; return 1;
  }
  grep -q 'listen 443 ssl;' "$BENCH_DIR/config/nginx.conf" || {
    echo "Generated Frappe Nginx config has no HTTPS listener"; return 1;
  }
  [ -s "/etc/nginx/conf.d/00-erpnext-http-redirect.conf" ] || {
    echo "HTTP-to-HTTPS redirect config missing"; return 1;
  }
  sudo nginx -t || return 1
  code=$(curl -k -sS -o /dev/null -m 15 --resolve "$SITE_NAME:443:127.0.0.1" -w '%{http_code}' "https://$SITE_NAME/" 2>&1) || {
    echo "HTTPS curl failed: $code"; return 1;
  }
  echo "HTTPS response code=$code"
  [[ "$code" =~ ^[23][0-9][0-9]$ ]] || return 1
  sudo ss -ltnH 'sport = :443' | grep -q .
}
fix_ssl() {
  [ "$SSL_MODE" = selfsigned ] || return 0
  local ip tmpconf
  ip="$(hostname -I | awk '{print $1}')"
  [ -n "$ip" ] || { echo "Could not determine server IPv4 address for certificate SAN"; return 1; }
  run sudo install -d -m 700 "$SSL_DIR" || return 1
  if [ ! -s "$SSL_CERT" ] || [ ! -s "$SSL_KEY" ]; then
    tmpconf="$(mktemp)"
    cat > "$tmpconf" <<EOFSSL
[ req ]
distinguished_name = dn
x509_extensions = v3_req
prompt = no
[ dn ]
CN = $SITE_NAME
[ v3_req ]
subjectAltName = @alt_names
keyUsage = critical, digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
[ alt_names ]
DNS.1 = $SITE_NAME
IP.1 = $ip
EOFSSL
    run sudo openssl req -x509 -nodes -newkey rsa:3072 -sha256 -days 825 \
      -keyout "$SSL_KEY" -out "$SSL_CERT" -config "$tmpconf" || { rm -f "$tmpconf"; return 1; }
    rm -f "$tmpconf"
    run sudo chmod 600 "$SSL_KEY"
    run sudo chmod 644 "$SSL_CERT"
  fi

  # Change the generated Frappe virtual host from HTTP to HTTPS.
  # Bench regenerates this file on a fresh install, so patch it after bench setup nginx.
  sudo python3 - "$BENCH_DIR/config/nginx.conf" "$SSL_CERT" "$SSL_KEY" <<'PYSSL'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
cert, key = sys.argv[2], sys.argv[3]
s = p.read_text()
if 'listen 443 ssl;' not in s:
    if 'listen 80;' not in s:
        raise SystemExit('Could not find generated Frappe listen 80; directive')
    s = s.replace('listen 80;', 'listen 443 ssl;', 1)
    s = s.replace('listen [::]:80;', 'listen [::]:443 ssl;', 1)
    marker = 'listen 443 ssl;'
    insert = marker + f'\n    ssl_certificate {cert};\n    ssl_certificate_key {key};\n    ssl_protocols TLSv1.2 TLSv1.3;\n    ssl_session_cache shared:ERPNextSSL:10m;'
    s = s.replace(marker, insert, 1)
else:
    if 'ssl_certificate ' not in s:
        s = s.replace('listen 443 ssl;', 'listen 443 ssl;\n    ssl_certificate ' + cert + ';\n    ssl_certificate_key ' + key + ';\n    ssl_protocols TLSv1.2 TLSv1.3;', 1)
p.write_text(s)
PYSSL
  [ "$?" -eq 0 ] || return 1
  run sudo tee /etc/nginx/conf.d/00-erpnext-http-redirect.conf >/dev/null <<EOFREDIR
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _ $SITE_NAME;
    return 301 https://\$host\$request_uri;
}
EOFREDIR
  run sudo nginx -t || return 1
  run sudo systemctl reload nginx
  sleep 3
  log "Self-signed HTTPS configured for https://$SITE_NAME/ and https://$ip/"
}
chk_cron() { crontab -l 2>/dev/null | grep "bench --site $SITE_NAME backup"; }
fix_cron() {
  ( crontab -l 2>/dev/null; echo "0 2 * * * cd $BENCH_DIR && /usr/local/bin/bench --site $SITE_NAME backup --with-files >> $BENCH_DIR/logs/backup.log 2>&1" ) | crontab -
}
chk_certbot() { command -v certbot; }
fix_certbot() { run sudo snap install core && run sudo snap refresh core && run sudo snap install --classic certbot && run sudo ln -sf /snap/bin/certbot /usr/bin/certbot; }
chk_cert()    { sudo test -d "/etc/letsencrypt/live/$SITE_NAME" && echo "cert present"; }
fix_cert()    { ( cd "$BENCH_DIR" && run sudo -H bench setup lets-encrypt "$SITE_NAME" ); }

########################################################################
# STEP 6 - REBOOT + POST-REBOOT VERIFY
########################################################################
chk_vsvc()  { [ -f /usr/local/sbin/erpnext-install.sh ] && systemctl is-enabled erpnext-postreboot.service; }
fix_vsvc() {
  [ -f "$SCRIPT_PATH" ] || { echo "cannot locate script file ($SCRIPT_PATH)"; return 1; }
  run sudo install -m 755 "$SCRIPT_PATH" /usr/local/sbin/erpnext-install.sh
  sudo tee /etc/systemd/system/erpnext-postreboot.service >/dev/null <<EOF
[Unit]
Description=ERPNext post-reboot verification (runs once)
After=network-online.target mariadb.service nginx.service supervisor.service
Wants=network-online.target

[Service]
Type=oneshot
Environment=ERP_USER=${RUN_USER}
Environment=BOOT_WAIT=45
ExecStart=/bin/bash /usr/local/sbin/erpnext-install.sh verify
ExecStopPost=/bin/systemctl disable erpnext-postreboot.service
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
EOF
  run sudo systemctl daemon-reload
  run sudo systemctl enable erpnext-postreboot.service
}
chk_svc_mdb() { systemctl is-active mariadb; }
fix_svc_mdb() { run sudo systemctl start mariadb; sleep 5; }
chk_svc_ngx() { systemctl is-active nginx; }
fix_svc_ngx() { run sudo systemctl start nginx; sleep 3; }
chk_svc_sup() { systemctl is-active supervisor; }
fix_svc_sup() { run sudo systemctl start supervisor; sleep 10; }

########################################################################
# MAIN
########################################################################
log "ERPNext installer v10 | mode=$MODE | host=$(hostname) | user=$RUN_USER | ${CPU} CPU / ${RAM_MB} MB RAM"
log "log file: $LOG"

# ---------------- diag mode ----------------
if [ "$MODE" = diag ]; then
  [ -f "$CONF_FILE" ] && . "$CONF_FILE"
  inventory; collect_diag; exit 0
fi

# ---------------- verify mode (also runs automatically after reboot) ----------------
if [ "$MODE" = verify ]; then
  [ -f "$CONF_FILE" ] && . "$CONF_FILE"
  [ -n "$SITE_NAME" ] || die "SITE_NAME unknown (missing $CONF_FILE)"
  SSL_MODE="${SSL_MODE:-none}"
  SSL_CERT="${SSL_DIR}/${SITE_NAME}.crt"
  SSL_KEY="${SSL_DIR}/${SITE_NAME}.key"
  log "waiting ${BOOT_WAIT:-0}s for services to settle"; sleep "${BOOT_WAIT:-0}"
  STAGE_ID=V
  stage_begin "POST-REBOOT VERIFICATION"
  step "MariaDB active"                 chk_svc_mdb fix_svc_mdb
  step "Nginx active"                   chk_svc_ngx fix_svc_ngx
  step "Supervisor active"              chk_svc_sup fix_svc_sup
  step "Bench processes all RUNNING"    chk_sup     fix_sup
  if [ "$SSL_MODE" = selfsigned ]; then step "Self-signed HTTPS active" chk_ssl fix_ssl; fi
  step "Site answers (8000 / 80 / ping)" chk_http   fix_http
  step "erpnext installed on site"      chk_instapp ""
  stage_end
  print_summary
  if [ "$SSL_MODE" = selfsigned ]; then
    echo; echo "${G}VERIFY PASSED${N} - open https://$(hostname -I | awk '{print $1}')/ (self-signed certificate)"
  else
    echo; echo "${G}VERIFY PASSED${N} - open http://$(hostname -I | awk '{print $1}')/"
  fi
  exit 0
fi

# ---------------- PRE-FLIGHT ----------------
echo "${B}######## PRE-FLIGHT ########${N}"
preflight_os_or_exit
sudo -v || die "sudo is required."
( while true; do sudo -n true; sleep 50; kill -0 "$$" 2>/dev/null || exit; done ) &
KEEPALIVE=$!

gen_pass()   { tr -dc 'A-Za-z0-9' </dev/urandom | head -c 18; }
PASS_RE='^[A-Za-z0-9@#%^_+=.:,!-]+$'
SITE_RE='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
valid_pass() { [ "${#1}" -ge 8 ] && [[ $1 =~ $PASS_RE ]]; }

[ -n "$SITE_NAME" ] || read -rp "Site name (e.g. erp.flora.local): " SITE_NAME
[[ $SITE_NAME =~ $SITE_RE ]] || die "Invalid site name: '$SITE_NAME'"
SSL_CERT="${SSL_DIR}/${SITE_NAME}.crt"
SSL_KEY="${SSL_DIR}/${SITE_NAME}.key"
if [ -z "$DB_ROOT_PASS" ]; then
  read -rsp "MariaDB root password to set (Enter = auto-generate): " DB_ROOT_PASS; echo
  [ -n "$DB_ROOT_PASS" ] || DB_ROOT_PASS="$(gen_pass)"
fi
if [ -z "$ADMIN_PASS" ]; then
  read -rsp "ERPNext Administrator password (Enter = auto-generate): " ADMIN_PASS; echo
  [ -n "$ADMIN_PASS" ] || ADMIN_PASS="$(gen_pass)"
fi
valid_pass "$DB_ROOT_PASS" || die "DB root password: min 8 chars, allowed: A-Z a-z 0-9 @#%^_+=.:,!-"
valid_pass "$ADMIN_PASS"   || die "Admin password: min 8 chars, allowed: A-Z a-z 0-9 @#%^_+=.:,!-"

( umask 077; cat > "$CRED_FILE" <<EOF
ERPNext credentials (created $(date '+%F %T'))
Site            : $SITE_NAME
Login           : Administrator
Admin password  : $ADMIN_PASS
MariaDB root pw : $DB_ROOT_PASS
Bench dir       : $BENCH_DIR
EOF
)
cat > "$CONF_FILE" <<EOF
SITE_NAME="$SITE_NAME"
BENCH_NAME="$BENCH_NAME"
BENCH_DIR="$BENCH_DIR"
RUN_USER="$RUN_USER"
SSL_MODE="$SSL_MODE"
EOF
log "site name: $SITE_NAME | bench: $BENCH_DIR | branch: $FRAPPE_BRANCH | timezone: $TIMEZONE"
log "passwords are NOT written to the log; saved to $CRED_FILE (chmod 600)"
inventory

# ---------------- STEP 1 ----------------
STAGE_ID=1; stage_begin "STEP 1 - HARDWARE CHECK"
step "CPU architecture supported"        chk_arch     ""
step "CPU cores >= $MIN_CPU (minimum)"   chk_cpu_min  fix_hw
step "CPU cores >= $REC_CPU (recommended)" chk_cpu_rec fix_hw   soft
step "RAM >= ${MIN_RAM_MB}MB (minimum)"  chk_ram_min  fix_hw
step "RAM >= ${REC_RAM_MB}MB (recommended)" chk_ram_rec fix_hw  soft
step "Swap >= ${MIN_SWAP_MB}MB"          chk_swap     fix_swap  soft
step "Disk >= ${REC_DISK_GB}GB (recommended)" chk_disk_rec fix_disk soft
step "Disk >= ${MIN_DISK_GB}GB, ${MIN_FREE_GB}GB free (minimum)" chk_disk_min "" 
stage_end

# ---------------- STEP 2 ----------------
STAGE_ID=2; stage_begin "STEP 2 - OS CHECK + FULL UPDATE"
step "Supported Ubuntu LTS (22.04 / 24.04)" chk_os        fix_os
step "apt repositories reachable"        chk_aptupdate fix_aptupdate
step "Timezone = $TIMEZONE"              chk_tz        fix_tz   soft
step "System FULLY updated (full-upgrade)" chk_fullupg fix_fullupg
step "No reboot pending"                 chk_reboot_pending fix_reboot_pending soft
stage_end

# ---------------- STEP 3 ----------------
STAGE_ID=3; stage_begin "STEP 3 - ERPNEXT REQUIREMENTS CHECK"
step "Internet access to all package sources" chk_net   fix_net
step "Hostname resolves"                 chk_hostres   fix_hostres
step "System locale is UTF-8"            chk_locale    fix_locale
step "Time synchronised (NTP)"           chk_timesync  fix_timesync soft
step "apt/dpkg not locked"               chk_aptlock   fix_aptlock
step "Required ports free"               chk_ports     fix_ports
step "No conflicting servers"            chk_conflicts fix_conflicts
stage_end

# ---------------- STEP 4 ----------------
STAGE_ID=4; stage_begin "STEP 4 - INSTALL REQUIRED SOFTWARE"
step "Base build packages"               chk_base   fix_base
step "Python 3.11 isolated with uv" chk_py311 fix_py311
step "Redis server + cli"                chk_redis  fix_redis
step "MariaDB installed & running"       chk_mdb    fix_mdb
step "MariaDB version >= 10.6.6"          chk_mdbver ""
step "MariaDB config (utf8mb4 + tuning)" chk_mdbcnf fix_mdbcnf
step "MariaDB root password set"         chk_mdbroot fix_mdbroot
step "MariaDB charset utf8mb4 active"    chk_mdbcs  fix_mdbcs
step "wkhtmltopdf (patched Qt)"          chk_wk     fix_wk
step "Node.js (18-22)"                   chk_node   fix_node
step "Yarn"                              chk_yarn   fix_yarn
step "Supervisor + Nginx"                chk_web    fix_web
step "frappe-bench CLI"                  chk_bench  fix_bench
step "Firewall allows 80/443"            chk_ufw    fix_ufw  soft
step "Installed versions recorded"       chk_versions ""
stage_end

# ---------------- STEP 5 ----------------
STAGE_ID=5; stage_begin "STEP 5 - INSTALL ERPNEXT"
step "bench init ($FRAPPE_BRANCH)"       chk_init    fix_init
step "Gunicorn workers = CPU+1"          chk_workers fix_workers
step "Bench Redis running (temporary, for install)" chk_redisup fix_redisup
step "Site $SITE_NAME created"           chk_site    fix_site
step "App downloaded: payments"          chk_getpay  fix_getpay
step "App downloaded: erpnext"           chk_geterp  fix_geterp
step "App installed on site: erpnext"    chk_instapp fix_instapp
step "Scheduler on, default site set"    chk_use     fix_use
step "Production (supervisor + nginx)"   chk_prod    fix_prod
step "All bench processes RUNNING"       chk_sup     fix_sup
step "Nightly backup cron (02:00)"       chk_cron    fix_cron soft
if [ "$SSL_MODE" = selfsigned ]; then
  # Configure HTTPS before chk_http because its ping test uses HTTPS.
  step "Self-signed HTTPS certificate + Nginx" chk_ssl fix_ssl
elif [ "$SSL_MODE" != none ]; then
  die "Unsupported SSL_MODE='$SSL_MODE'. Use selfsigned or none."
fi
step "Site answers (8000 / 80 / HTTPS ping)" chk_http fix_http
stage_end

# ---------------- STEP 6 ----------------
STAGE_ID=6; stage_begin "STEP 6 - REBOOT"
step "Post-reboot verification service installed" chk_vsvc fix_vsvc soft
stage_end

print_summary
IP="$(hostname -I | awk '{print $1}')"
echo
echo "${G}INSTALL PASSED${N}"
if [ "$SSL_MODE" = selfsigned ]; then
  echo "URL        : https://${IP}/   (or https://${SITE_NAME}/ if DNS/hosts resolves)"
  echo "HTTP       : redirects to HTTPS"
  echo "SSL cert   : $SSL_CERT (copy to Windows and trust it to remove browser warning)"
else
  echo "URL        : http://${IP}/   (or http://${SITE_NAME}/ if DNS/hosts resolves)"
fi
echo "Login      : Administrator  (passwords in $CRED_FILE)"
echo "Logs       : $LOG_DIR/   (latest.log -> this run)"
echo "After boot : verification runs automatically -> $LOG_DIR/post-reboot-verify-*.log"

if [ "$NO_REBOOT" = yes ]; then
  log "NO_REBOOT=yes -> reboot manually when ready: sudo reboot"
else
  trap 'echo "Reboot cancelled. Run: sudo reboot"; exit 0' INT
  echo; echo "Rebooting in 20 seconds (Ctrl+C to cancel)..."
  for i in $(seq 20 -1 1); do printf '%s ' "$i"; sleep 1; done; echo
  log "REBOOTING NOW"; sync; sleep 2
  sudo reboot
fi
exit 0
