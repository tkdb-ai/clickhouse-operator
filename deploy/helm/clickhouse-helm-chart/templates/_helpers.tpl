{{/*
Expand the name of the chart.
*/}}
{{- define "clickhouse.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "clickhouse.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "clickhouse.labels" -}}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{ include "clickhouse.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "clickhouse.selectorLabels" -}}
app.kubernetes.io/name: {{ include "clickhouse.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the ServiceAccount to use
*/}}
{{- define "clickhouse.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "clickhouse.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Returns N random hex characters, stable across template re-renders within a release.
*/}}
{{- define "clickhouse.randHex" -}}
    {{- $result := "" }}
    {{- range $i := until 100 }}
        {{- if lt (len $result) . }}
            {{- $rand_list := randAlphaNum . | splitList "" -}}
            {{- $reduced_list := without $rand_list "g" "h" "i" "j" "k" "l" "m" "n" "o" "p" "q" "r" "s" "t" "u" "v" "w" "x" "y" "z" "A" "B" "C" "D" "E" "F" "G" "H" "I" "J" "K" "L" "M" "N" "O" "P" "Q" "R" "S" "T" "U" "V" "W" "X" "Y" "Z" }}
            {{- $rand_string := join "" $reduced_list }}
            {{- $result = print $result $rand_string -}}
        {{- end }}
    {{- end }}
    {{- $result | trunc . }}
{{- end }}

{{/*
Where clickhouse-backup uploads to. An explicit backup.s3.endpoint always wins
(e.g. an external Garage/MinIO/AWS); otherwise the bundled Garage when enabled.
*/}}
{{- define "clickhouse.backupEndpoint" -}}
{{- if .Values.backup.s3.endpoint -}}
{{- .Values.backup.s3.endpoint -}}
{{- else if .Values.garage.enabled -}}
http://{{ .Release.Name }}-garage:3900
{{- end -}}
{{- end }}

{{/*
Which Secret/keys hold the backup S3 credentials, as JSON {secret, accessKey, secretKey}:
  1. backup.s3.existingSecret (keys S3_ACCESS_KEY / S3_SECRET_KEY)
  2. the bundled Garage's generated key, when backing up to the bundled Garage
  3. the chart's own <fullname>-backup Secret built from backup.s3.accessKey/secretKey
*/}}
{{- define "clickhouse.backupCredentials" -}}
{{- $fullname := include "clickhouse.fullname" . -}}
{{- if .Values.backup.s3.existingSecret -}}
{{- dict "secret" .Values.backup.s3.existingSecret "accessKey" "S3_ACCESS_KEY" "secretKey" "S3_SECRET_KEY" | toJson -}}
{{- else if and .Values.garage.enabled (not .Values.backup.s3.endpoint) -}}
{{- dict "secret" (printf "%s-garage-backup" $fullname) "accessKey" "access-key-id" "secretKey" "secret-access-key" | toJson -}}
{{- else -}}
{{- dict "secret" (printf "%s-backup" $fullname) "accessKey" "S3_ACCESS_KEY" "secretKey" "S3_SECRET_KEY" | toJson -}}
{{- end -}}
{{- end }}
