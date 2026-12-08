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
