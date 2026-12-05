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
apt-get install -y ufw certbot dnsutils curl jq wireguard qrencode uuid-runtime openssl iptables ca-certificates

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
ufw allow 5667/udp >/dev/null
ufw allow 6000:8442/udp >/dev/null
ufw allow 8444:19999/udp >/dev/null
sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="ACCEPT"/' /etc/default/ufw
ufw --force enable
ufw status | head -15

echo ">> Installing Xray..."
bash -c "$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)" @ install

IP=$(curl -fsS4 https://api.ipify.org || hostname -I | awk '{print $1}')
mkdir -p /etc/vpspanel /usr/local/etc/xray
echo "$IP" > /etc/vpspanel/ip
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

# ---------- 15 SLOWDNS (dnstt) ----------
sdns_menu() {
  clear; echo -e "${Y}== SLOWDNS (dnstt -> SSH) ==${N}"
  echo "Needs: an NS record. Example: A record ns1.example.com -> $IP, and NS record t.example.com -> ns1.example.com"
  if ! systemctl cat slowdns >/dev/null 2>&1; then
    read -rp "NS domain (e.g. t.example.com) or Enter to cancel: " ns; [ -z "$ns" ] && return
    ensure_pkg golang-go
    GOBIN=/usr/local/bin GOPATH=/tmp/gopath go install www.bamsoftware.com/git/dnstt.git/dnstt-server@latest || { echo "Build failed"; pause; return; }
    mkdir -p /etc/slowdns; cd /etc/slowdns; dnstt-server -gen-key -privkey-file server.key -pubkey-file server.pub
    if [ -f /etc/systemd/resolved.conf ]; then mkdir -p /etc/systemd/resolved.conf.d; printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/nostub.conf; systemctl restart systemd-resolved; fi
    cat > /etc/systemd/system/slowdns.service <<EOC
[Unit]
After=network.target
[Service]
ExecStart=/usr/local/bin/dnstt-server -udp :53 -privkey-file /etc/slowdns/server.key $ns 127.0.0.1:22
Restart=always
[Install]
WantedBy=multi-user.target
EOC
    ufw allow 53/udp >/dev/null 2>&1
    systemctl daemon-reload; systemctl enable --now slowdns
    echo "$ns" > /etc/slowdns/ns
  fi
  echo "Status: $(systemctl is-active slowdns)"; echo "NS domain: $(cat /etc/slowdns/ns)"; echo "Public key: $(cat /etc/slowdns/server.pub)"; pause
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

# ---------- 24 DNS BOOST ----------
dns_boost() {
  mkdir -p /etc/systemd/resolved.conf.d
  printf '[Resolve]\nDNS=1.1.1.1 8.8.8.8 9.9.9.9\nCache=yes\n' > /etc/systemd/resolved.conf.d/boost.conf
  systemctl restart systemd-resolved
  grep -q bbr /etc/sysctl.d/99-vpspanel.conf || printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >> /etc/sysctl.d/99-vpspanel.conf
  sysctl -p /etc/sysctl.d/99-vpspanel.conf >/dev/null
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

zivpn_menu() {
  clear; echo -e "${Y}== UDP ZIVPN (UDP 5667, forwarded 6000-19999) ==${N}"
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
    ufw allow 5667/udp >/dev/null; ufw allow 6000:8442/udp >/dev/null; ufw allow 8444:19999/udp >/dev/null
    systemctl daemon-reload; systemctl enable --now zivpn zivpn-nat
  fi
  echo "Status: $(systemctl is-active zivpn)"; echo "Server: $IP   Passwords: $(jq -r '.auth.config|join(", ")' /etc/zivpn/config.json)"
  echo "1) Add password  2) Remove password  x) Back"; read -rp "> " a
  case $a in
    1) read -rp "New password: " p; [ -n "$p" ] && jq --arg p "$p" '.auth.config+=[$p]' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json && systemctl restart zivpn;;
    2) read -rp "Password to remove: " p; jq --arg p "$p" '.auth.config-=[$p]' /etc/zivpn/config.json > /tmp/z.json && mv /tmp/z.json /etc/zivpn/config.json && systemctl restart zivpn;;
  esac
}

while true; do
  clear
  echo -e "${M}┌──────────────────── ${Y}SERVICE${M} ────────────────────┐${N}"
  printf "${C}XRAY      :${N} %-22b ${C}OPENVPN   :${N} %b\n" "$(st xray)" "$(st openvpn-server@server)"
  printf "${C}SSH       :${N} %-22b ${C}HYSTERIA  :${N} %b\n" "$(st ssh)" "$(st hysteria-server)"
  printf "${C}WIREGUARD :${N} %-22b ${C}ANYTLS    :${N} %b\n" "$(st wg-quick@wg0)" "$(st sing-box)"
  printf "${C}UDPGW     :${N} %-22b ${C}SLOWDNS   :${N} %b\n" "$(st udpgw)" "$(st slowdns)"
  printf "${C}ZIVPN     :${N} %b\n" "$(st zivpn)"
  echo -e "${M}└──────────────────────────────────────────────────┘${N}"
  echo -e "${M}┌──────────────────── ${Y}MAIN MENU${M} ──────────────────┐${N}"
  echo -e " ${Y}<1>${N}  SSH          ${Y}<9>${N}  STATUS"
  echo -e " ${Y}<2>${N}  VMESS        ${Y}<10>${N} CLEAR RAM"
  echo -e " ${Y}<3>${N}  VLESS        ${Y}<11>${N} REBOOT VPS"
  echo -e " ${Y}<4>${N}  TROJAN       ${Y}<12>${N} UNINSTALL"
  echo -e " ${Y}<5>${N}  SSWS         ${Y}<13>${N} UDP CUSTOM"
  echo -e " ${Y}<6>${N}  WIREGUARD    ${Y}<14>${N} OPENVPN"
  echo -e " ${Y}<7>${N}  UDP ZIVPN    ${Y}<15>${N} SLOWDNS"
  echo -e " ${Y}<8>${N}  TOOLS        ${Y}<16>${N} ONLINE USERS"
  echo -e " ${Y}<17>${N} USAGE        ${Y}<18>${N} HYSTERIA"
  echo -e " ${Y}<19>${N} ANYTLS       ${Y}<20>${N} DNS BOOST"
  echo -e " ${Y}<x>${N}  EXIT"
  echo -e "${M}└──────────────────────────────────────────────────┘${N}"
  read -rp "Select: " o
  case $o in
    1) ssh_menu;; 2) xray_menu VMESS vmess;; 3) xray_menu VLESS vless;; 4) xray_menu TROJAN trojan;;
    5) ssws_menu;; 6) wg_menu;; 7) zivpn_menu;; 8) tools_menu;; 9) status_menu;;
    10) sync; echo 3 > /proc/sys/vm/drop_caches; echo "RAM cache cleared"; sleep 1;;
    11) read -rp "Reboot? (y/n) " y; [ "$y" = y ] && reboot;;
    12) uninstall;; 13) udpc_menu;; 14) ovpn_menu;; 15) sdns_menu;; 16) online_users;; 17) usage_menu;;
    18) hy_menu;; 19) any_menu;; 20) dns_boost;; x|X) exit 0;;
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
