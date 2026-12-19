set -e

export DEBIAN_FRONTEND=noninteractive
if ! dpkg -s fail2ban python3-systemd >/dev/null 2>&1; then
  apt-get update
  apt-get install -y fail2ban python3-systemd
fi

%{if !(enable_ssh_port_reconcile || length(ssh_additional_ports) > 0)~}
mkdir -p /etc/ssh/sshd_config.d
cat > /etc/ssh/sshd_config.d/kube-hetzner.conf <<'EOF'
Port ${ssh_port}
PasswordAuthentication no
X11Forwarding no
MaxAuthTries ${ssh_max_auth_tries}
AllowTcpForwarding yes
AllowAgentForwarding yes
AuthorizedKeysFile .ssh/authorized_keys
%{if enable_sudo~}
PermitRootLogin no
%{endif~}
EOF

%{endif~}%{if has_dns_servers~}
cat > /etc/resolv.conf <<'EOF'
# Managed by kube-hetzner
%{for dns_server in dns_servers~}
nameserver ${dns_server}
%{endfor~}
EOF
%{endif~}

cat > /etc/sysctl.d/99-kube-hetzner-nat-router.conf <<'EOF'
net.ipv4.ip_forward=1
EOF
sysctl -w net.ipv4.ip_forward=1 >/dev/null || true

if [ -f /etc/network/interfaces ]; then
  sed -i -E \
    -e "\\#iptables -t nat -A POSTROUTING -s '${private_network_ipv4_range}'#d" \
    -e "/iptables -t nat -A PREROUTING -i eth0 -p tcp --dport [0-9]+ -j DNAT --to-destination/d" \
    -e "/iptables -t nat -A POSTROUTING -d [0-9.]+ -p tcp --dport [0-9]+ -j MASQUERADE/d" \
    /etc/network/interfaces
fi

cat > /usr/local/sbin/kube-hetzner-nat-router-rules <<'EOF'
#!/bin/sh
set -eu

PRIVATE_RANGE='${private_network_ipv4_range}'
CP_LB_PRIVATE_IP='${cp_lb_private_ip}'
KUBEAPI_PORT='${kubernetes_api_port}'
ENABLE_CP_LB_PORT_FORWARD='${enable_cp_lb_port_forward}'

while iptables -t nat -C POSTROUTING -s "$PRIVATE_RANGE" ! -d "$PRIVATE_RANGE" -o eth0 -j MASQUERADE 2>/dev/null; do
  iptables -t nat -D POSTROUTING -s "$PRIVATE_RANGE" ! -d "$PRIVATE_RANGE" -o eth0 -j MASQUERADE || true
done

iptables-save -t nat 2>/dev/null | while IFS= read -r line; do
  case "$line" in
    *"kube-hetzner-masquerade"*|*"kube-hetzner-cp-lb-forward"*|*"kube-hetzner-cp-lb-masquerade"*)
      delete_rule=$(printf '%s\n' "$line" | sed 's/^-A /-D /')
      eval "iptables -t nat $delete_rule" || true
      ;;
    "-A PREROUTING "*"-i eth0 "*"-p tcp "*"--to-destination $CP_LB_PRIVATE_IP:"*)
      [ -n "$CP_LB_PRIVATE_IP" ] || continue
      delete_rule=$(printf '%s\n' "$line" | sed 's/^-A /-D /')
      eval "iptables -t nat $delete_rule" || true
      ;;
    "-A POSTROUTING "*"-d $CP_LB_PRIVATE_IP/"*"-p tcp "*"-j MASQUERADE")
      [ -n "$CP_LB_PRIVATE_IP" ] || continue
      delete_rule=$(printf '%s\n' "$line" | sed 's/^-A /-D /')
      eval "iptables -t nat $delete_rule" || true
      ;;
  esac
done

iptables -t nat -C POSTROUTING -s "$PRIVATE_RANGE" ! -d "$PRIVATE_RANGE" -o eth0 -m comment --comment kube-hetzner-masquerade -j MASQUERADE 2>/dev/null \
  || iptables -t nat -A POSTROUTING -s "$PRIVATE_RANGE" ! -d "$PRIVATE_RANGE" -o eth0 -m comment --comment kube-hetzner-masquerade -j MASQUERADE

