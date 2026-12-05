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
read -rp "Enter your domain pointed to this VPS (e.g. vpn.example.com), or press Enter to use the IP: " DOMAIN </dev/tty
DOMAIN=$(echo "$DOMAIN" | tr -d ' ' | tr 'A-Z' 'a-z')
export DEBIAN_FRONTEND=noninteractive
echo ">> Installing packages..."
apt-get update -y
apt-get install -y vnstat ufw certbot dnsutils curl jq wireguard qrencode uuid-runtime openssl iptables ca-certificates

echo ">> Opening firewall ports..."
SSHP=$(ss -tlnp 2>/dev/null | awk '/sshd/{n=split($4,a,":"); print a[n]}' | sort -u | head -1)
for p in 22 ${SSHP:-22} 80 443 8080; do ufw allow ${p}/tcp >/dev/null; done
ufw allow 51820/udp >/dev/null
ufw allow 1194/udp >/dev/null
ufw allow 8443/udp >/dev/null
ufw allow 8444/tcp >/dev/null
ufw allow 8880/tcp >/dev/null
ufw allow 53/udp >/dev/null
ufw allow 7100:7900/tcp >/dev/null
sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
ufw --force enable
ufw status | head -15

echo ">> Installing Xray..."
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

IP=$(curl -fsS4 https://api.ipify.org || hostname -I | awk '{print $1}')
mkdir -p /etc/vpspanel /usr/local/etc/xray
echo "$IP" > /etc/vpspanel/ip
curl -fsS -m 5 "http://ip-api.com/line/?fields=isp" > /etc/vpspanel/isp 2>/dev/null || echo Unknown > /etc/vpspanel/isp
systemctl enable --now vnstat >/dev/null 2>&1 || true
HOST="$IP"; REALCERT=0
if [ -n "$DOMAIN" ]; then
  DIP=$(dig +short A "$DOMAIN" | tail -1)
  if [ "$DIP" != "$IP" ]; then
    echo "WARNING: $DOMAIN resolves to '${DIP:-nothing}', but this VPS IP is $IP."
    echo "Point the A record to $IP first (if using Cloudflare, set it to DNS only)."
    read -rp "Continue anyway? (y/N): " yn </dev/tty
    [ "$yn" = y ] || { echo "Aborted."; exit 1; }
  fi
  HOST="$DOMAIN"
  echo ">> Getting TLS certificate for $DOMAIN..."
  systemctl stop nginx apache2 2>/dev/null || true
  while true; do
    if certbot certonly --standalone -d "$DOMAIN" --register-unsafely-without-email --agree-tos -n; then
      cp /etc/letsencrypt/live/$DOMAIN/fullchain.pem /etc/vpspanel/cert.pem
      cp /etc/letsencrypt/live/$DOMAIN/privkey.pem /etc/vpspanel/key.pem
      chmod 644 /etc/vpspanel/key.pem
      echo "0 3 1 * * root certbot renew -q --deploy-hook 'cp /etc/letsencrypt/live/$DOMAIN/fullchain.pem /etc/vpspanel/cert.pem; cp /etc/letsencrypt/live/$DOMAIN/privkey.pem /etc/vpspanel/key.pem; systemctl restart xray'" > /etc/cron.d/vpspanel-cert
      REALCERT=1; break
    fi
    echo
    echo "Certificate failed. Check these:"
    echo " 1) The VPS provider's own firewall (cloud firewall / security group) must allow TCP 80 and 443."
    echo " 2) The domain's A record must point to $IP (if on Cloudflare, set it to DNS only)."
    echo " 3) Wait a few minutes if you just changed DNS."
    read -rp "Retry now? (y = retry, n = continue with self-signed): " yn </dev/tty
    [ "$yn" = y ] || { echo "Using a self-signed certificate. You can retry later: menu > 8 TOOLS > 5."; break; }
  done
fi
echo "$HOST" > /etc/vpspanel/host
echo "$REALCERT" > /etc/vpspanel/realcert
if [ "$REALCERT" = 0 ]; then
  openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -subj "/CN=$HOST" \
    -keyout /etc/vpspanel/key.pem -out /etc/vpspanel/cert.pem 2>/dev/null
  chmod 644 /etc/vpspanel/key.pem
fi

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
    {"tag":"trojan","port":443,"protocol":"trojan",
     "settings":{"clients":[]},
     "streamSettings":{"network":"tcp","security":"tls",
       "tlsSettings":{"certificates":[{"certificateFile":"/etc/vpspanel/cert.pem","keyFile":"/etc/vpspanel/key.pem"}]}}}
  ],
  "outbounds": [{"protocol":"freedom"}]
}
EOF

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

