#!/usr/bin/env bash
# Writes the kubeconfig to hand to the tenant. Needs admin on context `lamg`.
#   ./make-kubeconfig.sh [output file]     default: ~/jhonny-kubeconfig.yaml
# Revoke: kubectl --context lamg delete secret jhonny-kubectl -n jhonny-system
# (ArgoCD recreates it with a new token, the old one stays dead).
set -euo pipefail
OUT="${1:-$HOME/jhonny-kubeconfig.yaml}"
K=(kubectl --context lamg -n jhonny-system get secret jhonny-kubectl)

umask 077
CA="$("${K[@]}" -o jsonpath='{.data.ca\.crt}')"
TOKEN="$("${K[@]}" -o jsonpath='{.data.token}' | base64 -d)"
cat > "$OUT" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: lamg
    cluster:
      server: https://80.241.214.254:6443
      certificate-authority-data: $CA
users:
  - name: jhonny
    user:
      token: $TOKEN
contexts:
  - name: jhonny
    context:
      cluster: lamg
      user: jhonny
      namespace: jhonny
current-context: jhonny
EOF
echo "wrote $OUT"