if [ "$ENABLE_CP_LB_PORT_FORWARD" = "true" ] && [ -n "$CP_LB_PRIVATE_IP" ]; then
  iptables -t nat -C PREROUTING -i eth0 -p tcp --dport "$KUBEAPI_PORT" -m comment --comment kube-hetzner-cp-lb-forward -j DNAT --to-destination "$CP_LB_PRIVATE_IP:$KUBEAPI_PORT" 2>/dev/null \
    || iptables -t nat -A PREROUTING -i eth0 -p tcp --dport "$KUBEAPI_PORT" -m comment --comment kube-hetzner-cp-lb-forward -j DNAT --to-destination "$CP_LB_PRIVATE_IP:$KUBEAPI_PORT"
  iptables -t nat -C POSTROUTING -d "$CP_LB_PRIVATE_IP" -p tcp --dport "$KUBEAPI_PORT" -m comment --comment kube-hetzner-cp-lb-masquerade -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -d "$CP_LB_PRIVATE_IP" -p tcp --dport "$KUBEAPI_PORT" -m comment --comment kube-hetzner-cp-lb-masquerade -j MASQUERADE
fi
EOF
chmod 0755 /usr/local/sbin/kube-hetzner-nat-router-rules

mkdir -p /etc/network/if-up.d
cat > /etc/network/if-up.d/kube-hetzner-nat-router <<'EOF'
#!/bin/sh
[ "$${IFACE:-}" = "eth0" ] || exit 0
/usr/local/sbin/kube-hetzner-nat-router-rules || true
EOF
chmod 0755 /etc/network/if-up.d/kube-hetzner-nat-router
/usr/local/sbin/kube-hetzner-nat-router-rules

%{if enable_redundancy~}
if ! dpkg -s jq keepalived >/dev/null 2>&1; then
  apt-get update
  apt-get install -y jq keepalived
fi
id -u keepalived_script >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin keepalived_script

mkdir -p /etc/keepalived /etc/systemd/system/keepalived.service.d
cat > /usr/local/bin/wait-for-ip.sh <<'EOF'
#!/bin/bash
TARGET_IP="${my_private_ip}"

echo "Waiting for $TARGET_IP to appear on private interface..."
while true; do
  INTERFACE=$(ip -o -4 addr show | awk -v target_ip="$TARGET_IP" '$4 ~ ("^" target_ip "/") {print $2; exit}')
  if [ -n "$INTERFACE" ]; then
    break
  fi
  sleep 1
done

sed "s/__NAT_PRIVATE_IFACE__/$INTERFACE/g" /etc/keepalived/keepalived.conf.tmpl > /etc/keepalived/keepalived.conf
echo "Private interface is $INTERFACE, keepalived config rendered."
EOF
chmod 0700 /usr/local/bin/wait-for-ip.sh

cat > /etc/systemd/system/wait-for-private-ip.service <<'EOF'
[Unit]
Description=Wait for Private Network IP
After=network.target
Before=keepalived.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/wait-for-ip.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/systemd/system/keepalived.service.d/override.conf <<'EOF'
[Unit]
Requires=wait-for-private-ip.service
After=wait-for-private-ip.service
EOF

cat > /etc/keepalived/keepalived.conf.tmpl <<'EOF'
global_defs {
    enable_script_security
    script_user keepalived_script
    max_auto_priority
}

vrrp_script check_internet {
    script "/usr/local/bin/check_wan.sh"
    interval 2
    fall 3
    rise 3
}

vrrp_instance VI_NAT {
    state BACKUP
    interface __NAT_PRIVATE_IFACE__
    virtual_router_id 51
    priority ${priority}
    advert_int 1
    nopreempt
    unicast_src_ip ${my_private_ip}
    unicast_peer {
%{for peer_ip in peer_private_ips~}
      ${peer_ip}
%{endfor~}
    }
    virtual_ipaddress {
      ${nat_gateway_ip} dev __NAT_PRIVATE_IFACE__
    }
    authentication {
      auth_type PASS
      auth_pass ${vip_auth_pass}
    }

    track_script {
      check_internet
    }

    notify_master "/usr/local/bin/hcloud-alias-failover.sh"
}
EOF

cat > /usr/local/bin/check_wan.sh <<'EOF'
#!/bin/bash

/usr/bin/ping -W 1 -c 1 8.8.8.8 >/dev/null 2>/dev/null
GOOGLE_PING=$?
/usr/bin/ping -W 1 -c 1 1.1.1.1 >/dev/null 2>/dev/null
CF_PING=$?

