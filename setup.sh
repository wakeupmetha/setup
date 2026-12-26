#!/usr/bin/env bash
# VPS bootstrap: base packages, docker, python, fastfetch/anifetch, distillium/motd,
# shell shortcuts, github ssh key. Ubuntu 22.04/24.04, Debian 12. Run as root or with sudo.
#
#   ./setup.sh                  # default sections
#   ./setup.sh docker shell     # only these sections
#   ./setup.sh verify           # check what's installed
#
# Default:  base tune docker firewall sshd python ssh fetch speedtest shell motd
# Opt-in:   warp (cloudflare warp, changes routing)  remnawave (vpn panel CLIs)
#
# Env: SSH_EMAIL=you@mail.com   comment on the github key (asked interactively if unset)
#      GIT_NAME= GIT_EMAIL=     git config --global
#      ANI_FILE=x.mp4           animation for `ani` (menu if unset and assets/ has several)
#      PANEL_HOST=host          panel host (full access + node API); no default, a re-run keeps
#                               the saved one, empty = no panel rule
#      NODE_API_PORT=3000       remnanode APP_PORT, opened to the panel only
#      NODE_PUBLIC_PORTS="8443" extra VLESS inbound ports on top of 80/443/2525
#      NODE_UDP_PORTS="443"     udp inbounds (XHTTP/h3/hysteria only)
#      SELFSTEAL_PORT=9443      caddy decoy port, checked for leaks (never opened)
#      XRAY_UNIT=xray           systemd unit to raise LimitNOFILE on ('' to skip)
#      RESTART_XRAY=1           restart it right away instead of at the next restart
#      ENABLE_TFO=1             TCP Fast Open on the server side too
#      UFW_YES=1                enable ufw unattended
#      VERBOSE=1                full apt output instead of the progress bar
set -euo pipefail

# user whose $HOME gets pipx/anifetch/ssh keys (sudo-aware)
TARGET_USER="${SUDO_USER:-$(id -un)}"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
# gif/video anifetch plays; drop files into ./assets next to this script
ANI_FILE="${ANI_FILE:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOGFILE="${LOGFILE:-/var/log/vps-set.log}"
VERBOSE="${VERBOSE:-0}"

log()  { printf '\n\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
have() { command -v "$1" >/dev/null 2>&1; }
as_user() { sudo -u "$TARGET_USER" -H "$@"; }

[ "$(id -u)" -eq 0 ] || { echo "run as root: sudo $0 $*"; exit 1; }
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1   # no service-restart menu mid-run

# a fresh VPS is usually mid-unattended-upgrade; wait for the dpkg lock instead of dying
apt-get() { command apt-get -o DPkg::Lock::Timeout=600 "$@"; }

# --- progress bar -------------------------------------------------------
STEP=0 STEPS_TOTAL=0
BAR_FULL='########################' BAR_EMPTY='........................'

draw() { # pct msg spinner
  local pct=$1 filled=$(( $1 * 24 / 100 ))
  printf '\r\033[K  [%s%s] %3d%%  %s %s' \
    "${BAR_FULL:0:filled}" "${BAR_EMPTY:0:$((24-filled))}" "$pct" "$3" "$2"
}

# step "what it's doing" cmd args...   — output goes to $LOGFILE, bar to the terminal.
# Only for non-interactive commands; anything that asks questions runs in the foreground.
step() {
  local msg=$1; shift
  STEP=$((STEP+1))
  local pct=$(( STEPS_TOTAL > 0 ? STEP * 100 / STEPS_TOTAL : 100 ))
  [ "$pct" -le 100 ] || pct=100

  if [ "$VERBOSE" = 1 ] || [ ! -t 1 ]; then
    printf '  -> %s\n' "$msg"
    "$@"
    return
  fi

  "$@" </dev/null >>"$LOGFILE" 2>&1 &
  local pid=$! i=0 rc=0 spin='|/-\'
  while kill -0 "$pid" 2>/dev/null; do
    draw "$pct" "$msg" "${spin:i++%4:1}"
    sleep 0.2
  done
  wait "$pid" || rc=$?
  if [ "$rc" -eq 0 ]; then
    draw "$pct" "$msg" $'\033[32mok\033[0m'; printf '\n'
  else
    draw "$pct" "$msg" $'\033[31mFAIL\033[0m'; printf '\n'
    warn "last 20 lines of $LOGFILE:"; tail -n 20 "$LOGFILE"
    return "$rc"
  fi
}

# Third-party code runs as root, so it is pinned: a commit in the url plus the sha256 of
# the reviewed file. To update: read the upstream diff, then change both.
fetch_pinned() { # url sha256 file
  curl -fsSL "$1" -o "$3" && printf '%s  %s\n' "$2" "$3" | sha256sum -c --quiet - \
    || { rm -f "$3"; echo "download or sha256 check failed: $1" >&2; return 1; }
}

# download a third-party installer to /tmp, print the path, then run it (keeps the TTY —
# these ask questions)
run_remote() { # url sha256
  local url=$1 tmp; tmp=$(mktemp "/tmp/$(basename "$url").XXXXXX")
  fetch_pinned "$url" "$2" "$tmp" || return 1
  warn "third-party installer at $tmp (from $url) — review with: less $tmp"
  local rc=0
  bash "$tmp" || rc=$?
  rm -f "$tmp"
  return "$rc"
}

# --- base ---------------------------------------------------------------
base() {
  log "base packages"
  step "apt update"  apt-get update -qq
  step "apt upgrade" apt-get -y -qq -o Dpkg::Options::=--force-confold upgrade
  step "tools" apt-get install -y -qq \
    ca-certificates curl wget gnupg lsb-release apt-transport-https software-properties-common \
    git nano vim htop tmux screen unzip zip tar rsync tree ncdu jq \
    net-tools iproute2 dnsutils iputils-ping mtr-tiny nmap \
    build-essential pkg-config ufw fail2ban
  # ufw installed but NOT enabled — enabling blind over SSH locks you out.
}

# --- network tuning -----------------------------------------------------
# BBR, socket buffers, fd limits. Idempotent: safe on a live server.
XRAY_UNIT="${XRAY_UNIT-xray}"          # systemd unit to raise LimitNOFILE on ("" skips)
RESTART_XRAY="${RESTART_XRAY:-0}"      # 1 = restart it so the new limit takes effect now
ENABLE_TFO="${ENABLE_TFO:-0}"          # 1 = TCP Fast Open on the server side too
SYSCTL_FILE=/etc/sysctl.d/99-proxy-tuning.conf

tune() {
  log "network tuning"
  ok()   { printf '  \033[32mok\033[0m   %s\n' "$*"; }
  skip() { printf '  \033[33m--\033[0m   %s\n' "$*"; }

  local bbr=0 IFACE cur_qdisc cur_cc conflict f dropin pid
  grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null \
    || modprobe tcp_bbr 2>/dev/null || true
  if grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control 2>/dev/null; then
    bbr=1
    echo tcp_bbr > /etc/modules-load.d/bbr.conf
    ok "bbr available, module pinned in /etc/modules-load.d/bbr.conf"
  else
    warn "bbr unavailable — LXC/OpenVZ container, or missing linux-modules-extra-$(uname -r)"
  fi

  # containers usually mount /proc/sys read-only; bail out before writing a file
  # that would only fail on every boot
  cur_cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || true)
  if [ -z "$cur_cc" ] || ! sysctl -w "net.ipv4.tcp_congestion_control=$cur_cc" >/dev/null 2>&1; then
    warn "sysctl is read-only here — kernel tuning skipped"
  else
    {
      echo "# Managed by setup.sh (vps-set) — edits get overwritten."
      if [ "$bbr" = 1 ]; then cat <<'EOF'

# BBR paces on measured bandwidth/RTT instead of reacting to loss, which is
# what matters on long routes with background packet loss.
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
      fi
      cat <<'EOF'

# Defaults are too small to fill a long fat pipe: BDP at 100 Mbit/s and 50 ms
# is ~625 KB.
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 131072 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216

# Proxy traffic is bursty; collapsing the window after every idle pause means
# re-ramping the speed each time.
net.ipv4.tcp_slow_start_after_idle = 0

# Saves us from MTU black holes when WireGuard/WARP sits in the path.
net.ipv4.tcp_mtu_probing = 1

net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192
EOF
      if [ "$ENABLE_TFO" = 1 ]; then cat <<'EOF'

# 3 = client + server. Saves a round trip, but only with clients that send it.
net.ipv4.tcp_fastopen = 3
EOF
      fi
    } > "$SYSCTL_FILE"
    if sysctl -p "$SYSCTL_FILE" >/dev/null 2>&1; then
      ok "$SYSCTL_FILE applied"
    else
      warn "some values did not apply — check: sysctl -p $SYSCTL_FILE"
    fi
  fi

  # interface from the default route, not the first UP one: on a box with
  # warp/wg the first UP interface is the tunnel
  IFACE=$(ip route show default 2>/dev/null | awk '{print $5; exit}')
  if [ -z "$IFACE" ]; then
    warn "no default route — cannot pick an interface for fq"
  elif [ "$bbr" = 0 ]; then
    skip "qdisc left alone, bbr is off"
  else
    cur_qdisc=$(tc qdisc show dev "$IFACE" 2>/dev/null | awk 'NR==1{print $2}' || true)
    if [ "$cur_qdisc" = fq ]; then
      ok "$IFACE already on fq"
    # default_qdisc only applies to interfaces brought up after it was set,
    # so a live interface gets switched by hand
    elif tc qdisc replace dev "$IFACE" root fq 2>/dev/null; then
      ok "$IFACE: $cur_qdisc -> fq"
    else
      warn "could not switch $IFACE to fq (still $cur_qdisc)"
    fi
  fi

  # ours is 99-* so it wins, but a conflicting file is worth knowing about
  conflict=$(grep -rlE '^\s*net\.core\.default_qdisc' /etc/sysctl.conf /etc/sysctl.d/ \
    /usr/lib/sysctl.d/ 2>/dev/null | grep -v "$SYSCTL_FILE" || true)
  [ -n "$conflict" ] && warn "default_qdisc is also set in: $(echo "$conflict" | tr '\n' ' ')"

  # every connection is at least two sockets, every socket a descriptor; on the
  # default limit xray silently starts dropping connections
  if [ -z "$XRAY_UNIT" ]; then
    skip "XRAY_UNIT empty, fd limits skipped"
  elif ! systemctl cat "${XRAY_UNIT}.service" >/dev/null 2>&1; then
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx remnanode; then
      skip "xray runs in the remnanode container — set nofile via ulimits in its compose"
    else
      skip "no ${XRAY_UNIT}.service — set XRAY_UNIT if the unit has another name"
    fi
  else
    dropin="/etc/systemd/system/${XRAY_UNIT}.service.d"
    mkdir -p "$dropin"
    printf '[Service]\nLimitNOFILE=65535\n' > "$dropin/limits.conf"
    systemctl daemon-reload
    ok "LimitNOFILE=65535 for ${XRAY_UNIT}.service"
    if [ "$RESTART_XRAY" = 1 ]; then
      systemctl restart "$XRAY_UNIT" && ok "$XRAY_UNIT restarted" \
        || warn "restart of $XRAY_UNIT failed"
    else
      skip "not restarting — the new limit applies after the next restart"
    fi
  fi

  echo
  printf '  congestion : %s\n' "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
  [ -n "$IFACE" ] && printf '  qdisc      : %s (%s)\n' \
    "$(tc qdisc show dev "$IFACE" 2>/dev/null | awk 'NR==1{print $2}')" "$IFACE"
  printf '  rmem_max   : %s\n' "$(sysctl -n net.core.rmem_max 2>/dev/null || echo '?')"
  printf '  tfo        : %s\n' "$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo '?')"
  pid=$(systemctl show -p MainPID --value "${XRAY_UNIT:-nope}" 2>/dev/null || true)
  [ -n "$pid" ] && [ "$pid" != 0 ] && [ -r "/proc/$pid/limits" ] \
    && printf '  nofile     : %s\n' "$(awk '/Max open files/{print $4}' "/proc/$pid/limits")"
  # empty until xray reopens its sockets — existing connections keep the old cc
  printf '  bbr sockets: %s\n' "$(ss -tin 2>/dev/null | grep -c bbr || true)"
}

