#!/usr/bin/env bash
# Restores one volume from the nightly copy on nas02 the way backup_rsyncd_pvc writes it:
# an rsync daemon next to nas02 and an rsync next to the volume, so neither side stats
# files across the tailnet. Use it for local-path volumes on ovh02; ps-data (237k files)
# over plain NFS from there takes hours.
#
#   ALLOW_LIVE_WRITE=1 ./restore-rsyncd.sh <ns> <pvc> [dest-ns] [dest-pvc]
#
# The destination defaults to the same volume, and ends up identical to the copy: what is
# not in the copy is deleted. Refuses a volume that a running pod mounts, so scale the
# app to 0 first. See RESTORE.md, scenario D.
set -euo pipefail
NS=${1:?ns}; PVC=${2:?pvc}; DNS=${3:-$NS}; DPVC=${4:-$PVC}
CTX=lamg
NFS_SERVER=192.168.0.29
NFS_PATH=/mnt/RAID/docker/backups-iscsi
SRC=restore-src-$DPVC
DST=restore-$DPVC
k() { kubectl --context "$CTX" -n "$DNS" "$@"; }
cleanup() { k delete job "$SRC" "$DST" --ignore-not-found >/dev/null 2>&1 || true; k delete secret "$SRC" --ignore-not-found >/dev/null 2>&1 || true; }

k get pvc "$DPVC" >/dev/null
users=$(k get pods -o json | jq -r --arg p "$DPVC" '.items[] | select(.status.phase=="Running" or .status.phase=="Pending") | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName==$p)) | .metadata.name')
[ -z "$users" ] || { echo "$DNS/$DPVC is mounted by: $users. Scale the app to 0 first." >&2; exit 1; }

cleanup
trap cleanup EXIT
k create secret generic "$SRC" --from-literal=password="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')" >/dev/null
k apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $SRC
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 14400
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      nodeSelector:
        kubernetes.io/hostname: nas02-k3s
      containers:
        - name: rsyncd
          image: alpine:latest
          env:
            - name: PASS
              valueFrom: {secretKeyRef: {name: $SRC, key: password}}
          command:
            - sh
            - -c
            - |
              set -e
              [ -n "\$(ls -A /backup/$NS/$PVC)" ] || { echo "no copy in $NS/$PVC"; exit 1; }
              apk add --no-cache rsync
              echo "restore:\$PASS" > /etc/rsyncd.secrets
              chmod 600 /etc/rsyncd.secrets
              printf '%s\n' 'uid = root' 'gid = root' 'use chroot = yes' '[source]' \
                'path = /backup/$NS/$PVC' 'read only = yes' 'auth users = restore' \
                'secrets file = /etc/rsyncd.secrets' > /etc/rsyncd.conf
              exec rsync --daemon --no-detach --port=8730 --log-file=/dev/stdout
          readinessProbe:
            tcpSocket: {port: 8730}
            periodSeconds: 3
          volumeMounts:
            - {name: backup, mountPath: /backup, readOnly: true}
          resources:
            requests: {cpu: 50m, memory: 64Mi}
            limits: {memory: 512Mi}
      volumes:
        - name: backup
          nfs: {server: $NFS_SERVER, path: $NFS_PATH, readOnly: true}
EOF
k wait pod -l job-name="$SRC" --for=condition=Ready --timeout=300s
IP=$(k get pod -l job-name="$SRC" -o jsonpath='{.items[0].status.podIP}')
k apply -f - <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $DST
spec:
  backoffLimit: 0
  activeDeadlineSeconds: 14400
  template:
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      containers:
        - name: rsync
          image: alpine:latest
          env:
            - name: RSYNC_PASSWORD
              valueFrom: {secretKeyRef: {name: $SRC, key: password}}
          command:
            - sh
            - -c
            - apk add --no-cache rsync && rsync -a --numeric-ids --delete --stats rsync://restore@$IP:8730/source/ /data/
          volumeMounts:
            - {name: data, mountPath: /data}
          resources:
            requests: {cpu: 50m, memory: 128Mi}
            limits: {memory: 1Gi}
      volumes:
        - name: data
          persistentVolumeClaim: {claimName: $DPVC}
EOF
while :; do
  c=$(k get job "$DST" -o jsonpath='{.status.conditions[?(@.status=="True")].type}')
  case "$c" in *Complete*) rc=0; break ;; *Failed*) rc=1; break ;; esac
  sleep 5
done
k logs "job/$DST" --tail=20
[ $rc = 0 ] && echo "restored $NS/$PVC -> $DNS/$DPVC" || { echo "RESTORE FAILED" >&2; exit 1; }