if [ $GOOGLE_PING -ne 0 ] && [ $CF_PING -ne 0 ]
then
    exit 1
else
    exit 0
fi
EOF
chown keepalived_script:keepalived_script /usr/local/bin/check_wan.sh
chmod 0744 /usr/local/bin/check_wan.sh

cat > /usr/local/bin/hcloud-alias-failover.sh <<'EOF'
#!/bin/bash
set -euo pipefail

MODE="$${1:-failover}"

# Load environment variables, including HCLOUD_TOKEN
ENV_FILE="/etc/keepalived/hcloud.env"
if [ -f "$ENV_FILE" ]
then
  source "$ENV_FILE"
else
  exit 1
fi

NET_ID="${network_id}"
VIP="${nat_gateway_ip}"
CLUSTER_NAME="${cluster_name}"

api_request() {
  curl -f -s --connect-timeout 5 --max-time 15 "$@"
}

assert_local_master() {
  ip -o -4 addr show | awk -v vip="$VIP" \
    '{split($4, address, "/"); if (address[1] == vip) found=1} END {exit !found}'
}

server_has_vip() {
  printf '%s' "$1" | jq -e --arg net_id "$NET_ID" --arg vip "$VIP" \
    'def ipv4: type == "string"
      and test("^(0|[1-9][0-9]{0,2})(\\.(0|[1-9][0-9]{0,2})){3}$")
      and (split(".") | all(.[]; tonumber <= 255));
    .server | select(type == "object") | .private_net | select(type == "array")
    | select(all(.[]; type == "object" and (.network | type) == "number"
        and (.alias_ips | type == "array" and all(.[]; ipv4))))
    | any(.[]; (.network | tostring) == $net_id and any(.alias_ips[]; . == $vip))' >/dev/null 2>&1
}

# API acceptance is not completion. Do not race the peer's release action.
wait_for_action() {
  local response="$1" action_id status deadline remaining request_timeout
  action_id=$(printf '%s' "$response" | jq -er '.action.id | numbers | select(. > 0 and . <= 9007199254740991 and floor == .)' 2>/dev/null) || return 1
  deadline=$((SECONDS + 60))
  while true; do
    # Always inspect a received response, even when the last GET used the remaining budget.
    status=$(printf '%s' "$response" | jq -er --argjson action_id "$action_id" '
      .action | select(type == "object" and .id == $action_id and (.id | type) == "number" and .id <= 9007199254740991
        and (.status | type) == "string" and has("error") and .error == null)
      | .status' 2>/dev/null) || return 1
    case "$status" in
      success) return 0 ;;
      running) ;;
      *) return 1 ;;
    esac
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    sleep 1
    remaining=$((deadline - SECONDS))
    [ "$remaining" -gt 0 ] || break
    request_timeout=15
    if [ "$remaining" -lt "$request_timeout" ]; then request_timeout=$remaining; fi
    response=$(api_request --max-time "$request_timeout" -H "Authorization: Bearer $HCLOUD_TOKEN" \
      "https://api.hetzner.cloud/v1/actions/$action_id") || return 1
  done
  echo "NAT alias action did not complete before the deadline." >&2
  return 1
}

if ! assert_local_master; then
  [ "$MODE" = "--self-heal" ] && exit 0
  exit 1
fi

if command -v flock >/dev/null 2>&1; then
  LOCK_FILE="$${HCLOUD_ALIAS_LOCK_FILE:-/var/lib/keepalived-hcloud/failover.lock}"
  LOCK_DIR=$(dirname "$LOCK_FILE")
  if [ -d "$LOCK_DIR" ] && [ -w "$LOCK_DIR" ]; then
    exec 9>"$LOCK_FILE"
    flock -w 60 9 || exit 1
  fi
fi

if ! assert_local_master; then
  [ "$MODE" = "--self-heal" ] && exit 0
  exit 1
fi

# Get own hcloud server id by calling metadata service
MY_ID=$(api_request http://169.254.169.254/hetzner/v1/metadata/instance-id)

case "$MY_ID" in
  ''|*[!0-9]*) exit 1 ;;
esac