cat > /usr/local/bin/menu <<'MENU'
#!/bin/bash
[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
XC=/usr/local/etc/xray/config.json
IP=$(cat /etc/vpspanel/host)
INSEC=$([ "$(cat /etc/vpspanel/realcert)" = 1 ] && echo 0 || echo 1)
C='\e[36m'; G='\e[32m'; R='\e[31m'; Y='\e[33m'; M='\e[35m'; N='\e[0m'

st() { systemctl cat "$1" >/dev/null 2>&1 || { [ "$1" = ssh ] || { echo -e "${Y}NOT INSTALLED${N}"; return; }; }
  systemctl is-active --quiet "$1" || { [ "$1" = ssh ] && systemctl is-active --quiet ssh.socket; } && echo -e "${G}ONLINE${N}" || echo -e "${R}OFFLINE${N}"; }
pause() { read -rp "Press Enter..." _; }


xray_add() { # tag
  local tag=$1 name days uuid exp
  read -rp "Username: " name; [ -z "$name" ] && return
  read -rp "Days valid [30]: " days; days=${days:-30}
  uuid=$(uuidgen); exp=$(date -d "+$days days" +%F)
  if [ "$tag" = ssws ]; then
    jq --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag=="ssws").settings.clients)+=[{"password":$u,"method":"chacha20-ietf-poly1305","email":$n}]' $XC > /tmp/x.json
  elif [ "$tag" = trojan ]; then
    jq --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag=="trojan").settings.clients)+=[{"password":$u,"email":$n}]' $XC > /tmp/x.json
  else
    jq --arg t "$tag" --arg u "$uuid" --arg n "$name" '(.inbounds[]|select(.tag==$t).settings.clients)+=[{"id":$u,"email":$n}]' $XC > /tmp/x.json
  fi
  mv /tmp/x.json $XC; echo "$tag $name $exp" >> /etc/vpspanel/expiry.db
  systemctl restart xray
  echo
  case $tag in
    vless) echo "vless://$uuid@$IP:80?type=ws&path=%2Fvless&security=none#$name";;
    vmess) echo "vmess://$(echo -n "{\"v\":\"2\",\"ps\":\"$name\",\"add\":\"$IP\",\"port\":\"8080\",\"id\":\"$uuid\",\"aid\":\"0\",\"net\":\"ws\",\"path\":\"/vmess\",\"tls\":\"\"}" | base64 -w0)";;
    ssws) echo "ss://$(echo -n "chacha20-ietf-poly1305:$uuid" | base64 -w0)@$IP:8880?type=ws&path=%2Fssws#$name";;
    trojan) echo "trojan://$uuid@$IP:443?security=tls&allowInsecure=$INSEC&sni=$IP#$name";;
  esac
  echo "Expires: $exp"; pause
}

xray_del() {
  read -rp "Username to delete: " name; [ -z "$name" ] && return
  jq --arg n "$name" '(.inbounds[].settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
  sed -i "/ $name /d" /etc/vpspanel/expiry.db 2>/dev/null
  systemctl restart xray; echo "Deleted (if existed)."; pause
}

xray_menu() {
  clear; echo -e "${Y}== $1 ==${N}"; echo "1) Add user  2) Delete user  3) List users  x) Back"
  read -rp "> " a
  case $a in
    1) xray_add "$2";; 2) xray_del;;
    3) jq -r --arg t "$2" '.inbounds[]|select(.tag==$t).settings.clients[].email' $XC; pause;;
  esac
}

ssh_menu() {
  clear; echo -e "${Y}== SSH ==${N}"; echo "1) Add user  2) Delete user  3) List users  x) Back"
  read -rp "> " a
  case $a in
    1) read -rp "Username: " u; read -rp "Password: " p; read -rp "Days [30]: " d; d=${d:-30}
       useradd -M -s /bin/false -e "$(date -d "+$d days" +%F)" "$u" && echo "$u:$p" | chpasswd \
       && echo "Created. Host $IP port 22, expires $(date -d "+$d days" +%F)"; pause;;
    2) read -rp "Username: " u; userdel "$u" && echo Deleted; pause;;
    3) awk -F: '$3>=1000 && $7=="/bin/false"{print $1}' /etc/passwd; pause;;
  esac
}