# --- docker -------------------------------------------------------------
docker_repo() {
  install -m 0755 -d /etc/apt/keyrings
  local distro; distro=$(. /etc/os-release && echo "$ID")
  curl -fsSL "https://download.docker.com/linux/$distro/gpg" \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg --yes
  chmod a+r /etc/apt/keyrings/docker.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
https://download.docker.com/linux/$distro $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") stable" \
    > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
}

docker_enable() {
  systemctl enable --now docker
  [ "$TARGET_USER" = root ] || usermod -aG docker "$TARGET_USER"
}

docker_install() {
  if have docker; then log "docker already installed ($(docker --version))"; return; fi
  log "docker"
  step "docker apt repo" docker_repo
  step "docker engine + compose" apt-get install -y -qq \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  step "enable docker" docker_enable
}

# --- python -------------------------------------------------------------
python_install() {
  log "python"
  step "python3 + pipx" apt-get install -y -qq python3 python3-pip python3-venv python3-dev pipx
  # no `pipx ensurepath`: it can hang on sudo/userpath, and profile.d/99-vps-set.sh
  # plus the `ani` wrapper already put ~/.local/bin on PATH
}

# --- neofetch / anifetch ------------------------------------------------
# fastfetch only entered the ubuntu archive in 25.04, so on noble it comes from the
# release deb. anifetch drives fastfetch by default and its config is what renders
# the panel next to the animation.
fastfetch_pkg() {
  have fastfetch && return 0
  apt-get install -y -qq fastfetch 2>/dev/null && return 0
  local arch tmp
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) warn "no fastfetch build for $(uname -m), falling back to neofetch"
       apt-get install -y -qq neofetch; return 0 ;;
  esac
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/fastfetch.deb" \
    "https://github.com/fastfetch-cli/fastfetch/releases/latest/download/fastfetch-linux-$arch.deb"
  apt-get install -y -qq "$tmp/fastfetch.deb"
  rm -rf "$tmp"
}
# PyPI `anifetch` is an abandoned 0.1.0 that divides by total_swap and dies with
# ZeroDivisionError on any swapless box. The maintained package is `anifetch-cli`
# (same `anifetch` command). Needs python >= 3.11.
anifetch_pkg() {
  as_user pipx uninstall anifetch >/dev/null 2>&1 || true
  # pip burns 5 retries x 15s against an index it cannot reach, then reports the useless
  # "from versions: none". One 8s probe fails the step in a breath and says the truth.
  # Probes the index only — a dead files.pythonhosted.org still falls through to pip.
  curl -fsS --max-time 8 -o /dev/null https://pypi.org/simple/anifetch-cli/ \
    || { echo "pypi.org unreachable from this box"; return 1; }
  # no `|| pipx upgrade` fallback: install already exits 0 when it's present, so the
  # fallback only ever ran after a real failure and buried it under "not installed".
  # pip has no happy-eyeballs: on a box whose IPv6 route to the CDN black-holes it sits
  # on every connect for the full timeout, 5 times per file, and the probe above cannot
  # see that — files.pythonhosted.org is a different host than the index. Cap the lot.
  as_user env PIP_DEFAULT_TIMEOUT=10 PIP_RETRIES=1 timeout 300 pipx install anifetch-cli
}