if [ "$MODE" = "--self-heal" ]; then
  SERVER=$(api_request -H "Authorization: Bearer $HCLOUD_TOKEN" \
    "https://api.hetzner.cloud/v1/servers/$MY_ID")
  if server_has_vip "$SERVER"; then
    exit 0
  fi
fi

# Inspect all NAT routers for this cluster and converge VIP ownership on NET_ID
SERVERS_JSON=$(api_request -H "Authorization: Bearer $HCLOUD_TOKEN" \
  "https://api.hetzner.cloud/v1/servers?label_selector=role=nat_router,cluster=$CLUSTER_NAME")

PEER_RELEASES=$(printf '%s' "$SERVERS_JSON" | jq -er --arg my_id "$MY_ID" --arg net_id "$NET_ID" --arg vip "$VIP" '
  def ipv4: type == "string"
    and test("^(0|[1-9][0-9]{0,2})(\\.(0|[1-9][0-9]{0,2})){3}$")
    and (split(".") | all(.[]; tonumber <= 255));
  .servers | select(type == "array")
  | select(all(.[]; type == "object"
      and (.id | type) == "number" and .id > 0 and .id <= 9007199254740991 and (.id | floor) == .id and (.id | tostring | test("^[1-9][0-9]*$"))
      and (.private_net | type) == "array"
      and all(.private_net[]; type == "object" and (.network | type) == "number"
        and (.alias_ips | type) == "array" and all(.alias_ips[]; ipv4))))
  | [ .[]
      | select((.id | tostring) != $my_id)
      | .id as $id
      | .private_net[]
      | select((.network | tostring) == $net_id and any(.alias_ips[]; . == $vip))
      | "\($id)\t\([.alias_ips[] | select(. != $vip)] | tojson)"
    ] | join("\n")
')

MY_HAS_VIP=$(printf '%s' "$SERVERS_JSON" | jq -r --arg my_id "$MY_ID" --arg net_id "$NET_ID" --arg vip "$VIP" '
  any(.servers[]; (.id | tostring) == $my_id
    and any(.private_net[]; (.network | tostring) == $net_id and any(.alias_ips[]; . == $vip)))
')

OWN_TARGET_ALIASES=$(printf '%s' "$SERVERS_JSON" | jq -er --arg my_id "$MY_ID" --arg net_id "$NET_ID" --arg vip "$VIP" '
  ([ .servers[]
     | select((.id | tostring) == $my_id)
     | .private_net[]
     | select((.network | tostring) == $net_id)
     | .alias_ips[]
   ] + [$vip]) | unique | tojson
')

# Remove VIP from any peer NAT router currently holding it on this network
if [ -n "$PEER_RELEASES" ]; then
  while IFS=$'\t' read -r PEER_ID PEER_REMAINING_ALIASES; do
    [ -n "$PEER_ID" ] || continue
    assert_local_master
    ACTION=$(api_request -X POST "https://api.hetzner.cloud/v1/servers/$PEER_ID/actions/change_alias_ips" \
      -H "Authorization: Bearer $HCLOUD_TOKEN" -H "Content-Type: application/json" \
      -d "{\"network\": $NET_ID, \"alias_ips\": $PEER_REMAINING_ALIASES}")
    wait_for_action "$ACTION"
  done <<< "$PEER_RELEASES"
fi

# Assign VIP to Me if not already owned
if [ "$MY_HAS_VIP" != "true" ]; then
  assert_local_master
  ACTION=$(api_request -X POST "https://api.hetzner.cloud/v1/servers/$MY_ID/actions/change_alias_ips" \
    -H "Authorization: Bearer $HCLOUD_TOKEN" -H "Content-Type: application/json" \
    -d "{\"network\": $NET_ID, \"alias_ips\": $OWN_TARGET_ALIASES}")
  wait_for_action "$ACTION"
fi

SERVER=$(api_request -H "Authorization: Bearer $HCLOUD_TOKEN" \
  "https://api.hetzner.cloud/v1/servers/$MY_ID")
server_has_vip "$SERVER"
EOF
chown keepalived_script:keepalived_script /usr/local/bin/hcloud-alias-failover.sh
chmod 0700 /usr/local/bin/hcloud-alias-failover.sh

install -d -o keepalived_script -g keepalived_script -m 0700 /var/lib/keepalived-hcloud

cat > /etc/systemd/system/hcloud-alias-selfheal.service <<'EOF'
[Unit]
Description=Reconcile Hetzner Cloud NAT VIP alias IP when VRRP master
After=network-online.target keepalived.service
Wants=network-online.target

[Service]
Type=oneshot
User=keepalived_script
Group=keepalived_script
StateDirectory=keepalived-hcloud
StateDirectoryMode=0700
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ExecStart=/usr/local/bin/hcloud-alias-failover.sh --self-heal
EOF

cat > /etc/systemd/system/hcloud-alias-selfheal.timer <<'EOF'
[Unit]
Description=Periodically verify Hetzner Cloud NAT VIP alias IP ownership

[Timer]
OnBootSec=15s
OnUnitActiveSec=20s
AccuracySec=1s
RandomizedDelaySec=2s
Unit=hcloud-alias-selfheal.service

[Install]
WantedBy=timers.target
EOF

cat > /etc/keepalived/hcloud.env <<'EOF'
export HCLOUD_TOKEN="${hcloud_token}"
EOF
chown keepalived_script:keepalived_script /etc/keepalived/hcloud.env
chmod 0600 /etc/keepalived/hcloud.env

systemctl daemon-reload
systemctl enable wait-for-private-ip.service
systemctl restart wait-for-private-ip.service
systemctl enable keepalived
systemctl restart keepalived
systemctl enable --now hcloud-alias-selfheal.timer
%{endif~}

%{if enable_ssh_port_reconcile || length(ssh_additional_ports) > 0~}
mkdir -p /etc/ssh/sshd_config.d
KH_SSHD_CONF="/etc/ssh/sshd_config.d/kube-hetzner.conf"
KH_SSHD_BACKUP=""
KH_SSHD_HAD_CONF=false
kh_restore_sshd_conf() {
  if [ "$KH_SSHD_HAD_CONF" = "true" ] && [ -n "$KH_SSHD_BACKUP" ] && [ -f "$KH_SSHD_BACKUP" ]; then
    mv -f "$KH_SSHD_BACKUP" "$KH_SSHD_CONF"
  elif [ "$KH_SSHD_HAD_CONF" = "false" ]; then
    rm -f "$KH_SSHD_CONF"
  fi
}
if [ -f "$KH_SSHD_CONF" ]; then
  KH_SSHD_HAD_CONF=true
  KH_SSHD_BACKUP="$(mktemp /tmp/kube-hetzner-sshd.conf.XXXXXX)"
  cp -p "$KH_SSHD_CONF" "$KH_SSHD_BACKUP"
fi
cat > "$KH_SSHD_CONF" <<'EOF'
Port ${ssh_port}
%{for extra_port in ssh_additional_ports~}
Port ${extra_port}
%{endfor~}
PasswordAuthentication no
X11Forwarding no
MaxAuthTries ${ssh_max_auth_tries}
AllowTcpForwarding yes
AllowAgentForwarding yes
AuthorizedKeysFile .ssh/authorized_keys
%{if enable_sudo~}
PermitRootLogin no
%{endif~}
EOF
if ! sshd -t; then
  echo "ERROR: sshd -t failed after updating $KH_SSHD_CONF; restoring previous config" >&2
  kh_restore_sshd_conf
  exit 1
fi
if ! (systemctl restart ssh || systemctl restart sshd); then
  echo "ERROR: failed to restart sshd; rolling back" >&2
  kh_restore_sshd_conf
  systemctl restart ssh || systemctl restart sshd || true
  exit 1
fi
if command -v ss >/dev/null 2>&1; then
  for kh_port in ${join(" ", concat([ssh_port], ssh_additional_ports))}; do
    kh_listening=false
    for _ in 1 2 3 4 5; do
      if ss -tlnHp | awk -v port="$kh_port" '{ n = split($4, parts, ":"); if (parts[n] == port && $0 ~ /users:\(\("(sshd|systemd)"/) found=1 } END { exit !found }'; then
        kh_listening=true
        break
      fi
      sleep 1
    done
    if [ "$kh_listening" != "true" ]; then
      echo "ERROR: sshd is not listening on port $kh_port after restart; rolling back" >&2
      kh_restore_sshd_conf
      systemctl restart ssh || systemctl restart sshd || true
      exit 1
    fi
  done
fi
[ -n "$KH_SSHD_BACKUP" ] && rm -f "$KH_SSHD_BACKUP" || true
%{else~}
systemctl restart ssh || systemctl restart sshd || true
%{endif~}
