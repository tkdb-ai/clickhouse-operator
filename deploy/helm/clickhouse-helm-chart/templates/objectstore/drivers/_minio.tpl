{{/* MinIO. Uses the plain S3 API (aws-cli): the minio/mc image is no longer pullable from Docker Hub or Quay. */}}
{{- define "clickhouse.objectStore.driver.minio" -}}
{{- dict "region" "us-east-1" "pathStyle" true "endpointRequired" true "virtualHosted" false "image" "amazon/aws-cli:2.17.0" | toJson -}}
{{- end }}

{{- define "clickhouse.objectStore.driver.minio.script" -}}
{{ include "clickhouse.objectStore.s3apiScript" . }}
{{- end }}
