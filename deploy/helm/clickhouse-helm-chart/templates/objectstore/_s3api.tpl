{{/* Shared by drivers with no native client: plain S3 API, path-style addressing, admin keys. */}}
{{- define "clickhouse.objectStore.s3apiScript" -}}
export AWS_ACCESS_KEY_ID="$ADMIN_ACCESS_KEY" AWS_SECRET_ACCESS_KEY="$ADMIN_SECRET_KEY" AWS_DEFAULT_REGION="$REGION"
aws configure set default.s3.addressing_style path
for b in $BUCKETS; do
  if aws --endpoint-url "$ENDPOINT" s3api head-bucket --bucket "$b" >/dev/null 2>&1; then echo "bucket $b exists"; continue; fi
  aws --endpoint-url "$ENDPOINT" s3api create-bucket --bucket "$b"
  echo "created bucket $b"
done
{{- end }}