wg_menu() {
  clear; echo -e "${Y}== WIREGUARD ==${N}"; echo "1) Add client  2) List peers  x) Back"
  read -rp "> " a
  case $a in
    1) read -rp "Client name: " n; [ -z "$n" ] && return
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
    2) wg show; pause;;
  esac
}

status_menu() {
  clear; for s in xray ssh wg-quick@wg0; do printf "%-14s " "$s"; st $s; echo; done
  free -h | head -2; df -h / | tail -1; uptime -p; pause
}

uninstall() {
  read -rp "Remove Xray, WireGuard config and panel? (yes/no): " a; [ "$a" = yes ] || return
  systemctl disable --now xray wg-quick@wg0 2>/dev/null
  bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ remove --purge
  rm -rf /etc/vpspanel /etc/wireguard /usr/local/bin/menu; echo Done; exit 0
}

NIC=$(ip -o -4 route show to default | awk '{print $5}' | head -1)

ensure_pkg() { dpkg -s "$1" >/dev/null 2>&1 || { apt-get update -y >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get install -y "$1"; }; }

# ---------- 5 SSWS (Shadowsocks over WebSocket, via Xray) ----------
ssws_menu() {
  if ! jq -e '.inbounds[]|select(.tag=="ssws")' $XC >/dev/null; then
    jq '.inbounds += [{"tag":"ssws","port":8880,"protocol":"shadowsocks","settings":{"clients":[],"network":"tcp,udp"},"streamSettings":{"network":"ws","wsSettings":{"path":"/ssws"}}}]' $XC > /tmp/x.json && mv /tmp/x.json $XC
    systemctl restart xray
  fi
  xray_menu SSWS ssws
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
ovpn_menu() {
  clear; echo -e "${Y}== OPENVPN ==${N}"; echo "1) Add client (.ovpn)  2) List clients  x) Back"; read -rp "> " a
  case $a in
    1) ovpn_setup || { pause; return; }
       read -rp "Client name: " n; [ -z "$n" ] && return
       cd /etc/openvpn/easy-rsa && ./easyrsa --batch build-client-full "$n" nopass >/dev/null
       f=/root/$n.ovpn
       { echo "client"; echo "dev tun"; echo "proto udp"; echo "remote $IP 1194"; echo "resolv-retry infinite"; echo "nobind"
         echo "persist-key"; echo "persist-tun"; echo "remote-cert-tls server"; echo "data-ciphers AES-256-GCM:AES-128-GCM"; echo "verb 3"
         echo "<ca>"; cat pki/ca.crt; echo "</ca>"
         echo "<cert>"; openssl x509 -in pki/issued/$n.crt; echo "</cert>"
         echo "<key>"; cat pki/private/$n.key; echo "</key>"
         echo "<tls-crypt>"; cat /etc/openvpn/server/tls-crypt.key; echo "</tls-crypt>"; } > $f
       echo "Client file saved: $f  (download it with SFTP in Termius)"; pause;;
    2) ls /etc/openvpn/easy-rsa/pki/issued 2>/dev/null | sed 's/.crt//' | grep -v '^server$'; pause;;
  esac
}

