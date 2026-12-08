#!/usr/bin/env bash
## curl -fsSl https://raw.githubusercontent.com/oraculox/sh/main/aws-ecr-secret-creation-v3.sh -o aws-ecr-secret-creation.sh && sh aws-ecr-secret-creation.sh

set +x
set -euo pipefail

prompt_required() {
  local name=$1 label=$2 mode=${3:-visible}
  local options=(-r)
  if [[ $mode == hidden ]]; then
    options+=(-s)
  fi
  while [[ -z ${!name:-} ]]; do
    printf '%s: ' "$label" >&2
    if ! IFS= read "${options[@]}" "$name"; then
      printf '\nMissing input for %s.\n' "$name" >&2
      return 1
    fi
    if [[ $mode == hidden ]]; then
      printf '\n' >&2
    fi
    if [[ -z ${!name} ]]; then
      echo "A value is required." >&2
    fi
  done
}

prompt_required NS 'Target Kubernetes namespace'
prompt_required AWS_REGION 'AWS region (e.g. eu-west-2)'
prompt_required AWS_ACCOUNT_ID 'AWS account ID (12 digits)'
while [[ ! $AWS_ACCOUNT_ID =~ ^[0-9]{12}$ ]]; do
  echo "AWS account ID must contain exactly 12 digits." >&2
  AWS_ACCOUNT_ID=
  prompt_required AWS_ACCOUNT_ID 'AWS account ID (12 digits)'
done
prompt_required AWS_ACCESS_KEY_ID 'AWS access key ID' hidden
prompt_required AWS_SECRET_ACCESS_KEY 'AWS secret access key' hidden
if [[ -t 0 && -z ${AWS_SESSION_TOKEN:-} ]]; then
  read -rsp 'AWS session token (press Enter for long-term credentials): ' AWS_SESSION_TOKEN
  printf '\n' >&2
fi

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
