#!/bin/bash
# Do not add `set -x`: the trace would copy OPENVPN_PASSWORD and the callback
# token in INSTANCE_ID into the container log.

CONFIG_FLAG="/etc/app_configured"

# =============================================================================
# Platform Callback
# =============================================================================

callback_installed() {
    if [[ "${SKIP_APPBOX_CALLBACK:-0}" == "1" ]]; then
        echo "Skipping Appbox callback (SKIP_APPBOX_CALLBACK=1)"
        return 0
    fi

    local callback_url="https://api.cylo.net/v1/apps/installed/${INSTANCE_ID}"
    local headers=(
        -H "Accept: application/json"
        -H "Content-Type:application/json"
    )

    if [[ -n "${CALLBACK_TOKEN:-}" ]]; then
        headers+=(-H "Authorization: Bearer ${CALLBACK_TOKEN}")
    fi

    until curl -fsS -o /dev/null "${headers[@]}" -X POST "${callback_url}"; do
        sleep 5
    done
}

# =============================================================================
# Per-boot setup
# =============================================================================

mkdir -p /var/tmp/nginx/

# Migration: move .htpasswd from old location (pre-2.0 images stored it at /)
if [[ -f /.htpasswd ]]; then
    mv /.htpasswd /etc/openvpn/.htpasswd
fi

# Fresh install: initialize PKI and create default VPN client
if [[ -z "$(ls -A /configs 2>/dev/null)" ]]; then
    # .htpasswd is written once the keys are complete. With it, only the
    # profiles are gone and the keys are still in use. Without it, any keys are
    # from a first start that failed or was cut short, and ovpn_initpki cannot reuse them.
    if [[ ! -s /etc/openvpn/.htpasswd ]]; then
        rm -rf /etc/openvpn/pki
        echo yes | /usr/local/bin/ovpn_genconfig -b -u udp://${DOMAIN}:${EXTERNAL_PORT} -C 'AES-256-GCM' -a 'SHA384' &&
        echo yes | /usr/local/bin/ovpn_initpki nopass &&
        echo yes | /usr/local/bin/easyrsa build-client-full config nopass &&
        printf '%s:%s\n' "${OPENVPN_USER}" "$(printf '%s\n' "${OPENVPN_PASSWORD}" | openssl passwd -6 -stdin)" > /etc/openvpn/.htpasswd
    fi
    /usr/local/bin/ovpn_getclient config > /tmp/config.ovpn && mv /tmp/config.ovpn /configs/config.ovpn
    sed -i 's#localhost#'${DOMAIN}'#g' /etc/nginx/sites-enabled/openvpn.conf
fi

# Only the install user may download config.ovpn; every other login gets
# just its own <username>.ovpn (see nginx-openvpn.conf). Fall back to the
# first .htpasswd entry, as moduser.sh does, if OPENVPN_USER isn't usable.
OVPN_OWNER=""
if [[ "${OPENVPN_USER:-}" =~ ^[A-Za-z0-9_.-]+$ ]] && grep -q "^${OPENVPN_USER}:" /etc/openvpn/.htpasswd 2>/dev/null; then
    OVPN_OWNER="${OPENVPN_USER}"