fetch_install() {
  log "fastfetch / anifetch"
  step "fastfetch" fastfetch_pkg
  # --no-install-recommends: ffmpeg otherwise drags in ~100 MB of mesa/gtk/vulkan
  # drivers that are useless on a headless VPS.
  step "chafa + ffmpeg" apt-get install -y -qq --no-install-recommends chafa ffmpeg
  # cosmetic: a wedged pipx or unreachable PyPI must not abort docker/ssh/shell after it.
  # Everything downstream already guards on anifetch being missing; verify reports MISS.
  step "anifetch" anifetch_pkg \
    || warn "anifetch skipped, ani will not work — why in $LOGFILE. Retry later: sudo $0 fetch"
  step "login panel + daily cache" fetch_panel
  echo "  panel keys are Nerd Font glyphs — install one in your LOCAL terminal, or they render as boxes"

  # copy local gifs/videos into anifetch's asset dir — media only, the README in
  # there is documentation, not something to play
  local assets="$TARGET_HOME/.local/share/anifetch/assets" f copied=0
  for f in "$SCRIPT_DIR"/assets/*; do
    [ -f "$f" ] || continue
    is_media "$f" || continue
    install -d -o "$TARGET_USER" -g "$TARGET_USER" "$assets"
    cp "$f" "$assets/"; copied=1
  done
  [ "$copied" = 0 ] || chown -R "$TARGET_USER:$TARGET_USER" "$assets"
  [ -n "$ANI_FILE" ] || pick_animation "$assets" \
    || warn "no anifetch asset found — put a .gif/.mp4 in $SCRIPT_DIR/assets or run: ANI_FILE=x.mp4 $0 fetch shell"

  # For video sources anifetch renders JPEG frames via `ffmpeg -vf format=rgba`, and
  # mjpeg cannot do rgba — the result is an RGB JPEG with no JFIF header, which chafa
  # 1.14 (the version in noble) refuses with "Unknown file format". A .gif source takes
  # anifetch's transparent path and yields PNG frames instead, which always load.
  ensure_gif
}

# $ANI_FILE must always end up a .gif, whichever section set it — see the comment above.
ensure_gif() {
  local assets="$TARGET_HOME/.local/share/anifetch/assets" dst
  case "${ANI_FILE,,}" in ""|*.gif) return 0 ;; esac
  dst="${ANI_FILE%.*}.gif"
  if [ -s "$assets/$dst" ] || step "converting $ANI_FILE to gif" gif_convert "$assets/$ANI_FILE"; then
    if [ -s "$assets/$dst" ]; then
      ANI_FILE="$dst"; echo "  animation: $ANI_FILE"; return 0
    fi
  fi
  warn "gif conversion failed — keeping $ANI_FILE, chafa will likely reject its frames"
}

gif_convert() {
  local src=$1 dst="${1%.*}.gif"
  [ -s "$dst" ] && return 0
  ffmpeg -y -v error -i "$src" \
    -vf "fps=12,scale=480:-1:flags=lanczos,split[a][b];[a]palettegen[p];[b][p]paletteuse" \
    -loop 0 "$dst"
  chown "$TARGET_USER:$TARGET_USER" "$dst"
}

# Everything in the login panel that needs the network or a slow apt call is
# refreshed once a day here, never at login.
fetch_cache_install() {
  install -d /etc/vps-set
  # written once, never clobbered by a re-run — these are yours to edit
  [ -f /etc/vps-set/fetch.conf ] || cat > /etc/vps-set/fetch.conf <<'EOF'
# Daily speedtest for the login panel, via cloudflare-speed-cli.
# It moves REAL traffic: roughly link-speed x duration, both ways. On a 1 Gbit
# node the settings below cost ~500 MB per run, ~15 GB a month. SPEEDTEST=0 off.
SPEEDTEST=1
SPEEDTEST_DOWN=3s
SPEEDTEST_UP=2s
EOF

  cat > /usr/local/bin/vps-set-fetch-cache <<'EOF'
#!/usr/bin/env bash
# Cache public IP, geo and pending updates for the login panel.
set -uo pipefail
OUT="${FETCH_CACHE:-/var/cache/vps-set/fetch.env}"
mkdir -p "$(dirname "$OUT")"
get() { curl -fsS --max-time 6 "$@" 2>/dev/null; }
json=$(get https://ipinfo.io/json || true)
field() { printf '%s' "$json" | jq -r ".$1 // empty" 2>/dev/null; }
ip4=$(field ip); [ -n "$ip4" ] || ip4=$(get -4 https://ipinfo.io/ip || true)
ip6=$(get -6 https://ipinfo.io/ip || true)
# -s upgrade is slow (~1s) but this runs daily in the background, not at login
upg=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep -c '^Inst ') || upg=0
sec=$(apt-get -s -o Debug::NoLocking=1 upgrade 2>/dev/null | grep '^Inst ' | grep -ci security) || sec=0

# speedtest — real traffic, so it is a knob. --silent would swallow the json too.
SPEEDTEST=1 SPEEDTEST_DOWN=3s SPEEDTEST_UP=2s
[ -f /etc/vps-set/fetch.conf ] && . /etc/vps-set/fetch.conf
st=""
if [ "${SPEEDTEST:-1}" = 1 ] && command -v cloudflare-speed-cli >/dev/null 2>&1; then
  st=$(timeout 180 cloudflare-speed-cli --json \
         --download-duration "${SPEEDTEST_DOWN:-3s}" \
         --upload-duration "${SPEEDTEST_UP:-2s}" 2>/dev/null) || st=""
fi
sj() { [ -n "$st" ] && printf '%s' "$st" | jq -r "$1 // empty" 2>/dev/null; }
{
  printf 'PUBLIC_IP4=%q\n' "$ip4"
  printf 'PUBLIC_IP6=%q\n' "$ip6"
  printf 'CITY=%q\n'       "$(field city)"
  printf 'REGION=%q\n'     "$(field region)"
  printf 'COUNTRY=%q\n'    "$(field country)"
  printf 'TIMEZONE=%q\n'   "$(field timezone)"
  printf 'ORG=%q\n'        "$(field org)"
  printf 'UPDATES=%q\n'    "$upg"
  printf 'SECURITY=%q\n'   "$sec"
  printf 'DOWN_MBPS=%q\n'  "$(sj '.download.mbps'         | cut -d. -f1)"
  printf 'UP_MBPS=%q\n'    "$(sj '.upload.mbps'           | cut -d. -f1)"
  printf 'PING_MS=%q\n'    "$(sj '.idle_latency.median_ms' | cut -d. -f1)"
  printf 'ST_MIB=%q\n'     "$(sj '((.download.bytes // 0) + (.upload.bytes // 0)) / 1048576 | floor')"
  printf 'ST_AT=%q\n'      "$([ -n "$st" ] && date '+%d.%m %H:%M')"
} > "$OUT"
chmod 644 "$OUT"
EOF
  chmod 755 /usr/local/bin/vps-set-fetch-cache

  cat > /etc/systemd/system/vps-set-fetch-cache.service <<'EOF'
[Unit]
Description=Refresh the login panel cache
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/vps-set-fetch-cache
EOF
  cat > /etc/systemd/system/vps-set-fetch-cache.timer <<'EOF'
[Unit]
Description=Daily login panel cache refresh
[Timer]
OnCalendar=daily
OnBootSec=2min
Persistent=true
RandomizedDelaySec=30m
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now vps-set-fetch-cache.timer >/dev/null
}

# The panel anifetch draws next to the animation (and what plain `ff` prints).
# logo: none — anifetch supplies the visual, fastfetch must not draw its own.
fastfetch_config() {
  local dir="$TARGET_HOME/.config/fastfetch"
  install -d -o "$TARGET_USER" -g "$TARGET_USER" "$dir"
  cat > "$dir/config.jsonc" <<'EOF'
{
  "$schema": "https://github.com/fastfetch-cli/fastfetch/raw/dev/doc/json_schema.json",
  "logo": {
    "type": "none"
  },
  "display": {
    "separator": "  ",
    "color": {
      "keys": "33"
    },
    "key": {
      "width": 3
    }
  },
  "modules": [
    {
      "type": "title",
      "key": "",
      "format": "{user-name}@{host-name}"
    },
    "break",
    {
      "type": "os",
      "key": ""
    },
    {
      "type": "kernel",
      "key": ""
    },
    {
      "type": "uptime",
      "key": ""
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "[ -f /var/cache/vps-set/fetch.env ] && . /var/cache/vps-set/fetch.env; now=$(date \"+%H:%M %Z\"); srv=$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null); if [ -n \"${TIMEZONE:-}\" ] && [ \"$TIMEZONE\" != \"$srv\" ]; then echo \"$now  |  $(TZ=$TIMEZONE date \"+%H:%M\") ${TIMEZONE##*/}\"; else echo \"$now\"; fi"
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "s=${SHELL:-$(getent passwd \"$(id -un)\" | cut -d: -f7)}; v=$(\"$s\" --version 2>/dev/null | head -1 | grep -oE \"[0-9]+\\.[0-9]+(\\.[0-9]+)?\" | head -1); echo \"$s${v:+ $v}\""
    },
    {
      "type": "packages",
      "key": ""
    },
    "break",
    {
      "type": "cpu",
      "key": "󰉉"
    },
    {
      "type": "loadavg",
      "key": "󰍛"
    },
    {
      "type": "memory",
      "key": "󰩟"
    },
    {
      "type": "swap",
      "key": "󰩟"
    },
    {
      "type": "disk",
      "key": "",
      "folders": "/"
    },
    "break",
    {
      "type": "localip",
      "key": "",
      "defaultRouteOnly": true,
      "showIpv6": false
    },
    {
      "type": "command",
      "key": "󰊢",
      "parallel": true,
      "text": "[ -f /var/cache/vps-set/fetch.env ] && . /var/cache/vps-set/fetch.env; printf '%s' \"${PUBLIC_IP4:-n/a}\"; [ -n \"${PUBLIC_IP6:-}\" ] && printf '  %s' \"$PUBLIC_IP6\"; echo"
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "[ -f /var/cache/vps-set/fetch.env ] && . /var/cache/vps-set/fetch.env; echo \"${CITY:-?}, ${COUNTRY:-?} - $(echo \"${ORG:-?}\" | cut -c1-28)\""
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "i=$(ip route show default 2>/dev/null | awk \"{print \\$5; exit}\"); [ -n \"$i\" ] || { echo \"no default route\"; exit 0; }; s=$(cat /sys/class/net/$i/speed 2>/dev/null); awk -v ifc=\"$i\" -v spd=\"$s\" 'function h(b,  u,n){split(\"B KiB MiB GiB TiB\",u,\" \");n=1;while(b>=1024&&n<5){b/=1024;n++}return sprintf(\"%.1f %s\",b,u[n])} $0 ~ \"^ *\"ifc\":\" {sub(/^ *[^:]*: */,\"\"); print ifc (spd>0 ? \" \" spd \"Mb/s\" : \"\") \"  down \" h($1) \"  up \" h($9)}' /proc/net/dev"
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "[ -f /var/cache/vps-set/fetch.env ] && . /var/cache/vps-set/fetch.env; [ -n \"${DOWN_MBPS:-}\" ] || { echo \"not measured yet\"; exit 0; }; echo \"${DOWN_MBPS} down / ${UP_MBPS} up Mbps  ${PING_MS}ms  (${ST_AT}, ${ST_MIB} MiB used)\""
    },
    "break",
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "command -v docker >/dev/null || { echo 'not installed'; exit 0; }; r=$(docker ps -q 2>/dev/null | wc -l); t=$(docker ps -aq 2>/dev/null | wc -l); echo \"$r running / $t total\""
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "docker ps --format '{{.Names}}' 2>/dev/null | grep -qx remnanode && echo 'remnanode up' || echo 'not deployed'"
    },
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "s=$(ufw status 2>/dev/null | sed -n 's/^Status: //p'); n=$(ufw status numbered 2>/dev/null | grep -c '^\\['); echo \"${s:-no access}${n:+, $n rules}\""
    },
    {
      "type": "command",
      "key": "󰝚",
      "parallel": true,
      "text": "s=$(fail2ban-client status sshd 2>/dev/null) || { echo 'n/a'; exit 0; }; c=$(printf '%s' \"$s\" | sed -n 's/.*Currently banned:[[:space:]]*//p'); t=$(printf '%s' \"$s\" | sed -n 's/.*Total banned:[[:space:]]*//p'); echo \"${c:-0} banned now / ${t:-0} total\""
    },
    "break",
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "last -i -w -n 12 2>/dev/null | awk '$1!=\"reboot\" && $3 ~ /^[0-9]/ {printf \"%-15s %s %s %s\\n\", $3, $5, $6, $7}' | head -3",
      "splitLines": true
    },
    "break",
    {
      "type": "command",
      "key": "",
      "parallel": true,
      "text": "[ -f /var/cache/vps-set/fetch.env ] && . /var/cache/vps-set/fetch.env; echo \"${UPDATES:-?} pending, ${SECURITY:-0} security\""
    },
    {
      "type": "command",
      "key": "󰅐",
      "text": "[ -f /var/run/reboot-required ] && echo 'REQUIRED - new kernel or libs staged' || echo 'not needed'"
    },
    "break",
    "colors"
  ]
}
EOF
  chown "$TARGET_USER:$TARGET_USER" "$dir/config.jsonc"
}

