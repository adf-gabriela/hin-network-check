#!/usr/bin/env bash
#
# stargate-precheck.sh - HIN Stargate / HIN Gateway (mailgateway) prerequisite checker
#                      (test-email tool: see stargate-mailtest.sh in this directory)
#
# Checks are derived from the official documentation:
#   https://health-info-net-ag.github.io/Stargate-deployment/en/            (Pre-Requisites, Server Requirements, port tables)
#   https://health-info-net-ag.github.io/Stargate-deployment/en/Installation-guide/  (Step 0, Step 1.1 smoke test, Step 5)
#   https://health-info-net-ag.github.io/Stargate-deployment/en/Troubleshooting/     (Network & ports, mail not flowing)
#   https://health-info-net-ag.github.io/Stargate-deployment/en/Applications/
#
# Usage:
#   ./stargate-precheck.sh check [--target <gateway-ip>] [--domain example.com] [--fqdn mail.example.com]
#                               [--public-ip 203.0.113.10] [--report FILE] [--json] [--only host,inbound,outbound,dns,docker]
#   ./stargate-precheck.sh probe <host> <port>
#
# Run "check" in two places:
#   1) on the (future) gateway VM itself            -> local checks (OS, CPU/RAM/disk, firewall, docker, listeners)
#   2) on your admin machine with --target <ip>      -> inbound reachability to the gateway (25, 443, 8180, 19818, ...)
#
# Exit code: 0 = no failed checks, 1 = at least one FAIL, 2 = usage error.

set -uo pipefail

VERSION="1.0.0"

# ---------------------------------------------------------------- defaults ---
CMD="check"
TARGET=""            # remote gateway IP (empty = check the local machine)
DOMAIN=""
FQDN=""
PUBLIC_IP=""
REPORT=""
JSON=0
ONLY="all"
TIMEOUT=6

PASS_N=0; FAIL_N=0; WARN_N=0; INFO_N=0; SKIP_N=0
declare -a RESULTS=()

# ------------------------------------------------------------------ output ---
if [ -t 1 ]; then
  C_OK='\033[1;32m'; C_FAIL='\033[1;31m'; C_WARN='\033[1;33m'; C_INFO='\033[1;36m'
  C_SKIP='\033[1;90m'; C_HDR='\033[1;34m'; C_OFF='\033[0m'
else
  C_OK=''; C_FAIL=''; C_WARN=''; C_INFO=''; C_SKIP=''; C_HDR=''; C_OFF=''
fi

res() { # res STATUS GROUP NAME DETAIL
  local status=$1 group=$2 name=$3 detail=${4:-}
  RESULTS+=("${status}|${group}|${name}|${detail}")
  local color label
  case "$status" in
    PASS) color=$C_OK;  label="PASS"; PASS_N=$((PASS_N+1));;
    FAIL) color=$C_FAIL; label="FAIL"; FAIL_N=$((FAIL_N+1));;
    WARN) color=$C_WARN; label="WARN"; WARN_N=$((WARN_N+1));;
    INFO) color=$C_INFO; label="INFO"; INFO_N=$((INFO_N+1));;
    SKIP) color=$C_SKIP; label="SKIP"; SKIP_N=$((SKIP_N+1));;
  esac
  [ "$JSON" = 1 ] && return
  printf '%s %-4s %s %s%s\n' "${color}[${label}]${C_OFF}" "$group" "$name" "${detail:+- $detail}"
}
pass() { res PASS "$1" "$2" "${3:-}"; }
fail() { res FAIL "$1" "$2" "${3:-}"; }
warn() { res WARN "$1" "$2" "${3:-}"; }
info() { res INFO "$1" "$2" "${3:-}"; }
skip() { res SKIP "$1" "$2" "${3:-}"; }
section() { [ "$JSON" = 1 ] || printf '\n%s== %s ==%s\n' "$C_HDR" "$1" "$C_OFF"; }

group_enabled() {
  [ "$ONLY" = "all" ] && return 0
  case ",$ONLY," in *",$1,"*) return 0;; *) return 1;; esac
}

# ----------------------------------------------------------------- helpers ---
have() { command -v "$1" >/dev/null 2>&1; }