else
    OVPN_FIRST_USER=$(head -1 /etc/openvpn/.htpasswd 2>/dev/null | cut -d: -f1)
    if [[ "${OVPN_FIRST_USER}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
        OVPN_OWNER="${OVPN_FIRST_USER}"
    fi
fi
if [[ -n "${OVPN_OWNER}" ]]; then
    printf '"%s:/config.ovpn" /config.ovpn;\n' "${OVPN_OWNER}" > /etc/nginx/ovpn-owner.map
else
    : > /etc/nginx/ovpn-owner.map
fi

# Keep ovpn_env.sh in sync with current port/host (handles server migration)
if [[ -f /etc/openvpn/ovpn_env.sh ]]; then
    sed -i -E "s/^declare -x OVPN_CN=.*/declare -x OVPN_CN='${VIRTUAL_HOST}'/" /etc/openvpn/ovpn_env.sh
    sed -i -E "s/^declare -x OVPN_PORT=.*/declare -x OVPN_PORT='${EXTERNAL_PORT}'/" /etc/openvpn/ovpn_env.sh
fi

# Reconfigure on every boot (handles server migration)
IP_SUBNET=$(ifconfig eth0 | grep ' inet ' | awk '{print $2}' | awk -F ':' '{print $2}' | awk -F '.' '{print $1"."$2"."$3".0"}')

sed -i '/\.\.\.0/d' /etc/openvpn/openvpn.conf

sed -i '/push "route/d' /etc/openvpn/openvpn.conf
sed -i '/push route/d' /etc/openvpn/openvpn.conf
echo "push \"route ${IP_SUBNET} 255.255.255.0\"" >> /etc/openvpn/openvpn.conf

# The tunnel only carries IPv4. Without these options a dual-stack client's IPv6
# traffic bypasses the VPN.
# - OpenVPN 2.x routes IPv6 into the tunnel, where block-ipv6 rejects it. If the
#   client can't apply block-ipv6 (2.4 doesn't know it), the server drops it.
# - OpenVPN 3 (OpenVPN Connect) ignores the routes and relies on block-ipv6.
# - The routes are the ones "redirect-gateway ipv6" adds. Don't push that instead:
#   it redirects IPv4 for clients that removed redirect-gateway, and adding !ipv4
#   to it stops IPv4 redirection for everyone else.
# - 2.4 needs a gateway on each route. The address itself is unused.
# - Don't push ifconfig-ipv6. Linux clients with IPv6 disabled exit when they
#   can't set the address.
sed -i -E '/^push "(block-ipv6|route-ipv6 .*)"$/d' /etc/openvpn/openvpn.conf
echo 'push "block-ipv6"' >> /etc/openvpn/openvpn.conf
for IPV6_NET in ::/3 2000::/4 3000::/4 fc00::/7; do
    echo "push \"route-ipv6 ${IPV6_NET} fd15:53b6:dead::1\"" >> /etc/openvpn/openvpn.conf
done

sed -i '/tls-auth/d' /etc/openvpn/openvpn.conf
echo 'tls-auth /etc/openvpn/pki/ta.key 0' >> /etc/openvpn/openvpn.conf

while read -r CONFIG; do
    sed -i -E "s/remote ${VIRTUAL_HOST} [0-9]*/remote ${VIRTUAL_HOST} ${EXTERNAL_PORT}/g" /configs/${CONFIG}
done < <(ls -la /configs/ | grep 'ovpn' | awk '{print $9}')

# =============================================================================
# First boot of this container image
# =============================================================================

if [[ ! -f "${CONFIG_FLAG}" ]]; then
    touch "${CONFIG_FLAG}"

    # Upgrade: regenerate client certs if TLS key has changed
    while read -r CONFIG; do
        USER=$(echo ${CONFIG} | sed 's/.ovpn//g')
        grep -Pzo '(-----BEGIN OpenVPN Static key V1-----)[\sa-zA-Z0-9]*(-----END OpenVPN Static key V1-----)' /configs/"$USER".ovpn > /tmp/"$USER"_key
        USER_SHA=$(sha1sum < /tmp/"$USER"_key)
        grep -Pzo '(-----BEGIN OpenVPN Static key V1-----)[\sa-zA-Z0-9]*(-----END OpenVPN Static key V1-----)' /etc/openvpn/pki/ta.key > /tmp/ta_key
        TA_SHA=$(sha1sum < /tmp/ta_key)
        if [[ "$USER_SHA" != "$TA_SHA" ]]; then
            echo yes | /usr/local/bin/easyrsa build-client-full "$USER" nopass
            /usr/local/bin/ovpn_getclient "$USER" > /configs/"$USER".ovpn
        fi
    done < <(ls -la /configs/ | grep 'ovpn' | awk '{print $9}')

    callback_installed
fi

chmod 775 /configs/

exec "$@"
