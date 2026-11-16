{{/* SeaweedFS S3 gateway (default port 8333). Plain S3 API, path-style. */}}
{{- define "clickhouse.objectStore.driver.seaweedfs" -}}
{{- dict "region" "us-east-1" "pathStyle" true "endpointRequired" true "virtualHosted" false "image" "amazon/aws-cli:2.17.0" | toJson -}}
{{- end }}

{{- define "clickhouse.objectStore.driver.seaweedfs.script" -}}
{{ include "clickhouse.objectStore.s3apiScript" . }}
{{- end }}