# ---------- 18 HYSTERIA 2 ----------
hy_write() {
  { echo "listen: :8443"; echo "tls:"; echo "  cert: /etc/vpspanel/cert.pem"; echo "  key: /etc/vpspanel/key.pem"
    echo "auth:"; echo "  type: userpass"; echo "  userpass:"
    while read -r n p; do [ -n "$n" ] && echo "    $n: $p"; done < /etc/vpspanel/hy_users
    echo "masquerade:"; echo "  type: proxy"; echo "  proxy:"; echo "    url: https://www.bing.com"; echo "    rewriteHost: true"; } > /etc/hysteria/config.yaml
  systemctl enable hysteria-server >/dev/null 2>&1; systemctl restart hysteria-server
}
hy_menu() {
  clear; echo -e "${Y}== HYSTERIA 2 (UDP 8443) ==${N}"; echo "1) Add user  2) Delete user  3) List users  x) Back"; read -rp "> " a
  [ -x /usr/local/bin/hysteria ] || [ "$a" = x ] || { echo "Installing Hysteria 2..."; bash <(curl -fsSL https://get.hy2.sh/) || { pause; return; }; mkdir -p /etc/hysteria; }
  touch /etc/vpspanel/hy_users
  case $a in
    1) read -rp "Username: " n; [ -z "$n" ] && return; p=$(uuidgen); echo "$n $p" >> /etc/vpspanel/hy_users; hy_write
       echo "hysteria2://$n:$p@$IP:8443/?sni=$IP&insecure=$INSEC#$n"; pause;;
    2) read -rp "Username: " n; sed -i "/^$n /d" /etc/vpspanel/hy_users; if [ -s /etc/vpspanel/hy_users ]; then hy_write; else systemctl stop hysteria-server; fi; echo Done; pause;;
    3) cut -d' ' -f1 /etc/vpspanel/hy_users; pause;;
  esac
}

# ---------- 19 ANYTLS (sing-box) ----------
any_write() {
  jq -n --rawfile u /etc/vpspanel/any_users '{log:{level:"warn"},inbounds:[{type:"anytls",listen:"::",listen_port:8444,users:([$u|split("\n")[]|select(length>0)|split(" ")|{name:.[0],password:.[1]}]),tls:{enabled:true,certificate_path:"/etc/vpspanel/cert.pem",key_path:"/etc/vpspanel/key.pem"}}],outbounds:[{type:"direct"}]}' > /etc/sing-box/config.json
  systemctl enable sing-box >/dev/null 2>&1; systemctl restart sing-box
}
any_menu() {
  clear; echo -e "${Y}== ANYTLS (TCP 8444, sing-box) ==${N}"; echo "1) Add user  2) Delete user  3) List users  x) Back"; read -rp "> " a
  [ "$a" = x ] || command -v sing-box >/dev/null || { echo "Installing sing-box..."; curl -fsSL https://sing-box.app/install.sh | sh || { pause; return; }; }
  mkdir -p /etc/sing-box; touch /etc/vpspanel/any_users
  case $a in
    1) read -rp "Username: " n; [ -z "$n" ] && return; p=$(uuidgen); echo "$n $p" >> /etc/vpspanel/any_users; any_write
       systemctl is-active --quiet sing-box || echo "WARNING: sing-box failed to start (needs version with AnyTLS support). Check: journalctl -u sing-box"
       echo "anytls://$p@$IP:8444?sni=$IP&insecure=$INSEC#$n"; pause;;
    2) read -rp "Username: " n; sed -i "/^$n /d" /etc/vpspanel/any_users; any_write; echo Done; pause;;
    3) cut -d' ' -f1 /etc/vpspanel/any_users; pause;;
  esac
}

