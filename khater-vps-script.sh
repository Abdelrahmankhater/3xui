#!/bin/bash
# VPS Panel installer: Xray (VLESS/VMess/Trojan), WireGuard, SSH users + main menu
# Target: Ubuntu 24.04 LTS. Run as root.
set -e
[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
. /etc/os-release
if [ "$ID" != "ubuntu" ] || [ "${VERSION_ID%%.*}" -lt 24 ]; then
  echo "This script targets Ubuntu 24.04 (found: $PRETTY_NAME)"; exit 1
fi
echo "================ VPS Panel ================"
# Modes: (no flag) install if new, otherwise only refresh the panel | --repair (reinstall base, keep users/keys/certs) | --reinstall (reset base)
MODE=install
case "$1" in --repair) MODE=repair;; --reinstall) MODE=reinstall;; --uninstall) [ -x /usr/local/bin/menu ] && exec /usr/local/bin/menu --uninstall; echo "Nothing to uninstall (panel not found)."; exit 0;; esac
BASE_OK=0
if [ -f /etc/vpspanel/host ] && [ -x /usr/local/bin/menu ] && [ -s /usr/local/etc/xray/config.json ] && [ -f /etc/wireguard/wg0.conf ]; then BASE_OK=1; fi
DO_BASE=1
if [ "$BASE_OK" = 1 ] && [ "$MODE" = install ]; then
  DO_BASE=0
  echo "Already installed: Xray, WireGuard, certificates, keys and all users are kept. Skipping the base install."
  echo "Only the panel script is refreshed. Options: --repair (reinstall base, keep users) | --reinstall (reset base, asks first)."
elif [ "$BASE_OK" = 0 ] && [ "$MODE" != install ]; then
  echo "No existing install found, doing a normal install."; MODE=install
fi
if [ "$MODE" = reinstall ]; then
  echo "FULL REINSTALL of the base: Xray config (VMESS/VLESS/TROJAN users) is reset. A backup is saved first."
  echo "Optional protocols (OpenVPN, Hysteria, AnyTLS, UDPGW, ZIVPN, DNSTT) are not touched."
  read -rp "Type YES to continue: " yn </dev/tty
  [ "$yn" = YES ] || { echo "Cancelled."; exit 1; }
  BK=/root/vpspanel-backup-$(date +%Y%m%d-%H%M%S); mkdir -p "$BK"
  cp -a /etc/vpspanel "$BK/" 2>/dev/null || true; cp -a /usr/local/etc/xray "$BK/" 2>/dev/null || true; cp -a /etc/wireguard "$BK/" 2>/dev/null || true
  echo "Backup: $BK"
fi
DOMAIN=""
if [ "$DO_BASE" = 1 ] && [ "$MODE" = repair ]; then
  echo "REPAIR: reinstalling base packages/Xray/panel, keeping config, users, keys and certificates."
elif [ "$DO_BASE" = 1 ]; then
  read -rp "Enter your domain pointed to this VPS (e.g. vpn.example.com), or press Enter to use the IP: " DOMAIN </dev/tty
  DOMAIN=$(echo "$DOMAIN" | tr -d ' ' | tr 'A-Z' 'a-z')
fi
DNSTT_NS=""
if ! systemctl cat dnstt-router >/dev/null 2>&1; then
  echo "DNSTT needs one NS domain (the NS record you created, e.g. dns.khater1899.com)."
  read -rp "DNSTT NS domain (Enter = install with placeholder dns.example.com, set it later in menu 15 > 5): " DNSTT_NS </dev/tty || true
  DNSTT_NS=$(echo "$DNSTT_NS" | tr -d ' ' | tr 'A-Z' 'a-z')
fi
SLIP_NS=""
if [ ! -s /etc/vpspanel/slipstream_domain ]; then
  echo "Slipstream needs its own NS domain, different from DNSTT's (e.g. s2.khater1899.com)."
  read -rp "Slipstream NS domain (Enter = skip; set it later in menu 22 > 2): " SLIP_NS </dev/tty || true
  SLIP_NS=$(echo "$SLIP_NS" | tr -d ' ' | tr 'A-Z' 'a-z')
fi
BOOST_NS=""
if ! systemctl cat dnstt-router >/dev/null 2>&1; then
  read -rp "DNS BOOST NS domain (Enter = same as the DNSTT domain): " BOOST_NS </dev/tty || true
  BOOST_NS=$(echo "$BOOST_NS" | tr -d ' ' | tr 'A-Z' 'a-z')
fi
export DEBIAN_FRONTEND=noninteractive
if [ "$DO_BASE" = 1 ]; then
echo ">> Installing packages..."
apt-get -o DPkg::Lock::Timeout=300 update -y
apt-get -o DPkg::Lock::Timeout=300 install -y vnstat ufw certbot dnsutils curl jq wireguard qrencode uuid-runtime openssl iptables ca-certificates
fi

echo ">> Opening firewall ports..."
SSHP=$(ss -tlnp 2>/dev/null | awk '/sshd/{n=split($4,a,":"); print a[n]}' | sort -u | head -1)
fw_allow() { # port/proto: add only if no identical rule exists yet
  if ufw show added 2>/dev/null | grep -Eq "^ufw allow $1( |$)"; then
    if [ "$DO_BASE" = 1 ]; then echo "  skip $1 (already open)"; fi
  else
    ufw allow "$1" comment "${2:-vpspanel}" >/dev/null 2>&1 && echo "  opened $1"
  fi
}
for p in 22 ${SSHP:-22}; do fw_allow ${p}/tcp ssh; done
for x in 80/tcp 443/tcp 8080/tcp 8880/tcp 8443/tcp 8444/tcp 8445/tcp 7100:7900/tcp 7300/tcp 853/tcp 8053/tcp \
         51820/udp 1194/udp 8443/udp 53/udp 88/udp 5300/udp 5353/udp 5354/udp 5667/udp 6000:8442/udp 8444:8445/udp 8447:19999/udp 8446/udp; do
  fw_allow $x
done
sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
ufw --force enable >/dev/null
[ "$DO_BASE" = 1 ] && ufw status | head -15
# OpenSSH must accept passwords for the SSH/DNSTT tunnel users (some images ship with it off)
if ! sshd -T 2>/dev/null | grep -qi '^passwordauthentication yes'; then
  mkdir -p /etc/ssh/sshd_config.d; printf 'PasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/00-vpspanel.conf
  sshd -t 2>/dev/null && { systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true; } || rm -f /etc/ssh/sshd_config.d/00-vpspanel.conf
fi

if [ "$DO_BASE" = 1 ]; then
echo ">> Installing Xray..."
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

IP=$(curl -fsS4 https://api.ipify.org || hostname -I | awk '{print $1}')
mkdir -p /etc/vpspanel /usr/local/etc/xray
echo "$IP" > /etc/vpspanel/ip
if [ "$MODE" = repair ]; then HOST=$(cat /etc/vpspanel/host); REALCERT=$(cat /etc/vpspanel/realcert 2>/dev/null || echo 0); fi
curl -fsS -m 5 "http://ip-api.com/line/?fields=isp" > /etc/vpspanel/isp 2>/dev/null || echo Unknown > /etc/vpspanel/isp
systemctl enable --now vnstat >/dev/null 2>&1 || true
if [ "$MODE" != repair ]; then HOST="$IP"; REALCERT=0; fi
if [ -n "$DOMAIN" ]; then
  DIP=$(dig +short A "$DOMAIN" | tail -1)
  if [ "$DIP" != "$IP" ]; then
    echo "WARNING: $DOMAIN resolves to '${DIP:-nothing}', but this VPS IP is $IP."
    echo "Point the A record to $IP first (if using Cloudflare, set it to DNS only). Continuing with a self-signed certificate; get the real one later: menu > 8 TOOLS > 5."
    SKIPCERT=1
  fi
  HOST="$DOMAIN"
  echo ">> Getting TLS certificate for $DOMAIN..."
  systemctl stop nginx apache2 sshws xray 2>/dev/null || true
  TRIES=0
  while [ "${SKIPCERT:-0}" != 1 ]; do
    TRIES=$((TRIES+1))
    if certbot certonly --standalone -d "$DOMAIN" --register-unsafely-without-email --agree-tos -n; then
      cp /etc/letsencrypt/live/$DOMAIN/fullchain.pem /etc/vpspanel/cert.pem
      cp /etc/letsencrypt/live/$DOMAIN/privkey.pem /etc/vpspanel/key.pem
      chmod 644 /etc/vpspanel/key.pem
      echo "0 3 1 * * root /usr/local/bin/vpspanel-certrenew" > /etc/cron.d/vpspanel-cert
      REALCERT=1; break
    fi
    echo
    echo "Certificate failed. Check these:"
    echo " 1) The VPS provider's own firewall (cloud firewall / security group) must allow TCP 80 and 443."
    echo " 2) The domain's A record must point to $IP (if on Cloudflare, set it to DNS only)."
    echo " 3) Wait a few minutes if you just changed DNS."
    if [ $TRIES -lt 3 ]; then echo "Retrying in 10 seconds (attempt $TRIES of 3)..."; sleep 10
    else echo "Using a self-signed certificate. You can retry later: menu > 8 TOOLS > 5."; break; fi
  done
fi
echo "$HOST" > /etc/vpspanel/host
echo "$REALCERT" > /etc/vpspanel/realcert
if [ "$REALCERT" = 0 ] && { [ "$MODE" != repair ] || [ ! -s /etc/vpspanel/cert.pem ]; }; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -subj "/CN=$HOST" \
    -keyout /etc/vpspanel/key.pem -out /etc/vpspanel/cert.pem 2>/dev/null
  chmod 644 /etc/vpspanel/key.pem
fi

if [ "$MODE" != repair ] || [ ! -s /usr/local/etc/xray/config.json ]; then
cat > /usr/local/etc/xray/config.json <<'EOF'
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {"tag":"vless","port":80,"protocol":"vless",
     "settings":{"clients":[],"decryption":"none"},
     "streamSettings":{"network":"ws","wsSettings":{"path":"/vless"}}},
    {"tag":"vmess","port":8080,"protocol":"vmess",
     "settings":{"clients":[]},
     "streamSettings":{"network":"ws","wsSettings":{"path":"/vmess"}}},
    {"tag":"trojan","port":8445,"protocol":"trojan",
     "settings":{"clients":[]},
     "streamSettings":{"network":"tcp","security":"tls",
       "tlsSettings":{"certificates":[{"certificateFile":"/etc/vpspanel/cert.pem","keyFile":"/etc/vpspanel/key.pem"}]}}},
    {"tag":"api","listen":"127.0.0.1","port":10085,"protocol":"dokodemo-door",
     "settings":{"address":"127.0.0.1"}}
  ],
  "stats": {},
  "api": {"tag":"api","services":["StatsService"]},
  "policy": {"levels":{"0":{"statsUserUplink":true,"statsUserDownlink":true}},"system":{}},
  "routing": {"rules":[{"type":"field","inboundTag":["api"],"outboundTag":"api"}]},
  "outbounds": [{"protocol":"freedom"}]
}
EOF
else echo "Keeping existing Xray config and users."; fi

echo ">> Setting up WireGuard..."
mkdir -p /etc/wireguard/clients
if [ ! -f /etc/wireguard/wg0.conf ]; then
  NIC=$(ip -o -4 route show to default | awk '{print $5}' | head -1)
  wg genkey | tee /etc/wireguard/server.key | wg pubkey > /etc/wireguard/server.pub
  chmod 600 /etc/wireguard/server.key
  cat > /etc/wireguard/wg0.conf <<EOF
[Interface]
Address = 10.66.66.1/24
ListenPort = 51820
PrivateKey = $(cat /etc/wireguard/server.key)
PostUp = iptables -I FORWARD 1 -i wg0 -j ACCEPT; iptables -t nat -A POSTROUTING -o $NIC -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o $NIC -j MASQUERADE
EOF
fi
echo "net.ipv4.ip_forward=1" > /etc/sysctl.d/99-vpspanel.conf
sysctl -p /etc/sysctl.d/99-vpspanel.conf >/dev/null
fi

mkdir -p /usr/local/share/vpspanel
if [ -f "$0" ] && head -c 2 "$0" | grep -q '#!'; then cp "$0" /usr/local/share/vpspanel/install.sh 2>/dev/null || true; fi
cat > /usr/local/bin/menu <<'MENU'
#!/bin/bash
[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
XC=/usr/local/etc/xray/config.json
IP=$(cat /etc/vpspanel/host)
INSEC=$([ "$(cat /etc/vpspanel/realcert)" = 1 ] && echo 0 || echo 1)
C='\e[36m'; G='\e[32m'; R='\e[31m'; Y='\e[33m'; M='\e[35m'; N='\e[0m'
scr() { clear; }

st() { systemctl cat "$1" >/dev/null 2>&1 || { [ "$1" = ssh ] || { echo -e "${Y}NOT INSTALLED${N}"; return; }; }
  systemctl is-active --quiet "$1" || { [ "$1" = ssh ] && systemctl is-active --quiet ssh.socket; } && echo -e "${G}ONLINE${N}" || echo -e "${R}OFFLINE${N}"; }
pause() { read -rp "Press Enter..." _; }
UI_LINE="${C}──────────────────────────────────────────────────────${N}"
ui_title() { # centered title in a box
  local t=$1 w=54 l r bar; l=$(( (w-${#t})/2 )); [ $l -lt 0 ] && l=0; r=$(( w-${#t}-l )); [ $r -lt 0 ] && r=0
  bar=$(printf '═%.0s' $(seq 1 $w))
  printf "${C}╔%s╗${N}\n${C}║${N}${Y}%*s%s%*s${N}${C}║${N}\n${C}╚%s╝${N}\n" "$bar" $l "" "$t" $r "" "$bar"
}
ui_th() { printf '%b' "$C"; printf "$@"; printf '%b' "$N"; echo -e "$UI_LINE"; }
ui_menu() { # "1|Add" "2|Delete" ... numbered in two columns like the main page, plus <x> Back
  local i=0 it num
  for it in "$@"; do
    num="${it%%|*}"
    printf " ${Y}<%s>${N} %-$((26-${#num}))s" "$num" "${it#*|}"
    i=$((i+1)); [ $((i%2)) = 0 ] && echo
  done
  [ $((i%2)) = 1 ] && echo
  echo -e " ${Y}<${N}${R}x${N}${Y}>${N}  Back"; echo -e "$UI_LINE"
}
cst() { case $1 in active|ONLINE) echo -e "${G}$1${N}";; EXPIRED|DISABLED|REVOKED) echo -e "${R}$1${N}";; *) echo "$1";; esac; }
pick_users() { # label ARRAYNAME(1-indexed) -> PICKS; numbers, ranges (2-4), "all", 0 = cancel; asks to confirm
  local lbl=$1 in t a b i max c; local -n arr=$2; max=${#arr[@]}; PICKS=()
  [ "$max" -gt 0 ] || { echo "Nothing to delete."; pause; return 1; }
  read -rp "Delete which? number(s) like 1 3 5-7, 'all', or 0 to cancel: " in
  in=${in//,/ }; [ -z "$in" ] || [ "$in" = 0 ] && { echo "Cancelled."; return 1; }
  if [ "${in,,}" = all ]; then for ((i=1;i<=max;i++)); do PICKS+=("$i"); done
  else
    for t in $in; do
      if [[ $t =~ ^[0-9]+$ ]]; then { [ "$t" -ge 1 ] && [ "$t" -le "$max" ]; } && PICKS+=("$t")
      elif [[ $t =~ ^([0-9]+)-([0-9]+)$ ]]; then a=${BASH_REMATCH[1]}; b=${BASH_REMATCH[2]}; for ((i=a;i<=b;i++)); do { [ "$i" -ge 1 ] && [ "$i" -le "$max" ]; } && PICKS+=("$i"); done
      fi
    done
  fi
  [ ${#PICKS[@]} -gt 0 ] || { echo "Nothing valid selected."; pause; return 1; }
  mapfile -t PICKS < <(printf '%s\n' "${PICKS[@]}" | sort -nu)
  echo "Will delete from $lbl:"; for i in "${PICKS[@]}"; do echo "   $i) ${arr[$i]}"; done
  if [ ${#PICKS[@]} -eq "$max" ] && [ "$max" -gt 1 ]; then read -rp "That is ALL of them. Type YES to confirm: " c; [ "$c" = YES ] || { echo "Cancelled."; return 1; }
  else read -rp "Confirm? (y/N): " c; [ "$c" = y ] || { echo "Cancelled."; return 1; }; fi
  return 0
}


vless_links() { # name uuid -> prints VLESS WS, VLESS WS+TLS, and VLESS Reality links
  local name=$1 uuid=$2 tp rp
  tp=$(jq -r '.inbounds[]|select(.tag=="vless-tls").port // empty' $XC 2>/dev/null); tp=${tp:-443}
  rp=$(awk -F= '$1=="PORT"{print $2}' /etc/vpspanel/reality.conf 2>/dev/null); rp=${rp:-8443}
  echo -e "${C}1) VLESS (WS - TCP 80):${N}"
  xray_link vless "$name" "$uuid"
  echo -e "${C}2) VLESS + WS + TLS (TCP $tp):${N}"
  xray_link vless-tls "$name" "$uuid"
  echo -e "${C}3) VLESS + Reality (TCP $rp):${N}"
  xray_link vless-reality "$name" "$uuid"
}

xray_add() { # tag
  local tag=$1 name days uuid exp
  [ "$tag" = vless ] && vless_ensure_all
  read -rp "Username: " name; [ -z "$name" ] && return
  read -rp "Days valid [30]: " days; days=${days:-30}
  lim_ask "$tag"
  uuid=$(uuidgen); exp=$(date -d "+$days days" +%F)
  if [ "$tag" = ssws ]; then
    jq --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag=="ssws").settings.clients)+=[{"password":$u,"method":"chacha20-ietf-poly1305","email":$n}]' $XC > /tmp/x.json
  elif [ "$tag" = trojan ]; then
    jq --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag=="trojan").settings.clients)+=[{"password":$u,"email":$n}]' $XC > /tmp/x.json
  elif [ "$tag" = vless ]; then
    jq --arg u "$uuid" --arg n "$name" '
      (.inbounds[]|select(.tag=="vless").settings.clients) |= (map(select(.email!=$n)) + [{"id":$u,"email":$n}]) |
      (.inbounds[]|select(.tag=="vless-tls").settings.clients) |= (map(select(.email!=$n)) + [{"id":$u,"email":$n}]) |
      (.inbounds[]|select(.tag=="vless-reality").settings.clients) |= (map(select(.email!=$n)) + [{"id":$u,"flow":"xtls-rprx-vision","email":$n}])
    ' $XC > /tmp/x.json
  elif [ "$tag" = vless-reality ]; then
    jq --arg t "$tag" --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag==$t).settings.clients)+=[{"id":$u,"flow":"xtls-rprx-vision","email":$n}]' $XC > /tmp/x.json
  else
    jq --arg t "$tag" --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag==$t).settings.clients)+=[{"id":$u,"email":$n}]' $XC > /tmp/x.json
  fi
  mv /tmp/x.json $XC; exp_set "$tag" "$name" "$exp"
  lim_set "$tag" "$name" "$LIM_CONN" "$LIM_GB"
  systemctl restart xray
  echo
  if [ "$tag" = vless ]; then vless_links "$name" "$uuid"; else xray_link "$tag" "$name" "$uuid"; fi
  echo "Expires: $exp   Limits: $(lim_fmt "$tag" "$name")"; pause
}

xray_del() {
  read -rp "Username to delete: " name; [ -z "$name" ] && return
  jq --arg n "$name" '(.inbounds[].settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
  [ -f /etc/vpspanel/expiry.db ] && awk -v n="$name" '!($2==n && ($1=="vmess"||$1=="vless"||$1=="vless-tls"||$1=="trojan"||$1=="ssws"||$1=="vless-reality"))' /etc/vpspanel/expiry.db > /tmp/e.db && cp /tmp/e.db /etc/vpspanel/expiry.db
  [ -f $LIMDB ] && awk -v n="$name" '!($2==n && ($1=="vmess"||$1=="vless"||$1=="vless-tls"||$1=="trojan"||$1=="ssws"||$1=="vless-reality"))' $LIMDB > /tmp/l.db && cp /tmp/l.db $LIMDB
  systemctl restart xray; echo "Deleted (if existed)."; pause
}

