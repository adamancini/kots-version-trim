# KOTS Version History Trimmer

A purpose-built tool for trimming accumulated KOTS version history from rqlite
and corresponding application archives from MinIO. Prevents storage exhaustion
in the rqlite PVC without requiring the destructive `kubectl delete pvc`
workaround that destroys all version history.

Supports two retention modes (`--keep-last N` and `--below-sequence N`), a
mandatory-first `--dry-run` preview, and optional MinIO archive cleanup.

## Prerequisites

- `kubectl` access to the KOTS namespace (typically `kotsadm`)
- `docker` to build the container image (or access to a pre-built image)

## Secret Verification

Before running the Job, confirm the required secrets exist and contain the
expected keys.

### rqlite secret

```bash
kubectl get secret kotsadm-rqlite -n kotsadm -o jsonpath='{.data.password}' | base64 -d
```

### MinIO / S3 secret

```bash
kubectl get secret kotsadm-s3 -n kotsadm
```

Some KOTS installations use different secret key names (`accessKey` vs
`accesskey`). Inspect the actual keys before deploying:

```bash
kubectl get secret kotsadm-s3 -n kotsadm -o jsonpath='{.data}' | jq -r 'keys[]'
```

If the key names differ from the defaults in `manifests/job.yaml` (`accesskey`
and `secretkey`), update the `secretKeyRef.key` values in the manifest
accordingly.

## Build and Push

```bash
docker build -t ghcr.io/adamancini/kots-version-trim:latest .
docker push ghcr.io/adamancini/kots-version-trim:latest
```

## Deployment Workflow

### Step 1: Verify secrets exist

```bash
kubectl get secret kotsadm-rqlite -n kotsadm
kubectl get secret kotsadm-s3 -n kotsadm
```

### Step 2: Apply ServiceAccount

```bash
kubectl apply -f manifests/serviceaccount.yaml
```

### Step 3: Review and edit the Job manifest

Open `manifests/job.yaml` and set:
- `metadata.namespace` to the KOTS namespace (default: `kotsadm`)
- `spec.template.spec.containers[0].image` to the built image tag
- `args` to the desired `--keep-last` or `--below-sequence` value

The args default to `--dry-run` for safety.

### Step 4: Run the dry-run

```bash
kubectl apply -f manifests/job.yaml
```

### Step 5: Watch logs

```bash
kubectl logs -f job/kots-version-trim -n kotsadm
```

### Step 6: Review dry-run output

Examine the preview carefully. Verify the correct number of versions will be
retained and the correct MinIO archives will be removed.

### Step 7: Execute the trim

Edit `manifests/job.yaml` to remove `"--dry-run"` from the `args` list, then
delete the old Job and re-apply:

```bash
kubectl delete job kots-version-trim -n kotsadm
kubectl apply -f manifests/job.yaml
```

### Step 8: Watch execution logs

```bash
kubectl logs -f job/kots-version-trim -n kotsadm
```

Confirm the post-execution state summary shows the expected retention.

### Step 9: Clean up

```bash
kubectl delete -f manifests/
```

The Job also auto-cleans after 24 hours via `ttlSecondsAfterFinished: 86400`.

## Troubleshooting

### Wrong secret key names

If the Job pod fails to start with a `CreateContainerConfigError` referencing a
missing secret key, the key names in your cluster likely differ from the
defaults.

Inspect the actual keys:

```bash
kubectl get secret kotsadm-s3 -n kotsadm -o jsonpath='{.data}' | jq -r 'keys[]'
```

Update `manifests/job.yaml` to match.

### rqlite unreachable

Test connectivity from your workstation with a port-forward:

```bash
kubectl port-forward svc/kotsadm-rqlite 4001:4001 -n kotsadm
curl -sf -u kotsadm:<password> http://localhost:4001/readyz
```

If the rqlite service name or port differs in your cluster, update the
`RQLITE_HOST` and `RQLITE_PORT` env vars in the Job manifest.

### Missing mc (MinIO client)

If you only need to clean rqlite and want to skip MinIO archive cleanup, add
`"--skip-minio"` to the Job args:

```yaml
args:
  - "--namespace"
  - "kotsadm"
  - "--keep-last"
  - "10"
  - "--skip-minio"
```

### Job fails to start (missing secret)

Check the pod events for details:

```bash
kubectl describe job kots-version-trim -n kotsadm
kubectl get events -n kotsadm --field-selector involvedObject.name=kots-version-trim --sort-by='.lastTimestamp'
```

Common causes: the secret does not exist in the target namespace, or the secret
key name is wrong. See "Wrong secret key names" above.

## Running Locally

You can run the script directly outside the cluster. Set up port-forwards to
rqlite (and optionally MinIO), then pass the required environment variables:

```bash
RQLITE_HOST=localhost RQLITE_PORT=4001 RQLITE_USER=kotsadm RQLITE_PASSWORD=<pw> \
  ./scripts/kots-version-trim.sh --keep-last 5 --dry-run --skip-minio
```

To include MinIO cleanup when running locally, also forward the MinIO service
and set the S3 environment variables:

```bash
kubectl port-forward svc/kotsadm-minio 9000:9000 -n kotsadm
```

```bash
RQLITE_HOST=localhost RQLITE_PORT=4001 RQLITE_USER=kotsadm RQLITE_PASSWORD=<pw> \
  S3_ENDPOINT=http://localhost:9000 S3_ACCESS_KEY_ID=<access> S3_SECRET_ACCESS_KEY=<secret> \
  ./scripts/kots-version-trim.sh --keep-last 5 --dry-run
```
