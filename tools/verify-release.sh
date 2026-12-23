#!/usr/bin/env bash
# Release gate for repo.cylo.net/openvpn:2.6.16-3. Run on the builder with the
# freshly built image as the only argument. Exits 0 only when every check
# passes and the registry confirms the tag does not exist yet.
set -uo pipefail

case "${1:-}" in
    repo.cylo.net/openvpn:2.6.16-3) EXPECTED_VERSION="2.6.16-3" ;;
    *) echo "Unsupported OpenVPN release candidate: ${1:-<none>}" >&2; exit 1 ;;
esac
NEW_IMAGE="$1"
# The releases that instances update from, pinned by digest. The 2.6.8 image is
# tagged "latest" in the registry.
DIGEST_2_6_8="sha256:c0292b23b29b0c4de19d83d6fe492eac83d0df55b11420bd130906ff5a51146a"
BASELINES="
2.6.8    ${DIGEST_2_6_8}
2.6.16   sha256:a1d7a8637f1d3ebd698fdd57d388b5b124212a528fcde7b262ed9a90f74527a6
2.6.16-1 sha256:446009920938001fe5fd78ecc63bf98c700235f972d8af35b7d065bba90352ed
2.6.16-2 sha256:089ad863f79f6e7e7995c277bfb533b38849b3b9e383c1a75f3c50fca855cfd8
"

for required_command in curl docker jq; do
    command -v "${required_command}" >/dev/null 2>&1 || { echo "Missing release-gate dependency: ${required_command}" >&2; exit 1; }
done

NONCE="$(date +%s)$$"
case "${NONCE}" in ''|*[!0-9]*) exit 1 ;; esac
P="openvpn-gate-${NONCE}"
REGISTRY_RESPONSE="$(mktemp /tmp/openvpn-registry-response.XXXXXX)"
WORK="$(mktemp -d /tmp/openvpn-gate.XXXXXX)"
# What complexPassword allows: spaces, quotes, $, a backslash and % too.
SPECIAL="Gate 'x' \"y\" \$HOME \\n %s ${NONCE}"
failures=0

cleanup() {
    docker rm -f "${P}-old" "${P}-up" "${P}-fresh" "${P}-killed" "${P}-client" >/dev/null 2>&1 || true
    docker volume ls -q --filter "name=^${P}-" | xargs -r docker volume rm >/dev/null 2>&1 || true
    rm -rf "${REGISTRY_RESPONSE}" "${WORK}"
}
trap cleanup EXIT INT TERM

http_code() { # container path [user:password]
    docker exec "$1" curl -s -o /dev/null -w '%{http_code}' ${3:+-u "$3"} "http://127.0.0.1$2"
}

expect() { # container path code [user:password]
    local who="${4:-none}" got
    who="${who%%:*}"
    got="$(http_code "$1" "$2" "${4:-}")"
    if [[ "${got}" == "$3" ]]; then
        echo "ok   ${who} $2 -> ${got}"
    else
        echo "FAIL ${who} $2 -> ${got} (want $3)"
        failures=$((failures + 1))
    fi
}

expect_ipv6_push() { # container lines
    local got
    got="$(docker exec "$1" grep -cE '^push "(block-ipv6|route-ipv6 .*)"$' /etc/openvpn/openvpn.conf)"
    if [[ "${got}" == "$2" ]]; then
        echo "ok   IPv6 push lines: ${got}"
    else
        echo "FAIL IPv6 push lines: ${got} (want $2)"
        failures=$((failures + 1))
    fi
}

wait_ready() {
    local i
    for i in $(seq 1 180); do
        if docker exec "$1" test -f /configs/config.ovpn 2>/dev/null && [[ "$(http_code "$1" /config.ovpn)" == 401 ]]; then
            return 0
        fi
        sleep 2
    done
    echo "FAIL $1 did not become ready" >&2
    return 1
}

start() { # name volume-prefix image [password]
    docker create --name "$1" --cap-add=NET_ADMIN \
        --add-host api.cylo.io:127.0.0.1 --add-host api.cylo.net:127.0.0.1 \
        -e OPENVPN_USER=admin -e OPENVPN_PASSWORD="${4:-GateAdmin123}" \
        -e DOMAIN=localhost -e EXTERNAL_PORT=1194 -e VIRTUAL_HOST=localhost \
        -e INSTANCE_ID=gate -e SKIP_APPBOX_CALLBACK=1 \
        -v "$2-configs:/configs" -v "$2-openvpn:/etc/openvpn" "$3" >/dev/null || return 1
    # 2.6.8 has no SKIP_APPBOX_CALLBACK; with this file it sends no callback.
    : >"${WORK}/empty"
    [[ "$3" != *"@${DIGEST_2_6_8}" ]] || docker cp "${WORK}/empty" "$1:/etc/app_configured" >/dev/null
    docker start "$1" >/dev/null
}

