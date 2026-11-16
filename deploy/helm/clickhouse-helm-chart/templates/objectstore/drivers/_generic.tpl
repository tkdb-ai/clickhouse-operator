{{/* Any other S3-compatible store. Plain S3 API, path-style. */}}
{{- define "clickhouse.objectStore.driver.generic" -}}
{{- dict "region" "us-east-1" "pathStyle" true "endpointRequired" true "virtualHosted" false "image" "amazon/aws-cli:2.17.0" | toJson -}}
{{- end }}

{{- define "clickhouse.objectStore.driver.generic.script" -}}
{{ include "clickhouse.objectStore.s3apiScript" . }}
{{- end }}
