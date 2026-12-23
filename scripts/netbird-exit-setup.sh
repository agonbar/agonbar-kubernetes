#!/usr/bin/env bash
# NetBird management side of the two internet exits (deployments/netbird-exit).
# Idempotent: creates whatever is missing, never edits or deletes.
#
#   exit-users   SSO users allowed to use the exits (set as their user auto_group)
#   exit-aya     the exit pod on an aya house node
#   exit-lamg    the exit pod on a lamg house node
#   exit-ovh     the exit pod on ovh02
#   route        what the guest picks in the client, named by role:
#                exit-home (aya, the default), exit-home-backup (lamg), exit-ovh;
#                0.0.0.0/0 via each pod, masquerade, distributed to exit-users only
#   policy       exit-users -> each exit group, nothing else
#
# The setup keys go straight into the Secret netbird-exit/netbird-exit-keys
# (keys NB_SETUP_KEY_AYA / NB_SETUP_KEY_LAMG / NB_SETUP_KEY_OVH), never to stdout or git.
# The exits are fenced off from anything private by the NetworkPolicy in the
# manifest, not by NetBird: an exit route covers 10/8 and 192.168/16 too.
#
#   scripts/netbird-exit-setup.sh            create what is missing
#   scripts/netbird-exit-setup.sh status     show what exists
#   scripts/netbird-exit-setup.sh guest EMAIL [HOURS]
#       wait up to HOURS (default 24) for EMAIL's first SSO login, then approve
#       the user as a plain `user` with auto_groups [exit-users] and turn off
#       login expiration on each of their peers, so they are not sent back to
#       the Authentik login every 24 h. Stops once a peer has been handled.
set -euo pipefail

API=https://netbird.senseivision.ai/api
CTX=${KUBE_CONTEXT:-lamg}
TOKEN=$(bitwarden-mcp bw get password netbird-pat 2>/dev/null)
[ -n "$TOKEN" ] || { echo "no netbird-pat in Bitwarden" >&2; exit 1; }

nb() { # nb METHOD PATH [JSON]
  curl -sf -X "$1" -H "Authorization: Token $TOKEN" -H 'Content-Type: application/json' \
    "$API/$2" ${3:+--data "$3"}
}

group_id() { nb GET groups | jq -r --arg n "$1" '.[] | select(.name == $n) | .id'; }

ensure_group() {
  local id; id=$(group_id "$1")
  if [ -z "$id" ]; then
    id=$(nb POST groups "$(jq -nc --arg n "$1" '{name: $n, peers: []}')" | jq -r .id)
    echo "group $1 created" >&2
  fi
  echo "$id"
}

ensure_setup_key() { # name group_id secret_key
  if nb GET setup-keys | jq -e --arg n "$1" '.[] | select(.name == $n and .valid)' >/dev/null; then
    return
  fi
  local key
  key=$(nb POST setup-keys "$(jq -nc --arg n "$1" --arg g "$2" \
    '{name: $n, type: "reusable", expires_in: 31536000, auto_groups: [$g], usage_limit: 0, ephemeral: true}')" | jq -r .key)
  kubectl --context "$CTX" create namespace netbird-exit --dry-run=client -o yaml | kubectl --context "$CTX" apply -f - >/dev/null
  kubectl --context "$CTX" -n netbird-exit patch secret netbird-exit-keys --type merge \
    -p "$(jq -nc --arg k "$3" --arg v "$key" '{stringData: {($k): $v}}')" >/dev/null 2>&1 ||
    kubectl --context "$CTX" -n netbird-exit create secret generic netbird-exit-keys --from-literal="$3=$key" >/dev/null
  echo "setup key $1 created, stored as $3" >&2
  echo "now reseal netbird-exit-keys into deployments/netbird-exit/sealedsecrets.yaml, or the old value comes back" >&2
}

ensure_route() { # network_id description peer_group users_group skip_auto_apply
  if nb GET routes | jq -e --arg n "$1" '.[] | select(.network_id == $n)' >/dev/null; then return; fi
  nb POST routes "$(jq -nc --arg n "$1" --arg d "$2" --arg pg "$3" --arg ug "$4" --argjson skip "$5" \
    '{network_id: $n, description: $d, enabled: true, network: "0.0.0.0/0", metric: 9999,
      masquerade: true, keep_route: true, peer_groups: [$pg], groups: [$ug],
      access_control_groups: [$pg], skip_auto_apply: $skip}')" >/dev/null
  echo "route $1 created" >&2
}