xray_link() { # tag name secret
  local tag=$1 name=$2 uuid=$3
  case $tag in
    vless) echo "vless://$uuid@$IP:80?type=ws&path=%2Fvless&security=none#$name";;
    vless-tls) local VTP; VTP=$(jq -r '.inbounds[]|select(.tag=="vless-tls").port // empty' $XC 2>/dev/null); VTP=${VTP:-443}; echo "vless://$uuid@$IP:$VTP?type=ws&path=%2Fvless&host=$IP&security=tls&sni=$IP&allowInsecure=$INSEC#$name-ws-tls";;
    vmess) echo "vmess://$(echo -n "{\"v\":\"2\",\"ps\":\"$name\",\"add\":\"$IP\",\"port\":\"8080\",\"id\":\"$uuid\",\"aid\":\"0\",\"net\":\"ws\",\"path\":\"/vmess\",\"tls\":\"\"}" | base64 -w0)";;
    ssws) echo "ss://$(echo -n "chacha20-ietf-poly1305:$uuid" | base64 -w0)@$IP:8880?type=ws&path=%2Fssws#$name";;
    trojan) local TP; TP=$(jq -r '.inbounds[]|select(.tag=="trojan").port // empty' $XC 2>/dev/null); TP=${TP:-8445}; echo "trojan://$uuid@$IP:$TP?security=tls&allowInsecure=$INSEC&sni=$IP#$name";;
    vless-reality) local PUB SID SNI2 RPORT; PUB=$(awk -F= '$1=="PUBLIC"{print $2}' /etc/vpspanel/reality.conf 2>/dev/null); SID=$(awk -F= '$1=="SID"{print $2}' /etc/vpspanel/reality.conf 2>/dev/null); SNI2=$(awk -F= '$1=="SNI"{print $2}' /etc/vpspanel/reality.conf 2>/dev/null); RPORT=$(awk -F= '$1=="PORT"{print $2}' /etc/vpspanel/reality.conf 2>/dev/null); RPORT=${RPORT:-8443}
      echo "vless://$uuid@$IP:$RPORT?security=reality&encryption=none&pbk=$PUB&fp=chrome&sni=$SNI2&sid=$SID&flow=xtls-rprx-vision#$name-reality";;
  esac
}
usage_add() { # tag name counter -> echoes new cumulative bytes; survives counter resets (service restarts)
  local t=$1 n=$2 cur=$3 last tot; touch $USAGEDB
  last=$(awk -v t="$t" -v n="$n" '$1==t&&$2==n{print $4}' $USAGEDB | tail -1); last=${last:-0}
  tot=$(awk -v t="$t" -v n="$n" '$1==t&&$2==n{print $3}' $USAGEDB | tail -1); tot=${tot:-0}
  [ "$cur" -ge "$last" ] && tot=$((tot + cur - last)) || tot=$((tot + cur))
  awk -v t="$t" -v n="$n" '!($1==t&&$2==n)' $USAGEDB > /tmp/u.db
  echo "$t $n $tot $cur" >> /tmp/u.db; cat /tmp/u.db > $USAGEDB
  echo $tot
}
quota_check() { # cron every 10 min: enforce GB quotas (WireGuard + Xray; other protocols have no usable counters)
  [ -s $LIMDB ] || return 0
  local name pub rx tx cur tot g ch=0 e t c
  if [ -f /etc/wireguard/wg0.conf ] && command -v wg >/dev/null 2>&1; then
    while read -r pub rx tx; do
      [ -n "$pub" ] || continue
      name=$(awk -v p="$pub" 'BEGIN{RS="";FS="\n"} {n="";k="";for(i=1;i<=NF;i++){if($i ~ /^# /)n=substr($i,3); if($i ~ /^PublicKey/){sub(/^PublicKey *= */,"",$i);k=$i}} if(k==p){print n; exit}}' /etc/wireguard/wg0.conf)
      [ -n "$name" ] || continue
      g=$(lim_get wg "$name" | awk '{print $2}'); g=${g:-0}; [ "$g" = 0 ] && continue
      tot=$(usage_add wg "$name" $((rx+tx)))
      if [ "$tot" -ge $((g*1024*1024*1024)) ]; then
        wg_del "$name" "$pub"; logger -t vpspanel-quota "WireGuard client $name removed: quota ${g}GB used up"
      fi
    done < <(wg show wg0 transfer 2>/dev/null)
  fi
  if command -v xray >/dev/null 2>&1 && jq -e .api $XC >/dev/null 2>&1; then
    [ -s $XDIS ] || echo '[]' > $XDIS
    while IFS=$'\t' read -r e cur; do
      [ -n "$e" ] || continue
      g=$(awk -v n="$e" '$2==n && ($1=="vmess"||$1=="vless"||$1=="vless-tls"||$1=="trojan"||$1=="ssws"||$1=="vless-reality"){print $4}' $LIMDB | tail -1); g=${g:-0}; [ "$g" = 0 ] && continue
      tot=$(usage_add xray "$e" "$cur")
      if [ "$tot" -ge $((g*1024*1024*1024)) ]; then
        for t in vmess vless vless-tls trojan ssws vless-reality; do
          jq -c --arg t "$t" --arg n "$e" '.inbounds[]|select(.tag==$t).settings.clients[]?|select(.email==$n)' $XC | while read -r c; do
            jq --argjson c "$c" --arg t "$t" '. += [{tag:$t,client:$c}]' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
          done
          jq --arg t "$t" --arg n "$e" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
        done
        logger -t vpspanel-quota "Xray user $e disabled: quota ${g}GB used up"; ch=1
      fi
    done < <(xray api statsquery --server=127.0.0.1:10085 --pattern 'user>>>' 2>/dev/null | jq -r 'select(.stat)|.stat|[.name,.value]|@tsv' 2>/dev/null | awk -F'\t' '{n=$1; sub(/^user>>>/,"",n); sub(/>>>traffic>>>(up|down)link$/,"",n); s[n]+=$2} END{for(k in s) print k"\t"s[k]}')
    [ $ch = 1 ] && systemctl restart xray
  fi
  return 0
}
XDIS=/etc/vpspanel/xray_disabled.json
exp_set() { # tag name date(empty = remove)
  touch /etc/vpspanel/expiry.db
  awk -v t="$1" -v n="$2" '!($1==t && $2==n)' /etc/vpspanel/expiry.db > /tmp/e.db && cp /tmp/e.db /etc/vpspanel/expiry.db
  [ -n "$3" ] && echo "$1 $2 $3" >> /etc/vpspanel/expiry.db
  return 0
}
# ---- per-user limits: max simultaneous connections + data quota (GB) ----
LIMDB=/etc/vpspanel/limits.db
USAGEDB=/etc/vpspanel/usage.db
lim_gb_enforced() { case $1 in wg|mieru|vmess|vless|vless-tls|trojan|ssws|vless-reality) return 0;; *) return 1;; esac; }
lim_ask() { # [tag] fills LIM_CONN (0 = unlimited) and LIM_GB (0 = unlimited); GB asked only where the server can enforce it
  local c g
  read -rp "Max connections (1, 2, ... / 0 = unlimited) [0]: " c; c=${c:-0}; [[ $c =~ ^[0-9]+$ ]] || c=0
  g=0
  if [ -z "$1" ] || lim_gb_enforced "$1"; then
    read -rp "Data quota in GB (0 = unlimited) [0]: " g; g=${g:-0}; [[ $g =~ ^[0-9]+$ ]] || g=0
  fi
  LIM_CONN=$c; LIM_GB=$g
}
lim_set() { # tag name conn gb
  touch $LIMDB
  awk -v t="$1" -v n="$2" '!($1==t && $2==n)' $LIMDB > /tmp/l.db && cp /tmp/l.db $LIMDB
  echo "$1 $2 $3 $4" >> $LIMDB
}
lim_get() { awk -v t="$1" -v n="$2" '$1==t && $2==n{print $3, $4}' $LIMDB 2>/dev/null | tail -1; }
lim_fmt() { # tag name -> "2c", "10G", "2c/10G", "-" when nothing set
  local c g out=""; read -r c g < <(lim_get "$1" "$2")
  [ "${c:-0}" = 0 ] && [ "${g:-0}" = 0 ] && { echo "-"; return; }
  [ "${c:-0}" != 0 ] && out="${c}c"
  if [ "${g:-0}" != 0 ]; then [ -n "$out" ] && out="$out/"; out="$out${g}G"; fi
  echo "$out"
}
lim_rm() { [ -f $LIMDB ] && awk -v t="$1" -v n="$2" '!($1==t && $2==n)' $LIMDB > /tmp/l.db && cp /tmp/l.db $LIMDB; return 0; }
lim_edit() { # tag name [applyfn]: show current, ask, save
  echo "Current limit for $2: $(lim_fmt "$1" "$2")  (- = unlimited)"
  lim_ask "$1"; lim_set "$1" "$2" "$LIM_CONN" "$LIM_GB"
  echo "$2 limits set to $(lim_fmt "$1" "$2")."
  [ -n "$3" ] && $3 "$2" "$LIM_CONN"
}
ssh_connlimit_apply() { # name conn: enforce via PAM maxlogins (SSH/DNSTT users)
  local f="/etc/security/limits.d/vpspanel-$1.conf"
  if [ "${2:-0}" -gt 0 ]; then echo "$1 hard maxlogins $2" > "$f"; echo "Connection limit for $1: $2 (applies to new SSH sessions)."
  else rm -f "$f"; fi
}
xray_list() { # tag -> numbered table, fills XU_N XU_S XU_D
  local tag=$1 n=0 e s d exp st t; t=$(date +%F)
  XU_N=(); XU_S=(); XU_D=()
  ui_th "%-3s %-18s %-12s %-9s %s\n" "#" USER EXPIRES LIMITS STATUS
  while IFS=$'\t' read -r e s d; do
    [ -n "$e" ] || continue
    n=$((n+1)); XU_N[$n]=$e; XU_S[$n]=$s; XU_D[$n]=$d
    exp=$(awk -v t="$tag" -v n="$e" '$1==t && $2==n{print $3}' /etc/vpspanel/expiry.db 2>/dev/null | tail -1); exp=${exp:-never}
    st=active; [ "$exp" != never ] && [[ "$exp" < "$t" ]] && st=EXPIRED
    [ "$d" = off ] && st=DISABLED
    printf "%-3s %-18s %-12s %-9s %s\n" $n "$e" "$exp" "$(lim_fmt "$tag" "$e")" "$(cst "$st")"
  done < <( { jq -r --arg t "$tag" '.inbounds[]|select(.tag==$t).settings.clients[]|[.email,(.id // .password),"on"]|@tsv' $XC 2>/dev/null
              jq -r --arg t "$tag" '.[]|select(.tag==$t)|[.client.email,(.client.id // .client.password),"off"]|@tsv' $XDIS 2>/dev/null; } )
  [ $n = 0 ] && echo "(no users)"
  return 0
}
xray_menu() {
  local tag=$2 a n name f c u d t
  [ -s $XDIS ] || echo '[]' > $XDIS
  [ "$tag" = vless ] && vless_ensure_all
  [ "$tag" = trojan ] || [ "$tag" = ssws ] && f=password || f=id
  while true; do
    scr; ui_title "$1 USERS"; xray_list "$tag"
    ui_menu "1|Add" "2|Delete (several / all)" "3|Renew (new expiry)" "4|Reset key / password" "5|Disable / Enable" "6|Show link" "7|Edit limits"
    read -rp "> " a
    case $a in
      x|X) return;;
      1) xray_add "$tag";;
      2) pick_users "$1" XU_N || continue
         for n in "${PICKS[@]}"; do name=${XU_N[$n]}
           if [ "$tag" = vless ]; then
             for t in vless vless-tls vless-reality; do
               jq --arg t "$t" --arg n "$name" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
               jq --arg t "$t" --arg n "$name" 'map(select((.tag==$t and .client.email==$n)|not))' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
               exp_set "$t" "$name" ""; lim_rm "$t" "$name"
             done
           else
             jq --arg t "$tag" --arg n "$name" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
             jq --arg t "$tag" --arg n "$name" 'map(select((.tag==$t and .client.email==$n)|not))' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
             exp_set "$tag" "$name" ""; lim_rm "$tag" "$name"
           fi
           echo "Deleted $name."
         done; systemctl restart xray; pause;;
      3|4|5|6|7)
        read -rp "User number: " n
        [[ $n =~ ^[0-9]+$ ]] && [ -n "${XU_N[$n]}" ] || continue
        name=${XU_N[$n]}
        case $a in
          3) read -rp "New validity in days from today [30]: " d; d=${d:-30}
             exp_set "$tag" "$name" "$(date -d "+$d days" +%F)"
             [ "$tag" = vless ] && { exp_set vless-tls "$name" ""; exp_set vless-reality "$name" ""; }
             echo "$name now expires $(date -d "+$d days" +%F)."; pause;;
          4) u=$(uuidgen)
             if [ "$tag" = vless ]; then
               for t in vless vless-tls vless-reality; do
                 jq --arg t "$t" --arg n "$name" --arg u "$u" --arg f "$f" '(.inbounds[]|select(.tag==$t)|.settings.clients[]|select(.email==$n)|.[$f])=$u' $XC > /tmp/x.json && mv /tmp/x.json $XC
                 jq --arg t "$t" --arg n "$name" --arg u "$u" --arg f "$f" '(.[]|select(.tag==$t and .client.email==$n)|.client[$f])=$u' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
               done
               systemctl restart xray; echo "New keys for $name:"; vless_links "$name" "$u"; pause
             else
               jq --arg t "$tag" --arg n "$name" --arg u "$u" --arg f "$f" '(.inbounds[]|select(.tag==$t)|.settings.clients[]|select(.email==$n)|.[$f])=$u' $XC > /tmp/x.json && mv /tmp/x.json $XC
               jq --arg t "$tag" --arg n "$name" --arg u "$u" --arg f "$f" '(.[]|select(.tag==$t and .client.email==$n)|.client[$f])=$u' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
               systemctl restart xray; echo "New key for $name:"; xray_link "$tag" "$name" "$u"; pause
             fi;;
          5) if [ "${XU_D[$n]}" = on ]; then
               if [ "$tag" = vless ]; then
                 for t in vless vless-tls vless-reality; do
                   c=$(jq -c --arg t "$t" --arg n "$name" '.inbounds[]|select(.tag==$t).settings.clients[]|select(.email==$n)' $XC | head -1)
                   [ -n "$c" ] && jq --argjson c "$c" --arg t "$t" '. += [{tag:$t,client:$c}]' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
                   jq --arg t "$t" --arg n "$name" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
                 done
               else
                 c=$(jq -c --arg t "$tag" --arg n "$name" '.inbounds[]|select(.tag==$t).settings.clients[]|select(.email==$n)' $XC)
                 jq --argjson c "$c" --arg t "$tag" '. += [{tag:$t,client:$c}]' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
                 jq --arg t "$tag" --arg n "$name" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
               fi
               echo "$name DISABLED (kept, can be enabled again)."
             else
               if [ "$tag" = vless ]; then
                 u="${XU_S[$n]}"
                 jq --arg u "$u" --arg n "$name" '
                   (.inbounds[]|select(.tag=="vless").settings.clients) |= (map(select(.email!=$n)) + [{"id":$u,"email":$n}]) |
                   (.inbounds[]|select(.tag=="vless-tls").settings.clients) |= (map(select(.email!=$n)) + [{"id":$u,"email":$n}]) |
                   (.inbounds[]|select(.tag=="vless-reality").settings.clients) |= (map(select(.email!=$n)) + [{"id":$u,"flow":"xtls-rprx-vision","email":$n}])
                 ' $XC > /tmp/x.json && mv /tmp/x.json $XC
                 for t in vless vless-tls vless-reality; do
                   jq --arg t "$t" --arg n "$name" 'map(select((.tag==$t and .client.email==$n)|not))' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
                 done
               else
                 c=$(jq -c --arg t "$tag" --arg n "$name" '.[]|select(.tag==$t and .client.email==$n)|.client' $XDIS)
                 jq --argjson c "$c" --arg t "$tag" '(.inbounds[]|select(.tag==$t)|.settings.clients)+=[$c]' $XC > /tmp/x.json && mv /tmp/x.json $XC
                 jq --arg t "$tag" --arg n "$name" 'map(select((.tag==$t and .client.email==$n)|not))' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
               fi
               echo "$name ENABLED."
             fi
             systemctl restart xray; pause;;
          6) if [ "$tag" = vless ]; then vless_links "$name" "${XU_S[$n]}"; else xray_link "$tag" "$name" "${XU_S[$n]}"; fi; pause;;
          7) lim_edit "$tag" "$name"; pause;;
        esac;;
    esac
  done
}