tcp_open() { # tcp_open HOST PORT [TIMEOUT] -> 0 if connect succeeds
  local host=$1 port=$2 t=${3:-$TIMEOUT}
  if have python3; then
    python3 - "$host" "$port" "$t" <<'PY' 2>/dev/null
import socket, sys
s = socket.socket()
s.settimeout(float(sys.argv[3]))
sys.exit(0 if s.connect_ex((sys.argv[1], int(sys.argv[2]))) == 0 else 1)
PY
    return $?
  elif have nc; then
    nc -z -w "$t" "$host" "$port" >/dev/null 2>&1; return $?
  else
    (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; return $?
  fi
}

http_ok() { # http_ok URL [TIMEOUT] -> 0 if HTTPS/TLS+HTTP responds (any HTTP code)
  local url=$1 t=${2:-$TIMEOUT} code
  have curl || { have wget || return 1; }
  if have curl; then
    code=$(curl -s -o /dev/null --max-time "$t" -w '%{http_code}' "$url" 2>/dev/null)
    [ "$code" != "000" ] && [ -n "$code" ]
  else
    wget -q -T "$t" -O /dev/null "$url" 2>/dev/null
  fi
}

dig_short() { # dig_short TYPE NAME [SERVER] -> prints records
  local type=$1 name=$2 server=${3:-}
  if have dig; then
    dig +short +time=3 +tries=1 ${server:+"@$server"} "$type" "$name" 2>/dev/null
  elif have nslookup; then
    nslookup -type="$type" "$name" ${server:+"$server"} 2>/dev/null | awk '/^Address|^MX|^Name|text|spf/ {print}'
  elif have host; then
    host -t "$type" "$name" ${server:+"$server"} 2>/dev/null
  else
    getent hosts "$name" 2>/dev/null
  fi
}

resolve_a() { dig_short A "$1" | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1; }

mx_records() { dig_short MX "$1" | awk '{print $1, $2}' | sort -n | awk '{print $2}' | sed 's/\.$//'; }

detect_public_ip() {
  local ip=""
  if have curl; then
    ip=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null)
    [ -z "$ip" ] && ip=$(curl -s --max-time 5 https://ifconfig.me 2>/dev/null)
  fi
  if [ -z "$ip" ] && have dig; then
    ip=$(dig +short +time=3 +tries=1 myip.opendns.com @resolver1.opendns.com 2>/dev/null | head -1)
  fi
  echo "$ip"
}

is_private_ipv4() { # RFC1918 / CGNAT / link-local
  python3 - "$1" <<'PY' 2>/dev/null
import sys, ipaddress
try:
    a = ipaddress.ip_address(sys.argv[1])
    sys.exit(0 if (a.is_private or a.is_link_local or a.is_loopback or a.is_reserved) else 1)
except ValueError:
    sys.exit(2)
PY
}

# =================================================================== CHECKS ===

check_host() {
  section "Host / OS requirements (run on the gateway VM)"

  # root or sudo (docs: "Must be run as root or with sudo")
  if [ "$(id -u)" = "0" ] || sudo -n true 2>/dev/null; then
    pass host "root/sudo access" "running as $(id -un), sudo available"
  else
    fail host "root/sudo access" "run as root or with passwordless sudo (required by the appliance)"
  fi

  # supported distribution
  if [ -r /etc/os-release ]; then
    . /etc/os-release
    local id=${ID:-unknown} ver=${VERSION_ID:-} like=${ID_LIKE:-}
    local ok=0
    case "$id $like" in
      *almalinux*|*rocky*|*centos*|*rhel*) case "$ver" in 8*|9*|10*) ok=1;; esac;;
      *ubuntu*) case "$ver" in 22*|24*) ok=1;; esac;;
      *debian*) case "$ver" in 11*|12*|13*) ok=1;; esac;;
    esac
    if [ "$ok" = 1 ]; then
      pass host "supported distribution" "$PRETTY_NAME"
    else
      warn host "supported distribution" "$PRETTY_NAME not in supported list (RHEL8/9/10-compatible, Ubuntu 22/24, Debian 11/12/13)"
    fi
  else
    skip host "supported distribution" "/etc/os-release not found"
  fi

  # CPU >= 4 (recommended 6)
  local cpu; cpu=$(nproc 2>/dev/null || echo 0)
  if [ "$cpu" -ge 6 ]; then pass host "CPU cores" "$cpu cores (recommended >= 6)"
  elif [ "$cpu" -ge 4 ]; then warn host "CPU cores" "$cpu cores (minimum 4, recommended 6)"
  else fail host "CPU cores" "$cpu cores < minimum 4"; fi

  # RAM >= 8 GB (recommended 12)
  local ram_kb ram_gb; ram_kb=$(awk '/^MemTotal/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)
  ram_gb=$(( ram_kb / 1024 / 1024 ))
  if [ "$ram_gb" -ge 12 ]; then pass host "RAM" "${ram_gb} GB (recommended >= 12)"
  elif [ "$ram_gb" -ge 8 ]; then warn host "RAM" "${ram_gb} GB (minimum 8, recommended 12)"
  else fail host "RAM" "${ram_gb} GB < minimum 8"; fi

  # disk: OS disk >= 60 GB; data disk (/var/data) >= 30 GB if present
  local avail; avail=$(df -BG --output=avail / 2>/dev/null | tail -1 | tr -dc '0-9')
  if [ -n "$avail" ] && [ "$avail" -ge 60 ]; then pass host "OS disk space" "${avail} GB free on / (minimum 60)"
  elif [ -n "$avail" ] && [ "$avail" -ge 30 ]; then warn host "OS disk space" "${avail} GB free on / (minimum 60 recommended)"
  else fail host "OS disk space" "${avail:-?} GB free on / (< 30 GB)"; fi
  if [ -d /var/data ] && mountpoint -q /var/data 2>/dev/null; then
    local davail; davail=$(df -BG --output=avail /var/data 2>/dev/null | tail -1 | tr -dc '0-9')
    if [ -n "$davail" ] && [ "$davail" -ge 30 ]; then pass host "Data disk /var/data" "${davail} GB free (minimum 30)"
    else fail host "Data disk /var/data" "${davail:-0} GB free (< 30 GB) - attach a blank >=30 GB second disk before first boot"; fi
  else
    info host "Data disk /var/data" "not mounted - on first boot the appliance formats a blank 2nd disk (label VEREIGN-DATA)"
  fi

  # real public IPv4 on an interface (unless NAT with known public IP)
  local addrs pub=0 priv=0
  addrs=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}')
  if [ -n "$addrs" ]; then
    while IFS= read -r a; do
      ip=${a%/*}
      if is_private_ipv4 "$ip"; then priv=$((priv+1)); else pub=$((pub+1)); fi
    done <<< "$addrs"
  fi
  if [ -n "$PUBLIC_IP" ]; then
    info host "public IPv4" "using provided public IP $PUBLIC_IP (${pub} public / ${priv} private on interfaces)"
  elif [ "$pub" -gt 0 ]; then
    pass host "public IPv4" "$pub public IPv4 address(es) on interfaces"
  elif [ "$priv" -gt 0 ]; then
    warn host "public IPv4" "only private addresses on interfaces - the gateway needs a real public IPv4 (or a documented 1:1 NAT, pass --public-ip)"
  else
    fail host "public IPv4" "no global IPv4 address found on any interface"
  fi

  # FQDN hostname
  local hn; hn=$(hostname -f 2>/dev/null || hostname)
  case "$hn" in *.*) pass host "hostname FQDN" "$hn";; *) warn host "hostname FQDN" "hostname '$hn' is not an FQDN (mail server host name is configured as FQDN)";; esac

  # time sync (docs: "Accurate time is not optional")
  if have timedatectl; then
    local sync; sync=$(timedatectl show -p SystemClockSynchronized --value 2>/dev/null)
    if [ "$sync" = "yes" ]; then pass host "time synchronization" "system clock synchronized (NTP active)"
    elif [ "$sync" = "no" ]; then fail host "time synchronization" "system clock NOT synchronized - cert validation, signing and logins will fail"
    else skip host "time synchronization" "timedatectl present but state unknown"; fi
  elif have chronyc; then
    if chronyc tracking 2>/dev/null | grep -q "Leap status.*Normal"; then pass host "time synchronization" "chrony synced"
    else warn host "time synchronization" "chrony not reporting normal sync"; fi
  else
    skip host "time synchronization" "neither timedatectl nor chronyc available"
  fi
}

check_inbound() {
  if [ -n "$TARGET" ]; then
    section "Inbound access to gateway $TARGET (run from your admin machine)"
    local p
    for p in 25 443 80 8180 19818; do
      if tcp_open "$TARGET" "$p"; then pass inbound "tcp/$p -> $TARGET" "open"
      else fail inbound "tcp/$p -> $TARGET" "CLOSED - firewall must allow this port"; fi
    done
    for p in 22 8190; do
      if tcp_open "$TARGET" "$p"; then pass inbound "tcp/$p -> $TARGET (optional)" "open"
      else warn inbound "tcp/$p -> $TARGET (optional)" "closed - needed for troubleshooting/logs (SSH, Dozzle)"; fi
    done
    info inbound "udp/19818 -> $TARGET" "UDP cannot be probed reliably - ensure WireGuard 19818 UDP+TCP is allowed any-to-gateway and gateway-to-any"
  else
    section "Inbound listeners + local firewall (run on the gateway VM)"
    local listen_ports p containers_running=0
    listen_ports=$(ss -tuln 2>/dev/null | awk 'NR>1 {n=split($4,a,":"); print a[n]}' | sort -u)
    docker ps -q >/dev/null 2>&1 && containers_running=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -c '^stargate' || true)
    for p in 25 443 80 8180 19818; do
      if grep -qx "$p" <<< "$listen_ports"; then
        pass inbound "listening on :$p" ""
      elif [ "$containers_running" -gt 0 ]; then
        fail inbound "listening on :$p" "stargate containers are running but port $p is not listening"
      else
        info inbound "listening on :$p" "not listening (expected before first boot / before stack start)"
      fi
    done
    # local firewall
    if have firewall-cmd && systemctl is-active --quiet firewalld 2>/dev/null; then
      local ports; ports=$(firewall-cmd --list-ports 2>/dev/null)
      for p in 25/tcp 19818/tcp 19818/udp 443/tcp 8180/tcp; do
        if grep -qw "$p" <<< "$ports" || firewall-cmd --query-port="$p" >/dev/null 2>&1; then
          pass inbound "firewalld allows $p" ""
        else fail inbound "firewalld allows $p" "not open in active zone"; fi
      done
    elif have ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
      local u; u=$(ufw status verbose 2>/dev/null)
      for p in 25 443 8180 19818; do
        if grep -qE "^${p}(/tcp)?[[:space:]]+ALLOW" <<< "$u"; then pass inbound "ufw allows $p" ""
        else fail inbound "ufw allows $p" "not allowed by ufw"; fi
      done
    elif have iptables; then
      local policy; policy=$(iptables -S INPUT 2>/dev/null | head -1)
      if [ -z "$policy" ]; then
        skip inbound "iptables INPUT policy" "could not read iptables (need root?)"
      elif grep -qE '^-P INPUT (DROP|REJECT)' <<< "$policy"; then
        local ok25=0
        if iptables -S INPUT 2>/dev/null | grep -qE -- '-p tcp .*--dport 25 .*ACCEPT|multiport.*25.*ACCEPT'; then ok25=1; fi
        if [ "$ok25" = 1 ]; then warn inbound "iptables INPUT policy DROP" "port 25 ACCEPT rule found, verify 19818 tcp/udp, 443, 8180 too"
        else fail inbound "iptables INPUT policy DROP" "no ACCEPT rule for port 25 found - inbound mail will be blocked"; fi
      else
        pass inbound "iptables INPUT policy" "$policy (ACCEPT - no local blocking)"
      fi
    else
      skip inbound "local firewall" "no firewalld/ufw/iptables detected"
    fi
  fi
}

check_outbound() {
  section "Outbound access (run on the gateway VM; server must reach these)"
  # endpoints verified against the official docs AND observed on the wire during a
  # real installation run (stargate-watch/DEFINITIVE-outbound-list.md)
  local hosts443=(
    registry-1.docker.io auth.docker.io production.cloudflare.docker.com
    production.cloudfront.docker.com quay.io cdn01.quay.io
    github.com release-assets.githubusercontent.com
    app.hin.ch apisix.verify-mail.hin-infra.ch
    witness-1.verify-mail.hin-infra.ch witness-2.verify-mail.hin-infra.ch witness-3.verify-mail.hin-infra.ch
  )
  local hosts_dns_only=(current.cvd.clamav.net public.pyzor.org)
  local h
  for h in "${hosts443[@]}"; do
    if http_ok "https://$h/" 8; then pass outbound "https $h:443" "reachable"
    elif tcp_open "$h" 443 8; then warn outbound "https $h:443" "TCP connect ok but HTTPS request failed (proxy/TLS issue?)"
    else fail outbound "https $h:443" "UNREACHABLE"; fi
  done
  # update servers (clamav db) on 80/443 - database.clamav.net seen on BOTH 80 and 443 in captures
  if tcp_open database.clamav.net 443 8 || tcp_open database.clamav.net 80 8; then
    pass outbound "update servers (database.clamav.net)" "reachable on 80/443"
  else fail outbound "update servers (database.clamav.net)" "unreachable on 80/443"; fi

  # outbound plain HTTP (80) to OS/container update mirrors - containers (e.g. debian-based
  # clamav) run apt over HTTP; docs require 80,443 to update servers of alpine/almalinux/clamav etc.
  local hosts80=(
    debian.org security.debian.org            # debian-based containers (apt)
    dl-cdn.alpinelinux.org                     # alpine containers
    repo.almalinux.org dl.rockylinux.org       # rhel-compatible hosts/containers
    mirror.stream.centos.org vault.centos.org  # centos stream
    hub.docker.com                             # docs list it under 80,443 update servers
  )
  local h80 ok80=0
  for h80 in "${hosts80[@]}"; do
    if http_ok "http://$h80/" 8; then pass outbound "http $h80:80" "reachable"; ok80=1
    elif tcp_open "$h80" 80 8; then warn outbound "http $h80:80" "TCP open but HTTP request failed (proxy?)"; ok80=1
    else fail outbound "http $h80:80" "UNREACHABLE - plain HTTP/80 egress is required for package updates"; fi
  done
  # optional: used by the appliance/dashboard for public-IP auto-detection (install Step 9)
  if http_ok "https://api.ipify.org/" 6; then pass outbound "api.ipify.org:443 (optional)" "reachable - public IP auto-detection works"
  else warn outbound "api.ipify.org:443 (optional)" "unreachable - auto public-IP detection will fail; manual entry still possible"; fi
  local h2
  for h2 in "${hosts_dns_only[@]}"; do
    if [ -n "$(resolve_a "$h2")" ] || [ -n "$(dig_short TXT "$h2" | head -1)" ]; then
      pass outbound "dns-only endpoint $h2" "resolves via DNS"
    else
      warn outbound "dns-only endpoint $h2" "does not resolve - check DNS 53 udp/tcp"
    fi
  done

  # DNS (port 53 UDP+TCP to configured resolvers + external resolution)
  local ns_list ns ok_any=0
  ns_list=$(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null)
  if [ -z "$ns_list" ]; then
    fail outbound "DNS resolver configured" "no nameserver in /etc/resolv.conf"
  else
    pass outbound "DNS resolver configured" "$(echo $ns_list | tr '\n' ' ')"
    while IFS= read -r ns; do
      [ -z "$ns" ] && continue
      if [ -n "$(dig_short A app.hin.ch "$ns" | head -1)" ]; then
        pass outbound "DNS query via $ns (53 udp/tcp)" "resolves app.hin.ch"
        ok_any=1
      elif [ -n "$(dig_short A app.hin.ch | head -1)" ]; then
        warn outbound "DNS query via $ns (53 udp/tcp)" "explicit query to $ns failed, but system resolution works"
        ok_any=1
      else
        fail outbound "DNS query via $ns (53 udp/tcp)" "no answer for app.hin.ch - DNS port 53 udp+tcp must be allowed"
      fi
      tcp_open "$ns" 53 4 && pass outbound "TCP/53 to $ns" "open" || warn outbound "TCP/53 to $ns" "closed (UDP may still work)"
    done <<< "$ns_list"
    [ "$ok_any" = 0 ] && fail outbound "DNS resolution" "no configured resolver answered"
  fi

  # NTP udp/123 to ntp.metas.ch
  if have python3; then
    local ntp_out
    ntp_out=$(python3 - ntp.metas.ch <<'PY' 2>/dev/null
import socket, struct, sys, time
try:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(5)
    s.sendto(b'\x1b' + 47*b'\0', (sys.argv[1], 123))
    data, _ = s.recvfrom(1024)
    stratum = data[1]
    t = struct.unpack('>I', data[40:44])[0] - 2208988800
    print("stratum=%d time=%s" % (stratum, time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime(t))))
except Exception as e:
    sys.exit(1)
PY
)
    if [ $? -eq 0 ]; then pass outbound "NTP ntp.metas.ch:123/udp" "$ntp_out"
    else fail outbound "NTP ntp.metas.ch:123/udp" "no answer - allow udp/123 or configure your own NTP server"; fi
  else
    skip outbound "NTP ntp.metas.ch:123/udp" "python3 not available"
  fi

  # outbound SMTP port 25 (direct MX delivery) - the classic cloud-provider blocker
  local mxdomain=${MX_TEST_DOMAIN:-hin.ch} mx mx_ok=0 first_mx=""
  while IFS= read -r mx; do
    [ -z "$mx" ] && continue
    [ -z "$first_mx" ] && first_mx=$mx
    if tcp_open "$mx" 25 8; then pass outbound "outbound tcp/25 to MX $mx ($mxdomain)" "open - direct SMTP delivery possible"; mx_ok=1; break; fi
  done < <(mx_records "$mxdomain")
  if [ "$mx_ok" = 0 ]; then
    if [ -n "$first_mx" ]; then
      fail outbound "outbound tcp/25 (MX $first_mx of $mxdomain)" "BLOCKED - many providers/clouds block port 25; request an exception (Azure blocks it by default)"
    else
      warn outbound "outbound tcp/25" "no MX found for $mxdomain to test with"
    fi
  fi

  # WireGuard peer (HIN Central Stargate)
  if tcp_open 185.98.123.16 19818 8; then pass outbound "WireGuard peer 185.98.123.16:19818 tcp" "reachable"
  else fail outbound "WireGuard peer 185.98.123.16:19818 tcp" "unreachable - allow 19818 tcp+udp to HIN network (185.98.123.16 / Cloudscale ASN)"; fi
  info outbound "WireGuard 19818/udp" "UDP not reliably probeable - must be open in firewall (any-to-gateway and gateway-to-any)"
}

check_dns_records() {
  section "DNS records for your mail domain (needs --domain)"
  if [ -z "$DOMAIN" ]; then
    skip dns "domain DNS records" "pass --domain example.com to check MX/SPF/DMARC/A records"
    return
  fi
  local mxs spf dmarc a
  mxs=$(mx_records "$DOMAIN" | tr '\n' ' ')
  if [ -n "$mxs" ]; then pass dns "MX records for $DOMAIN" "$mxs"
  else fail dns "MX records for $DOMAIN" "no MX records - inbound mail cannot be routed"; fi

  spf=$(dig_short TXT "$DOMAIN" | grep -i 'v=spf1' | head -1)
  if [ -n "$spf" ]; then pass dns "SPF record for $DOMAIN" "$spf"
  else fail dns "SPF record for $DOMAIN" "no v=spf1 TXT record - needed for SPF-based allowlisting"; fi

  dmarc=$(dig_short TXT "_dmarc.$DOMAIN" | grep -i 'v=DMARC1' | head -1)
  if [ -n "$dmarc" ]; then pass dns "DMARC record _dmarc.$DOMAIN" "$dmarc"
  else warn dns "DMARC record _dmarc.$DOMAIN" "not found (recommended)"; fi

  local mailhost=${FQDN:-mail.$DOMAIN}
  a=$(resolve_a "$mailhost")
  if [ -n "$a" ]; then
    pass dns "A record for $mailhost" "$a"
    if [ -n "$PUBLIC_IP" ]; then
      if [ "$a" = "$PUBLIC_IP" ]; then pass dns "A matches public IP" "$mailhost -> $PUBLIC_IP"
      else warn dns "A vs public IP" "$mailhost resolves to $a but --public-ip is $PUBLIC_IP (ok if 1:1 NAT, else fix DNS)"; fi
    fi
    # MX should point at this gateway for inbound delivery
    if [ -n "$PUBLIC_IP" ] && [ -n "$mxs" ]; then
      local mx_a mxmatch=0
      while IFS= read -r mx; do
        mx_a=$(resolve_a "$mx")
        [ "$mx_a" = "$PUBLIC_IP" ] && mxmatch=1
      done < <(mx_records "$DOMAIN")
      if [ "$mxmatch" = 1 ]; then pass dns "MX points to this gateway" ""
      else warn dns "MX -> gateway" "no MX target resolves to $PUBLIC_IP - inbound mail will not reach this gateway yet"; fi
    fi
  else
    fail dns "A record for $mailhost" "does not resolve - create it pointing to the gateway public IP"
  fi

  if [ -n "$PUBLIC_IP" ]; then
    local ptr
    ptr=$(dig +short +time=3 +tries=1 -x "$PUBLIC_IP" 2>/dev/null | head -1)
    if [ -n "$ptr" ]; then
      ptr=${ptr%.}
      if [ "$ptr" = "$mailhost" ]; then pass dns "PTR/rDNS for $PUBLIC_IP" "$ptr"
      else warn dns "PTR/rDNS for $PUBLIC_IP" "$ptr != $mailhost - set rDNS to the mail server FQDN"; fi
    else
      warn dns "PTR/rDNS for $PUBLIC_IP" "no PTR record - many receiving MTAs reject/spam-filter without rDNS"
    fi
  fi
}

check_docker() {
  section "Docker / appliance (run on the gateway VM)"
  if ! have docker; then
    skip docker "docker" "not installed on this machine (expected only on the gateway appliance)"
    return
  fi
  if docker info >/dev/null 2>&1; then pass docker "docker daemon" "running ($(docker version --format '{{.Server.Version}}' 2>/dev/null))"
  else fail docker "docker daemon" "docker installed but daemon not reachable (run as root/sudo)"; return; fi

  local names; names=$(docker ps --format '{{.Names}}' 2>/dev/null)
  local n; n=$(grep -c '^stargate' <<< "$names" || true)
  if [ "$n" -gt 0 ]; then
    info docker "stargate containers" "$n running: $(grep '^stargate' <<< "$names" | tr '\n' ' ')"
    local hc=/usr/share/stargate-deployment/docker-compose/scripts/health-check.sh
    if [ -x "$hc" ]; then
      local hc_out; hc_out=$("$hc" 2>/dev/null | grep -E '\[(OK|FAIL|WARN|SKIP)\]' | head -40)
      if [ -n "$hc_out" ]; then
        if grep -q '\[FAIL\]' <<< "$hc_out"; then
          fail docker "appliance health-check" "FAIL lines present:"$'\n'"$hc_out"
        else
          pass docker "appliance health-check" "no FAIL lines"
        fi
      else skip docker "appliance health-check" "ran but produced no [..] lines"; fi
    fi
  else
    info docker "stargate containers" "none running (expected before first boot)"
  fi

  # docker network overlap with host routes (known failure from Troubleshooting)
  if have python3; then
    local overlap
    overlap=$(python3 - <<'PY' 2>/dev/null
import subprocess, ipaddress
try:
    nets = subprocess.run(['docker','network','ls','--format','{{.Name}}'],capture_output=True,text=True).stdout.split()
    routes = subprocess.run(['ip','-o','-4','route','show'],capture_output=True,text=True).stdout
    host_nets = []
    for line in routes.splitlines():
        parts = line.split()
        if len(parts) >= 2 and '/' in parts[1]:
            try: host_nets.append(ipaddress.ip_network(parts[1], strict=False))
            except ValueError: pass
    bad = []
    for n in nets:
        if n in ('host','none'): continue
        out = subprocess.run(['docker','network','inspect','-f','{{range .IPAM.Config}}{{.Subnet}} {{end}}',n],capture_output=True,text=True).stdout.split()
        for sub in out:
            try: dn = ipaddress.ip_network(sub, strict=False)
            except ValueError: continue
            for hn in host_nets:
                if dn.overlaps(hn): bad.append(f"{dn} overlaps host route {hn}")
    print('\n'.join(bad))
except Exception:
    pass
PY
)
    if [ -n "$overlap" ]; then
      fail docker "docker network overlap" "$overlap - add a free range to /etc/docker/daemon.json (see Troubleshooting)"
    else
      pass docker "docker network overlap" "no overlap with host routes"
    fi
  fi
}

run_checks() {
  [ "$JSON" = 1 ] || printf '%sHIN Stargate prerequisite check v%s - %s - mode: %s%s\n' \
    "$C_HDR" "$VERSION" "$(date -u '+%Y-%m-%d %H:%M:%S UTC')" \
    "$([ -n "$TARGET" ] && echo "remote target $TARGET" || echo "local ($(hostname -f 2>/dev/null || hostname))")" "$C_OFF"
  group_enabled host     && check_host
  group_enabled inbound  && check_inbound
  group_enabled outbound && check_outbound
  group_enabled dns      && check_dns_records
  group_enabled docker   && [ -z "$TARGET" ] && check_docker
}

finish() {
  if [ "$JSON" = 1 ]; then
    python3 - "$PASS_N" "$FAIL_N" "$WARN_N" "$INFO_N" "$SKIP_N" "${RESULTS[@]}" <<'PY'
import json, sys
counts = dict(pass_=int(sys.argv[1]), fail=int(sys.argv[2]), warn=int(sys.argv[3]), info=int(sys.argv[4]), skip=int(sys.argv[5]))
out = {"tool": "stargate-precheck", "version": "1.0.0", "counts": counts, "results": []}
for entry in sys.argv[6:]:
    s, g, n, d = (entry.split("|", 3) + [""])[:4]
    out["results"].append({"status": s, "group": g, "check": n, "detail": d})
print(json.dumps(out, indent=2))
PY
  else
    printf '\n%s== Summary ==%s  PASS: %d  FAIL: %d  WARN: %d  INFO: %d  SKIP: %d\n' \
      "$C_HDR" "$C_OFF" "$PASS_N" "$FAIL_N" "$WARN_N" "$INFO_N" "$SKIP_N"
    if [ "$FAIL_N" -gt 0 ]; then
      printf '%s%d check(s) FAILED - fix these before the installation appointment.%s\n' "$C_FAIL" "$FAIL_N" "$C_OFF"
    else
      printf '%sNo failed checks. Share the report (--report) with HIN if anything looks off.%s\n' "$C_OK" "$C_OFF"
    fi
  fi
  [ "$FAIL_N" -gt 0 ] && exit 1
  exit 0
}


cmd_probe() { # probe <host> <port>
  local host=${1:-} port=${2:-}
  [ -z "$host" ] && { echo "usage: probe <host> <port>" >&2; exit 2; }
  [ -z "$port" ] && port=25
  python3 - "$host" "$port" "$TIMEOUT" <<'PY'
import socket, sys
host, port, t = sys.argv[1], int(sys.argv[2]), float(sys.argv[3])
s = socket.create_connection((host, port), timeout=t)
s.settimeout(t)
try:
    banner = s.recv(1024).decode(errors='replace').strip()
    print(f"connected to {host}:{port}")
    print(f"banner: {banner}")
except socket.timeout:
    print(f"connected to {host}:{port} (no banner within {t}s - not an SMTP service?)")
s.close()
PY
}


# ================================================================== PARSE ===

usage() {
  sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'
}

main() {
  CMD=${1:-check}; [ $# -gt 0 ] && shift
  case "$CMD" in
    check|probe|help|-h|--help|version) ;;
    *) echo "unknown command: $CMD" >&2; usage; exit 2;;
  esac

  if [ "$CMD" = "help" ] || [ "$CMD" = "-h" ] || [ "$CMD" = "--help" ]; then usage; exit 0; fi
  if [ "$CMD" = "version" ]; then echo "stargate-precheck v$VERSION"; exit 0; fi

  if [ "$CMD" = "probe" ]; then cmd_probe "$@"; exit $?; fi


  # check command options
  while [ $# -gt 0 ]; do
    case "$1" in
      --target) TARGET=$2; shift 2;;
      --domain) DOMAIN=$2; shift 2;;
      --fqdn) FQDN=$2; shift 2;;
      --public-ip) PUBLIC_IP=$2; shift 2;;
      --report) REPORT=$2; shift 2;;
      --json) JSON=1; shift;;
      --only) ONLY=$2; shift 2;;
      --timeout) TIMEOUT=$2; shift 2;;
      -h|--help) usage; exit 0;;
      *) echo "unknown option: $1" >&2; usage; exit 2;;
    esac
  done

  [ -n "$PUBLIC_IP" ] || PUBLIC_IP=$(detect_public_ip)
  if [ -n "$REPORT" ]; then
    exec > >(tee "$REPORT") 2>&1
  fi

  run_checks
  finish
}

main "$@"