fetch_panel() { fastfetch_config; fetch_cache_install; /usr/local/bin/vps-set-fetch-cache; }

is_media() { case "${1,,}" in *.gif|*.mp4|*.webm|*.mkv|*.mov|*.avi|*.m4v) return 0 ;; *) return 1 ;; esac; }

# menu of playable files in the assets dir; sets $ANI_FILE. One file or no tty -> first.
pick_animation() {
  local assets=$1 files=() n i=1
  [ -d "$assets" ] || return 1
  # hide a source once we have converted it: listing both playboi-carti.mp4 and
  # playboi-carti.gif is noise, and picking the mp4 gives frames chafa cannot read
  mapfile -t files < <(cd "$assets" && ls -1 | grep -Ei '\.(gif|mp4|webm|mkv|mov|avi|m4v)$' \
    | while read -r n; do case "${n,,}" in *.gif) echo "$n" ;; *) [ -e "${n%.*}.gif" ] || echo "$n" ;; esac; done)
  [ ${#files[@]} -gt 0 ] || return 1

  if [ ${#files[@]} -eq 1 ] || [ ! -t 0 ]; then
    ANI_FILE="${files[0]}"
  else
    echo
    echo "Animation for \`ani\`:"
    for f in "${files[@]}"; do printf '  %d) %s\n' "$i" "$f"; i=$((i+1)); done
    read -r -p "Choice [1-${#files[@]}, default 1]: " n
    [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#files[@]}" ] || n=1
    ANI_FILE="${files[n-1]}"
  fi
  echo "  animation: $ANI_FILE"
}

# --- cloudflare speedtest -----------------------------------------------
# prebuilt static musl binary from the release page — `cargo install` would pull
# the whole rust toolchain for a single CLI.
speedtest_get() {
  local arch
  case "$(uname -m)" in
    x86_64|amd64)  arch=x86_64-unknown-linux-musl ;;
    aarch64|arm64) arch=aarch64-unknown-linux-musl ;;
    *) echo "no prebuilt binary for $(uname -m)"; return 1 ;;
  esac
  apt-get install -y -qq xz-utils
  local base=https://github.com/kavehtehrani/cloudflare-speed-cli/releases/latest/download
  local f="cloudflare-speed-cli-$arch.tar.xz" tmp
  tmp=$(mktemp -d)
  curl -fsSL -o "$tmp/$f" "$base/$f"
  curl -fsSL -o "$tmp/$f.sha256" "$base/$f.sha256"
  ( cd "$tmp" && sha256sum -c "$f.sha256" )   # release ships checksums, so check them
  tar -xJf "$tmp/$f" -C "$tmp"
  install -m 755 "$tmp/cloudflare-speed-cli-$arch/cloudflare-speed-cli" /usr/local/bin/
  rm -rf "$tmp"
}

speedtest_install() {
  log "cloudflare-speed-cli"
  step "download + verify + install" speedtest_get
}

# --- motd (distillium) --------------------------------------------------
motd_install() {
  log "distillium/motd"
  motd_drop_backup
  # a second run of the installer only offers a reinstall, and that rolls system dirs back.
  # The marker appears before the install, so a failed one has it too: check motd-set as well
  if [ -f /opt/motd/custom_motd_installed ] && [ -x /usr/local/bin/motd-set ]; then
    echo "  already installed — configure with: motd-set   (reinstall: remove it there first)"
    return 0
  fi
  # the installer asks its questions on /dev/tty and dies without one
  { : </dev/tty; } 2>/dev/null || { warn "motd skipped: no terminal. Later: sudo $0 motd"; return 0; }
  step "toilet" apt-get install -y -qq toilet toilet-fonts
  run_remote https://raw.githubusercontent.com/distillium/motd/0f335b4c57306f1452be125ded94f23cc3ad8a36/install-motd.sh \
    566f9cc4067570a6ad096a10ee8de18aafd4aeac2f435c9bb18953c83ee7ce40 \
    || warn "motd not installed. Retry later: sudo $0 motd"
  motd_drop_backup
  # it appends to sshd_config, which is an error after a Match block and stops sshd at the next boot
  sshd -t || warn "sshd config is broken — fix /etc/ssh/sshd_config before you log out or reboot"
  # configure later with: motd-set   |  render manually: motd
}

# The installer copies whole system dirs, and its reinstall and `motd-set` -> Remove do
# rm -rf + restore of them: sshd hardening and every command added to /usr/local/bin since
# would vanish. A dir with no copy is left alone, so drop the two dangerous copies.
motd_drop_backup() {
  rm -rf /opt/motd/complete-backup/etc_ssh /opt/motd/complete-backup/usr_local_bin
}

# --- github ssh key -----------------------------------------------------
ssh_key() {
  local dir="$TARGET_HOME/.ssh" key="$TARGET_HOME/.ssh/id_ed25519"
  local comment="${SSH_EMAIL:-${GIT_EMAIL:-}}" default="$TARGET_USER@$(hostname -s)"
  install -d -m 700 -o "$TARGET_USER" -g "$TARGET_USER" "$dir"

  # comment is what GitHub shows next to the key — an email makes it identifiable
  if [ -z "$comment" ] && [ -t 0 ]; then
    read -r -p "Email for the GitHub key comment [$default]: " comment
  fi
  comment="${comment:-$default}"

  if [ -f "$key" ]; then
    log "ssh key exists: $key"
    # rewrite the comment on an existing key when an email was given explicitly
    if [ -n "${SSH_EMAIL:-${GIT_EMAIL:-}}" ]; then
      as_user ssh-keygen -c -C "$comment" -f "$key" -q -P "" \
        && echo "  comment -> $comment" || warn "could not change key comment (passphrase-protected?)"
    fi
  else
    log "generating ed25519 key for github"
    # no passphrase: unattended git pulls / deploy keys. Add one with `ssh-keygen -p -f $key`.
    step "ssh-keygen ($comment)" as_user ssh-keygen -t ed25519 -C "$comment" -f "$key" -N "" -q
  fi
  chown "$TARGET_USER:$TARGET_USER" "$key" "$key.pub"
  chmod 600 "$key"; chmod 644 "$key.pub"

  if ! grep -qs '^Host github.com' "$dir/config"; then
    log "ssh config -> github.com"
    cat >> "$dir/config" <<EOF

Host github.com
    User git
    IdentityFile $key
    IdentitiesOnly yes
    AddKeysToAgent yes
EOF
    chown "$TARGET_USER:$TARGET_USER" "$dir/config"; chmod 600 "$dir/config"
  fi

  if ! grep -qs 'github.com' "$dir/known_hosts"; then
    log "pinning github.com host keys"
    ssh-keyscan -t rsa,ecdsa,ed25519 github.com 2>/dev/null >> "$dir/known_hosts"
    chown "$TARGET_USER:$TARGET_USER" "$dir/known_hosts"; chmod 644 "$dir/known_hosts"
    warn "verify these against https://docs.github.com/en/authentication/keeping-your-account-secure/githubs-ssh-key-fingerprints:"
    ssh-keygen -lf "$dir/known_hosts" | sed 's/^/    /'
  fi

  [ -z "${GIT_NAME:-}" ]  || as_user git config --global user.name  "$GIT_NAME"
  [ -z "${GIT_EMAIL:-}" ] || as_user git config --global user.email "$GIT_EMAIL"

  printf '\n\033[1;32mAdd this key at https://github.com/settings/ssh/new\033[0m\n\n'
  cat "$key.pub"
  printf '\nthen test:  ssh -T git@github.com\n'
}

# --- cloudflare warp (native/wireguard) ---------------------------------
warp_install() {
  log "distillium/warp-native"
  run_remote https://raw.githubusercontent.com/distillium/warp-native/0e72d8e594c6c22aecf2e0842c2730eb470e1a71/install.sh \
    afd6db07d6739d0ff5b077f2787ebc6acf1ce83dcb5ffb9023e1a01b778c56c6
  # service: wg-quick@warp   | uninstall: .../uninstall.sh
}

# --- remnawave CLI wrappers ---------------------------------------------
remnawave_get() {
  local base=https://raw.githubusercontent.com/DigneZzZ/remnawave-scripts/87f8556da419d784358ded589f603b98d072a225
  local s sha tmp; tmp=$(mktemp)
  while read -r s sha; do
    fetch_pinned "$base/$s.sh" "$sha" "$tmp" || return 1
    install -m 755 "$tmp" "/usr/local/bin/$s"
  done <<'EOF'
remnawave a6a727d6a13865a0d3525abb4cdc2bf3343d1927899efa4d2c34a53307227c08
remnanode 2be3cf274bb882d9297be40f4ae870466a20428ea15b812256902ff21dfbda01
selfsteal d89c014430986aba124a436d5a999cbe38fbdc9709dfca59edb62804a529a9d0
wtm 7440fd1393521e67503c6a10f1926a68eaef866f03bfc9317a86f2be87ef028d
EOF
  rm -f "$tmp"
}

remnawave_install() {
  log "DigneZzZ/remnawave-scripts (CLI wrappers only)"
  step "remnawave remnanode selfsteal wtm" remnawave_get
  warn "wrappers only — nothing deployed. Run the install yourself, e.g. 'remnanode install' (interactive)."
}

# --- shell shortcuts ----------------------------------------------------
shell_install() {
  log "meth-setup -> /usr/local/bin"
  # one entry point from anywhere: updates the repo, then re-runs this script
  local origin
  origin=$(git -C "$SCRIPT_DIR" remote get-url origin 2>/dev/null) \
    || origin=https://github.com/wakeupmetha/setup.git
  { printf '#!/usr/bin/env bash\nDIR=%q\nREPO=%q\n' "$SCRIPT_DIR" "$origin"
    cat <<'EOF'
# meth-setup [section...] — pull the repo and run setup.sh
set -euo pipefail
case "${1:-}" in
  -h|--help)
    echo "meth-setup [section...]"
    echo "  sections: base docker python fetch speedtest motd shell ssh"
    echo "            firewall sshd node crowdsec warp remnawave verify"
    echo "  no args  = default run"
    exit 0 ;;
esac
if [ -d "$DIR/.git" ]; then
  git -C "$DIR" pull --ff-only || {
    echo "[!] repo not updated — running the copy on disk" >&2
    git -C "$DIR" status --short >&2
  }
else
  git clone "$REPO" "$DIR"
fi
[ "$(id -u)" -eq 0 ] && exec "$DIR/setup.sh" "$@" || exec sudo -E "$DIR/setup.sh" "$@"
EOF
  } > /usr/local/bin/meth-setup
  chmod 755 /usr/local/bin/meth-setup
  echo "  meth-setup [section...]  — updates $SCRIPT_DIR and re-runs from anywhere"

  # a real command, not a shell function: works in the shell that just ran setup,
  # with no `source` and no re-login
  cat > /usr/local/bin/ani <<'EOF'
#!/usr/bin/env bash
# animated neofetch. `ani --fresh` throws the frame cache away first: anifetch calls
# ffmpeg without -y, so it will not overwrite frames left by an interrupted render.
ani() {
  # pipx installs anifetch into ~/.local/bin, and that lands on PATH only when
  # profile.d is read at login — a standalone script has to add it itself
  case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac
  command -v anifetch >/dev/null || {
    echo "anifetch not installed — run: sudo setup.sh fetch"; exit 1; }

  if [ "${1:-}" = "--fresh" ]; then
    shift
    find "$HOME/.local/share/anifetch" -maxdepth 1 -type d \
      -regextype posix-extended -regex '.*/[0-9a-f]{64}' -exec rm -rf {} + 2>/dev/null
    set -- -fr "$@"
  fi
  # read the current pick from disk, not from whatever this shell sourced hours ago —
  # otherwise `setup.sh fetch` changes the animation and the open shell keeps the old one
  local cfg=/etc/profile.d/99-vps-set.sh name chafa loop
  name=$(sed -n  's/^ANIFETCH_FILE="\(.*\)"$/\1/p'  "$cfg" 2>/dev/null)
  chafa=$(sed -n 's/^ANIFETCH_CHAFA="\(.*\)"$/\1/p' "$cfg" 2>/dev/null)
  loop=$(sed -n  's/^ANIFETCH_LOOP="\(.*\)"$/\1/p'  "$cfg" 2>/dev/null)
  [ -n "$name" ] || { echo "no animation set — run: sudo setup.sh fetch shell"; exit 1; }
  local f="$HOME/.local/share/anifetch/assets/$name"
  [ -f "$f" ] || f="$name"
  # anifetch drives fastfetch by default; noble ships neofetch instead
  local backend=""
  command -v fastfetch >/dev/null || backend="-nf --force"
  # --no-input-restore: without it anifetch imports pynput on exit to replay your
  # keystrokes, which needs an X display and blows up on a headless box.
  # --symbols block: `wide` means full-width CJK glyphs — that is why the animation
  # comes out as japanese text. Override the lot with ANI_CHAFA=...
  # chafa's colour depth is a "best guess" from TERM/COLORTERM, so the same gif looks
  # different per client; pin it with ANI_CHAFA="... -c 256".
  # ANI_LOOP: -1 loops forever. Clients that redraw poorly (Termius) lock up if you
  # scroll while it is still animating — give them a finite count.
  anifetch "$f" -r 10 -W 60 -H 30 -l "${ANI_LOOP:-${loop:--1}}" \
    -ca "${ANI_CHAFA:-${chafa:---symbols block --fg-only -c 256}}" \
    --no-input-restore $backend "$@"
}
ani "$@"
EOF
  chmod 755 /usr/local/bin/ani
  ani_unshadow

  log "shortcuts -> /etc/profile.d/99-vps-set.sh"
  # $ANI_FILE is set by the fetch section; running `shell` on its own must not wipe
  # the animation, so recover it from the file we are about to overwrite.
  if [ -z "$ANI_FILE" ]; then
    ANI_FILE=$(sed -n 's/^ANIFETCH_FILE="\(.*\)"$/\1/p' /etc/profile.d/99-vps-set.sh 2>/dev/null) || true
    # nothing configured yet: take the first asset, never prompt from here
    [ -n "$ANI_FILE" ] \
      || pick_animation "$TARGET_HOME/.local/share/anifetch/assets" </dev/null \
      || true
  fi
  # the fallback above can land on an .mp4, whose frames chafa cannot read
  ensure_gif
  # ani settings live at the top of the generated file so they can be edited in place;
  # keep whatever is there already rather than resetting it on every run
  local pd=/etc/profile.d/99-vps-set.sh chafa loop
  chafa=$(sed -n 's/^ANIFETCH_CHAFA="\(.*\)"$/\1/p' "$pd" 2>/dev/null) || true
  loop=$(sed -n 's/^ANIFETCH_LOOP="\(.*\)"$/\1/p'  "$pd" 2>/dev/null) || true
  # -c 256 on purpose: chafa's colour mode is otherwise a "best guess" from
  # TERM/COLORTERM, so the same gif renders differently per client and per server.
  printf '%s\n' \
    "ANIFETCH_FILE=\"${ANI_FILE:-}\"" \
    "ANIFETCH_CHAFA=\"${chafa:---symbols block --fg-only -c 256}\"" \
    "ANIFETCH_LOOP=\"${loop:--1}\"" > "$pd"
  cat >> /etc/profile.d/99-vps-set.sh <<'EOF'
# --- vps-set shortcuts ---
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) PATH="$HOME/.local/bin:$PATH" ;; esac
export PATH