# ---------- 13 UDP CUSTOM (UDPGW for SSH apps) ----------
udpc_menu() {
  clear; echo -e "${Y}== UDP CUSTOM (badvpn-udpgw, ports 7100-7900) ==${N}"
  if [ ! -x /usr/local/bin/badvpn-udpgw ]; then
    echo "Building badvpn-udpgw 1.999.130 from source (github.com/ambrop72/badvpn)..."
    apt-get update -y >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential cmake git >/dev/null || { echo "Could not install build tools"; pause; return; }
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
dnstt_unit() { # args: nice(0|-5) 
  cat > /etc/systemd/system/slowdns.service <<EOC
[Unit]
Description=DNSTT (SlowDNS) server
After=network.target
[Service]
ExecStart=/usr/local/bin/dnstt-server -udp :53 -privkey-file /etc/slowdns/server.key $(cat /etc/slowdns/ns) 127.0.0.1:22
Restart=always
Nice=$1
LimitNOFILE=65535
[Install]
WantedBy=multi-user.target
EOC
  systemctl daemon-reload; systemctl enable slowdns >/dev/null 2>&1; systemctl restart slowdns
}
fast_on() {
  printf 'net.core.rmem_max=16777216\nnet.core.wmem_max=16777216\nnet.core.rmem_default=4194304\nnet.core.wmem_default=4194304\nnet.core.netdev_max_backlog=5000\n' > /etc/sysctl.d/98-dnstt-fast.conf
  sysctl -p /etc/sysctl.d/98-dnstt-fast.conf >/dev/null; echo on > /etc/slowdns/fast; dnstt_unit -5
}
fast_off() { rm -f /etc/sysctl.d/98-dnstt-fast.conf; echo off > /etc/slowdns/fast; dnstt_unit 0; }
dnstt_install() {
  echo "Needs an NS record. Example: A record ns1.example.com -> $(cat /etc/vpspanel/ip), NS record t.example.com -> ns1.example.com"
  read -rp "NS domain (e.g. t.example.com) or Enter to cancel: " ns; [ -z "$ns" ] && return 1
  ensure_pkg golang-go
  GOBIN=/usr/local/bin GOPATH=/tmp/gopath go install www.bamsoftware.com/git/dnstt.git/dnstt-server@latest || { echo "Build failed"; return 1; }
  mkdir -p /etc/slowdns; cd /etc/slowdns || return 1
  [ -f server.key ] || dnstt-server -gen-key -privkey-file server.key -pubkey-file server.pub
  echo "$ns" > /etc/slowdns/ns
  if [ -f /etc/systemd/resolved.conf ]; then mkdir -p /etc/systemd/resolved.conf.d; printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/nostub.conf; systemctl restart systemd-resolved; fi
  ufw allow 53/udp comment 'dnstt' >/dev/null 2>&1
  fast_on
  dns_boost_apply
  echo "DNSTT installed: SlowDNS + fast tuning + DNS Boost. DoH/DoT client info: menu 15, option 5."
}
dnstt_doh() {
  local ns key; ns=$(cat /etc/slowdns/ns); key=$(cat /etc/slowdns/server.pub)
  { echo "DNSTT client setup (DoH / DoT / UDP)"; echo "NS domain  : $ns"; echo "Public key : $key"; echo
    echo "Server side needs nothing extra: the DoH/DoT resolver forwards your queries to this server on UDP 53."
    echo "Save the public key to a file on the client (server.pub), then run ONE of:"; echo
    echo "# DoH (encrypted, HTTPS)"
    echo "dnstt-client -doh https://dns.google/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -doh https://cloudflare-dns.com/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -doh https://dns.quad9.net/dns-query -pubkey-file server.pub $ns 127.0.0.1:7000"; echo
    echo "# DoT (encrypted, TLS port 853)"
    echo "dnstt-client -dot dns.google:853 -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -dot cloudflare-dns.com:853 -pubkey-file server.pub $ns 127.0.0.1:7000"
    echo "dnstt-client -dot dns.quad9.net:853 -pubkey-file server.pub $ns 127.0.0.1:7000"; echo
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
  clear; echo -e "${Y}== DNSTT (SlowDNS + Fast + DNS Boost + DoH/DoT) ==${N}"
  if ! systemctl cat slowdns >/dev/null 2>&1; then
    echo "Not installed. Install everything together?"; read -rp "(y/N): " yn; [ "$yn" = y ] || return
    dnstt_install || { pause; return; }
  fi
  echo "Status: $(systemctl is-active slowdns)   NS: $(cat /etc/slowdns/ns)   Fast mode: $(cat /etc/slowdns/fast 2>/dev/null || echo off)"
  echo "Public key: $(cat /etc/slowdns/server.pub)"
  echo "1) Fast mode ON  2) Fast mode OFF  3) Re-apply DNS Boost  4) Change NS domain  5) DoH / DoT client setup  x) Back"; read -rp "> " a
  case $a in
    1) fast_on; echo "Fast mode ON"; pause;;
    2) fast_off; echo "Fast mode OFF"; pause;;
    3) dns_boost;;
    5) dnstt_doh;;
    4) read -rp "New NS domain: " ns; [ -n "$ns" ] && { echo "$ns" > /etc/slowdns/ns; dnstt_unit "$([ "$(cat /etc/slowdns/fast 2>/dev/null)" = on ] && echo -5 || echo 0)"; }; pause;;
  esac
}

