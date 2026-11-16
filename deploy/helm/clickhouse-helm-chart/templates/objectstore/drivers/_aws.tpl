{{/* AWS S3. Virtual-hosted URLs, endpoint optional; us-east-1 create-bucket must omit LocationConstraint. IRSA works when no admin keys are given. */}}
{{- define "clickhouse.objectStore.driver.aws" -}}
{{- dict "region" "us-east-1" "pathStyle" false "endpointRequired" false "virtualHosted" true "image" "amazon/aws-cli:2.17.0" | toJson -}}
{{- end }}

{{- define "clickhouse.objectStore.driver.aws.script" -}}
export AWS_ACCESS_KEY_ID="${ADMIN_ACCESS_KEY:-${AWS_ACCESS_KEY_ID:-}}" AWS_SECRET_ACCESS_KEY="${ADMIN_SECRET_KEY:-${AWS_SECRET_ACCESS_KEY:-}}"
[ -n "$AWS_ACCESS_KEY_ID" ] || unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
export AWS_DEFAULT_REGION="$REGION"
for b in $BUCKETS; do
  if aws s3api head-bucket --bucket "$b" >/dev/null 2>&1; then echo "bucket $b exists"; continue; fi
  if [ "$REGION" = "us-east-1" ]; then aws s3api create-bucket --bucket "$b"
  else aws s3api create-bucket --bucket "$b" --create-bucket-configuration "LocationConstraint=$REGION"; fi
  echo "created bucket $b"
done
{{- end }}