# `ip` with no args -> public IPv4 + IPv6 of this box.
# With any argument it falls through to real iproute2, so `ip a`, `ip route`,
# and every script keep working (functions aren't exported to non-interactive shells).
ip() {
  [ $# -eq 0 ] || { command ip "$@"; return; }
  local v4 v6
  v4=$(curl -4 -fsS --max-time 5 https://ifconfig.me 2>/dev/null) \
    || v4=$(command ip -4 -o addr show scope global | awk 'NR==1{sub(/\/.*/,"",$4); print $4}')
  v6=$(curl -6 -fsS --max-time 5 https://ifconfig.me 2>/dev/null) \
    || v6=$(command ip -6 -o addr show scope global | awk 'NR==1{sub(/\/.*/,"",$4); print $4}')
  printf 'IPv4: %s\nIPv6: %s\n' "${v4:-none}" "${v6:-disabled}"
}

# ipv6 [status|off|on] — sysctl-level toggle, persisted in /etc/sysctl.d
ipv6() {
  local S=""; [ "$(id -u)" -eq 0 ] || S=sudo
  case "${1:-status}" in
    off|disable)
      case "${SSH_CONNECTION:-}" in
        *:*:*) echo "refusing: you are connected over IPv6 — this would drop your session." >&2
               echo "reconnect over IPv4 first, or force it with: ipv6 off -f" >&2
               [ "${2:-}" = "-f" ] || return 1 ;;
      esac
      printf 'net.ipv6.conf.all.disable_ipv6 = 1\nnet.ipv6.conf.default.disable_ipv6 = 1\nnet.ipv6.conf.lo.disable_ipv6 = 1\n' \
        | $S tee /etc/sysctl.d/99-disable-ipv6.conf >/dev/null
      $S sysctl --system >/dev/null && echo "IPv6 disabled (persists across reboot)"
      ;;
    on|enable)
      $S rm -f /etc/sysctl.d/99-disable-ipv6.conf
      $S sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 net.ipv6.conf.lo.disable_ipv6=0
      echo "IPv6 enabled"
      ;;
    status|*)
      if [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = 1 ] \
         || [ ! -e /proc/sys/net/ipv6 ]; then echo "IPv6: disabled"
      else echo "IPv6: enabled"; fi
      ;;
  esac
}

