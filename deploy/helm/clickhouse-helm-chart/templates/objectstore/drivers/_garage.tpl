{{/* External Garage. Bucket creation goes through the v2 admin API; the bundled Garage uses its own hook instead. */}}
{{- define "clickhouse.objectStore.driver.garage" -}}
{{- dict "region" "garage" "pathStyle" true "endpointRequired" true "virtualHosted" false "image" "curlimages/curl:8.8.0" | toJson -}}
{{- end }}

{{- define "clickhouse.objectStore.driver.garage.script" -}}
: "${ADMIN_SECRET_KEY:?garage needs the admin token in adminSecret (key: adminSecretKeyKey)}"
ADMIN="${GARAGE_ADMIN_ENDPOINT:-${ENDPOINT%:3900}:3903}"
for b in $BUCKETS; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$ADMIN/v2/CreateBucket" \
    -H "Authorization: Bearer $ADMIN_SECRET_KEY" -H 'Content-Type: application/json' \
    -d "{\"globalAlias\":\"$b\"}")
  case "$code" in 200) echo "created bucket $b";; 409) echo "bucket $b exists";; *) echo "bucket $b failed: HTTP $code"; exit 1;; esac
done
{{- end }}