# ---------- 16 ONLINE USERS ----------
online_users() {
  clear; echo -e "${Y}== SSH sessions ==${N}"; ps -eo args | grep '^sshd: ' | grep -v -e '\[priv\]' -e '\[listener\]' -e grep
  echo -e "${Y}== WireGuard (handshake < 3 min) ==${N}"
  wg show wg0 latest-handshakes 2>/dev/null | awk -v n="$(date +%s)" '$2>0 && n-$2<180{print $1}'
  echo -e "${Y}== OpenVPN ==${N}"; grep '^CLIENT_LIST' /var/log/openvpn-status.log 2>/dev/null | cut -d, -f2,3
  pause
}

# ---------- 17 USAGE ----------
usage_menu() {
  clear; ensure_pkg vnstat >/dev/null 2>&1; echo -e "${Y}== Traffic (vnstat) ==${N}"; vnstat 2>/dev/null || echo "vnstat is collecting data, check later"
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
  if certbot certonly --standalone -d "$d" --register-unsafely-without-email --agree-tos -n; then
    cp /etc/letsencrypt/live/$d/fullchain.pem /etc/vpspanel/cert.pem; cp /etc/letsencrypt/live/$d/privkey.pem /etc/vpspanel/key.pem; chmod 644 /etc/vpspanel/key.pem
    echo "$d" > /etc/vpspanel/host; echo 1 > /etc/vpspanel/realcert
    echo "0 3 1 * * root certbot renew -q --deploy-hook 'cp /etc/letsencrypt/live/$d/fullchain.pem /etc/vpspanel/cert.pem; cp /etc/letsencrypt/live/$d/privkey.pem /etc/vpspanel/key.pem; systemctl restart xray'" > /etc/cron.d/vpspanel-cert
    for u in xray hysteria-server sing-box; do systemctl cat $u >/dev/null 2>&1 && systemctl restart $u; done
    echo "Certificate installed for $d. Links created from now on use the domain. Existing Trojan/Hysteria/AnyTLS links need allowInsecure turned off or re-creating."
  else
    echo "Failed. Check the provider's cloud firewall for TCP 80/443 and the DNS A record."
  fi
  pause
}

tools_menu() {
  clear; echo -e "${Y}== TOOLS ==${N}"; echo "1) Speedtest  2) Restart all services  3) Open ports  4) Update panel packages  5) Get Let's Encrypt certificate  x) Back"; read -rp "> " a
  case $a in
    1) ensure_pkg speedtest-cli; speedtest-cli --simple; pause;;
    2) for s in xray wg-quick@wg0 openvpn-server@server hysteria-server sing-box slowdns udpgw zivpn; do systemctl cat $s >/dev/null 2>&1 && systemctl restart $s; done; echo Done; pause;;
    3) ss -tulnp | awk 'NR==1||/LISTEN|UNCONN/{print $1,$5,$7}' | column -t; pause;;
    4) apt-get update -y && apt-get upgrade -y; pause;;
    5) get_cert;;
  esac
}

zivpn_range() {
  if [ "$1" = on ]; then
    cat > /etc/systemd/system/zivpn-nat.service <<EOC
[Unit]
After=network.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/iptables -t nat -A PREROUTING -i $NIC -p udp --dport 6000:8442 -j REDIRECT --to-ports 5667
ExecStart=/sbin/iptables -t nat -A PREROUTING -i $NIC -p udp --dport 8444:19999 -j REDIRECT --to-ports 5667
ExecStop=/sbin/iptables -t nat -D PREROUTING -i $NIC -p udp --dport 6000:8442 -j REDIRECT --to-ports 5667
ExecStop=/sbin/iptables -t nat -D PREROUTING -i $NIC -p udp --dport 8444:19999 -j REDIRECT --to-ports 5667
[Install]
WantedBy=multi-user.target
EOC
    ufw allow 6000:8442/udp comment 'zivpn range' >/dev/null 2>&1; ufw allow 8444:19999/udp comment 'zivpn range' >/dev/null 2>&1
    systemctl daemon-reload; systemctl enable --now zivpn-nat; systemctl restart zivpn-nat; echo "Range ON."
  else
    systemctl disable --now zivpn-nat 2>/dev/null; rm -f /etc/systemd/system/zivpn-nat.service; systemctl daemon-reload
    ufw delete allow 6000:8442/udp >/dev/null 2>&1; ufw delete allow 8444:19999/udp >/dev/null 2>&1; echo "Range OFF."
  fi
  pause
}