ports()  { ss -tulpn; }
alias speedtest='cloudflare-speed-cli'
update() { sudo apt-get update && sudo apt-get -y upgrade; }
ff()     { command -v fastfetch >/dev/null && fastfetch "$@" || neofetch "$@"; }

alias d='docker'
alias dc='docker compose'
alias dps='docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"'
alias dlog='docker logs -f --tail 100'
alias ll='ls -alFh'
alias ..='cd ..'
alias ...='cd ../..'
alias df='df -hT -x tmpfs -x devtmpfs'
alias free='free -h'

EOF
  chmod 644 /etc/profile.d/99-vps-set.sh

  # render the frames now, so the first `ani` shows the animation instead of sitting
  # through an ffmpeg pass
  if [ -x "$TARGET_HOME/.local/bin/anifetch" ] && [ -n "$ANI_FILE" ]; then
    step "pre-rendering $ANI_FILE" ani_warm
  fi

  echo "  ani works right now — it is a command, not a shell function"
  # the rest are functions/aliases, and profile.d is only read at login
  echo "  ip / ipv6 / ports / ff / speedtest need: source /etc/profile.d/99-vps-set.sh"
}

# A hand-written ani() in a dotfile wins over /usr/local/bin/ani and silently keeps
# running the old flags — comment it out rather than leave the command shadowed.
ani_unshadow() {
  local f
  for f in "$TARGET_HOME/.bashrc" "$TARGET_HOME/.bash_aliases" "$TARGET_HOME/.zshrc" /etc/bash.bashrc; do
    [ -f "$f" ] || continue
    grep -qE '^[[:space:]]*(ani\(\)|function ani|alias ani=)' "$f" || continue
    cp "$f" "$f.vps-set.bak"
    awk '
      /^[[:space:]]*(ani\(\)|function ani)/ { inf = 1 }
      inf { print "# vps-set: " $0; if ($0 ~ /^[[:space:]]*}[[:space:]]*$/) inf = 0; next }
      /^[[:space:]]*alias ani=/ { print "# vps-set: " $0; next }
      { print }
    ' "$f.vps-set.bak" > "$f"
    warn "commented out an old ani in $f (backup: $f.vps-set.bak) — it shadowed /usr/local/bin/ani"
  done
}

ani_warm() {
  timeout 300 sudo -u "$TARGET_USER" -H \
    env ANI_LOOP=1 PATH="$TARGET_HOME/.local/bin:$PATH" /usr/local/bin/ani >/dev/null 2>&1 || true
}

# --- firewall -----------------------------------------------------------
# Node profile: remnanode + caddy selfsteal, everything in docker.
# env first, then what this box was set up with, so a re-run never swaps the panel
panel_conf() { sed -n "s/^$1=//p" /etc/vps-set/panel.conf 2>/dev/null || true; }
PANEL_HOST="${PANEL_HOST:-$(panel_conf PANEL_HOST)}"          # panel: full access + the only source allowed on the node API
NODE_API_PORT="${NODE_API_PORT:-$(panel_conf NODE_API_PORT)}"
NODE_API_PORT="${NODE_API_PORT:-3000}"          # remnanode APP_PORT — must match the node's .env
NODE_PUBLIC_PORTS="${NODE_PUBLIC_PORTS:-}"      # extra VLESS inbound ports, e.g. "8443 2053"
NODE_UDP_PORTS="${NODE_UDP_PORTS:-}"            # only if an inbound uses XHTTP/h3/hysteria
SELFSTEAL_PORT="${SELFSTEAL_PORT:-9443}"        # caddy decoy — must stay 127.0.0.1 only
FIXED_PORTS="80 443 2525"                       # decoy http, xray reality inbound, remnawave smtp relay

# whatever sshd is really listening on — hardcoding 22 locks you out on a moved port
sshd_ports() {
  local p
  p=$(sshd -T 2>/dev/null | awk '/^port /{print $2}') || true
  [ -n "$p" ] || p=$(ss -tlnpH 2>/dev/null | awk '/sshd/{sub(/.*:/,"",$4); print $4}' | sort -u) || true
  echo "${p:-22}"
}

# without this docker writes ACCEPT straight into FORWARD and every published
# container port is reachable regardless of ufw
ufw_docker_get() {
  local tmp; tmp=$(mktemp)
  # chained: called as `step ... || warn`, where bash ignores set -e
  fetch_pinned https://raw.githubusercontent.com/chaifeng/ufw-docker/020a8699f95592561f254d8d4ad1bb40d401dfc7/ufw-docker \
    643e56b080567c567b4aa28650196849b2a2da5dd0473fd3e5216b0886035ab0 "$tmp" \
    && install -m 755 "$tmp" /usr/local/bin/ufw-docker \
    && rm -f "$tmp" \
    && ufw-docker install || return 1
  systemctl restart ufw || true
}

