#cloud-config
package_reboot_if_required: false
package_update: true
package_upgrade: true
packages:
- fail2ban
- python3-systemd
%{ if enable_redundancy ~}
- jq
- keepalived
%{ endif ~}

write_files:
  - path: /etc/network/interfaces
    content: |
      auto eth0
      iface eth0 inet dhcp
          post-up echo 1 > /proc/sys/net/ipv4/ip_forward
          post-up iptables -t nat -A POSTROUTING -s '${ private_network_ipv4_range }' ! -d '${ private_network_ipv4_range }' -o eth0 -j MASQUERADE
%{ if enable_cp_lb_port_forward ~}
          post-up iptables -t nat -A PREROUTING -i eth0 -p tcp --dport ${ kubernetes_api_port } -j DNAT --to-destination ${ cp_lb_private_ip }:${ kubernetes_api_port }
          post-up iptables -t nat -A POSTROUTING -d ${ cp_lb_private_ip } -p tcp --dport ${ kubernetes_api_port } -j MASQUERADE
%{ endif ~}
    append: true

  # Disable ssh password authentication
  - content: |
      Port ${ ssh_port }
%{ for extra_port in ssh_additional_ports ~}
      Port ${ extra_port }
%{ endfor ~}
      PasswordAuthentication no
      X11Forwarding no
      MaxAuthTries ${ ssh_max_auth_tries }
      AllowTcpForwarding yes
      AllowAgentForwarding yes
      AuthorizedKeysFile .ssh/authorized_keys
%{ if enable_sudo ~}
      PermitRootLogin no
%{ endif ~}
    path: /etc/ssh/sshd_config.d/kube-hetzner.conf
  - path: /etc/fail2ban/jail.d/sshd.local
    content: |
      [sshd]
      enabled = true
      port = ${ join(",", concat([ssh_port], ssh_additional_ports)) }
      backend = systemd
      journalmatch = _SYSTEMD_UNIT=ssh.service + _COMM=sshd
      maxretry = 5
      bantime = 86400

%{ if enable_redundancy ~}
  # We might run into race condition of keepalived starting and the private subnet ip being attached to the interface
  # in that case, keepalived would go into fault state if we don't wait for it
  - path: /usr/local/bin/wait-for-ip.sh
    permissions: '0700'
    content: |
      #!/bin/bash
      TARGET_IP="${ my_private_ip }"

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
  - path: /etc/systemd/system/wait-for-private-ip.service
    content: |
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
  - path: /etc/systemd/system/keepalived.service.d/override.conf
    content: |
      [Unit]
      # Require the specific IP wait service
      Requires=wait-for-private-ip.service
      After=wait-for-private-ip.service
  - path: /etc/keepalived/keepalived.conf.tmpl
    content: |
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
          priority ${ priority }
          advert_int 1
          nopreempt
          unicast_src_ip ${ my_private_ip }
          unicast_peer {
%{ for peer_ip in peer_private_ips ~}
            ${ peer_ip }
%{ endfor ~}
          }
          virtual_ipaddress {
            ${ vip } dev __NAT_PRIVATE_IFACE__
          }
          authentication {
            auth_type PASS
            auth_pass ${ vip_auth_pass }
          }

          track_script {
            check_internet
          }

          # Call Hetzner API for alias IP change
          notify_master "/usr/local/bin/hcloud-alias-failover.sh"
      }
  - path: /usr/local/bin/check_wan.sh
    owner: keepalived_script:keepalived_script
    defer: true
    permissions: '0744'
    content: |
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

  - path: /usr/local/bin/hcloud-alias-failover.sh
    owner: keepalived_script:keepalived_script
    defer: true
    permissions: '0700'
    content: |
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

      NET_ID="${ network_id }"
      VIP="${ vip }"
      CLUSTER_NAME="${ cluster_name }"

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

  - path: /etc/systemd/system/hcloud-alias-selfheal.service
    content: |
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
  - path: /etc/systemd/system/hcloud-alias-selfheal.timer
    content: |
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

  - path: /etc/keepalived/hcloud.env
    owner: keepalived_script:keepalived_script
    permissions: '0600'
    defer: true
    content: |
      export HCLOUD_TOKEN="${ hcloud_token }"
%{ endif ~}

users:
  - name: nat-router
    groups:
%{ if enable_sudo ~}
      - sudo
%{ endif ~}
%{ if enable_sudo ~}
    sudo:
      - ALL=(ALL) NOPASSWD:ALL
%{ endif ~}
# Add ssh authorized keys
    ssh_authorized_keys:
      ${replace(trimspace(sshAuthorizedKeysYaml), "\n", "\n      ")}
%{ if enable_redundancy ~}
  - name: keepalived_script
%{ endif ~}

# Apply DNS config
%{ if has_dns_servers ~}
manage_resolv_conf: true
resolv_conf:
  nameservers:
%{ for dns_server in dns_servers ~}
    - ${dns_server}
%{ endfor ~}
%{ endif ~}


runcmd:
  - [systemctl, 'enable', '--now', 'fail2ban']
  - [systemctl, 'restart', 'fail2ban']
  - [systemctl, 'restart', 'sshd']
  - [systemctl, 'restart', 'networking']
%{ if enable_redundancy ~}
  - [install, '-d', '-o', 'keepalived_script', '-g', 'keepalived_script', '-m', '0700', '/var/lib/keepalived-hcloud']
  - [systemctl, 'daemon-reload']
  - [systemctl, 'enable', 'wait-for-private-ip.service']
  - [systemctl, 'enable', 'keepalived']
  - [systemctl, 'restart', 'keepalived']
  - [systemctl, 'enable', '--now', 'hcloud-alias-selfheal.timer']
%{ endif ~}
