# KOTS Version History Trimmer

Deletes old KOTS version history records from rqlite (the embedded database
KOTS uses internally) to free up PVC storage without destroying all history.
Optionally removes corresponding MinIO/S3 archives. Requires a dry-run pass
before any data is modified.

## Quick Start

**1. Apply the ServiceAccount**

```bash
kubectl apply -f manifests/serviceaccount.yaml
```

**2. Run the dry-run Job**

```bash
kubectl apply -f manifests/job.yaml
```

`job.yaml` runs `--keep-last 10 --dry-run` by default. No data is changed.

**3. Review logs**

```bash
kubectl logs -f job/kots-version-trim -n kotsadm
```

Confirm the preview lists the correct versions for deletion.

**4. Execute the trim**

```bash
kubectl delete job kots-version-trim -n kotsadm
kubectl apply -f manifests/job-execute.yaml
kubectl logs -f job/kots-version-trim -n kotsadm
```

`job-execute.yaml` runs `--keep-last 2` with no `--dry-run`.
Edit the `args` in either manifest before applying if you need a different
retention value.

**5. Clean up**

```bash
kubectl delete -f manifests/
```

The Job also auto-deletes after 24 hours via `ttlSecondsAfterFinished: 86400`.

## Embedded Cluster

For Embedded Cluster (k0s) installations, SSH to the node and use the
bundled kubectl:

```bash
ssh user@host
sudo ./embedded-cluster shell
# you should be dropped into a `root` shell with $KUBECONFIG set appropriately
# root@host $ kubectl get ...
# root@host $ kubectl logs ...
#
```

Alternatively, you could set up a shell alias to load the appropriate `$KUBECONFIG` 
and use the full path to the `kubectl` binary:

```bash
 alias kubectl='sudo KUBECONFIG=/var/lib/embedded-cluster/k0s/pki/admin.conf \
  /var/lib/embedded-cluster/bin/kubectl'
```

The same manifests apply. Run the same quick-start steps above with this alias
in place.

## Retention Modes

| Flag | Behavior |
|---|---|
| `--keep-last N` | Keep the N most recent versions; delete everything older |
| `--below-sequence N` | Delete all versions with a sequence number below N |

## Troubleshooting

- **No `kotsadm-s3` secret** — KOTS can run without MinIO (object storage not
  required). The S3 secret refs in both manifests are `optional: true` so the
  pod starts regardless. Add `--skip-minio` to the Job args to suppress the
  MinIO cleanup steps entirely.
- **Wrong secret key names** (`accessKey` vs `accesskey`) — inspect the actual
  keys and update `secretKeyRef.key` in the manifest:

  ```bash
  kubectl get secret kotsadm-s3 -n kotsadm -o jsonpath='{.data}' | jq -r 'keys[]'
  ```

- **rqlite unreachable** — verify connectivity, then check or override
  `RQLITE_HOST` / `RQLITE_PORT` in the Job manifest:

  ```bash
  kubectl port-forward svc/kotsadm-rqlite 4001:4001 -n kotsadm
  curl -sf -u kotsadm:<password> http://localhost:4001/readyz
  ```

- **Pod fails to start (`CreateContainerConfigError`)** — check events:

  ```bash
  kubectl describe job kots-version-trim -n kotsadm
  kubectl get events -n kotsadm \
    --field-selector involvedObject.name=kots-version-trim \
    --sort-by='.lastTimestamp'
  ```

## Reference

### Arguments

| Argument | Description |
|---|---|
| `--keep-last N` | Keep last N versions, delete older ones |
| `--below-sequence N` | Delete all versions with sequence < N |
| `--dry-run` | Preview only; no data is modified |
| `--skip-minio` | Skip MinIO archive cleanup |
| `--namespace NS` | KOTS namespace (default: `kotsadm`) |

### Environment Variables

| Variable | Default | Source |
|---|---|---|
| `RQLITE_PASSWORD` | _(required)_ | `kotsadm-rqlite` secret, key `password` |
| `RQLITE_HOST` | `kotsadm-rqlite` | Job manifest env |
| `RQLITE_PORT` | `4001` | Job manifest env |
| `S3_ENDPOINT` | `http://kotsadm-minio:9000` | Job manifest env |
| `S3_ACCESS_KEY_ID` | _(optional)_ | `kotsadm-s3` secret, key `accesskey` |
| `S3_SECRET_ACCESS_KEY` | _(optional)_ | `kotsadm-s3` secret, key `secretkey` |
| `S3_BUCKET_NAME` | `kotsadm` | Job manifest env |

Retrieve the rqlite password for reference:

```bash
kubectl get secret kotsadm-rqlite -n kotsadm \
  -o jsonpath='{.data.password}' | base64 -d
```