# resolves the panel host and syncs the node-API rule; run now and daily by timer
panel_sync_install() {
  cat > /usr/local/bin/vps-set-panel-ip <<'EOF'
#!/usr/bin/env bash
# Sync the ufw rule for the node API port with the panel host's current IPs.
set -euo pipefail
. "${PANEL_CONF:-/etc/vps-set/panel.conf}"
STATE="${PANEL_STATE:-/etc/vps-set/panel.ips}"
new=$(getent ahosts "$PANEL_HOST" | awk '{print $1}' | sort -u)
# DNS down: keep the rules that are there. Never open up, never lock out.
[ -n "$new" ] || { echo "cannot resolve $PANEL_HOST — keeping current rules"; exit 0; }
old=$(cat "$STATE" 2>/dev/null || true)
for ip in $old; do
  grep -qxF -- "$ip" <<<"$new" && continue
  ufw --force delete allow from "$ip" to any port "$NODE_API_PORT" proto tcp >/dev/null 2>&1 || true
  ufw --force delete allow from "$ip" >/dev/null 2>&1 || true
done
# always, even when the IPs did not change: the rules may be gone (ufw reset, removed by
# hand), and ufw skips the ones that exist
for ip in $new; do
  ufw allow from "$ip" to any port "$NODE_API_PORT" proto tcp comment "panel $PANEL_HOST" >/dev/null
  ufw allow from "$ip" comment "panel $PANEL_HOST" >/dev/null
done
printf '%s\n' "$new" > "$STATE"
echo "panel $PANEL_HOST -> $(echo $new | tr '\n' ' ')"
EOF
  chmod 755 /usr/local/bin/vps-set-panel-ip

  cat > /etc/systemd/system/vps-set-panel-ip.service <<'EOF'
[Unit]
Description=Sync ufw rules with the panel host's IP
After=network-online.target
[Service]
Type=oneshot
ExecStart=/usr/local/bin/vps-set-panel-ip
EOF
  cat > /etc/systemd/system/vps-set-panel-ip.timer <<'EOF'
[Unit]
Description=Daily panel IP re-resolve
[Timer]
OnCalendar=daily
Persistent=true
RandomizedDelaySec=1h
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now vps-set-panel-ip.timer >/dev/null
}

firewall() {
  log "ufw (node profile)"
  have ufw || step "ufw" apt-get install -y -qq ufw

  local host="$PANEL_HOST" api="$NODE_API_PORT" extra="$NODE_PUBLIC_PORTS" ans p
  if [ -t 0 ]; then
    read -r -p "Panel host, gets full access [${PANEL_HOST:-none}]: " ans; host="${ans:-$PANEL_HOST}"
    read -r -p "Node API port, panel-only [$NODE_API_PORT]: " ans; api="${ans:-$NODE_API_PORT}"
    read -r -p "Extra public ports (space separated) [${NODE_PUBLIC_PORTS:-none}]: " ans; extra="${ans:-$NODE_PUBLIC_PORTS}"
  fi

  ufw default deny incoming  >/dev/null
  ufw default allow outgoing >/dev/null
  ufw default deny routed    >/dev/null
  echo "  default: deny incoming / allow outgoing / deny routed"

  # ssh open to the world but rate-limited: >6 connections in 30s and the source is dropped
  for p in $(sshd_ports); do
    ufw limit "$p"/tcp comment 'ssh rate-limited' >/dev/null && echo "  limit $p/tcp (sshd)"
  done

  for p in $(printf '%s\n' $FIXED_PORTS $extra | sort -un); do
    ufw allow "$p"/tcp comment 'vps-set node' >/dev/null && echo "  allow $p/tcp"
  done
  for p in $NODE_UDP_PORTS; do
    ufw allow "$p"/udp comment 'vps-set node' >/dev/null && echo "  allow $p/udp"
  done

  # the selfsteal decoy is fronted by xray on 127.0.0.1 — reachable from outside it
  # answers with the same cert on a second port and gives the disguise away
  if ufw status | grep -q "^$SELFSTEAL_PORT"; then
    warn "$SELFSTEAL_PORT/tcp (caddy selfsteal) is open to the world — remove it: ufw delete allow $SELFSTEAL_PORT/tcp"
  fi

  if [ -n "$host" ]; then
    install -d /etc/vps-set
    printf 'PANEL_HOST=%s\nNODE_API_PORT=%s\n' "$host" "$api" > /etc/vps-set/panel.conf
    panel_sync_install
    /usr/local/bin/vps-set-panel-ip || warn "panel rule not applied — check: vps-set-panel-ip"
  else
    warn "no PANEL_HOST — the panel cannot reach this node. Add it: PANEL_HOST=panel.example.com sudo -E $0 firewall"
  fi

  if ufw status | grep -q '^Status: active'; then
    ufw reload >/dev/null; echo "  ufw already active, rules reloaded"
  else
    echo; ufw show added
    if [ -t 0 ]; then
      read -r -p $'\nEnable ufw now? Everything else gets closed. [y/N]: ' ans
      [ "$ans" = y ] || [ "$ans" = Y ] || { warn "left disabled — enable later with: ufw enable"; return 0; }
    elif [ "${UFW_YES:-0}" != 1 ]; then
      warn "non-interactive: not enabling. Re-run with UFW_YES=1, or: ufw enable"; return 0
    fi
    ufw --force enable
  fi

  # after the enable, never before: ufw-docker's first line is a `ufw status | grep
  # active` and it dies on a merely-inactive firewall with the misleading
  # "mismatched iptables legacy/nf_tables". container_ports below needs it installed.
  have docker && { step "ufw-docker" ufw_docker_get \
    || warn "ufw-docker skipped — published container ports stay open past ufw. Retry: sudo $0 firewall"; }

  container_ports
}

# remnanode and caddy-selfsteal both run with network_mode: host, so their sockets land
# in the normal INPUT chain and the ufw rules above already cover them — ufw-docker has
# no bridge IP to work with and would just error out. It still matters for every OTHER
# container on the box: bridge + `-p` publishes straight past ufw.
container_ports() {
  local c mode ports p
  have docker || return 0
  echo
  for c in $(docker ps --format '{{.Names}}' 2>/dev/null || true); do
    mode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c" 2>/dev/null || echo '?')
    if [ "$mode" = host ]; then
      printf '  %-16s network=host — covered by the ufw rules above\n' "$c"
      continue
    fi
    # only bindings that face the world. A port published as -p 127.0.0.1:5432:5432 is
    # not reachable from outside and must not get a rule.
    ports=$(docker inspect -f '{{range $p, $b := .NetworkSettings.Ports}}{{range $b}}{{if or (eq .HostIp "0.0.0.0") (eq .HostIp "::") (eq .HostIp "")}}{{$p}} {{end}}{{end}}{{end}}' "$c" 2>/dev/null | tr ' ' '\n' | sort -u | tr '\n' ' ' || true)
    if [ -z "$ports" ]; then
      printf '  %-16s network=%s, nothing public\n' "$c" "$mode"
      continue
    fi
    for p in $ports; do
      # A database published on 0.0.0.0 was reachable from the internet before
      # ufw-docker existed, because docker bypassed ufw entirely. Closing it is the
      # whole point of installing ufw-docker, so these do NOT get an automatic rule.
      case "${p%%/*}" in
        5432|3306|27017|6379|9200|11211|5984|9042|1433|5672)
          warn "$c publishes $p on 0.0.0.0 — a database/cache open to the internet. Left CLOSED."
          echo  "      keep it closed properly:  edit the compose file to -p 127.0.0.1:${p%%/*}:${p%%/*}"
          echo  "      or reopen it to the world: ufw-docker allow $c $p"
          continue ;;
      esac
      ufw-docker allow "$c" "$p" >/dev/null 2>&1 \
        && echo "  ufw-docker allow $c $p" \
        || warn "ufw-docker allow $c $p failed — run it by hand"
    done
  done
}

# --- node check ---------------------------------------------------------
# Run this after deploying remnanode/selfsteal: answers "why can't users connect".
node_check() {
  log "node check"
  local c mode p listen

  for c in remnanode caddy; do
    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$c"; then
      mode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c")
      printf '  \033[32mok\033[0m   %-12s running (network=%s)\n' "$c" "$mode"
    else
      printf '  \033[33m--\033[0m   %-12s not running\n' "$c"
    fi
  done

  echo
  echo "  publicly bound sockets:"
  ss -tulnH 2>/dev/null | awk '{print $1, $5}' | grep -Ev ' (127\.0\.0\.1|\[::1\])' \
    | sort -u | sed 's/^/    /'

  # every public listener should have a matching ufw rule, or users get nothing
  echo
  echo "  inbound vs ufw:"
  for p in $(ss -tlnH 2>/dev/null | awk '{print $4}' | grep -Ev '^(127\.0\.0\.1|\[::1\])' \
             | sed 's/.*://' | sort -un); do
    if ufw status | grep -qE "^$p(/tcp)?[[:space:]]+ALLOW|^$p(/tcp)? "; then
      printf '    \033[32mok\033[0m   %-6s listening, allowed\n' "$p"
    else
      printf '    \033[31mBLOCKED\033[0m %-6s listening but ufw drops it — ufw allow %s/tcp\n' "$p" "$p"
    fi
  done

  # decoy must answer only to xray on loopback
  listen=$(ss -tlnH "sport = :$SELFSTEAL_PORT" 2>/dev/null | awk '{print $4}' || true)
  echo
  case "$listen" in
    "")            echo "  selfsteal $SELFSTEAL_PORT: nothing listening (caddy down?)" ;;
    127.0.0.1:*|\[::1\]:*) printf '  \033[32mok\033[0m   selfsteal %s bound to loopback only\n' "$SELFSTEAL_PORT" ;;
    *)             warn "selfsteal $SELFSTEAL_PORT is bound to $listen — should be 127.0.0.1 only, it leaks the decoy" ;;
  esac
}