zivpn_menu() {
  clear; echo -e "${Y}== UDP ZIVPN (UDP 5667) ==${N}"
  if ! systemctl cat zivpn >/dev/null 2>&1; then
    [ "$(uname -m)" = x86_64 ] || { echo "Only x86_64 servers are supported."; pause; return; }
    echo "This downloads a third-party closed-source binary (github.com/zahidbd2/udp-zivpn, release udp-zivpn_1.4.9)"
    echo "and runs it as root. Its source is not published."
    read -rp "Continue? (y/N): " yn; [ "$yn" = y ] || return
    curl -fsSL -o /tmp/zivpn.bin https://github.com/zahidbd2/udp-zivpn/releases/download/udp-zivpn_1.4.9/udp-zivpn-linux-amd64 || { echo "Download failed"; pause; return; }
    [ "$(sha256sum /tmp/zivpn.bin | cut -d' ' -f1)" = df6658c195882ff2f6cefb44050e8cb2c238ceb2b6e3fbefb931698f4f0519cb ] || { echo "Checksum mismatch, aborting."; rm -f /tmp/zivpn.bin; pause; return; }
    install -m 755 /tmp/zivpn.bin /usr/local/bin/zivpn; rm -f /tmp/zivpn.bin
    mkdir -p /etc/zivpn
    openssl req -new -newkey rsa:2048 -days 3650 -nodes -x509 -subj "/CN=zivpn" -keyout /etc/zivpn/zivpn.key -out /etc/zivpn/zivpn.crt 2>/dev/null
    read -rp "Password(s), comma separated [zi]: " pw; pw=${pw:-zi}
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
    ufw allow 5667/udp comment 'zivpn' >/dev/null 2>&1
    systemctl daemon-reload; systemctl enable --now zivpn
  fi
  ufw allow 5667/udp comment 'zivpn' >/dev/null 2>&1
  [ -f /etc/systemd/system/zivpn-nat.service ] && range="ON (UDP 6000-19999 -> 5667)" || range="OFF (only UDP 5667 is open)"
  echo "Status: $(systemctl is-active zivpn)"; echo "Server: $IP   Passwords: $(jq -r '.auth.config|join(", ")' /etc/zivpn/config.json)"
  echo "Port range forwarding: $range"
  echo "1) Add password  2) Remove password  3) Turn ON port range 6000-19999  4) Turn OFF port range  x) Back"; read -rp "> " a
  case $a in
    3) zivpn_range on;;
    4) zivpn_range off;;
    1) read -rp "New password: " p; [ -n "$p" ] && jq --arg p "$p" '.auth.config+=[$p]' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json && systemctl restart zivpn;;
    2) read -rp "Password to remove: " p; jq --arg p "$p" '.auth.config-=[$p]' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json && systemctl restart zivpn;;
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
  local vm vl tj ss sh zi hy wg dn tot on o1 o2 o3
  vm=$(xcount vmess); vl=$(xcount vless); tj=$(xcount trojan); ss=$(xcount ssws)
  sh=$(awk -F: '$3>=1000 && $7=="/bin/false"' /etc/passwd | wc -l)
  zi=$(jq -r '.auth.config|length' /etc/zivpn/config.json 2>/dev/null || echo 0)
  hy=$(grep -c . /etc/vpspanel/hy_users 2>/dev/null || true); hy=${hy:-0}
  wg=$(grep -c '^\[Peer\]' /etc/wireguard/wg0.conf 2>/dev/null || true); wg=${wg:-0}
  dn=0; systemctl is-active --quiet slowdns 2>/dev/null && dn=$sh
  tot=$((vm+vl+tj+ss+sh+zi+hy+wg))
  o1=$(ps -eo args 2>/dev/null | grep -E '^sshd: [^ ]+@' | grep -vc '^sshd: root' || true)
  o2=$(wg show wg0 latest-handshakes 2>/dev/null | awk -v n="$(date +%s)" '$2>0 && n-$2<180' | wc -l)
  o3=$(grep -c '^CLIENT_LIST' /var/log/openvpn-status.log 2>/dev/null || true)
  on=$(( ${o1:-0} + ${o2:-0} + ${o3:-0} ))
  gtop "USER STATS"
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" VMESS $vm VLESS $vl TROJAN $tj
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" SSWS $ss SSH $sh ZIVPN $zi
  printf "${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-6s${N}: ${VAL}%-9s${N}${LBL}%-7s${N}: ${VAL}%s${N}\n" DNSTT $dn HY2 $hy "WG VPN" $wg
  printf "${LBL}%-6s${N}: ${YEL}%-9s${N}${LBL}%-6s${N}: ${VAL}%s${N}\n" TOTAL $tot ONLINE $on
  gbot
}