ssh_setpw() { # user pass: write SHA-512 hash directly (bypasses pam_pwquality enforce_for_root)
  local h
  h=$(printf '%s\n' "$2" | openssl passwd -6 -stdin) || return 1
  usermod -p "$h" "$1"
}
ssh_pw_ensure() { # make sure OpenSSH accepts password logins (tunnel apps need it)
  grep -qx '/bin/false' /etc/shells 2>/dev/null || echo /bin/false >> /etc/shells
  sshd -T 2>/dev/null | grep -qi '^passwordauthentication yes' && return 0
  mkdir -p /etc/ssh/sshd_config.d
  printf 'PasswordAuthentication yes\n' > /etc/ssh/sshd_config.d/00-vpspanel.conf
  if sshd -t 2>/dev/null; then
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
    echo "SSH password login was OFF on this server; turned it ON (/etc/ssh/sshd_config.d/00-vpspanel.conf)."
  else rm -f /etc/ssh/sshd_config.d/00-vpspanel.conf; echo "WARNING: could not enable SSH password login (sshd -t failed)."; fi
}
ssh_list() { # numbered table of SSH/DNSTT users, fills SSH_U
  SSH_U=(); local n=0 u uid sh e st today; today=$(date +%F)
  ui_th "%-3s %-18s %-12s %-9s %s\n" "#" USER EXPIRES LIMITS STATUS
  while IFS=: read -r u _ uid _ _ _ sh; do
    [ "$uid" -ge 1000 ] 2>/dev/null && [ "$sh" = /bin/false ] || continue
    n=$((n+1)); SSH_U[$n]=$u
    e=$(chage -l "$u" 2>/dev/null | awk -F': ' '/Account expires/{print $2}')
    if [ -z "$e" ] || [ "$e" = never ]; then e=never; else e=$(date -d "$e" +%F 2>/dev/null || echo "$e"); fi
    st=active; [ "$e" != never ] && [[ "$e" < "$today" ]] && st=EXPIRED
    printf "%-3s %-18s %-12s %-9s %s\n" $n "$u" "$e" "$(lim_fmt ssh "$u")" "$(cst "$st")"
  done < /etc/passwd
  [ $n = 0 ] && echo "(no users)"
  return 0
}
sshws_install() { # SSH over WebSocket on TCP 80 (Xray VLESS moves to 127.0.0.1:10080 behind it)
  local moved=0 vp
  cat > /usr/local/bin/sshws.py <<'SSHWSPY'
#!/usr/bin/env python3
# SSH over WebSocket/HTTP-upgrade front end on TCP 80.
#   WebSocket Upgrade or CONNECT, any Host, any path -> 101/200, then raw pipe to OpenSSH 127.0.0.1:22
#   path starting /dropbear -> Dropbear 127.0.0.1:109
#   path starting /vless    -> Xray VLESS-WS (moved to 127.0.0.1:10080), request forwarded untouched
#   anything else           -> small 200 page and close
import asyncio, os, base64, hashlib, socket
PORT = int(os.environ.get("WS_PORT", "80"))
XRAY = ("127.0.0.1", int(os.environ.get("XRAY_PORT", "10080")))
SSH = ("127.0.0.1", int(os.environ.get("SSH_PORT", "22")))
DROPBEAR = ("127.0.0.1", 109)
GUID = b"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

async def pipe(r, w):
    try:
        while True:
            d = await r.read(65536)
            if not d:
                break
            w.write(d)
            await w.drain()
    except Exception:
        pass
    finally:
        try:
            w.close()
        except Exception:
            pass

async def relay(cr, cw, target, first=None, resp=None):
    try:
        br, bw = await asyncio.open_connection(*target)
    except Exception:
        try:
            cw.write(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            await cw.drain()
        except Exception:
            pass
        cw.close()
        return
    try:
        if resp:
            cw.write(resp)
            await cw.drain()
        if first:
            bw.write(first)
    except Exception:
        bw.close(); cw.close(); return
    await asyncio.gather(pipe(cr, bw), pipe(br, cw))

async def handle(cr, cw):
    try:
        sock = cw.get_extra_info("socket")
        if sock is not None:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
        try:
            head = await asyncio.wait_for(cr.readuntil(b"\r\n\r\n"), 15)
        except Exception:
            cw.close()
            return
        lines = head.decode("latin1").split("\r\n")
        first = lines[0].split(" ")
        method = first[0].upper()
        path = first[1] if len(first) > 1 else "/"
        hdr = {}
        for l in lines[1:]:
            if ":" in l:
                k, v = l.split(":", 1)
                hdr[k.strip().lower()] = v.strip()
        if path.startswith("/vless"):
            await relay(cr, cw, XRAY, first=head)
        elif method == "CONNECT":
            await relay(cr, cw, SSH, resp=b"HTTP/1.1 200 Connection Established\r\n\r\n")
        elif "websocket" in hdr.get("upgrade", "").lower() or "upgrade" in hdr.get("connection", "").lower():
            resp = b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            key = hdr.get("sec-websocket-key")
            if key:
                resp += b"Sec-WebSocket-Accept: " + base64.b64encode(hashlib.sha1(key.encode() + GUID).digest()) + b"\r\n"
            resp += b"\r\n"
            await relay(cr, cw, DROPBEAR if path.startswith("/dropbear") else SSH, resp=resp)
        else:
            body = b"OK\n"
            cw.write(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body)
            await cw.drain()
            cw.close()
    except Exception:
        try:
            cw.close()
        except Exception:
            pass

async def main():
    srv = await asyncio.start_server(handle, "0.0.0.0", PORT, backlog=512)
    async with srv:
        await srv.serve_forever()

asyncio.run(main())
SSHWSPY
  chmod +x /usr/local/bin/sshws.py
  cat > /etc/systemd/system/sshws.service <<'EOC'
[Unit]
Description=SSH over WebSocket (TCP 80)
After=network.target
[Service]
Environment=WS_PORT=80
Environment=XRAY_PORT=10080
ExecStart=/usr/bin/python3 /usr/local/bin/sshws.py
Restart=always
RestartSec=2
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOC
  vp=$(jq -r '.inbounds[]|select(.tag=="vless").port' $XC 2>/dev/null)
  if [ "$vp" = 80 ]; then
    jq '(.inbounds[]|select(.tag=="vless"))|=(.listen="127.0.0.1"|.port=10080)' $XC > /tmp/x.json && mv /tmp/x.json $XC && moved=1
    systemctl restart xray; sleep 1
  fi
  fw_allow 80/tcp
  systemctl daemon-reload; systemctl enable sshws >/dev/null 2>&1; systemctl restart sshws; sleep 1
  if systemctl is-active --quiet sshws; then echo "SSH WebSocket proxy is running on TCP 80 (VLESS /vless still works on port 80)."; return 0; fi
  echo "WARNING: sshws did not start. Last log lines:"; journalctl -u sshws --no-pager -n 15 2>/dev/null; ss -tlnp 2>/dev/null | grep ':80 '
  if [ $moved = 1 ]; then
    jq '(.inbounds[]|select(.tag=="vless"))|=(del(.listen)|.port=80)' $XC > /tmp/x.json && mv /tmp/x.json $XC; systemctl restart xray
    echo "VLESS moved back to port 80."
  fi
  return 1
}
sshws_menu() {
  local a
  scr; ui_title "SSH WEBSOCKET (TCP 80)"
  echo -e "Status: $(st sshws)"
  if ! systemctl cat sshws >/dev/null 2>&1; then
    read -rp "Not installed. Install now? (y/N): " a; [ "$a" = y ] && sshws_install; pause; return
  fi
  echo "TCP 80: WebSocket upgrade, any Host and path -> SSH (22). Path /dropbear -> Dropbear 109. Path /vless -> Xray VLESS."
  ui_menu "1|Restart service" "2|Client settings + CloudFront notes"; read -rp "> " a
  case $a in
    1) systemctl restart sshws; echo "Status: $(st sshws)"; pause;;
    2) echo "NetMod / HTTP Custom (SSH + WebSocket payload):"
       echo "  Server : $IP (or your domain)   Port : 80   User/Pass : an SSH user from menu 1"
       echo "  Payload: GET / HTTP/1.1[crlf]Host: YOUR-HOST[crlf]Upgrade: websocket[crlf][crlf]"
       echo "  Direct (no CDN): Host can be anything. Dropbear instead of OpenSSH: use path /dropbear in the GET line."
       echo
       echo "Through AWS CloudFront (often breaks raw tunnels, test carefully):"
       echo "  - Origin: your domain, Origin protocol = HTTP only, HTTP port 80"
       echo "  - Viewer protocol: allow HTTP; Allowed methods: GET, HEAD, OPTIONS, PUT, POST, PATCH, DELETE"
       echo "  - Cache policy: CachingDisabled; Origin request policy: AllViewer (forwards Host/Upgrade/Connection/Sec-WebSocket-*)"
       echo "  - Client payload must keep Upgrade: websocket; Host = the CloudFront domain or your alternate domain name"
       echo "  - CloudFront idle timeout can close quiet connections: keep SSH keepalive/ping on in the app"
       pause;;
  esac
}
ssh_menu() {
  local a n u p d
  while true; do
    scr; ui_title "SSH USERS (also DNSTT / UDP Custom)"; ssh_list
    ui_menu "1|Add" "2|Delete (several / all)" "3|Renew (new expiry)" "4|Change password" "5|Edit limits"; read -rp "> " a
    case $a in
      x|X) return;;
      1) read -rp "Username: " u; read -rp "Password: " p; read -rp "Days [30]: " d; d=${d:-30}; lim_ask ssh
         [ -n "$u" ] && [ -n "$p" ] || continue
         useradd -M -s /bin/false -e "$(date -d "+$d days" +%F)" "$u" && ssh_setpw "$u" "$p" \
         && { ssh_pw_ensure; lim_set ssh "$u" "$LIM_CONN" "$LIM_GB"; ssh_connlimit_apply "$u" "$LIM_CONN"; echo "Created. Host $IP port 22, expires $(date -d "+$d days" +%F), limits $(lim_fmt ssh "$u")"; }; pause;;
      2) pick_users "SSH users" SSH_U || continue
         for n in "${PICKS[@]}"; do u=${SSH_U[$n]}; pkill -KILL -u "$u" 2>/dev/null; rm -f "/etc/security/limits.d/vpspanel-$u.conf"; lim_rm ssh "$u"; userdel "$u" >/dev/null 2>&1 && echo "Deleted $u"; done; pause;;
      3|4|5)
        read -rp "User number: " n
        [[ $n =~ ^[0-9]+$ ]] && [ -n "${SSH_U[$n]}" ] || continue
        u=${SSH_U[$n]}
        case $a in
          3) read -rp "New validity in days from today [30]: " d; d=${d:-30}
             usermod -e "$(date -d "+$d days" +%F)" "$u" && echo "$u expires $(date -d "+$d days" +%F)"; pause;;
          4) read -rp "New password: " p; [ -n "$p" ] && ssh_setpw "$u" "$p" && echo "Password changed."; pause;;
          5) lim_edit ssh "$u" ssh_connlimit_apply; pause;;
        esac;;
    esac
  done
}

wg_list() { # numbered table of peers, fills WG_N WG_P
  WG_N=(); WG_P=(); local n=0 name pub ip hs ago st exp
  ui_th "%-3s %-16s %-16s %-11s %-9s %s\n" "#" CLIENT IP EXPIRES LIMITS STATUS
  while IFS='|' read -r name pub ip; do
    [ -n "$pub" ] || continue
    n=$((n+1)); WG_N[$n]=$name; WG_P[$n]=$pub
    hs=$(wg show wg0 latest-handshakes 2>/dev/null | awk -v k="$pub" '$1==k{print $2}'); hs=${hs:-0}
    if [ "$hs" -gt 0 ]; then ago=$(( $(date +%s) - hs )); [ $ago -lt 180 ] && st="ONLINE" || st="last seen $((ago/60)) min ago"; else st="never connected"; fi
    exp=$(awk -v u="$name" '$1=="wg" && $2==u{print $3}' /etc/vpspanel/expiry.db 2>/dev/null | tail -1); exp=${exp:-never}
    printf "%-3s %-16s %-16s %-11s %-9s %s\n" $n "${name:-?}" "$ip" "$exp" "$(lim_fmt wg "$name")" "$st"
  done < <(awk 'BEGIN{RS="";FS="\n"} /\[Peer\]/{name="";pub="";ip=""; for(i=1;i<=NF;i++){ if($i ~ /^# /){name=substr($i,3)} if($i ~ /^PublicKey/){sub(/^PublicKey *= */,"",$i);pub=$i} if($i ~ /^AllowedIPs/){sub(/^AllowedIPs *= */,"",$i);ip=$i} } print name "|" pub "|" ip}' /etc/wireguard/wg0.conf)
  [ $n = 0 ] && echo "(no clients)"
  return 0
}
wg_del() { # name pubkey
  wg set wg0 peer "$2" remove 2>/dev/null
  awk -v n="$1" -v RS= -v ORS="\n\n" '!(index($0,"[Peer]\n# " n "\n")==1)' /etc/wireguard/wg0.conf > /tmp/wg0.new && cat /tmp/wg0.new > /etc/wireguard/wg0.conf
  rm -f "/etc/wireguard/clients/$1.conf"; exp_set wg "$1" ""; lim_rm wg "$1"
}
expire_extra() { # called daily by cron: hysteria, anytls, wireguard
  local tag name exp t pub; t=$(date +%F)
  [ -f /etc/vpspanel/expiry.db ] || return 0
  while read -r tag name exp; do
    [ -n "$name" ] && [[ "$exp" < "$t" ]] || continue
    case $tag in
      hy) uf_rm /etc/vpspanel/hy_users "$name"; uf_rm /etc/vpspanel/hy_users.off "$name"; exp_set hy "$name" ""; lim_rm hy "$name"
          if [ -s /etc/vpspanel/hy_users ]; then hy_write; else systemctl stop hysteria-server 2>/dev/null; fi;;
      any) uf_rm /etc/vpspanel/any_users "$name"; uf_rm /etc/vpspanel/any_users.off "$name"; exp_set any "$name" ""; lim_rm any "$name"; any_write;;
      tuic) uf_rm /etc/vpspanel/tuic_users "$name"; uf_rm /etc/vpspanel/tuic_users.off "$name"; exp_set tuic "$name" ""; lim_rm tuic "$name"
            if [ -s /etc/vpspanel/tuic_users ]; then tuic_write; else systemctl stop tuic 2>/dev/null; fi;;
      mieru) uf_rm /etc/vpspanel/mita_users "$name"; uf_rm /etc/vpspanel/mita_users.off "$name"; exp_set mieru "$name" ""; lim_rm mieru "$name"; command -v mita >/dev/null 2>&1 && mita_write;;
      wg) pub=$(awk -v n="$name" 'BEGIN{RS="";FS="\n"} $2=="# " n {for(i=1;i<=NF;i++) if($i ~ /^PublicKey/){sub(/^PublicKey *= */,"",$i); print $i}}' /etc/wireguard/wg0.conf)
          wg_del "$name" "$pub";;
    esac
  done < <(cat /etc/vpspanel/expiry.db)
}
wg_menu() {
  scr; ui_title "WIREGUARD"; wg_list
  ui_menu "1|Add client" "2|Delete (several / all)" "3|Show client config" "4|Renew (new expiry)" "5|Edit limits"
  read -rp "> " a
  case $a in
    1) read -rp "Client name: " n; [ -z "$n" ] && return; read -rp "Days valid [30]: " d; d=${d:-30}; lim_ask wg; exp_set wg "$n" "$(date -d "+$d days" +%F)"; lim_set wg "$n" "$LIM_CONN" "$LIM_GB"
       k=$(wg genkey); pub=$(echo "$k" | wg pubkey)
       i=$(( $(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf) + 2 ))
       cat >> /etc/wireguard/wg0.conf <<EOF

[Peer]
# $n
PublicKey = $pub
AllowedIPs = 10.66.66.$i/32
EOF
       cat > /etc/wireguard/clients/$n.conf <<EOF
[Interface]
PrivateKey = $k
Address = 10.66.66.$i/32
DNS = 1.1.1.1

[Peer]
PublicKey = $(cat /etc/wireguard/server.pub)
Endpoint = $IP:51820
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
       systemctl restart wg-quick@wg0
       cat /etc/wireguard/clients/$n.conf; qrencode -t ansiutf8 < /etc/wireguard/clients/$n.conf
       echo "Saved: /etc/wireguard/clients/$n.conf"; pause;;
    2) pick_users "WireGuard clients" WG_N || return
       for n in "${PICKS[@]}"; do wg_del "${WG_N[$n]}" "${WG_P[$n]}"; echo "Deleted ${WG_N[$n]}."; done; pause;;
    3|4|5) read -rp "Client number: " n; [[ $n =~ ^[0-9]+$ ]] && [ -n "${WG_N[$n]}" ] || return
       if [ "$a" = 5 ]; then
         lim_edit wg "${WG_N[$n]}"
       elif [ "$a" = 4 ]; then
         read -rp "New validity in days from today [30]: " d; d=${d:-30}
         exp_set wg "${WG_N[$n]}" "$(date -d "+$d days" +%F)"; echo "${WG_N[$n]} now expires $(date -d "+$d days" +%F)."
       else
         cat "/etc/wireguard/clients/${WG_N[$n]}.conf" && qrencode -t ansiutf8 < "/etc/wireguard/clients/${WG_N[$n]}.conf"
       fi; pause;;
  esac
}

status_menu() {
  scr; for s in xray ssh wg-quick@wg0; do printf "%-14s " "$s"; st $s; echo; done
  free -h | head -2; df -h / | tail -1; uptime -p; pause
}

