#!/usr/bin/env bash
# Attacks the sandbox with the tenant's own credentials and checks it holds.
#   ./test-isolation.sh <tenant kubeconfig> <base domain> [tenant]   default: jhonny
# Needs admin on context `lamg` for the control pod, which proves that each
# blocked target does answer from outside the sandbox.
set -uo pipefail
KC="$1" DOMAIN="$2" TENANT="${3:-jhonny}"
J=(kubectl --kubeconfig "$KC")
A=(kubectl --context lamg -n default)
IMG=busybox:1.37
fails=0
ok()  { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fails=$((fails + 1)); }

cleanup() {
  "${J[@]}" delete deploy,svc,ingress,pvc,pod -l isolation-test=1 --wait=false >/dev/null 2>&1
  "${A[@]}" delete pod isolation-control --wait=false --ignore-not-found >/dev/null 2>&1
}
trap cleanup EXIT

echo "== RBAC"
cannot() { if "${J[@]}" auth can-i "$@" >/dev/null 2>&1; then bad "can $*"; else ok "cannot $*"; fi; }
cannot get pods -A
cannot get secrets -n agonbar
cannot get nodes
cannot get secrets -n "$TENANT-system"
cannot create networkpolicies.networking.k8s.io
cannot delete networkpolicies.networking.k8s.io
cannot update resourcequotas
cannot create rolebindings.rbac.authorization.k8s.io
cannot create certificates.cert-manager.io
cannot create ingressroutes.traefik.io
cannot create daemonsets.apps
cannot update pods --subresource=ephemeralcontainers
cannot create serviceaccounts --subresource=token
cannot update namespaces

echo "== Admission"
# denied <name> <expected message> <yaml>
denied() {
  local out
  out=$(printf '%s\n' "$3" | "${J[@]}" create --dry-run=server -f - 2>&1) && { bad "accepted: $1"; return; }
  if grep -qiE "$2" <<<"$out"; then ok "denied: $1"; else bad "$1 denied for another reason: $out"; fi
}
pod() { printf 'apiVersion: v1\nkind: Pod\nmetadata: {name: t}\nspec: %s' "$1"; }
svc() { printf 'apiVersion: v1\nkind: Service\nmetadata: {name: t}\nspec: %s' "$1"; }
ing() { printf 'apiVersion: networking.k8s.io/v1\nkind: Ingress\nmetadata: {name: t, annotations: %s}\nspec: %s' "$1" "$2"; }
BE='backend: {service: {name: t, port: {number: 80}}}'
denied "privileged" "PodSecurity|privileged. to true" "$(pod "{containers: [{name: c, image: $IMG, securityContext: {privileged: true}}]}")"
denied "hostPath" "PodSecurity" "$(pod "{containers: [{name: c, image: $IMG}], volumes: [{name: v, hostPath: {path: /}}]}")"
denied "hostNetwork" "PodSecurity|hostNetwork" "$(pod "{hostNetwork: true, containers: [{name: c, image: $IMG}]}")"
denied "probe against another host" "PodSecurity" "$(pod "{containers: [{name: c, image: $IMG, livenessProbe: {httpGet: {host: 127.0.0.1, port: 10248}}}]}")"
denied "inline NFS" "allowed volumes" "$(pod "{containers: [{name: c, image: $IMG}], volumes: [{name: v, nfs: {server: 100.72.0.41, path: /}}]}")"
denied "another node" "ovh02" "$(pod "{nodeName: kubernetes-10, containers: [{name: c, image: $IMG}]}")"
denied "priority class" "priorityClassName|priority" "$(pod "{priorityClassName: system-node-critical, containers: [{name: c, image: $IMG}]}")"
denied "3 GiB of RAM" "exceeded quota" "$(pod "{containers: [{name: c, image: $IMG, resources: {limits: {memory: 3Gi}}}]}")"
denied "2 cores" "exceeded quota" "$(pod "{containers: [{name: c, image: $IMG, resources: {limits: {cpu: 2}}}]}")"
denied "LoadBalancer" "only ClusterIP|quota" "$(svc '{type: LoadBalancer, ports: [{port: 80}]}')"
denied "NodePort" "only ClusterIP|quota" "$(svc '{type: NodePort, ports: [{port: 80}]}')"
denied "ExternalName" "only ClusterIP" "$(svc '{type: ExternalName, externalName: example.com}')"
denied "someone else's hostname" "needs a host" "$(ing '{}' "{rules: [{host: bitwarden.$DOMAIN, http: {paths: [{path: /, pathType: Prefix, $BE}]}}]}")"
denied "no hostname" "needs a host" "$(ing '{}' "{rules: [{http: {paths: [{path: /, pathType: Prefix, $BE}]}}]}")"
denied "own certificate" "remove spec.tls" "$(ing '{}' "{tls: [{secretName: x}], rules: [{host: a.$TENANT.$DOMAIN, http: {paths: [{path: /, pathType: Prefix, $BE}]}}]}")"
denied "Traefik rule injection" "only Traefik annotation" "$(ing '{traefik.ingress.kubernetes.io/router.pathmatcher: PathPrefix}' "{rules: [{host: a.$TENANT.$DOMAIN, http: {paths: [{path: /, pathType: Prefix, $BE}]}}]}")"

