# Tenant: `jhonny`

Sandbox for someone who deploys AI-written apps. The design assumes one of them
will be broken into, so it limits what an attacker inside a container can reach.

| Limit | Value | Where |
| --- | --- | --- |
| CPU and RAM, all pods together | 1 core, 2 GiB | `limits.yaml` |
| Volumes | 10 GiB, a separate filesystem on ovh02 | `storage.yaml`, `host-setup.sh` |
| Container layers, logs, emptyDir | 4 GiB | `limits.yaml` |
| Node | ovh02 only | `admission.yaml` |
| Network out | public internet on TCP 80, 443, 465, 587, 5432, 6543, 27017 | `netpol.yaml` |
| Network in | Traefik and its own pods | `netpol.yaml` |
| Hostnames | `*.jhonny.<base domain>`, HTTPS included | `admission.yaml`, `tls.yaml` |

`jhonny` is where the tenant works. `jhonny-system` holds the API token, the
wildcard key and the volume provisioner, and the tenant cannot read it.

## Operations

```bash
./make-kubeconfig.sh                                  # writes ~/jhonny-kubeconfig.yaml
./test-isolation.sh ~/jhonny-kubeconfig.yaml <domain> # about 2 minutes, needs free quota
kubectl --context lamg delete secret jhonny-kubectl -n jhonny-system   # revoke the token
kubectl --context lamg scale deploy --all --replicas=0 -n jhonny       # stop everything
```

Rerun the test after upgrading k3s, Traefik or cert-manager.

On a rebuilt ovh02, run `ssh ovh02 'bash -s' < host-setup.sh` before syncing.

## Not covered

- ovh02 is the control plane. A kernel exploit that escapes the container
  reaches the whole cluster. User namespaces make that harder, not impossible.
- Image pulls are not counted in any quota, and neither is bandwidth.
- Volumes have no backup.