uninstall() {
  echo -e "${R}== COMPLETE UNINSTALL ==${N}"
  echo "This removes everything this panel installed: Xray, WireGuard, OpenVPN, ZIVPN, Hysteria, AnyTLS (sing-box), UDPGW,"
  echo "DNSTT/Dropbear/router units, all their configs, keys, certificates, users, cron jobs, sysctl tuning, the firewall"
  echo "rules it added, SSH accounts it created, the VPN packages, and the 'menu' command itself."
  echo "NOT touched: sshd, your root login, SSH port 22 (and the current sshd port), ufw (kept enabled with SSH allowed)."
  read -rp "Type YES to wipe everything: " a </dev/tty; [ "$a" = YES ] || { echo "Cancelled."; return; }
  local u x sp n f ok=0 sshports done_list="" ovn
  ok() { done_list="$done_list\n  [x] $1"; }
  # 0. safety: keep SSH reachable before anything else
  sshports="22 $(ss -tlnp 2>/dev/null | awk '/sshd/{n=split($4,a,":"); print a[n]}' | sort -u | tr '\n' ' ')"
  for sp in $sshports; do ufw allow "${sp}/tcp" >/dev/null 2>&1; done
  ok "SSH kept open on port(s): $(echo $sshports | tr ' ' ',')"
  # remember issued OpenVPN client names (to remove their .ovpn files)
  ovn=$(ls /etc/openvpn/easy-rsa/pki/issued 2>/dev/null | sed 's/\.crt$//' | grep -v '^server$')
  # 1. stop and disable services (ExecStop lines also remove their iptables rules)
  for u in sshws dnstt-doh dnstt-router slowdns fastdns dnsboost dnstt-qos dropbear-dnstt dropbear udpgw udpgw-nat zivpn zivpn-nat \
           hysteria-server sing-box openvpn-server@server vpspanel-ovpn-nat wg-quick@wg0 xray mita tuic slipstream; do
    systemctl disable --now "$u" >/dev/null 2>&1
  done
  ok "services stopped and disabled"
  # 2. Xray and Hysteria official removers (internet), then manual cleanup
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ remove --purge >/dev/null 2>&1
  rm -rf /usr/local/bin/xray /usr/local/etc/xray /usr/local/share/xray /var/log/xray /etc/systemd/system/xray.service /etc/systemd/system/xray@.service /etc/systemd/system/xray.service.d /etc/systemd/system/xray@.service.d
  bash <(curl -fsSL https://get.hy2.sh/) --remove >/dev/null 2>&1
  rm -rf /usr/local/bin/hysteria /etc/hysteria /etc/systemd/system/hysteria-server.service /etc/systemd/system/hysteria-server@.service /etc/systemd/system/multi-user.target.wants/hysteria-server.service
  rm -rf /usr/local/bin/tuic-server /etc/tuic /etc/systemd/system/tuic.service /usr/local/bin/sing-box /etc/systemd/system/sing-box.service
  rm -f /usr/local/bin/slipstream-server /etc/systemd/system/slipstream.service /etc/sysctl.d/99-slipstream.conf
  id hysteria >/dev/null 2>&1 && userdel hysteria >/dev/null 2>&1
  ok "Xray and Hysteria removed"
  # 3. units, binaries, configs, data
  for u in sshws dnstt-doh dnstt-router slowdns fastdns dnsboost dnstt-qos dropbear-dnstt udpgw udpgw-nat zivpn zivpn-nat vpspanel-ovpn-nat; do rm -f "/etc/systemd/system/$u.service"; done
  systemctl unmask dropbear >/dev/null 2>&1
  rm -f /usr/local/bin/dnstt-server /usr/local/bin/dnstt-client /usr/local/bin/dnstt-router.py /usr/local/bin/dnstt-doh.py \
        /usr/local/bin/badvpn-udpgw /usr/local/bin/zivpn /usr/local/bin/vpspanel-expire /usr/local/bin/vpspanel-certrenew /usr/local/bin/sshws.py
  rm -rf /etc/slowdns /etc/zivpn /etc/sing-box /etc/openvpn/server /etc/openvpn/easy-rsa /etc/wireguard /etc/dropbear /etc/vpspanel /usr/local/share/vpspanel
  rm -rf /usr/local/go /tmp/gopath /tmp/dnstt-src /tmp/badvpn /root/go /root/.cache/go-build /var/log/vpspanel-dnstt-build.log /var/log/openvpn-status.log
  for n in $ovn; do rm -f "/root/$n.ovpn"; done
  rm -f /root/dnstt-client-info.txt
  ok "binaries, units, configs, keys, user data removed"
  # 4. Let's Encrypt certificate and renewal cron
  if [ -d /etc/letsencrypt/live ]; then for f in /etc/letsencrypt/live/*/; do n=$(basename "$f"); [ "$n" = README ] || certbot delete --cert-name "$n" -n >/dev/null 2>&1; done; fi
  rm -f /etc/cron.d/vpspanel /etc/cron.d/vpspanel-cert
  ok "certificates and cron jobs removed"
  # 5. SSH accounts created by the panel (no home, shell /bin/false) and the shells entry
  rm -f /etc/security/limits.d/vpspanel-*.conf
  while IFS=: read -r u _ x _ _ _ sh; do
    [ "$x" -ge 1000 ] 2>/dev/null && [ "$sh" = /bin/false ] && { pkill -KILL -u "$u" 2>/dev/null; userdel "$u" >/dev/null 2>&1; }
  done < /etc/passwd
  sed -i '\#^/bin/false$#d' /etc/shells
  ok "panel SSH accounts removed"
  # 6. sshd drop-in written by the panel (back to the image default; sshd and the current session stay up)
  if [ -f /etc/ssh/sshd_config.d/00-vpspanel.conf ]; then
    rm -f /etc/ssh/sshd_config.d/00-vpspanel.conf
    if sshd -t 2>/dev/null; then systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null; ok "SSH password-login override removed (image default restored)"
    else ok "WARNING: sshd -t failed after removing the override, check /etc/ssh"; fi
  fi
  # 7. sysctl / resolver tuning
  rm -f /etc/sysctl.d/99-vpspanel.conf /etc/sysctl.d/98-dnstt-fast.conf
  sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1; sysctl --system >/dev/null 2>&1
  rm -f /etc/systemd/resolved.conf.d/nostub.conf /etc/systemd/resolved.conf.d/boost.conf
  systemctl restart systemd-resolved >/dev/null 2>&1
  ok "sysctl tuning and DNS resolver settings removed (kernel buffers/BBR fully reset after a reboot)"
  # 8. firewall rules added by the panel (SSH rules stay), forward policy back to default
  for x in 80/tcp 443/tcp 8080/tcp 8880/tcp 8444/tcp 7100:7900/tcp 7300/tcp 853/tcp 8053/tcp 51820/udp 1194/udp 8443/udp 53/udp 88/udp \
           5300/udp 5353/udp 5354/udp 5667/udp 6000:8442/udp 8444:8445/udp 8447:19999/udp 8446/udp 20123/tcp 20200:20210/udp 8443/tcp 8445/tcp; do
    case " $sshports " in *" ${x%/*} "*) continue;; esac
    ufw delete allow "$x" >/dev/null 2>&1
  done
  sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="DROP"/' /etc/default/ufw
  ufw reload >/dev/null 2>&1
  ok "firewall rules removed (SSH kept), ufw still enabled"
  # 9. packages the panel installed (shared basics such as ufw, curl, jq, openssl, git are kept)
  systemctl daemon-reload
  local pk=""
  for x in wireguard wireguard-tools qrencode vnstat certbot python3-certbot openvpn easy-rsa dropbear dropbear-bin golang-go cmake sing-box speedtest-cli mita; do
    dpkg -s "$x" >/dev/null 2>&1 && pk="$pk $x"
  done
  [ -n "$pk" ] && DEBIAN_FRONTEND=noninteractive apt-get purge -y $pk >/dev/null 2>&1
  rm -f /etc/apt/sources.list.d/sagernet.* /etc/apt/sources.list.d/sing-box.* /etc/apt/keyrings/sagernet.* 2>/dev/null
  rm -rf /var/lib/vnstat /etc/vnstat.conf /etc/letsencrypt
  ok "VPN/build packages purged"
  rm -f /usr/local/bin/menu
  ok "panel command removed"
  echo; echo -e "${G}=========== UNINSTALL SUMMARY ===========${N}"; echo -e "$done_list"
  echo
  echo "Left behind on purpose: sshd and your SSH access, ufw (enabled, SSH allowed), curl, jq, dnsutils, openssl, iptables,"
  echo "ca-certificates, uuid-runtime, git, build-essential, any /root/vpspanel-backup-* folders, and unused dependencies"
  echo "(run apt autoremove yourself if you want those gone). Reboot recommended to reset kernel settings."
  echo "To install again, run the one-line install command."
  exit 0
}

NIC=$(ip -o -4 route show to default | awk '{print $5}' | head -1)

ensure_pkg() { dpkg -s "$1" >/dev/null 2>&1 || { apt-get -o DPkg::Lock::Timeout=300 update -y >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y "$1"; }; }

# ---------- 5 SSWS (Shadowsocks over WebSocket, via Xray) ----------
ssws_menu() {
  if ! jq -e '.inbounds[]|select(.tag=="ssws")' $XC >/dev/null; then
    jq '.inbounds += [{"tag":"ssws","port":8880,"protocol":"shadowsocks","settings":{"clients":[],"network":"tcp,udp"},"streamSettings":{"network":"ws","wsSettings":{"path":"/ssws"}}}]' $XC > /tmp/x.json && mv /tmp/x.json $XC
    systemctl restart xray
  fi
  xray_menu SSWS ssws
}

vlesstls_setup() {
  jq -e '.inbounds[]|select(.tag=="vless-tls")' $XC >/dev/null 2>&1 && { ufw allow 443/tcp >/dev/null 2>&1; return 0; }
  # If VLESS Reality was previously placed on TCP 443, move it to TCP 8443 so both work together
  if jq -e '.inbounds[]|select(.tag=="vless-reality" and .port==443)' $XC >/dev/null 2>&1; then
    jq '(.inbounds[]|select(.tag=="vless-reality").port)=8443' $XC > /tmp/x.json && mv /tmp/x.json $XC
    [ -f /etc/vpspanel/reality.conf ] && sed -i 's/^PORT=.*/PORT=8443/' /etc/vpspanel/reality.conf
    ufw allow 8443/tcp >/dev/null 2>&1
  fi
  if jq -e '.inbounds[]|select(.port==443)' $XC >/dev/null 2>&1; then
    echo "Port 443 is already used by another Xray inbound."
    return 1
  fi
  jq '.inbounds += [{"tag":"vless-tls","port":443,"protocol":"vless","settings":{"clients":[],"decryption":"none"},"streamSettings":{"network":"ws","wsSettings":{"path":"/vless"},"security":"tls","tlsSettings":{"alpn":["http/1.1"],"certificates":[{"certificateFile":"/etc/vpspanel/cert.pem","keyFile":"/etc/vpspanel/key.pem"}]}}}]' $XC > /tmp/x.json && mv /tmp/x.json $XC
  ufw allow 443/tcp >/dev/null 2>&1
  return 0
}

vreality_setup() { # VLESS + Reality on TCP 8443 (Hysteria v2 uses UDP 8443, VLESS-TLS uses TCP 443)
  if jq -e '.inbounds[]|select(.tag=="vless-reality")' $XC >/dev/null 2>&1; then
    if jq -e '.inbounds[]|select(.tag=="vless-reality" and .port==443)' $XC >/dev/null 2>&1; then
      jq '(.inbounds[]|select(.tag=="vless-reality").port)=8443' $XC > /tmp/x.json && mv /tmp/x.json $XC
      [ -f /etc/vpspanel/reality.conf ] && sed -i 's/^PORT=.*/PORT=8443/' /etc/vpspanel/reality.conf
    fi
    ufw allow 8443/tcp >/dev/null 2>&1
    return 0
  fi
  local kp pk pub sid
  kp=$(xray x25519) || { echo "xray x25519 failed"; return 1; }
  pk=$(awk -F': *' 'tolower($1) ~ /private/{print $2}' <<<"$kp" | head -1)
  pub=$(awk -F': *' 'tolower($1) ~ /public|password/{print $2}' <<<"$kp" | head -1)
  [ -n "$pk" ] && [ -n "$pub" ] || { echo "Could not parse xray x25519 output:"; echo "$kp"; return 1; }
  sid=$(openssl rand -hex 8)
  printf 'PRIVATE=%s\nPUBLIC=%s\nSID=%s\nSNI=www.microsoft.com\nPORT=8443\n' "$pk" "$pub" "$sid" > /etc/vpspanel/reality.conf
  jq --arg pk "$pk" --arg sid "$sid" '.inbounds += [{"tag":"vless-reality","port":8443,"protocol":"vless","settings":{"clients":[],"decryption":"none"},"streamSettings":{"network":"tcp","security":"reality","realitySettings":{"show":false,"dest":"www.microsoft.com:443","xver":0,"serverNames":["www.microsoft.com"],"privateKey":$pk,"shortIds":[$sid]}}}]' $XC > /tmp/x.json && mv /tmp/x.json $XC
  ufw allow 8443/tcp >/dev/null 2>&1
  return 0
}

vless_ensure_all() { # ensure VLESS-TLS (TCP 443) and VLESS-Reality (TCP 8443) exist and sync VLESS clients
  local before after
  before=$(md5sum $XC 2>/dev/null | awk '{print $1}')
  vlesstls_setup || true
  vreality_setup || true
  # Sync clients across vless, vless-tls, and vless-reality so all 3 links always work (and legacy users are kept)
  if jq -e '([.inbounds[].tag] | (index("vless") != null and index("vless-tls") != null and index("vless-reality") != null))' $XC >/dev/null 2>&1; then
    jq '
      ([(.inbounds[]|select(.tag=="vless-tls").settings.clients[]?), (.inbounds[]|select(.tag=="vless-reality").settings.clients[]?)]) as $extra |
      (.inbounds[]|select(.tag=="vless").settings.clients) |= (
        reduce $extra[] as $c (.; if (map(.email)|index($c.email)) == null then . + [{"id":$c.id,"email":$c.email}] else . end)
      ) |
      (.inbounds[]|select(.tag=="vless").settings.clients) as $vc |
      (.inbounds[]|select(.tag=="vless-tls").settings.clients) |= (
        . as $cur | $cur + ([ $vc[] | select(.email as $e | ($cur|map(.email)|index($e)) == null) | {"id":.id,"email":.email} ])
      ) |
      (.inbounds[]|select(.tag=="vless-reality").settings.clients) |= (
        . as $cur | $cur + ([ $vc[] | select(.email as $e | ($cur|map(.email)|index($e)) == null) | {"id":.id,"flow":"xtls-rprx-vision","email":.email} ])
      )
    ' $XC > /tmp/x.json && mv /tmp/x.json $XC
  fi
  after=$(md5sum $XC 2>/dev/null | awk '{print $1}')
  [ "$before" != "$after" ] && systemctl restart xray
  return 0
}

# ---------- 14 OPENVPN ----------
ovpn_setup() {
  [ -f /etc/openvpn/server/server.conf ] && return 0
  ensure_pkg openvpn; ensure_pkg easy-rsa
  rm -rf /etc/openvpn/easy-rsa; make-cadir /etc/openvpn/easy-rsa; cd /etc/openvpn/easy-rsa || return 1
  ./easyrsa --batch init-pki >/dev/null && ./easyrsa --batch build-ca nopass >/dev/null && ./easyrsa --batch build-server-full server nopass >/dev/null || { echo "PKI failed"; return 1; }
  openvpn --genkey secret /etc/openvpn/server/tls-crypt.key
  cp pki/ca.crt pki/issued/server.crt pki/private/server.key /etc/openvpn/server/
  cat > /etc/openvpn/server/server.conf <<EOC
port 1194
proto udp
dev tun
ca ca.crt
cert server.crt
key server.key
dh none
tls-crypt tls-crypt.key
server 10.8.0.0 255.255.255.0
push "redirect-gateway def1 bypass-dhcp"
push "dhcp-option DNS 1.1.1.1"
keepalive 10 120
data-ciphers AES-256-GCM:AES-128-GCM
user nobody
group nogroup
persist-key
persist-tun
status /var/log/openvpn-status.log
verb 3
EOC
  cat > /etc/systemd/system/vpspanel-ovpn-nat.service <<EOC
[Unit]
Description=OpenVPN NAT
After=network.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o $NIC -j MASQUERADE
ExecStart=/sbin/iptables -I FORWARD 1 -s 10.8.0.0/24 -j ACCEPT
ExecStop=/sbin/iptables -t nat -D POSTROUTING -s 10.8.0.0/24 -o $NIC -j MASQUERADE
ExecStop=/sbin/iptables -D FORWARD -s 10.8.0.0/24 -j ACCEPT
[Install]
WantedBy=multi-user.target
EOC
  systemctl daemon-reload; systemctl enable --now vpspanel-ovpn-nat openvpn-server@server
}
ovpn_list() { # fills OV_N
  OV_N=(); local n=0 f c e st
  ui_th "%-3s %-18s %-24s %-9s %s\n" "#" CLIENT "CERT EXPIRES" LIMITS STATUS
  for f in /etc/openvpn/easy-rsa/pki/issued/*.crt; do
    [ -e "$f" ] || continue; c=$(basename "$f" .crt); [ "$c" = server ] && continue
    n=$((n+1)); OV_N[$n]=$c
    e=$(openssl x509 -enddate -noout -in "$f" 2>/dev/null | cut -d= -f2)
    st=active; grep -q "^R.*/CN=$c\$" /etc/openvpn/easy-rsa/pki/index.txt 2>/dev/null && st=REVOKED
    printf "%-3s %-18s %-24s %-9s %s\n" $n "$c" "$e" "$(lim_fmt ovpn "$c")" "$st"
  done
  [ $n = 0 ] && echo "(no clients)"
  return 0
}
ovpn_menu() {
  scr; ui_title "OPENVPN"; ovpn_list; echo "(no expiry control here; revoke blocks the client)"
  ui_menu "1|Add client (.ovpn)" "2|Revoke (several / all)" "3|Edit limits"; read -rp "> " a
  case $a in
    1) ovpn_setup || { pause; return; }
       read -rp "Client name: " n; [ -z "$n" ] && return
       lim_ask ovpn; lim_set ovpn "$n" "$LIM_CONN" "$LIM_GB"
       cd /etc/openvpn/easy-rsa && ./easyrsa --batch build-client-full "$n" nopass >/dev/null
       f=/root/$n.ovpn
       { echo "client"; echo "dev tun"; echo "proto udp"; echo "remote $IP 1194"; echo "resolv-retry infinite"; echo "nobind"
         echo "persist-key"; echo "persist-tun"; echo "remote-cert-tls server"; echo "data-ciphers AES-256-GCM:AES-128-GCM"; echo "verb 3"
         echo "<ca>"; cat pki/ca.crt; echo "</ca>"
         echo "<cert>"; openssl x509 -in pki/issued/$n.crt; echo "</cert>"
         echo "<key>"; cat pki/private/$n.key; echo "</key>"
         echo "<tls-crypt>"; cat /etc/openvpn/server/tls-crypt.key; echo "</tls-crypt>"; } > $f
       echo "Client file saved: $f  (download it with SFTP in Termius)"; pause;;
    2) pick_users "OpenVPN clients" OV_N || return
       for n in "${PICKS[@]}"; do lim_rm ovpn "${OV_N[$n]}"; ( cd /etc/openvpn/easy-rsa && ./easyrsa --batch revoke "${OV_N[$n]}" >/dev/null ) && echo "Revoked ${OV_N[$n]}." || echo "Revoke failed for ${OV_N[$n]}."; done
       ( cd /etc/openvpn/easy-rsa && ./easyrsa --batch gen-crl >/dev/null && cp pki/crl.pem /etc/openvpn/server/crl.pem && chmod 644 /etc/openvpn/server/crl.pem ) || { echo "CRL update failed."; pause; return; }
       grep -q '^crl-verify' /etc/openvpn/server/server.conf || echo "crl-verify /etc/openvpn/server/crl.pem" >> /etc/openvpn/server/server.conf
       systemctl restart openvpn-server@server; pause;;
    3) read -rp "Client number: " n; [[ $n =~ ^[0-9]+$ ]] && [ -n "${OV_N[$n]}" ] || return
       lim_edit ovpn "${OV_N[$n]}"; pause;;
  esac
}

# ---------- 18 HYSTERIA V2 ----------
hy_write() {
  local n p
  mkdir -p /etc/hysteria
  { echo "listen: :8443"; echo "tls:"; echo "  cert: /etc/vpspanel/cert.pem"; echo "  key: /etc/vpspanel/key.pem"
    echo "auth:"; echo "  type: userpass"; echo "  userpass:"
    while read -r n p; do [ -n "$n" ] && echo "    $n: $p"; done < /etc/vpspanel/hy_users
    echo "masquerade:"; echo "  type: proxy"; echo "  proxy:"; echo "    url: https://www.bing.com"; echo "    rewriteHost: true"; } > /etc/hysteria/config.yaml
  ufw allow 8443/udp comment 'hysteria2' >/dev/null 2>&1
  systemctl enable hysteria-server >/dev/null 2>&1; systemctl restart hysteria-server
}
uf_rm() { awk -v n="$2" '$1!=n' "$1" > /tmp/uf.tmp && cat /tmp/uf.tmp > "$1"; }
uf_manage() { # title file writefn linkfn addfn service expiry-tag
  local t=$1 f=$2 w=$3 l=$4 ad=$5 svc=$6 tg=$7 a n i name pass exp st today d; today=$(date +%F)
  touch "$f" "$f.off"
  while true; do
    UF_N=(); UF_P=(); UF_D=(); i=0
    while read -r name pass; do [ -n "$name" ] || continue; i=$((i+1)); UF_N[$i]=$name; UF_P[$i]=$pass; UF_D[$i]=on; done < "$f"
    while read -r name pass; do [ -n "$name" ] || continue; i=$((i+1)); UF_N[$i]=$name; UF_P[$i]=$pass; UF_D[$i]=off; done < "$f.off"
    scr; ui_title "$t USERS"; ui_th "%-3s %-18s %-12s %-9s %s\n" "#" USER EXPIRES LIMITS STATUS
    for ((n=1;n<=i;n++)); do
      exp=$(awk -v t="$tg" -v u="${UF_N[$n]}" '$1==t && $2==u{print $3}' /etc/vpspanel/expiry.db 2>/dev/null | tail -1); exp=${exp:-never}
      st=active; [ "$exp" != never ] && [[ "$exp" < "$today" ]] && st=EXPIRED
      [ "${UF_D[$n]}" = off ] && st=DISABLED
      printf "%-3s %-18s %-12s %-9s %s\n" $n "${UF_N[$n]}" "$exp" "$(lim_fmt "$tg" "${UF_N[$n]}")" "$(cst "$st")"
    done
    [ $i = 0 ] && echo "(no users)"
    ui_menu "1|Add" "2|Delete (several / all)" "3|Renew (new expiry)" "4|Change password" "5|Disable / Enable" "6|Show link" "7|Edit limits"; read -rp "> " a
    case $a in
      x|X) return;;
      1) $ad;;
      2) pick_users "$t" UF_N || continue
         for n in "${PICKS[@]}"; do name=${UF_N[$n]}; uf_rm "$f" "$name"; uf_rm "$f.off" "$name"; exp_set "$tg" "$name" ""; lim_rm "$tg" "$name"; echo "Deleted $name."; done
         if [ -s "$f" ]; then $w; else systemctl stop "$svc" 2>/dev/null; fi
         pause;;
      3|4|5|6|7) read -rp "User number: " n; [[ $n =~ ^[0-9]+$ ]] && [ -n "${UF_N[$n]}" ] || continue
        name=${UF_N[$n]}
        case $a in
          3) read -rp "New validity in days from today [30]: " d; d=${d:-30}
             exp_set "$tg" "$name" "$(date -d "+$d days" +%F)"; echo "$name now expires $(date -d "+$d days" +%F)."; [ -s "$f" ] && $w; pause; continue;;
          4) pass=$(uuidgen); uf_rm "$f" "$name"; uf_rm "$f.off" "$name"
             if [ "${UF_D[$n]}" = on ]; then echo "$name $pass" >> "$f"; else echo "$name $pass" >> "$f.off"; fi
             echo "New password for $name: $pass"; $l "$name" "$pass";;
          5) if [ "${UF_D[$n]}" = on ]; then uf_rm "$f" "$name"; echo "$name ${UF_P[$n]}" >> "$f.off"; echo "$name DISABLED."
             else uf_rm "$f.off" "$name"; echo "$name ${UF_P[$n]}" >> "$f"; echo "$name ENABLED."; fi;;
          6) $l "$name" "${UF_P[$n]}"; pause; continue;;
          7) lim_edit "$tg" "$name"; [ -s "$f" ] && $w; pause; continue;;
        esac
        if [ -s "$f" ]; then $w; else systemctl stop "$svc" 2>/dev/null; fi
        pause;;
    esac
  done
}
hy_link() { echo "hysteria2://$1:$2@$IP:8443/?sni=$IP&insecure=$INSEC#$1"; }
hy_add() {
  [ -x /usr/local/bin/hysteria ] || { echo "Installing Hysteria v2..."; bash <(curl -fsSL https://get.hy2.sh/) || { pause; return; }; mkdir -p /etc/hysteria; }
  ufw allow 8443/udp comment 'hysteria2' >/dev/null 2>&1
  local n p d
  if [ -n "$1" ]; then n=$1; d=""; else read -rp "Username: " n; [ -z "$n" ] && return; read -rp "Days valid [30]: " d; d=${d:-30}; lim_ask hy; fi
  p=$(uuidgen); echo "$n $p" >> /etc/vpspanel/hy_users; [ -n "$d" ] && exp_set hy "$n" "$(date -d "+$d days" +%F)"; [ -z "$1" ] && lim_set hy "$n" "$LIM_CONN" "$LIM_GB"; hy_write
  hy_link "$n" "$p"; pause
}
hy_menu() { ufw allow 8443/udp comment 'hysteria2' >/dev/null 2>&1; uf_manage "HYSTERIA V2 (UDP 8443)" /etc/vpspanel/hy_users hy_write hy_link hy_add hysteria-server hy; }

# ---------- 22 TUIC (QUIC, UDP 8446) ----------
tuic_write() {
  mkdir -p /etc/tuic
  jq -n --rawfile u /etc/vpspanel/tuic_users '{server:"[::]:8446",users:([$u|split("\n")[]|select(length>0)|split(" ")|select(.[0]!="" and .[1]!=null)|{key:(.[1]|split(":"))[0], value:((.[1]|split(":")) as $c|if ($c|length)>1 then $c[1] else $c[0] end)}]|from_entries),certificate:"/etc/vpspanel/cert.pem",private_key:"/etc/vpspanel/key.pem",congestion_control:"bbr",alpn:["h3"],udp_relay_ipv6:false,zero_rtt_handshake:false,log_level:"warn"}' > /etc/tuic/config.json
  systemctl enable tuic >/dev/null 2>&1; systemctl restart tuic
}
tuic_link() { echo "tuic://$2@$IP:8446?congestion_control=bbr&alpn=h3&allow_insecure=$INSEC#$1"; }
tuic_add() {
  if [ ! -x /usr/local/bin/tuic-server ]; then
    echo "Installing TUIC server (v1.0.0)..."
    local arch; arch=$(uname -m)
    case $arch in x86_64) arch=x86_64-unknown-linux-gnu;; aarch64|arm64) arch=aarch64-unknown-linux-gnu;; *) echo "TUIC has no prebuilt server for $arch."; pause; return;; esac
    curl -fsSL -o /tmp/tuic-server "https://github.com/tuic-protocol/tuic/releases/download/tuic-server-1.0.0/tuic-server-1.0.0-$arch" || { echo "Download failed"; pause; return; }
    curl -fsSL -o /tmp/tuic-server.sha256sum "https://github.com/tuic-protocol/tuic/releases/download/tuic-server-1.0.0/tuic-server-1.0.0-$arch.sha256sum" || { echo "Checksum download failed"; pause; return; }
    ( cd /tmp && echo "$(awk '{print $1}' tuic-server.sha256sum | head -1)  tuic-server" | sha256sum -c - ) || { echo "Checksum FAILED, aborting"; rm -f /tmp/tuic-server /tmp/tuic-server.sha256sum; pause; return; }
    chmod +x /tmp/tuic-server; mv /tmp/tuic-server /usr/local/bin/tuic-server; rm -f /tmp/tuic-server.sha256sum
    cat > /etc/systemd/system/tuic.service <<EOT