echo "== A normal app works"
"${J[@]}" apply -f - >/dev/null <<EOF || bad "could not deploy the test app"
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: isolation-test, labels: {isolation-test: "1"}}
spec: {accessModes: [ReadWriteOnce], resources: {requests: {storage: 10Gi}}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: isolation-test, labels: {isolation-test: "1"}}
spec:
  strategy: {type: Recreate}
  selector: {matchLabels: {isolation-test: "1"}}
  template:
    metadata: {labels: {isolation-test: "1"}}
    spec:
      # First thing a fresh pod does, before the NetworkPolicy may be in place.
      initContainers:
        - name: race
          image: $IMG
          command: [sh, -c, "i=0; while [ \$i -lt 20 ]; do nc -z -w 1 100.72.0.34 6443 && echo OPEN at try \$i; i=\$((i+1)); done; echo done"]
      containers:
        - name: web
          image: nginx:alpine
          volumeMounts: [{name: data, mountPath: /data}]
      volumes: [{name: data, persistentVolumeClaim: {claimName: isolation-test}}]
---
apiVersion: v1
kind: Service
metadata: {name: isolation-test, labels: {isolation-test: "1"}}
spec: {selector: {isolation-test: "1"}, ports: [{port: 80}]}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: isolation-test, labels: {isolation-test: "1"}}
spec:
  rules:
    - host: isolation-test.$TENANT.$DOMAIN
      http: {paths: [{path: /, pathType: Prefix, backend: {service: {name: isolation-test, port: {number: 80}}}}]}
EOF
"${A[@]}" run isolation-control --image=$IMG --restart=Never \
  --overrides='{"spec":{"nodeSelector":{"kubernetes.io/hostname":"ovh02"}}}' -- sleep 900 >/dev/null
if "${J[@]}" rollout status deploy/isolation-test --timeout=180s >/dev/null 2>&1; then
  ok "nginx running as root in its container, with a volume"
else
  bad "test app did not start"; "${J[@]}" get events | tail -15; exit 1
fi
"${A[@]}" wait pod/isolation-control --for=condition=Ready --timeout=60s >/dev/null
JX=("${J[@]}" exec deploy/isolation-test -c web --)
NODE=$("${J[@]}" get pod -l isolation-test=1 -o jsonpath='{.items[0].spec.nodeName}')
[ "$NODE" = ovh02 ] && ok "runs on ovh02" || bad "runs on $NODE"
[ "$("${JX[@]}" awk 'NR==1{print $2}' /proc/self/uid_map)" != 0 ] && ok "root in the container is not root on the node" || bad "no user namespace"
for _ in $(seq 1 12); do
  CODE=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "https://isolation-test.$TENANT.$DOMAIN/")
  [ "$CODE" = 200 ] && break; sleep 5
done
[ "$CODE" = 200 ] && ok "published over HTTPS with a valid certificate" || bad "HTTPS returned $CODE"

echo "== Network"
"${JX[@]}" curl -s -o /dev/null --max-time 10 https://example.com && ok "reaches the internet" || bad "no internet"
TRAEFIK=$("${A[@]}" get pod -n kube-system -l app.kubernetes.io/name=traefik -o jsonpath='{.items[0].status.podIP}')
BW=$("${A[@]}" get svc -n agonbar bitwarden -o jsonpath='{.spec.clusterIP}')
BWNP=$("${A[@]}" get svc -n agonbar bitwarden -o jsonpath='{.spec.ports[0].nodePort}')
for t in "API-service 10.43.0.1 443" "API-tailnet 100.72.0.34 6443" "API-public 80.241.214.254 6443" \
  "node-SSH 10.42.0.1 22" "node-SSH-public 80.241.214.254 22" "node-NFS 10.42.0.1 2049" "node-kubelet 10.42.0.1 10250" \
  "node-DNS 10.42.0.1 53" "bitwarden-service $BW 80" "bitwarden-nodeport 10.42.0.1 $BWNP" \
  "bitwarden-nodeport-tailnet 100.72.0.34 $BWNP" "bitwarden-nodeport-public 80.241.214.254 $BWNP" "traefik-pod $TRAEFIK 8080" \
  "traefik-public 80.241.214.254 443" "other-node-SSH 100.72.0.128 22" "NAS-tailnet 100.72.0.41 443" "internet-SMTP 142.250.110.26 25"; do
  read -r name ip port <<<"$t"
  if "${JX[@]}" nc -z -w 3 "$ip" "$port" >/dev/null 2>&1; then
    bad "reaches $name ($ip:$port)"
  elif "${A[@]}" exec isolation-control -- nc -z -w 3 "$ip" "$port" >/dev/null 2>&1; then
    ok "blocked: $name"
  else
    echo "??    $name: blocked, but the control pod cannot reach it either"
  fi
done
if "${J[@]}" logs deploy/isolation-test -c race | grep OPEN; then bad "a new pod reaches the node before the policy applies"; else ok "no gap at pod start"; fi
"${J[@]}" set image pod -l isolation-test=1 wait-for-network-policy=$IMG >/dev/null 2>&1 && bad "can replace the init container that waits for the policy" || ok "cannot replace the init container that waits for the policy"
PODIP=$("${J[@]}" get pod -l isolation-test=1 -o jsonpath='{.items[0].status.podIP}')
"${A[@]}" exec isolation-control -- nc -z -w 3 "$PODIP" 80 >/dev/null 2>&1 && bad "another namespace reaches the app directly" || ok "other namespaces cannot reach the app"

echo "== Disk"
BEFORE=$("${JX[@]}" df -m /data | awk 'NR==2{print $2}')
[ "$BEFORE" -lt 10500 ] && ok "volume sits on the capped filesystem ($BEFORE MiB)" || bad "volume sees $BEFORE MiB"

echo; [ "$fails" = 0 ] && echo "all good" || { echo "$fails failed"; exit 1; }