# --- sshd hardening + fail2ban ------------------------------------------
sshd_harden() {
  log "sshd hardening"
  local keys=0 f
  for f in /root/.ssh/authorized_keys "$TARGET_HOME/.ssh/authorized_keys"; do
    [ -s "$f" ] && keys=1 || true
  done
  if [ "$keys" = 0 ]; then
    warn "no authorized_keys for root or $TARGET_USER — NOT disabling password auth, that would lock you out."
    warn "install your key first (ssh-copy-id root@this-host), then: $0 sshd"
  else
    if ! grep -qs '^Include /etc/ssh/sshd_config.d/\*.conf' /etc/ssh/sshd_config; then
      warn "/etc/ssh/sshd_config has no Include for sshd_config.d — set PasswordAuthentication no there by hand"
    else
      # 00- prefix so this wins over cloud-init's 50-cloud-init.conf (first match wins in sshd)
      cat > /etc/ssh/sshd_config.d/00-vps-set.conf <<'EOF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
EOF
      if sshd -t; then
        systemctl reload ssh 2>/dev/null || systemctl reload sshd
        sshd -T | grep -E '^(permitrootlogin|passwordauthentication|kbdinteractiveauthentication) ' | sed 's/^/  /'
      else
        rm -f /etc/ssh/sshd_config.d/00-vps-set.conf
        warn "sshd -t failed, config reverted"
      fi
    fi
  fi

  log "fail2ban"
  have fail2ban-server || step "fail2ban" apt-get install -y -qq fail2ban
  # backend=systemd: 24.04 has no /var/log/auth.log unless rsyslog is installed
  cat > /etc/fail2ban/jail.local <<EOF
[sshd]
enabled  = true
port     = $(sshd_ports | tr '\n' ',' | sed 's/,$//')
backend  = systemd
maxretry = 5
findtime = 10m
bantime  = 1h
EOF
  systemctl enable fail2ban >/dev/null 2>&1 || true
  systemctl restart fail2ban
  fail2ban-client status sshd 2>/dev/null | sed 's/^/  /' || warn "sshd jail not up — check: journalctl -u fail2ban -n 30"
}

# --- crowdsec (opt-in) --------------------------------------------------
crowdsec_repo() {
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://packagecloud.io/crowdsec/crowdsec/gpgkey \
    | gpg --dearmor -o /etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.gpg --yes
  chmod a+r /etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.gpg
  # same file names as their installer, so a box that already ran it gets no duplicate source
  echo "deb [signed-by=/etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.gpg] \
https://packagecloud.io/crowdsec/crowdsec/any/ any main" > /etc/apt/sources.list.d/crowdsec_crowdsec.list
  apt-get update -qq
}

crowdsec_install() {
  log "crowdsec"
  step "crowdsec apt repo" crowdsec_repo
  step "crowdsec + firewall bouncer" apt-get install -y -qq crowdsec crowdsec-firewall-bouncer-iptables
  warn "crowdsec and fail2ban both ban ssh brute force — running both is redundant but harmless. Drop fail2ban with: systemctl disable --now fail2ban"
}

# --- verify -------------------------------------------------------------
verify() {
  log "verify"
  local rc=0
  check() { if have "$1"; then printf '  \033[32mok\033[0m   %-12s %s\n' "$1" "$(${2:-true} 2>/dev/null | head -n1)"; else printf '  \033[31mMISS\033[0m %s\n' "$1"; rc=1; fi; }
  check docker   "docker --version"
  check python3  "python3 --version"
  check pipx     "pipx --version"
  check chafa    "chafa --version"
  check ffmpeg
  check toilet
  check jq
  check cloudflare-speed-cli "cloudflare-speed-cli --version"
  have fastfetch || have neofetch || { echo "  MISS fastfetch/neofetch"; rc=1; }
  [ -f "$TARGET_HOME/.config/fastfetch/config.jsonc" ] || { printf '  \033[31mMISS\033[0m login panel config\n'; rc=1; }
  [ -f /var/cache/vps-set/fetch.env ] || { printf '  \033[31mMISS\033[0m panel cache (run: vps-set-fetch-cache)\n'; rc=1; }
  [ -x "$TARGET_HOME/.local/bin/anifetch" ] || { printf '  \033[31mMISS\033[0m anifetch\n'; rc=1; }
  [ -f /etc/profile.d/99-vps-set.sh ] || { printf '  \033[31mMISS\033[0m shortcuts\n'; rc=1; }
  [ -x /usr/local/bin/meth-setup ] || { printf '  \033[31mMISS\033[0m meth-setup\n'; rc=1; }
  [ -f /etc/update-motd.d/00-dist-motd ] || { printf '  \033[31mMISS\033[0m motd\n'; rc=1; }
  [ -f "$TARGET_HOME/.ssh/id_ed25519.pub" ] || { printf '  \033[31mMISS\033[0m github ssh key\n'; rc=1; }
  # opt-in sections: reported, never counted as failures
  ufw status 2>/dev/null | grep -q '^Status: active' && echo "  ok   ufw         active" || echo "  --   ufw         inactive"
  [ -x /usr/local/bin/ufw-docker ] && grep -qs '^# BEGIN UFW AND DOCKER' /etc/ufw/after.rules \
    && echo "  ok   ufw-docker  installed" || echo "  --   ufw-docker  not active (docker bypasses ufw)"
  systemctl is-active --quiet fail2ban && echo "  ok   fail2ban    active" || echo "  --   fail2ban    inactive"
  [ "$(sshd -T 2>/dev/null | awk '/^passwordauthentication /{print $2}')" = no ] \
    && echo "  ok   sshd        password auth off" || echo "  --   sshd        password auth still on"
  [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = bbr ] \
    && echo "  ok   bbr         congestion control active" || echo "  --   bbr         not active"
  systemctl is-active --quiet wg-quick@warp && echo "  ok   warp        active" || echo "  --   warp        not installed/inactive"
  [ -x /usr/local/bin/remnanode ] && echo "  ok   remnawave   CLIs present" || echo "  --   remnawave   not installed"
  return $rc
}

# --- main ---------------------------------------------------------------
# step count per section, only used to scale the progress bar (over/undershoot is clamped)
steps_of() {
  case $1 in
    base) echo 3;; docker) echo 3;; python) echo 1;; fetch) echo 4;;
    motd) echo 1;; ssh) echo 1;; remnawave) echo 1;; speedtest) echo 1;;
    firewall) echo 2;; sshd) echo 1;; crowdsec) echo 2;; *) echo 0;;
  esac
}

run() {
  case "$1" in
    base)   base ;;
    tune)   tune ;;
    docker) docker_install ;;
    python) python_install ;;
    fetch)  fetch_install ;;
    speedtest) speedtest_install ;;
    motd)   motd_install ;;
    shell)  shell_install ;;
    ssh)    ssh_key ;;
    firewall) firewall ;;
    node)   node_check ;;
    sshd)   sshd_harden ;;
    crowdsec) crowdsec_install ;;
    warp)   warp_install ;;
    remnawave) remnawave_install ;;
    verify) verify ;;
    *) echo "unknown section: $1 (base tune docker python fetch speedtest motd shell ssh firewall sshd node crowdsec warp remnawave verify)"; exit 1 ;;
  esac
}

SECTIONS=("$@")
# firewall/sshd before everything they do not need: a dead mirror in fetch/speedtest/motd or
# a blocked github.com:22 in ssh (ssh-keyscan) stops the run, and must not leave the box open.
# docker goes earlier because ufw-docker needs it.
[ $# -eq 0 ] && SECTIONS=(base tune docker firewall sshd python ssh fetch speedtest shell motd)
for s in "${SECTIONS[@]}"; do STEPS_TOTAL=$(( STEPS_TOTAL + $(steps_of "$s") )); done

: > "$LOGFILE" || true
[ "$VERBOSE" = 1 ] || echo "full output -> $LOGFILE  (VERBOSE=1 to see it live)"

for s in "${SECTIONS[@]}"; do run "$s"; done

if [ $# -eq 0 ]; then
  verify || warn "some checks failed"
  log "done — re-login (or: source /etc/profile.d/99-vps-set.sh) to get the shortcuts"
fi