[Unit]
Description=TUIC server (vpspanel)
After=network.target
[Service]
ExecStart=/usr/local/bin/tuic-server -c /etc/tuic/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOT
    systemctl daemon-reload
    ufw allow 8446/udp comment 'tuic' >/dev/null 2>&1
  fi
  local n p u d
  if [ -n "$1" ]; then n=$1; d=""; else read -rp "Username: " n; [ -z "$n" ] && return; read -rp "Days valid [30]: " d; d=${d:-30}; lim_ask tuic; fi
  u=$(uuidgen); p=$(uuidgen); echo "$n $u:$p" >> /etc/vpspanel/tuic_users; [ -n "$d" ] && exp_set tuic "$n" "$(date -d "+$d days" +%F)"; [ -z "$1" ] && lim_set tuic "$n" "$LIM_CONN" "$LIM_GB"; tuic_write
  tuic_link "$n" "$u:$p"; pause
}
tuic_menu() { uf_manage "TUIC / QUIC (UDP 8446)" /etc/vpspanel/tuic_users tuic_write tuic_link tuic_add tuic tuic; }

# ---------- 23 SLIPSTREAM (DNS tunnel, UDP 53 shared via dnstt-router) ----------
slipstream_route() { # (re)point the DNS router at the slipstream backend (localhost:5355)
  [ -f /etc/slowdns/routes.json ] || return 0
  local d; d=$(cat /etc/vpspanel/slipstream_domain 2>/dev/null)
  jq --arg d "$d" 'with_entries(select(.value != 5355)) + (if $d != "" then {($d):5355} else {} end)' /etc/slowdns/routes.json > /tmp/routes.new && cat /tmp/routes.new > /etc/slowdns/routes.json
  rm -f /tmp/routes.new
  systemctl cat dnstt-router >/dev/null 2>&1 && systemctl restart dnstt-router
}
slipstream_exec() {
  local port=${1:-5355} dom=${2:-unset.example.com}
  if /usr/local/bin/slipstream-server --help 2>&1 | grep -q -- '--dns-listen-address'; then
    echo "/usr/local/bin/slipstream-server --dns-listen-address 127.0.0.1 --dns-listen-port $port --target-address 127.0.0.1:22 --cert /etc/vpspanel/cert.pem --key /etc/vpspanel/key.pem --domain $dom"
  else
    echo "/usr/local/bin/slipstream-server --dns-listen-port $port --target-address 127.0.0.1:22 --cert /etc/vpspanel/cert.pem --key /etc/vpspanel/key.pem --domain $dom"
  fi
}
slipstream_install() {
  if [ ! -x /usr/local/bin/slipstream-server ]; then
    echo "Installing slipstream-server (EndPositive/slipstream v0.1.1, C original)..."
    local arch; arch=$(uname -m)
    case $arch in x86_64) arch=x86_64;; aarch64|arm64) arch=arm64;; *) echo "No prebuilt slipstream-server for $arch."; pause; return 1;; esac
    curl -fsSL -o /tmp/slipstream-server "https://github.com/EndPositive/slipstream/releases/download/v0.1.1/slipstream-server-v0.1.1-linux-$arch" || { echo "Download failed"; pause; return 1; }
    chmod +x /tmp/slipstream-server; mv /tmp/slipstream-server /usr/local/bin/slipstream-server
  fi
  local dom; dom=$(cat /etc/vpspanel/slipstream_domain 2>/dev/null); dom=${dom:-unset.example.com}
  cat > /etc/systemd/system/slipstream.service <<EOT
[Unit]
Description=Slipstream DNS tunnel server (vpspanel)
After=network.target dnstt-router.service
[Service]
ExecStart=$(slipstream_exec 5355 "$dom")
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOT
  systemctl daemon-reload
  # conntrack headroom for DNS tunneling on UDP 53 (slipstream docs recommendation)
  printf 'net.netfilter.nf_conntrack_max=262144\nnet.netfilter.nf_conntrack_udp_timeout=15\nnet.netfilter.nf_conntrack_udp_timeout_stream=60\n' > /etc/sysctl.d/99-slipstream.conf
  sysctl --system >/dev/null 2>&1
  if ! systemctl cat dnstt-router >/dev/null 2>&1; then
    if [ "$AUTO" = 1 ]; then echo "Slipstream needs the DNSTT suite (it owns UDP 53 and routes by domain). Set up menu 15 first, then menu 22."; return 1; fi
    echo "Slipstream shares UDP 53 with the DNSTT suite through its DNS router; DNSTT is not installed yet."
    read -rp "Install the DNSTT suite now? (y/n) " y
    [ "$y" = y ] || return 1
    dnstt_install || return 1
  fi
}
slipstream_set_domain() {
  local d ip; d=$1
  [ -z "$d" ] && read -rp "Slipstream NS domain (its own, e.g. s2.example.com; NOT the DNSTT one): " d
  [ -z "$d" ] && return
  echo "$d" > /etc/vpspanel/slipstream_domain
  sed -i "s|^ExecStart=.*|ExecStart=$(slipstream_exec 5355 "$d")|" /etc/systemd/system/slipstream.service
  systemctl daemon-reload; slipstream_route; systemctl enable slipstream >/dev/null 2>&1; systemctl restart slipstream
  ip=$(cat /etc/vpspanel/ip)
  echo; echo "Slipstream is live. Create these records at your domain provider:"
  echo "  NS record:  $d  ->  ns-$d"
  echo "  A  record:  ns-$d  ->  $ip"
}
slipstream_info() {
  local d ip; d=$(cat /etc/vpspanel/slipstream_domain 2>/dev/null); ip=$(cat /etc/vpspanel/ip 2>/dev/null)
  [ -z "$d" ] && { echo "Set the NS domain first (option 2)."; return; }
  echo "Client: slipstream-client v0.1.1 (same GitHub release as the server)."
  echo "  via public resolver:  slipstream-client --resolver 1.1.1.1 --domain $d"
  echo "  direct (faster, bbr): slipstream-client --congestion-control=bbr --resolver $ip:53 --domain $d"
  echo "The client opens a local TCP port (default 5201). The tunnel ends at SSH on this server:"
  echo "  ssh USER@127.0.0.1 -p 5201    (USER = an SSH account from menu 1)"
  echo "NOTE: Slipstream has no user accounts: anyone who knows the domain can use the tunnel."
}
slipstream_remove() {
  systemctl disable --now slipstream >/dev/null 2>&1
  rm -f /etc/systemd/system/slipstream.service /usr/local/bin/slipstream-server /etc/sysctl.d/99-slipstream.conf /etc/vpspanel/slipstream_domain
  systemctl daemon-reload; slipstream_route; sysctl --system >/dev/null 2>&1
  echo "Slipstream removed (its DNS route is gone; DNSTT keeps UDP 53)."
}
slipstream_menu() {
  local a d
  while true; do
    scr; ui_title "SLIPSTREAM (DNS TUNNEL, UDP 53)"
    d=$(cat /etc/vpspanel/slipstream_domain 2>/dev/null); d=${d:-not set}
    echo -e " ${C}NS domain :${N} $d"
    echo -e " ${C}Service   :${N} $(st slipstream)"
    echo -e " ${C}Target    :${N} 127.0.0.1:22 (SSH; accounts from menu 1)"
    ui_menu "1|Install / repair" "2|Set NS domain + show records" "3|Show client connection info" "4|Restart service" "5|Uninstall Slipstream"; read -rp "> " a
    case $a in
      x|X) return;;
      1) slipstream_install && echo "Installed."; pause;;
      2) slipstream_install || { pause; continue; }; slipstream_set_domain; pause;;
      3) slipstream_info; pause;;
      4) systemctl restart slipstream 2>/dev/null; echo Done; pause;;
      5) slipstream_remove; pause; return;;
    esac
  done
}

# ---------- 19 ANYTLS (sing-box) ----------
sb_install() {
  command -v sing-box >/dev/null 2>&1 && systemctl cat sing-box >/dev/null 2>&1 && return 0
  echo "Installing sing-box..."
  local arch ver url; arch=$(uname -m)
  case $arch in x86_64) arch=amd64;; aarch64|arm64) arch=arm64;; *) echo "Unsupported arch: $arch"; return 1;; esac
  ver=$(curl -fsSL https://api.github.com/repos/SagerNet/sing-box/releases/latest | jq -r '.tag_name // empty' | sed 's/^v//')
  ver=${ver:-1.12.12}
  url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"
  curl -fsSL "$url" -o /tmp/sb.tgz || { echo "sing-box download failed"; return 1; }
  tar -xzf /tmp/sb.tgz -C /tmp || { rm -f /tmp/sb.tgz; return 1; }
  install -m 755 "/tmp/sing-box-${ver}-linux-${arch}/sing-box" /usr/local/bin/sing-box
  rm -rf /tmp/sb.tgz "/tmp/sing-box-${ver}-linux-${arch}"
  mkdir -p /etc/sing-box
  cat > /etc/systemd/system/sing-box.service <<'EOT'
[Unit]
Description=sing-box service (vpspanel)
After=network.target nss-lookup.target
[Service]
ExecStart=/usr/local/bin/sing-box run -c /etc/sing-box/config.json
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
[Install]
WantedBy=multi-user.target
EOT
  systemctl daemon-reload
}
any_write() {
  mkdir -p /etc/sing-box
  touch /etc/vpspanel/any_users
  jq -n --rawfile u /etc/vpspanel/any_users '{log:{level:"warn"},inbounds:[{type:"anytls",listen:"::",listen_port:8444,users:([$u|split("\n")[]|select(length>0)|split(" ")|{name:.[0],password:.[1]}]),tls:{enabled:true,certificate_path:"/etc/vpspanel/cert.pem",key_path:"/etc/vpspanel/key.pem"}}],outbounds:[{type:"direct"}]}' > /etc/sing-box/config.json
  systemctl enable sing-box >/dev/null 2>&1; systemctl restart sing-box
}
any_link() { echo "anytls://$2@$IP:8444?sni=$IP&insecure=$INSEC#$1"; }
any_add() {
  sb_install || { pause; return; }
  local n p d
  if [ -n "$1" ]; then n=$1; d=""; else read -rp "Username: " n; [ -z "$n" ] && return; read -rp "Days valid [30]: " d; d=${d:-30}; lim_ask any; fi
  p=$(uuidgen); echo "$n $p" >> /etc/vpspanel/any_users; [ -n "$d" ] && exp_set any "$n" "$(date -d "+$d days" +%F)"; [ -z "$1" ] && lim_set any "$n" "$LIM_CONN" "$LIM_GB"; any_write
  systemctl is-active --quiet sing-box || echo "WARNING: sing-box failed to start. Check: journalctl -u sing-box"
  any_link "$n" "$p"; pause
}
any_menu() { uf_manage "ANYTLS (TCP 8444)" /etc/vpspanel/any_users any_write any_link any_add sing-box any; }

# ---------- 20 MIERU (mita server, TCP 20123 / UDP 20200-20210) ----------
MITA_VER=3.40.0
mita_write() { # rebuild the full mita config from mita_users (+ GB quotas from limits.db) and load it
  local u p q exp days mb users='[]'
  while read -r u p; do
    [ -n "$u" ] || continue
    q=$(lim_get mieru "$u" | awk '{print $2}'); q=${q:-0}
    if [ "$q" -gt 0 ]; then
      exp=$(awk -v u="$u" '$1=="mieru" && $2==u{print $3}' /etc/vpspanel/expiry.db 2>/dev/null | tail -1)
      if [ -n "$exp" ]; then days=$(( ( $(date -d "$exp" +%s) - $(date +%s) ) / 86400 )); [ $days -lt 1 ] && days=1; else days=365; fi
      users=$(jq --arg n "$u" --arg p "$p" --argjson d "$days" --argjson m "$((q*1024))" '. += [{"name":$n,"password":$p,"quotas":[{"days":$d,"megabytes":$m}]}]' <<<"$users")
    else
      users=$(jq --arg n "$u" --arg p "$p" '. += [{"name":$n,"password":$p}]' <<<"$users")
    fi
  done < /etc/vpspanel/mita_users
  jq -n --argjson u "$users" '{portBindings:[{port:20123,protocol:"TCP"},{portRange:"20200-20210",protocol:"UDP"}],loggingLevel:"INFO",mtu:1400,dns:{dualStack:"PREFER_IPv4"},users:$u}' > /etc/vpspanel/mita.json
  systemctl enable mita >/dev/null 2>&1 || true
  systemctl is-active --quiet mita || { systemctl start mita; sleep 1; }
  mita replace config /etc/vpspanel/mita.json
  if mita status 2>/dev/null | grep -qi RUNNING; then mita reload; else mita start; fi
}
mita_link() { echo "Server: $IP | TCP port: 20123 | UDP ports: 20200-20210 | User: $1 | Password: $2"; }
mita_add() {
  if ! command -v mita >/dev/null; then
    echo "Installing mita (Mieru server) v$MITA_VER..."
    local arch deb; arch=$(dpkg --print-architecture 2>/dev/null)
    case $arch in amd64|arm64) ;; *) echo "Unsupported architecture: $arch"; pause; return;; esac
    deb=mita_${MITA_VER}_$arch.deb
    curl -fsSL -o /tmp/$deb https://github.com/enfein/mieru/releases/download/v$MITA_VER/$deb || { echo "Download failed"; pause; return; }
    curl -fsSL -o /tmp/$deb.sha256.txt https://github.com/enfein/mieru/releases/download/v$MITA_VER/$deb.sha256.txt || { echo "Checksum download failed"; pause; return; }
    ( cd /tmp && sha256sum -c $deb.sha256.txt ) || { echo "Checksum mismatch, aborting."; rm -f /tmp/$deb*; pause; return; }
    dpkg -i /tmp/$deb || { echo "dpkg install failed"; pause; return; }
    rm -f /tmp/$deb /tmp/$deb.sha256.txt
    timedatectl set-ntp true 2>/dev/null || true  # mieru keys are time-based; server clock must be synced
  fi
  ufw allow 20123/tcp comment 'mieru' >/dev/null 2>&1; ufw allow 20200:20210/udp comment 'mieru' >/dev/null 2>&1
  local n p d
  if [ -n "$1" ]; then n=$1; d=""; else read -rp "Username: " n; [ -z "$n" ] && return; read -rp "Days valid [30]: " d; d=${d:-30}; lim_ask mieru; fi
  p=$(uuidgen); echo "$n $p" >> /etc/vpspanel/mita_users
  [ -n "$d" ] && exp_set mieru "$n" "$(date -d "+$d days" +%F)"
  [ -z "$1" ] && lim_set mieru "$n" "$LIM_CONN" "$LIM_GB"
  mita_write
  mita_link "$n" "$p"; pause
}
mieru_menu() { uf_manage "MIERU (TCP 20123 / UDP 20200-20210)" /etc/vpspanel/mita_users mita_write mita_link mita_add mita mieru; }

# ---------- 13 UDP CUSTOM (UDPGW for SSH apps) ----------
udpc_menu() {
  scr; echo -e "${Y}== UDP CUSTOM (badvpn-udpgw, ports 7100-7900) ==${N}"
  if [ ! -x /usr/local/bin/badvpn-udpgw ]; then
    echo "Building badvpn-udpgw 1.999.130 from source (github.com/ambrop72/badvpn)..."
    apt-get -o DPkg::Lock::Timeout=300 update -y >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y build-essential cmake git >/dev/null || { echo "Could not install build tools"; pause; return; }
    rm -rf /tmp/badvpn
    git clone -q --depth 1 --branch 1.999.130 https://github.com/ambrop72/badvpn.git /tmp/badvpn \
      && mkdir /tmp/badvpn/build && cd /tmp/badvpn/build \
      && cmake .. -DBUILD_NOTHING_BY_DEFAULT=1 -DBUILD_UDPGW=1 >/dev/null \
      && make -j"$(nproc)" >/dev/null \
      && install -m 755 udpgw/badvpn-udpgw /usr/local/bin/badvpn-udpgw \
      || { echo "Build failed"; cd /; pause; return; }
    cd /; rm -rf /tmp/badvpn
  fi
  cat > /etc/systemd/system/udpgw.service <<EOC
[Unit]
Description=badvpn udpgw
After=network.target
[Service]
ExecStart=/usr/local/bin/badvpn-udpgw --listen-addr 0.0.0.0:7300 --max-clients 500 --max-connections-for-client 20
User=nobody
Restart=always
[Install]
WantedBy=multi-user.target
EOC
  cat > /etc/systemd/system/udpgw-nat.service <<EOC
[Unit]
After=network.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/iptables -t nat -A PREROUTING -i $NIC -p tcp --dport 7100:7900 -j REDIRECT --to-ports 7300
ExecStop=/sbin/iptables -t nat -D PREROUTING -i $NIC -p tcp --dport 7100:7900 -j REDIRECT --to-ports 7300
[Install]
WantedBy=multi-user.target
EOC
  ufw allow 7100:7900/tcp >/dev/null 2>&1
  systemctl daemon-reload
  systemctl restart udpgw-nat 2>/dev/null; systemctl enable udpgw-nat >/dev/null 2>&1
  systemctl enable --now udpgw
  sleep 1; echo "Status: $(systemctl is-active udpgw)"
  echo "UDPGW ports: 7100-7900 (all forwarded to 7300). In your SSH tunnel app use UDPGW 127.0.0.1:7300 (or any port in 7100-7900) with the SSH users from menu 1."; pause
}

