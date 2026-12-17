# Tenant: `tokkenno`

Sandbox for an external developer, with the same limits as `../jhonny`: 1 core,
2 GiB of RAM, 10 GiB of volumes, ovh02 only, no access to the rest of the
cluster, and hostnames under `*.tokkenno.<base domain>`. See `../jhonny/README.md`
for the full table and for what the sandbox does not cover.

The only difference is the identity: an X509 client certificate, `CN=tokkenno`,
valid for one year.

```bash
./make-kubeconfig.sh                                         # new certificate
../jhonny/test-isolation.sh <kubeconfig> <domain> tokkenno   # about 2 minutes
ssh ovh02 'bash -s tokkenno' < ../jhonny/host-setup.sh       # rebuilt ovh02, before syncing
```

A certificate cannot be revoked. To cut the access, remove the RoleBinding
`tokkenno` from `rbac.yaml`. `kubeconfig-tokkenno.yaml` is a credential and is
ignored by git.