while true; do
  clear
  dashboard
  gtop SERVICE
  printf "${C}XRAY      :${N} %-22b ${C}OPENVPN   :${N} %b\n" "$(st xray)" "$(st openvpn-server@server)"
  printf "${C}SSH       :${N} %-22b ${C}HYSTERIA  :${N} %b\n" "$(st ssh)" "$(st hysteria-server)"
  printf "${C}WIREGUARD :${N} %-22b ${C}ANYTLS    :${N} %b\n" "$(st wg-quick@wg0)" "$(st sing-box)"
  printf "${C}UDPGW     :${N} %-22b ${C}DNSTT     :${N} %b\n" "$(st udpgw)" "$(st slowdns)"
  printf "${C}ZIVPN     :${N} %b\n" "$(st zivpn)"
  gbot
  gtop "MAIN MENU"
  echo -e " ${Y}<1>${N}  SSH          ${Y}<9>${N}  STATUS"
  echo -e " ${Y}<2>${N}  VMESS        ${Y}<10>${N} CLEAR RAM"
  echo -e " ${Y}<3>${N}  VLESS        ${Y}<11>${N} REBOOT VPS"
  echo -e " ${Y}<4>${N}  TROJAN       ${Y}<12>${N} UNINSTALL"
  echo -e " ${Y}<5>${N}  SSWS         ${Y}<13>${N} UDP CUSTOM"
  echo -e " ${Y}<6>${N}  WIREGUARD    ${Y}<14>${N} OPENVPN"
  echo -e " ${Y}<7>${N}  UDP ZIVPN    ${Y}<15>${N} DNSTT   "
  echo -e " ${Y}<8>${N}  TOOLS        ${Y}<16>${N} ONLINE USERS"
  echo -e " ${Y}<17>${N} USAGE        ${Y}<18>${N} HYSTERIA"
  echo -e " ${Y}<19>${N} ANYTLS"
  echo -e " ${Y}<x>${N}  EXIT"
  gbot
  read -rp "Select: " o
  case $o in
    1) ssh_menu;; 2) xray_menu VMESS vmess;; 3) xray_menu VLESS vless;; 4) xray_menu TROJAN trojan;;
    5) ssws_menu;; 6) wg_menu;; 7) zivpn_menu;; 8) tools_menu;; 9) status_menu;;
    10) sync; echo 3 > /proc/sys/vm/drop_caches; echo "RAM cache cleared"; sleep 1;;
    11) read -rp "Reboot? (y/n) " y; [ "$y" = y ] && reboot;;
    12) uninstall;; 13) udpc_menu;; 14) ovpn_menu;; 15) dnstt_menu;; 16) online_users;; 17) usage_menu;;
    18) hy_menu;; 19) any_menu;; x|X) exit 0;;
  esac
done
MENU
chmod +x /usr/local/bin/menu

# daily cleanup of expired xray users
cat > /usr/local/bin/vpspanel-expire <<'EOF'
#!/bin/bash
XC=/usr/local/etc/xray/config.json; T=$(date +%F); ch=0
while read -r tag name exp; do
  [ -n "$name" ] && [[ "$exp" < "$T" ]] && {
    jq --arg n "$name" '(.inbounds[].settings.clients)|=map(select(.email!=$n))' $XC > /tmp/x.json && mv /tmp/x.json $XC
    sed -i "/ $name /d" /etc/vpspanel/expiry.db; ch=1; }
done < /etc/vpspanel/expiry.db
[ $ch = 1 ] && systemctl restart xray
EOF
chmod +x /usr/local/bin/vpspanel-expire; touch /etc/vpspanel/expiry.db
echo "0 0 * * * root /usr/local/bin/vpspanel-expire" > /etc/cron.d/vpspanel


systemctl enable --now xray wg-quick@wg0
echo
echo "Installed. Host: $HOST"
echo "Type: menu"