# ---------- 15 DNSTT (SlowDNS + FastDNS tuning + DNS Boost) ----------
dnstt_unit() { # name port mtu domain upstream nice
  cat > /etc/systemd/system/$1.service <<EOC
[Unit]
Description=DNSTT $1
After=network.target
[Service]
ExecStart=/usr/local/bin/dnstt-server -udp :$2 -mtu $3 -privkey-file /etc/slowdns/server.key $4 $5
Restart=always
Nice=$6
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOC
}
dnstt_write_all() { # nice for fast/boost
  local nice=${1:-0} ns fns bns
  ns=$(cat /etc/slowdns/ns); fns=$(cat /etc/slowdns/ns_fast); bns=$(cat /etc/slowdns/ns_boost)
  dnstt_unit slowdns 5300 512 "$ns" 127.0.0.1:22 0
  dnstt_unit fastdns 5353 1232 "$fns" 127.0.0.1:109 "$nice"
  dnstt_unit dnsboost 5354 1232 "$bns" 127.0.0.1:109 "$nice"
  local sld; sld=$(cat /etc/vpspanel/slipstream_domain 2>/dev/null)
  jq -n --arg a "$ns" --arg b "$sld" --arg c "$bns" '{($a):5300} + (if $b != "" then {($b):5355} else {} end) + (if ($c != "" and $c != $a and $c != $b) then {($c):5354} else {} end)' > /etc/slowdns/routes.json   # SlowDNS on 53/88 (+ Slipstream/Boost routes if set)
  cat > /etc/systemd/system/dnstt-router.service <<EOC
[Unit]
Description=DNSTT domain router (UDP 53, 88)
After=network.target
[Service]
Environment=ROUTER_PORTS=53,88
ExecStart=/usr/bin/python3 /usr/local/bin/dnstt-router.py
Restart=always
[Install]
WantedBy=multi-user.target
EOC
  cat > /etc/systemd/system/dnstt-doh.service <<EOC
[Unit]
Description=DNSTT direct DoH (8053) and DoT (853)
After=network.target dnstt-router.service
[Service]
Environment=UP_PORT=5353
Environment=DOT_PORT=853
Environment=DOH_PORT=8053
ExecStart=/usr/bin/python3 /usr/local/bin/dnstt-doh.py
Restart=always
[Install]
WantedBy=multi-user.target
EOC
  systemctl daemon-reload
  for u in slowdns fastdns dnsboost dnstt-router dnstt-doh; do systemctl enable $u >/dev/null 2>&1; systemctl restart $u; done
}
fast_on() {
  printf 'net.core.rmem_max=33554432\nnet.core.wmem_max=33554432\nnet.core.rmem_default=8388608\nnet.core.wmem_default=8388608\nnet.core.netdev_max_backlog=10000\n' > /etc/sysctl.d/98-dnstt-fast.conf
  sysctl -p /etc/sysctl.d/98-dnstt-fast.conf >/dev/null
  cat > /etc/systemd/system/dnstt-qos.service <<EOC
[Unit]
After=network.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/iptables -t mangle -A OUTPUT -p udp --sport 53 -j DSCP --set-dscp-class EF
ExecStop=/sbin/iptables -t mangle -D OUTPUT -p udp --sport 53 -j DSCP --set-dscp-class EF
[Install]
WantedBy=multi-user.target
EOC
  systemctl daemon-reload; systemctl enable --now dnstt-qos >/dev/null 2>&1
  echo on > /etc/slowdns/fast; dnstt_write_all -5
}
fast_off() {
  rm -f /etc/sysctl.d/98-dnstt-fast.conf; systemctl disable --now dnstt-qos >/dev/null 2>&1
  echo off > /etc/slowdns/fast; dnstt_write_all 0
}
dropbear_setup() {
  ensure_pkg dropbear-bin 2>/dev/null || ensure_pkg dropbear
  [ -x /usr/sbin/dropbear ] || ensure_pkg dropbear
  grep -qx '/bin/false' /etc/shells || echo /bin/false >> /etc/shells
  # The packaged dropbear.service (default port 22, NO_START quirks) is not used: it conflicts with sshd and fails.
  systemctl disable --now dropbear >/dev/null 2>&1; systemctl mask dropbear >/dev/null 2>&1
  mkdir -p /etc/dropbear
  [ -s /etc/dropbear/dropbear_ed25519_host_key ] || dropbearkey -t ed25519 -f /etc/dropbear/dropbear_ed25519_host_key >/dev/null 2>&1
  [ -s /etc/dropbear/dropbear_ecdsa_host_key ] || dropbearkey -t ecdsa -f /etc/dropbear/dropbear_ecdsa_host_key >/dev/null 2>&1
  [ -s /etc/dropbear/dropbear_rsa_host_key ] || dropbearkey -t rsa -s 2048 -f /etc/dropbear/dropbear_rsa_host_key >/dev/null 2>&1
  cat > /etc/systemd/system/dropbear-dnstt.service <<'DBU'
[Unit]
Description=Dropbear SSH backend for DNSTT (127.0.0.1:109)
After=network.target
[Service]
ExecStart=/usr/sbin/dropbear -F -E -R -p 127.0.0.1:109
Restart=always
RestartSec=2
[Install]
WantedBy=multi-user.target
DBU
  systemctl daemon-reload
  systemctl stop dropbear-dnstt >/dev/null 2>&1
  if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -q '[:.]109$'; then
    echo "WARNING: something else is already listening on port 109:"; ss -tlnp 2>/dev/null | grep '[:.]109 '
  fi
  systemctl enable dropbear-dnstt >/dev/null 2>&1
  if ! systemctl restart dropbear-dnstt; then
    echo "WARNING: Dropbear did not start. Last log lines (script continues):"
    journalctl -u dropbear-dnstt --no-pager -n 20 2>/dev/null
  elif ! ss -tlnH 2>/dev/null | awk '{print $4}' | grep -q '127.0.0.1:109$'; then
    echo "WARNING: Dropbear is running but not listening on 127.0.0.1:109"; journalctl -u dropbear-dnstt --no-pager -n 10 2>/dev/null
  else
    echo "Dropbear OK on 127.0.0.1:109"
  fi
  return 0
}
write_dnstt_py() {
  cat > /usr/local/bin/dnstt-router.py <<'PYEOF'
#!/usr/bin/env python3
# DNS router: receives DNS queries on several UDP ports and forwards each one
# to the dnstt-server instance whose domain matches the query name.
import asyncio, json, os

CONF = os.environ.get("ROUTER_CONF", "/etc/slowdns/routes.json")  # {"domain": backend_port}
PORTS = [int(p) for p in os.environ.get("ROUTER_PORTS", "53,88").split(",")]
HOST = "127.0.0.1"


def qname(data):
    try:
        i, labels = 12, []
        while True:
            n = data[i]
            if n == 0:
                break
            if n & 0xC0:
                return None
            labels.append(data[i + 1:i + 1 + n].decode("ascii", "ignore").lower())
            i += 1 + n
        return ".".join(labels)
    except Exception:
        return None


def pick(routes, name):
    if not name:
        return None
    for dom, port in routes.items():
        if name == dom or name.endswith("." + dom):
            return port
    return None


class Router(asyncio.DatagramProtocol):
    def __init__(self, routes):
        self.routes = routes

    def connection_made(self, transport):
        self.t = transport

    def datagram_received(self, data, addr):
        asyncio.ensure_future(self.handle(data, addr))

    async def handle(self, data, addr):
        port = pick(self.routes, qname(data))
        if port is None:
            return
        loop = asyncio.get_running_loop()
        fut = loop.create_future()

        class P(asyncio.DatagramProtocol):
            def datagram_received(s, d, a):
                if not fut.done():
                    fut.set_result(d)

            def error_received(s, e):
                if not fut.done():
                    fut.set_result(None)

        tr, _ = await loop.create_datagram_endpoint(P, remote_addr=(HOST, port))
        try:
            tr.sendto(data)
            r = await asyncio.wait_for(fut, 5)
            if r:
                self.t.sendto(r, addr)
        except Exception:
            pass
        finally:
            tr.close()


async def main():
    with open(CONF) as f:
        routes = {k.lower().strip("."): int(v) for k, v in json.load(f).items()}
    loop = asyncio.get_running_loop()
    for p in PORTS:
        await loop.create_datagram_endpoint(lambda: Router(routes), local_addr=("0.0.0.0", p))
    await asyncio.Event().wait()


asyncio.run(main())
PYEOF
  cat > /usr/local/bin/dnstt-doh.py <<'PYEOF'
#!/usr/bin/env python3
# Direct DoT (TCP/TLS) and DoH (HTTPS, HTTP/1.1) front end. Every DNS message is
# forwarded over UDP to the local DNS router.
import asyncio, base64, os, ssl, struct

UP = ("127.0.0.1", int(os.environ.get("UP_PORT", "53")))
CERT = os.environ.get("TLS_CERT", "/etc/vpspanel/cert.pem")
KEY = os.environ.get("TLS_KEY", "/etc/vpspanel/key.pem")
DOT_PORT = int(os.environ.get("DOT_PORT", "853"))
DOH_PORT = int(os.environ.get("DOH_PORT", "8053"))


async def query(msg):
    loop = asyncio.get_running_loop()
    fut = loop.create_future()

    class P(asyncio.DatagramProtocol):
        def datagram_received(s, d, a):
            if not fut.done():
                fut.set_result(d)

        def error_received(s, e):
            if not fut.done():
                fut.set_result(None)

    tr, _ = await loop.create_datagram_endpoint(P, remote_addr=UP)
    try:
        tr.sendto(msg)
        return await asyncio.wait_for(fut, 5)
    except Exception:
        return None
    finally:
        tr.close()


async def dot(reader, writer):
    lock = asyncio.Lock()

    async def one(msg):
        r = await query(msg)
        if r:
            async with lock:
                writer.write(struct.pack(">H", len(r)) + r)
                await writer.drain()

    try:
        while True:
            n = struct.unpack(">H", await asyncio.wait_for(reader.readexactly(2), 60))[0]
            msg = await reader.readexactly(n)
            asyncio.ensure_future(one(msg))
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


def resp(code, body=b"", ctype="text/plain"):
    reason = {200: "OK", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed", 502: "Bad Gateway"}[code]
    return (f"HTTP/1.1 {code} {reason}\r\nContent-Type: {ctype}\r\nContent-Length: {len(body)}\r\n"
            f"Cache-Control: no-store\r\nConnection: keep-alive\r\n\r\n").encode() + body


async def doh(reader, writer):
    try:
        while True:
            head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 60)
            lines = head.decode("latin1").split("\r\n")
            method, target, _ = lines[0].split(" ", 2)
            hdrs = {}
            for l in lines[1:]:
                if ":" in l:
                    k, v = l.split(":", 1)
                    hdrs[k.strip().lower()] = v.strip()
            body = b""
            if "content-length" in hdrs:
                body = await reader.readexactly(int(hdrs["content-length"]))
            path, _, qs = target.partition("?")
            if path != "/dns-query":
                writer.write(resp(404, b"not found\n"))
            elif method == "POST":
                msg = body
            elif method == "GET":
                msg = None
                for kv in qs.split("&"):
                    if kv.startswith("dns="):
                        s = kv[4:]
                        msg = base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))
                if msg is None:
                    writer.write(resp(400, b"missing dns\n"))
                    await writer.drain()
                    continue
            else:
                writer.write(resp(405))
                await writer.drain()
                continue
            if path == "/dns-query" and method in ("POST", "GET"):
                r = await query(msg)
                writer.write(resp(200, r, "application/dns-message") if r else resp(502, b"upstream timeout\n"))
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass


async def main():
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(CERT, KEY)
    ctx.set_alpn_protocols(["http/1.1"])
    ctx2 = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx2.load_cert_chain(CERT, KEY)
    await asyncio.start_server(dot, "0.0.0.0", DOT_PORT, ssl=ctx2)
    await asyncio.start_server(doh, "0.0.0.0", DOH_PORT, ssl=ctx)
    await asyncio.Event().wait()


asyncio.run(main())
PYEOF
  chmod 755 /usr/local/bin/dnstt-router.py /usr/local/bin/dnstt-doh.py
}
dnstt_build() { # builds /usr/local/bin/dnstt-server, prints why on failure
  [ -x /usr/local/bin/dnstt-server ] && return 0
  local log=/var/log/vpspanel-dnstt-build.log arch ga
  : > "$log"; echo "Building dnstt-server (a few minutes; log: $log)..."
  export HOME=${HOME:-/root} GOPATH=/tmp/gopath GOBIN=/usr/local/bin PATH="$PATH:/usr/local/go/bin"
  if ! command -v go >/dev/null; then
    apt-get -o DPkg::Lock::Timeout=300 update -y >>"$log" 2>&1
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y golang-go git >>"$log" 2>&1
  fi
  if ! command -v go >/dev/null; then
    echo "apt could not install Go, downloading the official Go toolchain..."
    arch=$(uname -m); case $arch in x86_64) ga=amd64;; aarch64) ga=arm64;; *) ga=$arch;; esac
    curl -fsSL "https://go.dev/dl/go1.22.12.linux-$ga.tar.gz" -o /tmp/go.tgz >>"$log" 2>&1 && tar -C /usr/local -xzf /tmp/go.tgz >>"$log" 2>&1
  fi
  command -v go >/dev/null || { echo "DNSTT: Go is not available. Last log lines:"; tail -n 15 "$log"; return 1; }
  go version
  go install www.bamsoftware.com/git/dnstt.git/dnstt-server@latest >>"$log" 2>&1
  if [ ! -x /usr/local/bin/dnstt-server ]; then
    echo "go install failed, trying a direct git clone..."
    rm -rf /tmp/dnstt-src; command -v git >/dev/null || DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y git >>"$log" 2>&1
    git clone https://www.bamsoftware.com/git/dnstt.git /tmp/dnstt-src >>"$log" 2>&1 && (cd /tmp/dnstt-src/dnstt-server && go build -o /usr/local/bin/dnstt-server . >>"$log" 2>&1)
  fi
  [ -x /usr/local/bin/dnstt-server ] || { echo "DNSTT: build FAILED. Last log lines:"; tail -n 20 "$log"; return 1; }
  echo "dnstt-server built."
}
dnstt_install() {
  local old parent ns fns bns x
  old=$(cat /etc/slowdns/ns 2>/dev/null)
  echo "DNSTT suite uses ONE NS domain for all three modes. Needs an A record (ns1.yourdomain -> $(cat /etc/vpspanel/ip)) and one NS record (e.g. dns -> ns1.yourdomain)."
  if [ -n "$AUTO" ]; then ns=${DNSTT_NS:-${old:-dns.example.com}}
  else read -rp "NS domain [${old:-dns.example.com}]: " ns; ns=${ns:-$old}; fi
  [ -z "$ns" ] && return 1
  parent=${ns#*.}; fns=$ns; bns=${BOOST_NS:-$ns}
  dnstt_build || return 1
  mkdir -p /etc/slowdns; cd /etc/slowdns || return 1
  [ -f server.key ] || dnstt-server -gen-key -privkey-file server.key -pubkey-file server.pub
  echo "$ns" > ns; echo "$fns" > ns_fast; echo "$bns" > ns_boost
  if [ -f /etc/systemd/resolved.conf ]; then mkdir -p /etc/systemd/resolved.conf.d; printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/nostub.conf; systemctl restart systemd-resolved; fi
  for x in 53/udp 88/udp 5300/udp 5353/udp 5354/udp 853/tcp 8053/tcp; do ufw allow $x comment 'dnstt' >/dev/null 2>&1; done
  write_dnstt_py
  dropbear_setup
  fast_on
  dns_boost_apply
  echo "DNSTT suite installed: SlowDNS + FastDNS + DNSBoost, direct DoH/DoT, Dropbear on 127.0.0.1:109."
  [ "$bns" != "$ns" ] && { echo "DNS BOOST uses its own domain $bns - it needs one more record:"; echo "  NS record:  $bns  ->  ns1.$parent"; }
}
dnstt_account() {
  local u p d exp host ip key ns fns bns r lat
  read -rp "Username [test1]: " u; u=${u:-test1}
  read -rp "Password [random]: " p; p=${p:-$(( RANDOM % 900000 + 100000 ))}
  read -rp "Days valid [30]: " d; d=${d:-30}
  lim_ask ssh
  exp=$(date -d "+$d days" +%F)
  if id "$u" >/dev/null 2>&1; then usermod -e "$exp" "$u"; else useradd -M -s /bin/false -e "$exp" "$u"; fi
  ssh_setpw "$u" "$p"
  lim_set ssh "$u" "$LIM_CONN" "$LIM_GB"; ssh_connlimit_apply "$u" "$LIM_CONN"
  ssh_pw_ensure
  host=$(cat /etc/vpspanel/host); ip=$(cat /etc/vpspanel/ip); key=$(tr -d '\n' < /etc/slowdns/server.pub)
  ns=$(cat /etc/slowdns/ns); fns=$(cat /etc/slowdns/ns_fast); bns=$(cat /etc/slowdns/ns_boost)
  lat=""; for r in 94.140.14.14 208.67.222.222 64.6.64.6; do
    t=$(ping -c1 -W1 $r 2>/dev/null | sed -n 's/.*time=\([0-9.]*\) ms/\1/p')
    if [ -n "$t" ]; then lat="$lat $r(${t%%.*}ms)"; else lat="$lat $r(n/a)"; fi; done
  echo -e "${C}┏━━ DNSTT SUITE ACCOUNT (SLOWDNS / FASTDNS / DNSBOOST) ━━┓${N}"
  echo " Username         : $u"
  echo " Password         : $p"
  echo " Expiry Date      : $exp (${d}d)"
  echo " Server IP / Host : $ip  |  $host"
  echo " Public Key (Hex) : $key"
  echo -e "${C}┣━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┫${N}"
  echo " 1) SLOWDNS (Safe / Carrier Compatible):"
  echo "    NS Domain : $ns  UDP : 53, 88, 5300  MTU : 512  [OpenSSH Standard (127.0.0.1:22)]"
  echo " 2) FASTDNS (High-Speed EDNS0 + Direct DoH / DoT):"
  echo "    NS Domain : $fns  UDP : $ip:5353 (direct)  MTU : 1232  [Dropbear Turbo (127.0.0.1:109)]"
  echo "    Direct DoH: https://$host:8053/dns-query   DoT : $host:853"
  echo " 3) DNSBOOST (Kernel 32MB + QoS EF + Turbo Engine):"
  echo "    NS Domain : $bns  UDP : $ip:5354 (direct)  MTU : 1232  [Dropbear Turbo (127.0.0.1:109)]"
  echo "    Resolvers :$lat"
  echo " Note: all 3 modes use the same NS domain. Port 53/88 always reaches SlowDNS; FastDNS/DNSBoost"
  echo "       are reached on their own UDP port (set DNS server = $ip:5353 or :5354) or FastDNS via DoH/DoT."
  echo -e "${C}┣━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┫${N}"
  echo " HTTP Custom / DarkTunnel / ZIVPN / HTTP Injector Setup:"
  echo " - Mode      : SlowDNS / DNSTT (SSH Direct + SlowDNS)"
  echo " - DNS IP    : 1.1.1.1 (or 8.8.8.8)"
  echo " - Name Server (NS) : $ns   "
  echo " - Public Key       : $key"
  echo " - SSH User / Pass  : $u / $p"
  echo -e "${C}┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━┛${N}"
}
dnstt_doh() {
  local ns key; ns=$(cat /etc/slowdns/ns); key=$(cat /etc/slowdns/server.pub)
  { echo "DNSTT client setup (DoH / DoT / UDP)"; echo "NS domain  : $ns"; echo "Public key : $key"; echo
    echo "Public-resolver DoH/DoT queries reach this server on UDP 53 and are answered by SlowDNS (SSH 22). The direct DoH/DoT endpoints below use FastDNS (Dropbear)."
    echo "Save the public key to a file on the client (server.pub), then run ONE of:"; echo
    echo "# DoH (encrypted, HTTPS)"
    echo "dnstt-client -doh https://dns.google/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -doh https://cloudflare-dns.com/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -doh https://dns.quad9.net/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"; echo
    echo "# DoT (encrypted, TLS port 853)"
    echo "dnstt-client -dot dns.google:853 -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -dot cloudflare-dns.com:853 -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -dot dns.quad9.net:853 -pubkey-file server.pub $ns 127.0.0.1:7000"; echo
    echo "# Direct to this server (no public resolver; needs a real certificate for the domain)"
    echo "dnstt-client -doh https://$(cat /etc/vpspanel/host):8053/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -dot $(cat /etc/vpspanel/host):853 -pubkey-file server.pub $ns 127.0.0.1:7000"; echo
    echo "# Plain UDP (not encrypted, easiest to detect)"
    echo "dnstt-client -udp 8.8.8.8:53 -pubkey-file server.pub $ns 127.0.0.1:7000"; echo
    echo "127.0.0.1:7000 then forwards to this server's SSH (port 22): log in with an SSH user from menu 1."
    echo "In phone apps (SlowDNS/DNSTT apps): set NS domain + public key above, and choose DoH or DoT as the DNS type with one of the resolvers."
  } | tee /root/dnstt-client-info.txt
  echo; echo "Saved to /root/dnstt-client-info.txt"
  read -rp "Also build dnstt-client on this server for testing? (y/N): " yn
  [ "$yn" = y ] && { GOBIN=/usr/local/bin GOPATH=/tmp/gopath go install www.bamsoftware.com/git/dnstt.git/dnstt-client@latest && echo "dnstt-client installed in /usr/local/bin"; }
  pause
}
dnstt_menu() {
  scr; ui_title "DNSTT SUITE (SlowDNS / FastDNS / DNSBoost)"
  if ! systemctl cat dnstt-router >/dev/null 2>&1; then
    echo "Suite not installed yet. Install all together?"; read -rp "(y/N): " yn; [ "$yn" = y ] || return
    dnstt_install || { pause; return; }
  fi
  local u
  for u in slowdns fastdns dnsboost dnstt-router dnstt-doh dropbear-dnstt; do printf "%-14s %s\n" "$u" "$(systemctl is-active $u 2>/dev/null)"; done
  echo "Fast mode: $(cat /etc/slowdns/fast 2>/dev/null || echo off)   NS (shared by all modes): $(cat /etc/slowdns/ns)"
  ui_menu "1|Create account" "2|Fast mode ON" "3|Fast mode OFF" "4|Re-apply DNS Boost" "5|Change NS domain" "6|DoH / DoT client setup" "7|List / manage users"; read -rp "> " a
  case $a in
    1) dnstt_account; pause;;
    2) fast_on; echo "Fast mode ON"; pause;;
    3) fast_off; echo "Fast mode OFF"; pause;;
    4) dns_boost;;
    5) dnstt_install; pause;;
    6) dnstt_doh;;
    7) ssh_menu;;
  esac
}

# ---------- 16 ONLINE USERS ----------
online_users() {
  scr; echo -e "${Y}== SSH sessions ==${N}"; ps -eo args | grep '^sshd: ' | grep -v -e '\[priv\]' -e '\[listener\]' -e grep
  echo -e "${Y}== WireGuard (handshake < 3 min) ==${N}"
  wg show wg0 latest-handshakes 2>/dev/null | awk -v n="$(date +%s)" '$2>0 && n-$2<180{print $1}'
  echo -e "${Y}== OpenVPN ==${N}"; grep '^CLIENT_LIST' /var/log/openvpn-status.log 2>/dev/null | cut -d, -f2,3
  pause
}

# ---------- 17 USAGE ----------
usage_menu() {
  scr; ensure_pkg vnstat >/dev/null 2>&1; echo -e "${Y}== Traffic (vnstat) ==${N}"; vnstat 2>/dev/null || echo "vnstat is collecting data, check later"
  echo -e "${Y}== WireGuard per peer ==${N}"; wg show wg0 transfer 2>/dev/null; pause
}