ensure_policy() { # name src dst
  if nb GET policies | jq -e --arg n "$1" '.[] | select(.name == $n)' >/dev/null; then return; fi
  nb POST policies "$(jq -nc --arg n "$1" --arg s "$2" --arg d "$3" \
    '{name: $n, enabled: true, rules: [{name: $n, enabled: true, action: "accept",
      bidirectional: false, protocol: "all", sources: [$s], destinations: [$d]}]}')" >/dev/null
  echo "policy $1 created" >&2
}

if [ "${1:-}" = status ]; then
  nb GET groups | jq -r '.[] | select(.name | startswith("exit-")) | "group  \(.name)  peers=\(.peers_count)"'
  nb GET routes | jq -r '.[] | select(.network_id | startswith("exit-")) | "route  \(.network_id)  \(.network)  enabled=\(.enabled)"'
  nb GET policies | jq -r '.[] | select(.name | startswith("exit-")) | "policy \(.name)"'
  nb GET peers | jq -r '.[] | select(any(.groups[]; .name | startswith("exit-"))) |
    "peer   \(.name)  \(.ip)  connected=\(.connected)  groups=\(.groups | map(.name) | join(","))"'
  exit
fi

if [ "${1:-}" = guest ]; then
  email=${2:?usage: $0 guest EMAIL [HOURS]}
  deadline=$(( $(date +%s) + ${3:-24} * 3600 ))
  users=$(group_id exit-users)
  while [ "$(date +%s)" -lt "$deadline" ]; do
    user=$(nb GET users | jq -c --arg e "$email" '.[] | select(.email == $e)' || true)
    if [ -n "$user" ]; then
      uid=$(jq -r .id <<<"$user")
      if [ "$(jq -r .pending_approval <<<"$user")" = true ]; then
        nb POST "users/$uid/approve" >/dev/null && echo "$(date -Is) approved $email"
      fi
      if ! jq -e --arg g "$users" '.auto_groups | index($g)' <<<"$user" >/dev/null || [ "$(jq -r .role <<<"$user")" != user ]; then
        nb PUT "users/$uid" "$(jq -nc --arg g "$users" '{role: "user", auto_groups: [$g], is_blocked: false}')" >/dev/null &&
          echo "$(date -Is) $email -> role user, auto_groups [exit-users]"
      fi
      done_peers=0
      while read -r peer; do
        [ -n "$peer" ] || continue
        done_peers=1
        if [ "$(jq -r .login_expiration_enabled <<<"$peer")" = true ]; then
          nb PUT "peers/$(jq -r .id <<<"$peer")" "$(jq -c '{name, ssh_enabled, login_expiration_enabled: false,
            inactivity_expiration_enabled: false}' <<<"$peer")" >/dev/null &&
            echo "$(date -Is) login expiration off on peer $(jq -r .name <<<"$peer")"
        fi
      done < <(nb GET peers | jq -c --arg u "$uid" '.[] | select(.user_id == $u)')
      [ "$done_peers" = 1 ] && { echo "$(date -Is) done"; exit 0; }
    fi
    sleep 30
  done
  echo "$(date -Is) gave up waiting for $email" >&2
  exit 1
fi

users=$(ensure_group exit-users)
aya=$(ensure_group exit-aya)
lamg=$(ensure_group exit-lamg)
ovh=$(ensure_group exit-ovh)
ensure_setup_key netbird-exit-aya "$aya" NB_SETUP_KEY_AYA
ensure_setup_key netbird-exit-lamg "$lamg" NB_SETUP_KEY_LAMG
ensure_setup_key netbird-exit-ovh "$ovh" NB_SETUP_KEY_OVH
# Home (aya) is the default exit; the other two are opt-in from the client menu.
ensure_route exit-home "Salida casa (aya)" "$aya" "$users" false
ensure_route exit-home-backup "Salida casa respaldo (lamg)" "$lamg" "$users" true
ensure_route exit-ovh "Salida OVH" "$ovh" "$users" true
ensure_policy exit-users-to-aya "$users" "$aya"
ensure_policy exit-users-to-lamg "$users" "$lamg"
ensure_policy exit-users-to-ovh "$users" "$ovh"