expect_log_clean() { # container
    docker logs "$1" >"${WORK}/log" 2>&1
    if grep -qF -e "${NONCE}" "${WORK}/log"; then
        echo "FAIL a password is in the log of $1"
        failures=$((failures + 1))
    else
        echo "ok   no password in the container log"
    fi
}

# Connect to a server with a client profile, from another container.
expect_vpn() { # server-container profile-file
    local address i
    address="$(docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' "$1")"
    sed "s/^remote .*/remote ${address} 1194 udp/" "$2" >"${WORK}/client.ovpn"
    docker rm -f "${P}-client" >/dev/null 2>&1
    docker create --name "${P}-client" --cap-add=NET_ADMIN --device /dev/net/tun \
        --entrypoint openvpn "${NEW_IMAGE}" --config /client.ovpn >/dev/null
    docker cp "${WORK}/client.ovpn" "${P}-client:/client.ovpn" >/dev/null
    docker start "${P}-client" >/dev/null
    for i in $(seq 1 30); do
        docker logs "${P}-client" >"${WORK}/log" 2>&1
        if grep -q 'Initialization Sequence Completed' "${WORK}/log"; then
            echo "ok   VPN connects with $(basename "$2")"
            return
        fi
        sleep 1
    done
    echo "FAIL VPN does not connect with $(basename "$2")"
    tail -5 "${WORK}/log"
    failures=$((failures + 1))
}

while read -r version digest; do
    [[ -n "${version}" ]] || continue
    echo "== update from ${version}"
    baseline="repo.cylo.net/openvpn@${digest}"
    data="${P}-${version}"
    docker rm -f "${P}-up" >/dev/null 2>&1
    docker pull -q "${baseline}" >/dev/null || { echo "Cannot pull baseline image" >&2; exit 1; }
    start "${P}-old" "${data}" "${baseline}" && wait_ready "${P}-old" || exit 1
    docker exec "${P}-old" /scripts/adduser.sh alice GateAlice123 >/dev/null 2>&1
    docker cp "${P}-old:/configs/config.ovpn" "${WORK}/config.ovpn" >/dev/null
    docker cp "${P}-old:/configs/alice.ovpn" "${WORK}/alice.ovpn" >/dev/null
    docker rm -f "${P}-old" >/dev/null

    start "${P}-up" "${data}" "${NEW_IMAGE}" && wait_ready "${P}-up" || exit 1
    expect_ipv6_push "${P}-up" 5
    expect "${P}-up" /config.ovpn 401
    expect "${P}-up" /config.ovpn 401 admin:wrong
    expect "${P}-up" /config.ovpn 200 admin:GateAdmin123
    expect "${P}-up" /alice.ovpn 404 admin:GateAdmin123
    if [[ "${version}" == 2.6.8 ]]; then
        # 2.6.8 stores no hash for added users, so they never could log in.
        expect "${P}-up" /alice.ovpn 401 alice:GateAlice123
    else
        expect "${P}-up" /alice.ovpn 200 alice:GateAlice123
        expect "${P}-up" /config.ovpn 404 alice:GateAlice123
        expect "${P}-up" /admin.ovpn 404 alice:GateAlice123
        expect "${P}-up" / 404 alice:GateAlice123
    fi
    # The profiles that the previous release handed out.
    expect_vpn "${P}-up" "${WORK}/config.ovpn"
    expect_vpn "${P}-up" "${WORK}/alice.ovpn"
done <<<"${BASELINES}"

echo "== password changes on the last updated install"
docker exec "${P}-up" /moduser.sh "${SPECIAL}" >/dev/null 2>&1
expect "${P}-up" /config.ovpn 200 "admin:${SPECIAL}"
expect "${P}-up" /admin.ovpn 200 "admin:${SPECIAL}"
expect "${P}-up" /config.ovpn 401 admin:GateAdmin123
docker exec "${P}-up" /scripts/moduser.sh alice "${SPECIAL}-alice" >/dev/null 2>&1
expect "${P}-up" /alice.ovpn 200 "alice:${SPECIAL}-alice"
expect "${P}-up" /alice.ovpn 401 alice:GateAlice123
docker exec "${P}-up" /scripts/deluser.sh alice >/dev/null 2>&1
expect "${P}-up" /alice.ovpn 401 "alice:${SPECIAL}-alice"

echo "== restart"
docker restart "${P}-up" >/dev/null && wait_ready "${P}-up" || exit 1
expect_ipv6_push "${P}-up" 5
expect "${P}-up" /config.ovpn 200 "admin:${SPECIAL}"
for process in "openvpn --config" "nginx: master"; do
    if docker exec "${P}-up" pgrep -f "${process}" >/dev/null; then
        echo "ok   process running: ${process}"
    else
        echo "FAIL process not running: ${process}"
        failures=$((failures + 1))
    fi
