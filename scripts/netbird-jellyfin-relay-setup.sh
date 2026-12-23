#!/usr/bin/env bash
# NetBird management side of deployments/jellyfin-relay: the relay pod in ns
# media reaches a remote Jellyfin server over NetBird and serves it publicly on
# ovh02:8097. Idempotent: creates whatever is missing, never deletes.
#
#   jellyfin-relay    the relay pod (setup key auto_group, ephemeral peers)
#   jellyfin-servers  the remote peer running Jellyfin
#   policy            jellyfin-relay -> jellyfin-servers, tcp/8096 only, one way
#
# The setup key and the server's NetBird IP go straight into the Secret
# media/jellyfin-relay (NB_SETUP_KEY, TARGET), never to stdout or git.
#
#   scripts/netbird-jellyfin-relay-setup.sh PEER_NAME   e.g. the Windows hostname
set -euo pipefail

PEER=${1:?usage: $0 PEER_NAME}
API=https://netbird.senseivision.ai/api
CTX=${KUBE_CONTEXT:-lamg}
TOKEN=$(bitwarden-mcp bw get password netbird-pat 2>/dev/null)
[ -n "$TOKEN" ] || { echo "no netbird-pat in Bitwarden" >&2; exit 1; }

nb() { # nb METHOD PATH [JSON]
  curl -sf -X "$1" -H "Authorization: Token $TOKEN" -H 'Content-Type: application/json' \
    "$API/$2" ${3:+--data "$3"}
}

ensure_group() {
  local id; id=$(nb GET groups | jq -r --arg n "$1" '.[] | select(.name == $n) | .id')
  if [ -z "$id" ]; then
    id=$(nb POST groups "$(jq -nc --arg n "$1" '{name: $n, peers: []}')" | jq -r .id)
    echo "group $1 created" >&2
  fi
  echo "$id"
}

peer=$(nb GET peers | jq -c --arg n "$PEER" '[.[] | select(.name == $n)] | if length == 1 then .[0] else empty end')
[ -n "$peer" ] || { echo "no single NetBird peer named $PEER" >&2; exit 1; }
peer_id=$(jq -r .id <<<"$peer")
peer_ip=$(jq -r .ip <<<"$peer")

relay=$(ensure_group jellyfin-relay)
servers=$(ensure_group jellyfin-servers)

# Add the server peer to jellyfin-servers, keeping the members already there.
members=$(nb GET "groups/$servers" | jq -c '[.peers[]?.id]')
if ! jq -e --arg p "$peer_id" 'index($p)' <<<"$members" >/dev/null; then
  nb PUT "groups/$servers" "$(jq -nc --argjson m "$members" --arg p "$peer_id" \
    '{name: "jellyfin-servers", peers: ($m + [$p])}')" >/dev/null
  echo "peer $PEER added to jellyfin-servers" >&2
fi

if ! nb GET policies | jq -e '.[] | select(.name == "jellyfin-relay-to-servers")' >/dev/null; then
  nb POST policies "$(jq -nc --arg s "$relay" --arg d "$servers" \
    '{name: "jellyfin-relay-to-servers", enabled: true, rules: [{name: "jellyfin-relay-to-servers",
      enabled: true, action: "accept", bidirectional: false, protocol: "tcp", ports: ["8096"],
      sources: [$s], destinations: [$d]}]}')" >/dev/null
  echo "policy jellyfin-relay-to-servers created" >&2
fi

key=
if ! nb GET setup-keys | jq -e '.[] | select(.name == "jellyfin-relay" and .valid)' >/dev/null; then
  key=$(nb POST setup-keys "$(jq -nc --arg g "$relay" \
    '{name: "jellyfin-relay", type: "reusable", expires_in: 31536000, auto_groups: [$g], usage_limit: 0, ephemeral: true}')" | jq -r .key)
  echo "setup key jellyfin-relay created" >&2
fi

data=$(jq -nc --arg t "$peer_ip" --arg k "$key" '{TARGET: $t} + (if $k == "" then {} else {NB_SETUP_KEY: $k} end)')
kubectl --context "$CTX" -n media patch secret jellyfin-relay --type merge -p "{\"stringData\": $data}" >/dev/null 2>&1 || {
  [ -n "$key" ] || { echo "Secret media/jellyfin-relay missing and the setup key already exists: revoke it and rerun" >&2; exit 1; }
  kubectl --context "$CTX" -n media create secret generic jellyfin-relay \
    --from-literal="TARGET=$peer_ip" --from-literal="NB_SETUP_KEY=$key" >/dev/null
}
echo "Secret media/jellyfin-relay: TARGET=$peer_ip" >&2
echo "if it changed, reseal it into deployments/jellyfin-relay/sealedsecrets.yaml, or the old value comes back" >&2