# ---------- DNS BOOST ----------
dns_boost_apply() {
  mkdir -p /etc/systemd/resolved.conf.d
  printf '[Resolve]\nDNS=1.1.1.1 8.8.8.8 9.9.9.9\nCache=yes\n' > /etc/systemd/resolved.conf.d/boost.conf
  systemctl restart systemd-resolved
  grep -q bbr /etc/sysctl.d/99-vpspanel.conf || printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >> /etc/sysctl.d/99-vpspanel.conf
  sysctl -p /etc/sysctl.d/99-vpspanel.conf >/dev/null
}
dns_boost() {
  dns_boost_apply
  echo "DNS set to 1.1.1.1 / 8.8.8.8 / 9.9.9.9 with cache, BBR enabled ($(sysctl -n net.ipv4.tcp_congestion_control))"; pause
}

# ---------- 8 TOOLS ----------
get_cert() {
  read -rp "Domain (A record must point to $(cat /etc/vpspanel/ip)): " d; d=$(echo "$d" | tr -d ' ' | tr 'A-Z' 'a-z'); [ -z "$d" ] && return
  ufw allow 80/tcp >/dev/null 2>&1; ufw allow 443/tcp >/dev/null 2>&1
  ensure_pkg certbot
  systemctl stop sshws xray 2>/dev/null
  if certbot certonly --standalone -d "$d" --register-unsafely-without-email --agree-tos -n; then
    cp /etc/letsencrypt/live/$d/fullchain.pem /etc/vpspanel/cert.pem; cp /etc/letsencrypt/live/$d/privkey.pem /etc/vpspanel/key.pem; chmod 644 /etc/vpspanel/key.pem
    echo "$d" > /etc/vpspanel/host; echo 1 > /etc/vpspanel/realcert
    echo "0 3 1 * * root /usr/local/bin/vpspanel-certrenew" > /etc/cron.d/vpspanel-cert
    for u in hysteria-server sing-box dnstt-doh; do systemctl cat $u >/dev/null 2>&1 && systemctl restart $u; done
    echo "Certificate installed for $d. Links created from now on use the domain. Existing Trojan/Hysteria/AnyTLS links need allowInsecure turned off or re-creating."
  else
    echo "Failed. Check the provider's cloud firewall for TCP 80/443 and the DNS A record."
  fi
  systemctl start xray 2>/dev/null; systemctl start sshws 2>/dev/null
  pause
}

fw_allow() { # port/proto: add only if no identical rule exists yet
  if ufw show added 2>/dev/null | grep -Eq "^ufw allow $1( |$)"; then echo "  skip $1 (already open)"; else ufw allow "$1" comment "${2:-vpspanel}" >/dev/null 2>&1 && echo "  opened $1"; fi
}
open_all_ports() {
  command -v ufw >/dev/null 2>&1 || { apt-get install -y ufw >/dev/null 2>&1; }
  local sp x
  # SSH first, so enabling the firewall can never lock us out
  for sp in 22 $(ss -tlnp 2>/dev/null | awk '/sshd/{n=split($4,a,":"); print a[n]}' | sort -u); do fw_allow ${sp}/tcp ssh; done
  for x in 80/tcp 443/tcp 8080/tcp 8880/tcp 8444/tcp 7100:7900/tcp 7300/tcp 853/tcp 8053/tcp 20123/tcp 8443/tcp 8445/tcp \
           51820/udp 1194/udp 8443/udp 53/udp 88/udp 5300/udp 5353/udp 5354/udp 5667/udp 6000:8442/udp 8444:8445/udp 8447:19999/udp 20200:20210/udp 8446/udp; do
    fw_allow $x
  done
  systemctl cat zivpn >/dev/null 2>&1 && zivpn_range_enable
  ufw --force enable >/dev/null 2>&1
  echo -e "${G}All panel ports opened on this server's firewall (ufw).${N}"
  echo "SSH kept open. NOTE: a cloud firewall in your VPS provider panel is separate; open the same ports there."
  ufw status | head -50
}

install_missing() {
  local a k n=0 list=""
  echo -e "${Y}== Install a protocol that shows NOT INSTALLED ==${N}"
  chk() { # menu-number label unit-or-file
    if { [ "${3:0:1}" = / ] && [ -e "$3" ]; } || { [ "${3:0:1}" != / ] && systemctl cat "$3" >/dev/null 2>&1; }; then printf "  %-3s %-12s installed\n" "$1" "$2"
    else printf "  %-3s %-12s NOT INSTALLED\n" "$1" "$2"; list="$list $1"; fi
  }
  chk 7 ZIVPN zivpn; chk 13 "UDP CUSTOM" udpgw; chk 14 OPENVPN openvpn-server@server
  chk 15 DNSTT dnstt-router; chk 18 "HYSTERIA V2" hysteria-server; chk 19 ANYTLS sing-box; chk 20 MIERU mita; chk 21 TUIC tuic; chk 22 SLIPSTREAM slipstream
  [ -z "$list" ] && { echo "Everything is installed."; pause; return; }
  read -rp "Menu number to install (x = back): " a
  case " $list " in *" $a "*) ;; *) return;; esac
  case $a in
    7) zivpn_menu;; 13) udpc_menu;; 14) ovpn_setup && echo "OpenVPN ready. Add clients from menu 14."; pause;;
    15) dnstt_install; pause;; 18) hy_add;; 19) any_add;; 20) mita_add;; 21) tuic_add;; 22) slipstream_install; pause;;
  esac
}
install_all() { # unattended: install + start everything that is missing
  AUTO=1; pause() { :; }
  echo "--- SSH"; ssh_pw_ensure
  echo "--- SSH WEBSOCKET (TCP 80)"
  if [ -f /usr/local/bin/sshws.py ] && systemctl is-active --quiet sshws && [ "$(jq -r '.inbounds[]|select(.tag=="vless").port' $XC 2>/dev/null)" != 80 ]; then echo "already installed"; else sshws_install || echo "SSH WebSocket install failed"; fi
  echo "--- SSWS (Shadowsocks WS, TCP 8880)"
  if jq -e '.inbounds[]|select(.tag=="ssws")' $XC >/dev/null 2>&1; then echo "already installed"
  else jq '.inbounds += [{"tag":"ssws","port":8880,"protocol":"shadowsocks","settings":{"clients":[],"network":"tcp,udp"},"streamSettings":{"network":"ws","wsSettings":{"path":"/ssws"}}}]' $XC > /tmp/x.json && mv /tmp/x.json $XC && systemctl restart xray && echo "SSWS ready on TCP 8880."; fi
  echo "--- VLESS (WS + WS-TLS TCP 443 + Reality TCP 8443)"
  vless_ensure_all && echo "VLESS (WS / WS+TLS / Reality) ready."
  echo "--- UDP CUSTOM (udpgw)"
  if [ -x /usr/local/bin/badvpn-udpgw ] && systemctl is-active --quiet udpgw; then echo "already installed"; else udpc_menu; fi
  echo "--- OPENVPN"
  if [ -f /etc/openvpn/server/server.conf ] && systemctl is-active --quiet openvpn-server@server; then echo "already installed"; else ovpn_setup || echo "OpenVPN install failed"; fi
  echo "--- ZIVPN (UDP 5667 + auto range 6000-19999)"
  if systemctl cat zivpn >/dev/null 2>&1; then echo "already installed"; zivpn_range_enable; else zivpn_menu; fi
  echo "--- HYSTERIA V2 (UDP 8443)"
  ufw allow 8443/udp comment 'hysteria2' >/dev/null 2>&1
  if [ -x /usr/local/bin/hysteria ] && [ -s /etc/vpspanel/hy_users ]; then echo "already installed"; else hy_add default; fi
  echo "--- ANYTLS"
  if command -v sing-box >/dev/null && systemctl cat sing-box >/dev/null 2>&1 && [ -s /etc/vpspanel/any_users ]; then echo "already installed"; else any_add default; fi
  echo "--- DNSTT SUITE"
  if [ -f /etc/slowdns/ns_boost ] && systemctl cat slowdns >/dev/null 2>&1 && systemctl cat dnstt-router >/dev/null 2>&1 && systemctl cat dropbear-dnstt >/dev/null 2>&1; then echo "already installed"
  else
    dnstt_install || { echo "DNSTT install failed, retrying once..."; sleep 5; dnstt_install || echo "DNSTT FAILED: see the messages above and /var/log/vpspanel-dnstt-build.log. Retry later from menu 15."; }
  fi
  echo "--- MIERU (mita, TCP 20123 / UDP 20200-20210)"
  if command -v mita >/dev/null && [ -s /etc/vpspanel/mita_users ]; then echo "already installed"; else mita_add default; fi
  echo "--- TUIC (QUIC, UDP 8446)"
  if [ -x /usr/local/bin/tuic-server ] && [ -s /etc/vpspanel/tuic_users ]; then echo "already installed"; else tuic_add default; fi
  echo "--- SLIPSTREAM (DNS tunnel, shares UDP 53 via the DNSTT router)"
  if [ -x /usr/local/bin/slipstream-server ]; then echo "already installed"; else slipstream_install || echo "Slipstream skipped; finish setup in menu 22 (needs its own NS domain)."; fi
  if [ -x /usr/local/bin/slipstream-server ] && [ ! -s /etc/vpspanel/slipstream_domain ]; then
    if [ -n "$SLIP_NS" ]; then slipstream_set_domain "$SLIP_NS"; else echo "Slipstream: no domain given; set it later in menu 22 > 2."; fi
  fi
  # make sure everything that exists is running
  local u
  for u in xray sshws wg-quick@wg0 udpgw openvpn-server@server zivpn zivpn-nat hysteria-server sing-box slowdns fastdns dnsboost dnstt-router dnstt-doh dropbear-dnstt mita tuic slipstream; do
    systemctl cat "$u" >/dev/null 2>&1 && ! systemctl is-active --quiet "$u" && systemctl restart "$u" >/dev/null 2>&1
  done
  if [ -s /etc/vpspanel/mita_users ] && command -v mita >/dev/null 2>&1; then
    mita status 2>/dev/null | grep -qi RUNNING || mita start >/dev/null 2>&1 || true
  fi
  sleep 2
  echo; echo "================ SERVICE STATUS ================"
  for u in xray ssh sshws wg-quick@wg0 udpgw openvpn-server@server zivpn hysteria-server sing-box slowdns fastdns dnsboost dnstt-router dnstt-doh dropbear-dnstt mita tuic slipstream; do printf "%-22s %s\n" "$u" "$(st $u)"; done
  [ -f /etc/slowdns/ns ] && [ "$(cat /etc/slowdns/ns)" = dns.example.com ] && echo "NOTE: DNSTT uses the placeholder domain dns.example.com. Set yours: menu > 15 > 5."
  echo "Default users created for Hysteria v2/AnyTLS/TUIC: 'default' (delete/rename in menu 18/19/21). Links:"
  [ -s /etc/vpspanel/hy_users ] && while read -r n p; do hy_link "$n" "$p"; done < /etc/vpspanel/hy_users
  [ -s /etc/vpspanel/any_users ] && while read -r n p; do any_link "$n" "$p"; done < /etc/vpspanel/any_users
  [ -s /etc/vpspanel/tuic_users ] && while read -r n p; do tuic_link "$n" "$p"; done < /etc/vpspanel/tuic_users
  return 0
}
base_run() { # repair | reinstall
  local f=/usr/local/share/vpspanel/install.sh
  if [ -f "$f" ]; then bash "$f" --"$1"
  else echo "Saved installer not found. Re-run your install command with --$1 at the end, e.g.:"; echo "  bash <(curl -fsSL YOUR_RAW_FILE_URL) --$1"; fi
  pause
}
tools_menu() {
  scr; echo -e "${Y}== TOOLS ==${N}"; echo "1) Speedtest  2) Restart all services  3) Open ALL panel ports (firewall)  4) Update panel packages  5) Get Let's Encrypt certificate  6) Repair base (keeps users)  7) Full reinstall of base (resets Xray users)  8) Install a missing protocol  x) Back"; read -rp "> " a
  case $a in
    1) ensure_pkg speedtest-cli; speedtest-cli --simple; pause;;
    2) for s in xray sshws wg-quick@wg0 openvpn-server@server hysteria-server sing-box slowdns fastdns dnsboost dnstt-router dnstt-doh udpgw zivpn dropbear-dnstt mita tuic slipstream; do systemctl cat $s >/dev/null 2>&1 && systemctl restart $s; done; [ -s /etc/vpspanel/mita_users ] && command -v mita >/dev/null 2>&1 && { sleep 1; mita start >/dev/null 2>&1 || true; }; echo Done; pause;;
    3) open_all_ports; ss -tulnp | awk 'NR==1||/LISTEN|UNCONN/{print $1,$5,$7}' | column -t; pause;;
    4) apt-get update -y && apt-get upgrade -y; pause;;
    5) get_cert;;
    6) base_run repair;;
    7) base_run reinstall;;
    8) install_missing;;
  esac
}

zivpn_range_enable() {
  # Automatically forward UDP 6000-19999 -> 5667 (keeping 8443/udp for Hysteria v2 and 8446/udp for TUIC)
  ufw allow 5667/udp comment 'zivpn' >/dev/null 2>&1
  ufw allow 6000:8442/udp comment 'zivpn range' >/dev/null 2>&1
  ufw allow 8444:8445/udp comment 'zivpn range' >/dev/null 2>&1
  ufw allow 8447:19999/udp comment 'zivpn range' >/dev/null 2>&1
  if [ -f /etc/systemd/system/zivpn-nat.service ] && grep -q -- '--dport 8447:19999' /etc/systemd/system/zivpn-nat.service && systemctl is-active --quiet zivpn-nat 2>/dev/null; then
    return 0
  fi
  systemctl stop zivpn-nat 2>/dev/null || true
  cat > /etc/systemd/system/zivpn-nat.service <<EOC
[Unit]
After=network.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/iptables -t nat -A PREROUTING -i $NIC -p udp --dport 6000:8442 -j REDIRECT --to-ports 5667
ExecStart=/sbin/iptables -t nat -A PREROUTING -i $NIC -p udp --dport 8444:8445 -j REDIRECT --to-ports 5667
ExecStart=/sbin/iptables -t nat -A PREROUTING -i $NIC -p udp --dport 8447:19999 -j REDIRECT --to-ports 5667
ExecStop=/sbin/iptables -t nat -D PREROUTING -i $NIC -p udp --dport 6000:8442 -j REDIRECT --to-ports 5667
ExecStop=/sbin/iptables -t nat -D PREROUTING -i $NIC -p udp --dport 8444:8445 -j REDIRECT --to-ports 5667
ExecStop=/sbin/iptables -t nat -D PREROUTING -i $NIC -p udp --dport 8447:19999 -j REDIRECT --to-ports 5667
[Install]
WantedBy=multi-user.target
EOC
  systemctl daemon-reload; systemctl enable --now zivpn-nat >/dev/null 2>&1
}

zivpn_menu() {
  scr; ui_title "UDP ZIVPN (UDP 5667)"
  if ! systemctl cat zivpn >/dev/null 2>&1; then
    [ "$(uname -m)" = x86_64 ] || { echo "Only x86_64 servers are supported."; pause; return; }
    echo "This downloads a third-party closed-source binary (github.com/zahidbd2/udp-zivpn, release udp-zivpn_1.4.9)"
    echo "and runs it as root. Its source is not published."
    if [ -z "$AUTO" ]; then read -rp "Continue? (y/N): " yn; [ "$yn" = y ] || return; fi
    curl -fsSL -o /tmp/zivpn.bin https://github.com/zahidbd2/udp-zivpn/releases/download/udp-zivpn_1.4.9/udp-zivpn-linux-amd64 || { echo "Download failed"; pause; return; }
    [ "$(sha256sum /tmp/zivpn.bin | cut -d' ' -f1)" = df6658c195882ff2f6cefb44050e8cb2c238ceb2b6e3fbefb931698f4f0519cb ] || { echo "Checksum mismatch, aborting."; rm -f /tmp/zivpn.bin; pause; return; }
    install -m 755 /tmp/zivpn.bin /usr/local/bin/zivpn; rm -f /tmp/zivpn.bin
    mkdir -p /etc/zivpn
    openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 -subj "/CN=zivpn" -keyout /etc/zivpn/zivpn.key -out /etc/zivpn/zivpn.crt 2>/dev/null
    if [ -n "$AUTO" ]; then pw=$(openssl rand -hex 4); echo "ZIVPN password generated: $pw"; else read -rp "Password(s), comma separated [zi]: " pw; pw=${pw:-zi}; fi
    jq -n --arg p "$pw" '{listen:":5667",cert:"/etc/zivpn/zivpn.crt",key:"/etc/zivpn/zivpn.key",obfs:"zivpn",auth:{mode:"passwords",config:($p|split(",")|map(gsub(" ";"")))}}' > /etc/zivpn/config.json
    sysctl -w net.core.rmem_max=16777216 net.core.wmem_max=16777216 >/dev/null
    cat > /etc/systemd/system/zivpn.service <<EOC
[Unit]
Description=zivpn VPN Server
After=network.target
[Service]
WorkingDirectory=/etc/zivpn
ExecStart=/usr/local/bin/zivpn server -c /etc/zivpn/config.json
Restart=always
RestartSec=3
[Install]
WantedBy=multi-user.target
EOC
    systemctl daemon-reload; systemctl enable --now zivpn
  fi
  zivpn_range_enable
  local range
  systemctl is-active --quiet zivpn-nat 2>/dev/null && range="ON (UDP 6000-19999 -> 5667)" || range="OFF (only UDP 5667 is open)"
  echo "Status: $(systemctl is-active zivpn)"; echo "Server: $IP   (shared passwords, no names/expiry in this protocol)"
  ZP=(); local zi=0 zl
  while IFS= read -r zl; do zi=$((zi+1)); ZP[$zi]=$zl; done < <(jq -r '.auth.config[]' /etc/zivpn/config.json 2>/dev/null)
  ui_th "%-3s %-20s %s\n" "#" PASSWORD LIMITS
  for ((zi=1;zi<=${#ZP[@]};zi++)); do printf "%-3s %-20s %s\n" "$zi" "${ZP[$zi]}" "$(lim_fmt zivpn "${ZP[$zi]}")"; done
  echo "Port range forwarding: $range"
  [ -n "$AUTO" ] && return 0
  ui_menu "1|Add password" "2|Delete (several / all)" "3|Change a password" "4|Edit limits"; read -rp "> " a
  case $a in
    1) read -rp "New password: " p; [ -n "$p" ] && { lim_ask zivpn; jq --arg p "$p" '.auth.config+=[$p]' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json && lim_set zivpn "$p" "$LIM_CONN" "$LIM_GB" && systemctl restart zivpn; };;
    2) pick_users "ZIVPN passwords" ZP || return
       for n in "${PICKS[@]}"; do lim_rm zivpn "${ZP[$n]}"; jq --arg p "${ZP[$n]}" '.auth.config-=[$p]' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json; done
       systemctl restart zivpn; pause;;
    3) read -rp "Password number to change: " n; read -rp "New password: " p
       [[ $n =~ ^[0-9]+$ ]] && [ -n "$p" ] && jq --argjson i "$((n-1))" --arg p "$p" '.auth.config[$i]=$p' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json && systemctl restart zivpn && echo Changed; pause;;
    4) read -rp "Password number: " n; [[ $n =~ ^[0-9]+$ ]] && [ -n "${ZP[$n]}" ] || return
       lim_edit zivpn "${ZP[$n]}"; pause;;
  esac
}