done

echo "== profiles deleted by the owner"
docker cp "${P}-up:/configs/config.ovpn" "${WORK}/config.ovpn" >/dev/null
docker exec "${P}-up" sh -c 'rm -f /configs/*' && docker restart "${P}-up" >/dev/null && wait_ready "${P}-up" || exit 1
expect "${P}-up" /config.ovpn 200 "admin:${SPECIAL}"
expect_vpn "${P}-up" "${WORK}/config.ovpn"

echo "== fresh install"
start "${P}-fresh" "${P}-fresh" "${NEW_IMAGE}" "${SPECIAL}" && wait_ready "${P}-fresh" || exit 1
expect_ipv6_push "${P}-fresh" 5
docker exec "${P}-fresh" /scripts/adduser.sh bob "${SPECIAL}-bob" >/dev/null 2>&1
expect "${P}-fresh" /config.ovpn 200 "admin:${SPECIAL}"
expect "${P}-fresh" /config.ovpn 401 admin:Gate
expect "${P}-fresh" /bob.ovpn 200 "bob:${SPECIAL}-bob"
expect "${P}-fresh" /config.ovpn 404 "bob:${SPECIAL}-bob"
if docker exec "${P}-fresh" cat /etc/openvpn/.htpasswd | grep -qvE '^[a-z]+:\$6\$'; then
    echo "FAIL a password is not hashed with SHA-512"
    failures=$((failures + 1))
else
    echo "ok   passwords are hashed with SHA-512"
fi
expect_log_clean "${P}-fresh"
docker cp "${P}-fresh:/configs/config.ovpn" "${WORK}/config.ovpn" >/dev/null
expect_vpn "${P}-fresh" "${WORK}/config.ovpn"
if [[ "$(docker exec "${P}-fresh" grep -c -- '-----BEGIN' /configs/bob.ovpn)" == 4 ]]; then
    echo "ok   bob.ovpn has key, cert, ca and tls-auth blocks"
else
    echo "FAIL bob.ovpn is incomplete"
    failures=$((failures + 1))
fi

echo "== first start killed part-way"
start "${P}-killed" "${P}-killed" "${NEW_IMAGE}" "${SPECIAL}" || exit 1
for _ in $(seq 1 600); do
    docker exec "${P}-killed" test -e /etc/openvpn/pki/ca.crt 2>/dev/null && break
    sleep 0.1
done
docker kill "${P}-killed" >/dev/null
docker cp "${P}-killed:/configs/config.ovpn" "${WORK}/config.ovpn" >/dev/null 2>&1 && { echo "Setup finished before it was killed" >&2; exit 1; }
docker start "${P}-killed" >/dev/null && wait_ready "${P}-killed" || exit 1
expect "${P}-killed" /config.ovpn 200 "admin:${SPECIAL}"
docker cp "${P}-killed:/configs/config.ovpn" "${WORK}/config.ovpn" >/dev/null
expect_vpn "${P}-killed" "${WORK}/config.ovpn"
expect_log_clean "${P}-killed"

if (( failures > 0 )); then
    echo "${failures} check(s) failed; refusing publication" >&2
    exit 1
fi

echo "== registry"
docker_config="${DOCKER_CONFIG:-${HOME}/.docker}/config.json"
registry_auth="$(jq -er '(.auths["repo.cylo.net"].auth // .auths["https://repo.cylo.net"].auth // empty)' "${docker_config}" 2>/dev/null)" || {
    echo "Authenticated registry credentials unavailable; refusing publication" >&2
    exit 1
}
if ! registry_status="$(printf 'header = "Authorization: Basic %s"\n' "${registry_auth}" |
    curl --config - --silent --show-error --connect-timeout 10 --max-time 60 \
        --output "${REGISTRY_RESPONSE}" --write-out '%{http_code}' \
        --header 'Accept: application/vnd.docker.distribution.manifest.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.oci.image.index.v1+json' \
        "https://repo.cylo.net/v2/openvpn/manifests/${EXPECTED_VERSION}")"; then
    echo "Registry request failed; tag state is indeterminate" >&2
    exit 1
fi
unset registry_auth
if [[ "${registry_status}" == 404 ]] &&
    jq -e '.errors | type == "array" and any(.[]; .code == "MANIFEST_UNKNOWN")' "${REGISTRY_RESPONSE}" >/dev/null; then
    echo "Registry confirms ${NEW_IMAGE} is absent"
elif [[ "${registry_status}" == 200 ]]; then
    echo "Refusing to overwrite ${NEW_IMAGE}" >&2
    exit 1
else
    echo "Registry HTTP ${registry_status}; tag absence not proven" >&2
    exit 1
fi

echo "Release gate passed for ${NEW_IMAGE}"
