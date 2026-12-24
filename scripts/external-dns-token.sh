#!/usr/bin/env bash
# Creates the OVH API token of deployments/external-dns and seals it into
# deployments/external-dns/sealedsecrets.yaml. Nothing is written in plaintext
# and no value is echoed. Commit the file and set replicas to 1 afterwards.
#
# It is not the cert-manager token (ovh-dns-token-wizard.sh): external-dns has
# to list the account's zones, and that one can only see inside this zone.
set -euo pipefail

ZONE="adriangonzalezbarbosa.eu"
API="https://eu.api.ovh.com/1.0"
OUT="$(cd "$(dirname "$0")/.." && pwd)/deployments/external-dns/sealedsecrets.yaml"
R="/domain/zone/$ZONE"
URL="https://eu.api.ovh.com/createToken/?GET=/domain/zone&GET=$R/record&GET=$R/record/*&GET=$R/soa&POST=$R/record&PUT=$R/record/*&DELETE=$R/record/*&POST=$R/refresh"

echo "1. Abre esta página, con los permisos ya puestos:"
echo
echo "   $URL"
echo
echo "2. Script name: external-dns-lamg. Validity: Unlimited. Pulsa Create keys."
echo "3. Pega aquí los tres valores (no se ven al pegarlos)."
echo
read -rsp "Application key: " ak; echo
read -rsp "Application secret: " as; echo
read -rsp "Consumer key: " ck; echo

# get PATH: signed GET, prints the HTTP status code.
get() {
  local url="$API$1" ts sig
  ts=$(curl -s "$API/auth/time")
  sig="\$1\$$(printf '%s+%s+GET+%s++%s' "$as" "$ck" "$url" "$ts" | sha1sum | cut -d' ' -f1)"
  curl -s -o /dev/null -w '%{http_code}' -H "X-Ovh-Application: $ak" -H "X-Ovh-Consumer: $ck" \
    -H "X-Ovh-Timestamp: $ts" -H "X-Ovh-Signature: $sig" "$url"
}

for path in /domain/zone "$R/record" "$R/soa"; do
  code=$(get "$path")
  echo "GET $path -> $code"
  [[ "$code" == 200 ]] || { echo "OVH no acepta la clave. No se ha guardado nada." >&2; exit 1; }
done

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
export ak as ck
jq -n '{apiVersion: "v1", kind: "Secret", metadata: {name: "external-dns-ovh", namespace: "external-dns"},
        stringData: {OVH_APPLICATION_KEY: env.ak, OVH_APPLICATION_SECRET: env.as, OVH_CONSUMER_KEY: env.ck}}' \
  | kubeseal --context lamg -o yaml > "$tmp"
grep -q '^kind: SealedSecret' "$tmp" || { echo "kubeseal ha fallado. No se ha guardado nada." >&2; exit 1; }
cat "$tmp" > "$OUT"
echo "Guardado y cifrado en $OUT"