# ---------- DASHBOARD ----------
LBL='\e[38;5;45m'; VAL='\e[38;5;48m'; YEL='\e[38;5;227m'; MAG='\e[38;5;207m'; TTL='\e[1;38;5;227m'; GRY='\e[38;5;240m'; FIL='\e[38;5;48m'
PAL=(57 93 129 165 201 207 213 177 141 105 69 63)
BW=50
gline() { # count, start position
  local n=$1 s=$2 i c
  for ((i=0;i<n;i++)); do c=${PAL[$(( (s+i)*${#PAL[@]}/BW ))]}; printf '\e[38;5;%sm─' "$c"; done
}
gtop() { local t=" $1 " l r; l=$(( (BW-2-${#t})/2 )); r=$(( BW-2-${#t}-l ))
  printf '\e[38;5;57m┌'; gline $l 1; printf "${TTL}%s" "$t"; gline $r $((l+${#t}+1)); printf '\e[38;5;63m┐\e[0m\n'; }
gbot() { printf '\e[38;5;57m└'; gline $((BW-2)) 1; printf '\e[38;5;63m┘\e[0m\n'; }
bar() { # percent width
  local p=${1%.*} w=${2:-16} f i o="${GRY}["
  [ -z "$p" ] && p=0; [ "$p" -gt 100 ] && p=100
  f=$(( p*w/100 )); [ "$p" -gt 0 ] && [ "$f" -eq 0 ] && f=1
  for ((i=0;i<w;i++)); do if [ $i -lt $f ]; then o+="${FIL}█"; else o+="${GRY}░"; fi; done
  printf '%b%b]\e[0m' "$o" "$GRY"
}
human() { awk -v b="${1:-0}" 'BEGIN{split("B KB MB GB TB",u," ");i=1;while(b>=1024&&i<5){b/=1024;i++}; if(i==1)printf "%d B",b; else printf "%.2f %s",b,u[i]}'; }
cpu_tenths() {
  local a b c d e f g h t1 i1 t2 i2 dt
  read -r _ a b c d e f g h _ < /proc/stat; t1=$((a+b+c+d+e+f+g+h)); i1=$((d+e))
  sleep 0.2
  read -r _ a b c d e f g h _ < /proc/stat; t2=$((a+b+c+d+e+f+g+h)); i2=$((d+e))
  dt=$((t2-t1)); [ "$dt" -le 0 ] && { echo 0; return; }
  echo $(( (dt-(i2-i1))*1000/dt ))
}
uptime_short() { local s d h m; s=$(cut -d. -f1 /proc/uptime); d=$((s/86400)); h=$((s%86400/3600)); m=$((s%3600/60)); [ $d -gt 0 ] && printf '%dd %dh %dm' $d $h $m || printf '%dh %dm' $h $m; }
bw_get() { # echo: today yesterday month total (bytes)
  command -v vnstat >/dev/null 2>&1 || { echo "- - - -"; return; }
  local ty tm td yy ym yd
  read -r ty tm td <<<"$(date +'%Y %-m %-d')"; read -r yy ym yd <<<"$(date -d yesterday +'%Y %-m %-d')"
  vnstat --json 2>/dev/null | jq -r --arg n "$NIC" --argjson ty $ty --argjson tm $tm --argjson td $td --argjson yy $yy --argjson ym $ym --argjson yd $yd '
    ((.interfaces|map(select(.name==$n))[0]) // .interfaces[0]) as $i
    | def s(x): (x.rx+x.tx);
      ([$i.traffic.day[]?|select(.date.year==$ty and .date.month==$tm and .date.day==$td)|s(.)]|add // 0) as $t
    | ([$i.traffic.day[]?|select(.date.year==$yy and .date.month==$ym and .date.day==$yd)|s(.)]|add // 0) as $y
    | ([$i.traffic.month[]?|select(.date.year==$ty and .date.month==$tm)|s(.)]|add // 0) as $m
    | (($i.traffic.total // {rx:0,tx:0})|s(.)) as $a
    | "\($t) \($y) \($m) \($a)"' 2>/dev/null || echo "- - - -"
}
bwfmt() { [ "$1" = "-" ] && echo "N/A" || human "$1"; }
xcount() { jq -r --arg t "$1" '[.inbounds[]?|select(.tag==$t)|.settings.clients|length]|add // 0' $XC 2>/dev/null || echo 0; }
dashboard() {
  local isp os bbr cpu cpun ram_u ram_t ram_p dsk_u dsk_t dsk_p
  isp=$(cat /etc/vpspanel/isp 2>/dev/null); isp=${isp:-Unknown}
  os=$(. /etc/os-release; echo "$PRETTY_NAME")
  bbr=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null | tr 'a-z' 'A-Z')
  cpu=$(cpu_tenths); cpun=$(nproc)
  read -r ram_t ram_u <<<"$(free -m | awk '/^Mem:/{print $2, $3}')"; ram_p=$(( ram_u*100/ram_t ))
  read -r dsk_u dsk_t dsk_p <<<"$(df -h / | awk 'NR==2{print $3, $2, $5}')"
  gtop "SYSTEM DASHBOARD"
  printf "${LBL}%-12s${N}: ${VAL}%-22.22s${N} ${LBL}%-5s${N}: ${YEL}%s${N}\n" ISP "$isp" IP "$(cat /etc/vpspanel/ip)"
  printf "${LBL}%-12s${N}: ${VAL}%-22.22s${N} ${LBL}%-5s${N}: ${VAL}%s${N}\n" OS "$os" BBR "${bbr:-OFF}"
  printf "${LBL}%-12s${N}: ${VAL}%-22s${N} ${LBL}%-5s${N}: ${MAG}%s${N}\n" UPTIME "$(uptime_short)" HOST "$IP"
  printf "${LBL}%-12s${N}: %s ${VAL}%d.%d%% (%s Core)${N}\n" "CPU USAGE" "$(bar $((cpu/10)))" $((cpu/10)) $((cpu%10)) "$cpun"
  printf "${LBL}%-12s${N}: %s ${VAL}%sMB / %sMB (%s%%)${N}\n" "RAM USAGE" "$(bar $ram_p)" "$ram_u" "$ram_t" "$ram_p"
  printf "${LBL}%-12s${N}: %s ${VAL}%s/%s (%s)${N}\n" "DISK USAGE" "$(bar ${dsk_p%\%})" "$dsk_u" "$dsk_t" "$dsk_p"
  printf "${LBL}%-12s${N}: ${VAL}%s${N}\n" "SERVER TIME" "$(date -u +'%d-%m-%Y %H:%M:%S')"
  gbot
  local t y m a; read -r t y m a <<<"$(bw_get)"
  gtop "BANDWIDTH"
  printf "${LBL}%-9s${N}: ${VAL}%-14s${N} ${LBL}%-10s${N}: ${VAL}%s${N}\n" TODAY "$(bwfmt $t)" YESTERDAY "$(bwfmt $y)"
  printf "${LBL}%-9s${N}: ${VAL}%-14s${N} ${LBL}%-10s${N}: ${VAL}%s${N}\n" MONTH "$(bwfmt $m)" TOTAL "$(bwfmt $a)"
  gbot
  local vm vl tj ss sh zi hy wg dn tc mi an tot on o1 o2 o3
  vm=$(xcount vmess); vl=$(xcount vless); tj=$(xcount trojan); ss=$(xcount ssws)
  sh=$(awk -F: '$3>=1000 && $7=="/bin/false"' /etc/passwd | wc -l)
  zi=$(jq -r '.auth.config|length' /etc/zivpn/config.json 2>/dev/null || echo 0)
  hy=$(grep -c . /etc/vpspanel/hy_users 2>/dev/null || true); hy=${hy:-0}
  an=$(grep -c . /etc/vpspanel/any_users 2>/dev/null || true); an=${an:-0}
  tc=$(grep -c . /etc/vpspanel/tuic_users 2>/dev/null || true); tc=${tc:-0}
  mi=$(grep -c . /etc/vpspanel/mita_users 2>/dev/null || true); mi=${mi:-0}
  wg=$(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf 2>/dev/null || true); wg=${wg:-0}
  dn=0; systemctl is-active --quiet slowdns 2>/dev/null && dn=$sh
  tot=$((vm+vl+tj+ss+sh+zi+hy+an+wg+mi+tc))
  o1=$(ps -eo args 2>/dev/null | grep -E '^sshd: [^ ]+@' | grep -vc '^sshd: root' || true)
  o2=$(wg show wg0 latest-handshakes 2>/dev/null | awk -v n="$(date +%s)" '$2>0 && n-$2<180' | wc -l)
  o3=$(grep -c '^CLIENT_LIST' /var/log/openvpn-status.log 2>/dev/null || true)
  on=$(( ${o1:-0} + ${o2:-0} + ${o3:-0} ))
  gtop "USER STATS"
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" VMESS $vm VLESS $vl TROJAN $tj
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" SSWS $ss SSH $sh ZIVPN $zi
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" DNSTT $dn "HY V2" $hy "WG VPN" $wg
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" MIERU $mi TUIC $tc ANYTLS $an
  printf "${LBL}%-6s${N}: ${YEL}%-9s${N}${LBL}%-6s${N}: ${VAL}%s${N}\n" TOTAL $tot ONLINE $on
  gbot
}

[ "$1" = --expire ] && { expire_extra; exit 0; }
[ "$1" = --quota ] && { quota_check; exit 0; }
[ "$1" = --install-all ] && { install_all; exit 0; }
[ "$1" = --uninstall ] && { uninstall; exit 0; }
while true; do
  scr
  dashboard
  gtop SERVICE
  printf "${C}XRAY      :${N} %-22b ${C}OPENVPN   :${N} %b\n" "$(st xray)" "$(st openvpn-server@server)"
  printf "${C}SSH       :${N} %-22b ${C}HYSTERIA2 :${N} %b\n" "$(st ssh)" "$(st hysteria-server)"
  printf "${C}WIREGUARD :${N} %-22b ${C}ANYTLS    :${N} %b\n" "$(st wg-quick@wg0)" "$(st sing-box)"
  printf "${C}UDPGW     :${N} %-22b ${C}DNSTT     :${N} %b\n" "$(st udpgw)" "$(st slowdns)"
  printf "${C}ZIVPN     :${N} %-22b ${C}SSH-WS    :${N} %b\n" "$(st zivpn)" "$(st sshws)"
  printf "${C}MIERU     :${N} %-22b ${C}TUIC      :${N} %b\n" "$(st mita)" "$(st tuic)"
  printf "${C}SLIPSTREAM:${N} %b\n" "$(st slipstream)"
  gbot
  gtop "MAIN MENU"
  echo -e " ${Y}<1>${N}  SSH          ${Y}<9>${N}  STATUS"
  echo -e " ${Y}<2>${N}  VMESS        ${Y}<10>${N} CLEAR RAM"
  echo -e " ${Y}<3>${N}  VLESS        ${Y}<11>${N} REBOOT VPS"
  echo -e " ${Y}<4>${N}  TROJAN       ${Y}<12>${N} UNINSTALL"
  echo -e " ${Y}<5>${N}  SSWS         ${Y}<13>${N} UDP CUSTOM"
  echo -e " ${Y}<6>${N}  WIREGUARD    ${Y}<14>${N} OPENVPN"
  echo -e " ${Y}<7>${N}  UDP ZIVPN    ${Y}<15>${N} DNSTT"
  echo -e " ${Y}<8>${N}  TOOLS        ${Y}<16>${N} ONLINE USERS"
  echo -e " ${Y}<17>${N} USAGE        ${Y}<18>${N} HYSTERIA V2"
  echo -e " ${Y}<19>${N} ANYTLS       ${Y}<20>${N} MIERU"
  echo -e " ${Y}<21>${N} TUIC (QUIC)  ${Y}<22>${N} SLIPSTREAM"
  echo -e " ${Y}<x>${N}  EXIT"
  gbot
  read -rp "Select: " o
  case $o in
    1) ssh_menu;; 2) xray_menu VMESS vmess;; 3) xray_menu "VLESS (WS / TLS / REALITY)" vless;; 4) xray_menu TROJAN trojan;;
    5) ssws_menu;; 6) wg_menu;; 7) zivpn_menu;; 8) tools_menu;; 9) status_menu;;
    10) sync; echo 3 > /proc/sys/vm/drop_caches; echo "RAM cache cleared"; sleep 1;;
    11) read -rp "Reboot? (y/n) " y; [ "$y" = y ] && reboot;;
    12) uninstall;; 13) udpc_menu;; 14) ovpn_menu;; 15) dnstt_menu;; 16) online_users;; 17) usage_menu;;
    18) hy_menu;; 19) any_menu;; 20) mieru_menu;; 21) tuic_menu;; 22) slipstream_menu;; x|X) printf '\e[0m'; clear; exit 0;;
  esac
done
MENU
chmod +x /usr/local/bin/menu
# ensure no panel SSH account (/bin/false) stays locked
while IFS=: read -r _u _ _uid _ _ _ _sh; do
  if [ "${_uid:-0}" -ge 1000 ] 2>/dev/null && [ "$_sh" = /bin/false ]; then
    usermod -U "$_u" 2>/dev/null || true
  fi
done < /etc/passwd

# daily cleanup of expired xray users
cat > /usr/local/bin/vpspanel-expire <<'EOF'
#!/bin/bash
XC=/usr/local/etc/xray/config.json; XDIS=/etc/vpspanel/xray_disabled.json; T=$(date +%F); ch=0
while read -r tag name exp; do
  [ -n "$name" ] && [[ "$tag" =~ ^(vmess|vless|vless-tls|trojan|ssws|vless-reality)$ ]] && [[ "$exp" < "$T" ]] && {
    if [ "$tag" = vless ]; then
      for t in vless vless-tls vless-reality; do
        jq --arg t "$t" --arg n "$name" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
        [ -s $XDIS ] && jq --arg t "$t" --arg n "$name" 'map(select((.tag==$t and .client.email==$n)|not))' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
        awk -v t="$t" -v n="$name" '!($1==t && $2==n)' /etc/vpspanel/expiry.db > /tmp/e.db && cp /tmp/e.db /etc/vpspanel/expiry.db
        [ -f /etc/vpspanel/limits.db ] && awk -v t="$t" -v n="$name" '!($1==t && $2==n)' /etc/vpspanel/limits.db > /tmp/l.db && cp /tmp/l.db /etc/vpspanel/limits.db
      done
    else
      jq --arg t "$tag" --arg n "$name" '(.inbounds[]|select(.tag==$t)|.settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
      [ -s $XDIS ] && jq --arg t "$tag" --arg n "$name" 'map(select((.tag==$t and .client.email==$n)|not))' $XDIS > /tmp/d.json && mv /tmp/d.json $XDIS
      awk -v t="$tag" -v n="$name" '!($1==t && $2==n)' /etc/vpspanel/expiry.db > /tmp/e.db && cp /tmp/e.db /etc/vpspanel/expiry.db
      [ -f /etc/vpspanel/limits.db ] && awk -v t="$tag" -v n="$name" '!($1==t && $2==n)' /etc/vpspanel/limits.db > /tmp/l.db && cp /tmp/l.db /etc/vpspanel/limits.db
    fi
    ch=1; }
done < <(cat /etc/vpspanel/expiry.db)
[ $ch = 1 ] && systemctl restart xray
/usr/local/bin/menu --expire >/dev/null 2>&1 || true
EOF
cat > /usr/local/bin/vpspanel-certrenew <<'EOF'
#!/bin/bash
# monthly: renew the Let's Encrypt certificate (needs TCP 80 briefly), copy it for the panel services
H=$(cat /etc/vpspanel/host 2>/dev/null); [ "$(cat /etc/vpspanel/realcert 2>/dev/null)" = 1 ] || exit 0
certbot renew -q --pre-hook "systemctl stop sshws xray" --post-hook "systemctl start xray sshws" \
  --deploy-hook "cp /etc/letsencrypt/live/$H/fullchain.pem /etc/vpspanel/cert.pem; cp /etc/letsencrypt/live/$H/privkey.pem /etc/vpspanel/key.pem; chmod 644 /etc/vpspanel/key.pem"
for u in xray hysteria-server sing-box dnstt-doh; do systemctl cat $u >/dev/null 2>&1 && systemctl try-restart $u; done
EOF
chmod +x /usr/local/bin/vpspanel-expire /usr/local/bin/vpspanel-certrenew; touch /etc/vpspanel/expiry.db /etc/vpspanel/limits.db
{ echo "0 0 * * * root /usr/local/bin/vpspanel-expire"; echo "*/10 * * * * root /usr/local/bin/menu --quota >/dev/null 2>&1"; } > /etc/cron.d/vpspanel

# enable Xray per-user traffic stats (needed for GB quotas) if missing
if [ -s /usr/local/etc/xray/config.json ] && ! jq -e '.api.tag' /usr/local/etc/xray/config.json >/dev/null 2>&1; then
  if jq '.stats={} | .api={"tag":"api","services":["StatsService"]} | .policy={"levels":{"0":{"statsUserUplink":true,"statsUserDownlink":true}},"system":{}} | .routing={"rules":[{"type":"field","inboundTag":["api"],"outboundTag":"api"}]} | .inbounds+=[{"tag":"api","listen":"127.0.0.1","port":10085,"protocol":"dokodemo-door","settings":{"address":"127.0.0.1"}}]' /usr/local/etc/xray/config.json > /tmp/xstats.json 2>/dev/null && jq -e . /tmp/xstats.json >/dev/null 2>&1; then
    cp /tmp/xstats.json /usr/local/etc/xray/config.json
    systemctl cat xray >/dev/null 2>&1 && systemctl restart xray
    echo "Enabled Xray per-user traffic stats (used by the GB quotas)."
  else echo "WARNING: could not enable Xray stats; GB quotas for Xray users will not be enforced."; fi
fi
rm -f /tmp/xstats.json

# port moves: Trojan -> TCP 8445, VLESS-TLS -> TCP 443, VLESS Reality -> TCP 8443 (Hysteria v2 uses UDP 8443)
if [ -s /usr/local/etc/xray/config.json ]; then
  TPORT=$(jq -r '.inbounds[]|select(.tag=="trojan").port // empty' /usr/local/etc/xray/config.json)
  if [ -n "$TPORT" ] && [ "$TPORT" != 8445 ]; then
    if jq '(.inbounds[]|select(.tag=="trojan").port)=8445' /usr/local/etc/xray/config.json > /tmp/xports.json 2>/dev/null && jq -e . /tmp/xports.json >/dev/null 2>&1; then
      cp /tmp/xports.json /usr/local/etc/xray/config.json
      ufw allow 8445/tcp comment 'trojan' >/dev/null 2>&1
      systemctl cat xray >/dev/null 2>&1 && systemctl restart xray
      echo "PORT MOVE: Trojan moved from $TPORT to TCP 8445."
      echo "NOTE: old Trojan links stopped working. Give users new links from menu 4 > 6 (Show link)."
    else echo "WARNING: Trojan port move failed, Trojan still on $TPORT."; fi
  fi
  RPORT_CUR=$(jq -r '.inbounds[]|select(.tag=="vless-reality").port // empty' /usr/local/etc/xray/config.json)
  if [ "$RPORT_CUR" = 443 ]; then
    if jq '(.inbounds[]|select(.tag=="vless-reality").port)=8443' /usr/local/etc/xray/config.json > /tmp/xports.json 2>/dev/null && jq -e . /tmp/xports.json >/dev/null 2>&1; then
      cp /tmp/xports.json /usr/local/etc/xray/config.json
      [ -f /etc/vpspanel/reality.conf ] && sed -i 's/^PORT=.*/PORT=8443/' /etc/vpspanel/reality.conf
      ufw allow 8443/tcp comment 'vless-reality' >/dev/null 2>&1
      systemctl cat xray >/dev/null 2>&1 && systemctl restart xray
      echo "PORT MOVE: VLESS Reality moved to TCP 8443 so VLESS WS+TLS can use TCP 443."
    fi
  fi
fi
rm -f /tmp/xports.json
# ZIVPN redirect range: keep UDP 8443 free for Hysteria v2 and UDP 8446 free for TUIC
if [ -f /etc/systemd/system/zivpn-nat.service ] && grep -q '8444:19999' /etc/systemd/system/zivpn-nat.service; then
  awk '{ if (index($0,"--dport 8444:19999")>0) { l=$0; sub(/8444:19999/,"8444:8445",l); print l; l=$0; sub(/8444:19999/,"8447:19999",l); print l; next } print }' /etc/systemd/system/zivpn-nat.service > /tmp/znat.new && cat /tmp/znat.new > /etc/systemd/system/zivpn-nat.service
  rm -f /tmp/znat.new
  ufw delete allow 8444:19999/udp >/dev/null 2>&1
  ufw allow 8444:8445/udp comment 'zivpn range' >/dev/null 2>&1; ufw allow 8447:19999/udp comment 'zivpn range' >/dev/null 2>&1
  systemctl daemon-reload; systemctl restart zivpn-nat 2>/dev/null
  echo "ZIVPN range updated: UDP 8446 stays free for TUIC."
fi
# TUIC config fix: tuic-server rejects the client-only 'heartbeat' key and exits (config written by older versions)
if [ -s /etc/tuic/config.json ] && jq -e 'has("heartbeat")' /etc/tuic/config.json >/dev/null 2>&1; then
  if jq 'del(.heartbeat)' /etc/tuic/config.json > /tmp/tuiccfg.json 2>/dev/null && jq -e . /tmp/tuiccfg.json >/dev/null 2>&1; then
    cp /tmp/tuiccfg.json /etc/tuic/config.json
    systemctl cat tuic >/dev/null 2>&1 && systemctl restart tuic
    echo "TUIC config fixed: removed the 'heartbeat' key (server rejected it); service restarted."
  else echo "WARNING: could not fix /etc/tuic/config.json; TUIC may still be down."; fi
fi
rm -f /tmp/tuiccfg.json


if [ "$DO_BASE" = 1 ]; then
  systemctl enable xray wg-quick@wg0 >/dev/null 2>&1
  systemctl restart xray; systemctl start wg-quick@wg0 || true
  touch /etc/vpspanel/installed
  echo; echo "Base installed ($MODE). Host: $(cat /etc/vpspanel/host)"
else
  echo; echo "Panel script updated; base left as is."
fi
echo ">> Installing every protocol that is not installed yet (installed ones are skipped)..."
DNSTT_NS="$DNSTT_NS" BOOST_NS="$BOOST_NS" SLIP_NS="$SLIP_NS" /usr/local/bin/menu --install-all </dev/null || true
echo "Type: menu"
