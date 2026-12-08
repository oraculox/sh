#!/usr/bin/env bash
set +x
set -euo pipefail

NS=${NS:?Set NS to the target namespace}
: "${AWS_REGION:?Set AWS_REGION}" "${AWS_ACCOUNT_ID:?Set AWS_ACCOUNT_ID}"
[[ $AWS_ACCOUNT_ID =~ ^[0-9]{12}$ ]] || { echo "AWS_ACCOUNT_ID must contain 12 digits." >&2; exit 1; }
if [[ -z ${AWS_ACCESS_KEY_ID:-} ]]; then
  read -rsp 'AWS access key ID: ' AWS_ACCESS_KEY_ID
  echo >&2
fi
if [[ -z ${AWS_SECRET_ACCESS_KEY:-} ]]; then
  read -rsp 'AWS secret access key: ' AWS_SECRET_ACCESS_KEY
  echo >&2
fi
: "${AWS_ACCESS_KEY_ID:?Access key ID is empty}" "${AWS_SECRET_ACCESS_KEY:?Secret access key is empty}"

context=$(kubectl config current-context)
k=(kubectl --context "$context" --namespace "$NS")
echo "Installing in context $context, namespace $NS"
{
  for key in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_REGION AWS_ACCOUNT_ID AWS_SESSION_TOKEN; do
    if [[ -n ${!key:-} ]]; then
      printf '%s=%s\n' "$key" "${!key}"
    fi
  done
} | "${k[@]}" create secret generic ecr-credentials-sync-aws --from-env-file=/dev/stdin --dry-run=client -o json |
  "${k[@]}" apply --server-side --field-manager=ecr-sync-installer -f -

"${k[@]}" apply -f - <<'YAML'
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ecr-credentials-sync
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ecr-credentials-sync
rules:
  - apiGroups: [""]
    resources: ["secrets"]
    resourceNames: ["regcred"]
    verbs: ["patch", "get"]
  - apiGroups: [""]
    resources: ["secrets"]
    verbs: ["create"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ecr-credentials-sync
subjects:
  - kind: ServiceAccount
    name: ecr-credentials-sync
roleRef:
  kind: Role
  name: ecr-credentials-sync
  apiGroup: rbac.authorization.k8s.io
---
apiVersion: batch/v1
kind: CronJob
metadata:
  name: ecr-credentials-sync
spec:
  schedule: "0 */6 * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 1
  failedJobsHistoryLimit: 1
  jobTemplate:
    spec:
      backoffLimit: 1
      activeDeadlineSeconds: 240
      template:
        spec:
          serviceAccountName: ecr-credentials-sync
          restartPolicy: Never
          containers:
            - name: ecr-login
              image: alpine/k8s:1.32.13
              envFrom:
                - secretRef:
                    name: ecr-credentials-sync-aws
              env:
                - name: NS
                  valueFrom:
                    fieldRef:
                      fieldPath: metadata.namespace
              command:
                - /bin/sh
                - -ec
                - |
                  registry="${AWS_ACCOUNT_ID:?}.dkr.ecr.${AWS_REGION:?}.amazonaws.com"
                  token=$(aws ecr get-login-password --region "$AWS_REGION")
                  : "${token:?ECR returned an empty password}"
                  manifest=$(kubectl -n "$NS" create secret docker-registry regcred \
                    --docker-server="$registry" --docker-username=AWS \
                    --docker-password="$token" --dry-run=client -o json)
                  unset token
                  printf '%s\n' "$manifest" | kubectl -n "$NS" apply \
                    --server-side --field-manager=ecr-credentials-sync -f -
YAML

job="initial-sync-$(date +%s)-$RANDOM"
"${k[@]}" create job "$job" --from=cronjob/ecr-credentials-sync
if ! "${k[@]}" wait --for=condition=complete --timeout=300s "job/$job"; then
  printf 'Diagnostics: kubectl --context %q -n %q describe job %q\n' "$context" "$NS" "$job" >&2
  printf 'Logs: kubectl --context %q -n %q logs job/%q\n' "$context" "$NS" "$job" >&2
  exit 1
fi
"${k[@]}" get secret regcred

# Read the list and its resource version together to preserve concurrent changes.
state=$("${k[@]}" get serviceaccount default \
  -o go-template='{{.metadata.resourceVersion}}{{range .imagePullSecrets}} {{.name}}{{end}}')
read -r -a fields <<< "$state"
for secret in "${fields[@]:1}"; do
  if [[ $secret == regcred ]]; then
    echo "ServiceAccount $NS/default already includes regcred."
    exit 0
  fi
done

if (( ${#fields[@]} == 1 )); then
  change='{"op":"add","path":"/imagePullSecrets","value":[{"name":"regcred"}]}'
else
  change='{"op":"add","path":"/imagePullSecrets/-","value":{"name":"regcred"}}'
fi
patch=$(printf '[{"op":"test","path":"/metadata/resourceVersion","value":"%s"},%s]' "${fields[0]}" "$change")
"${k[@]}" patch serviceaccount default --type=json -p "$patch"
