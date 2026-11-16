{{/*
Resolved object-store connection, shared by the S3 disk, the s3 endpoint config
and the backup sidecar. Returns JSON; use as:
  {{- $os := include "clickhouse.objectStore" . | fromJson -}}

A driver is one file, templates/objectstore/drivers/_<name>.tpl, defining
"clickhouse.objectStore.driver.<name>" (JSON: region, pathStyle, endpointRequired,
virtualHosted, image) and "clickhouse.objectStore.driver.<name>.script" (bucket
creation). Nothing here names a provider, so a new driver is just a new file.

Precedence: objectStore.provider set -> that provider; else garage.enabled ->
bundled Garage; else legacy backup.s3.* values. Provider only supplies defaults
(region, path-style); every field can be overridden under objectStore.
Fields: provider, virtualHosted, endpoint (blank = AWS), region, pathStyle, useEnv, secretName,
accessKeyKey, secretKeyKey, bundled, configured.
*/}}
{{- define "clickhouse.objectStore" -}}
{{- $os := default (dict) .Values.objectStore -}}
{{- $cred := default (dict) $os.credentials -}}
{{- $fullname := include "clickhouse.fullname" . -}}
{{- $provider := $os.provider | default (ternary "garage" "" (.Values.garage.enabled | default false)) -}}
{{- $bundled := and (not $os.provider) (.Values.garage.enabled | default false) -}}
{{- $legacy := and (not $provider) .Values.backup.enabled -}}
{{- $d := dict -}}
{{- if $provider -}}
{{- $d = include (printf "clickhouse.objectStore.driver.%s" $provider) . | fromJson -}}
{{- else -}}
{{- $d = dict "region" .Values.backup.s3.region "pathStyle" .Values.backup.s3.forcePathStyle -}}
{{- end -}}
{{- $endpoint := $os.endpoint -}}
{{- $secretName := $cred.existingSecret -}}
{{- $accessKeyKey := $cred.accessKeyKey | default "access-key-id" -}}
{{- $secretKeyKey := $cred.secretKeyKey | default "secret-access-key" -}}
{{- if $bundled -}}
{{- $endpoint = default (printf "http://%s-garage:3900" .Release.Name) $endpoint -}}
{{- $secretName = default (printf "%s-garage-backup" $fullname) $secretName -}}
{{- else if $legacy -}}
{{- $endpoint = default .Values.backup.s3.endpoint $endpoint -}}
{{- $secretName = default (printf "%s-backup" $fullname) $secretName -}}
{{- if not $cred.existingSecret -}}{{- $accessKeyKey = "S3_ACCESS_KEY" -}}{{- $secretKeyKey = "S3_SECRET_KEY" -}}{{- end -}}
{{- else if and $provider (not $cred.existingSecret) (or $cred.accessKey $cred.secretKey) -}}
{{- $secretName = printf "%s-objectstore" $fullname -}}
{{- end -}}
{{- $useEnv := $cred.useEnvironment | default false -}}
{{- if and $provider (not $bundled) (not $endpoint) $d.endpointRequired -}}
{{- fail (printf "objectStore.endpoint is required for provider %q" $provider) -}}
{{- end -}}
{{- if and $provider (not $bundled) (not $useEnv) (not $secretName) -}}
{{- fail "objectStore needs credentials: set credentials.existingSecret, credentials.accessKey/secretKey, or credentials.useEnvironment" -}}
{{- end -}}
{{- dict "provider" $provider "bundled" $bundled "virtualHosted" ($d.virtualHosted | default false) "configured" (or $provider $legacy) "endpoint" $endpoint "region" ($os.region | default $d.region) "pathStyle" (ternary $d.pathStyle $os.pathStyle (kindIs "invalid" $os.pathStyle)) "useEnv" $useEnv "secretName" (ternary "" $secretName $useEnv) "accessKeyKey" $accessKeyKey "secretKeyKey" $secretKeyKey | toJson -}}
{{- end }}

{{/* ClickHouse S3 URL for a bucket (with trailing slash), from the resolved object store. */}}
{{- define "clickhouse.objectStoreURL" -}}
{{- $os := .os -}}
{{- if and (not $os.endpoint) $os.virtualHosted -}}
{{- printf "https://%s.s3.%s.amazonaws.com/" .bucket $os.region -}}
{{- else -}}
{{- printf "%s/%s/" (trimSuffix "/" $os.endpoint) .bucket -}}
{{- end -}}
{{- end }}

{{/* Space-separated, de-duplicated bucket names the object store needs (disk, data, backup). */}}
{{- define "clickhouse.objectStoreBuckets" -}}
{{- $b := list -}}
{{- $root := . -}}
{{- range $role := list "databaseDisk" "databaseData" "databaseBackup" -}}
{{- $n := include "clickhouse.objectStoreBucket" (dict "root" $root "role" $role) -}}
{{- if and $n (not (has $n $b)) -}}{{- $b = append $b $n -}}{{- end -}}
{{- end -}}
{{- join " " $b -}}
{{- end }}

{{/*
Shared skeleton for the per-driver bucket-provisioning Job. Each driver template
supplies its own image and script; admin credentials come from
objectStore.provisioning.adminSecret and reach the script as ADMIN_ACCESS_KEY /
ADMIN_SECRET_KEY (never written into the Job spec). The script is idempotent and
receives ENDPOINT, REGION and BUCKETS.
Args: dict "root" . "os" <resolved> "image" ... "script" ...
*/}}
{{- define "clickhouse.objectStoreProvisionJob" -}}
{{- $p := default (dict) .root.Values.objectStore.provisioning -}}
{{- $os := .os -}}
{{- if and (not $p.adminSecret) (not $os.useEnv) -}}
{{- fail "objectStore.provisioning.adminSecret is required (admin credentials used only to create buckets)" -}}
{{- end -}}
apiVersion: batch/v1
kind: Job
metadata:
  name: {{ include "clickhouse.fullname" .root }}-bucket-{{ $os.provider }}
  labels:
    {{- include "clickhouse.labels" .root | nindent 4 }}
    app.kubernetes.io/component: objectstore-provision
  annotations:
    "helm.sh/hook": post-install,post-upgrade
    "helm.sh/hook-weight": "5"
    "helm.sh/hook-delete-policy": before-hook-creation,hook-succeeded
spec:
  ttlSecondsAfterFinished: 300
  backoffLimit: 5
  template:
    spec:
      restartPolicy: OnFailure
      {{- if $p.serviceAccountName }}
      serviceAccountName: {{ $p.serviceAccountName }}
      {{- end }}
      containers:
        - name: provision
          image: {{ .image }}
          command: ["sh", "-c"]
          args:
            - |
              set -eu
              {{- .script | nindent 14 }}
          env:
            - name: ENDPOINT
              value: {{ $os.endpoint | quote }}
            - name: REGION
              value: {{ $os.region | quote }}
            - name: BUCKETS
              value: {{ include "clickhouse.objectStoreBuckets" .root | quote }}
            {{- if $p.adminSecret }}
            - name: ADMIN_ACCESS_KEY
              valueFrom:
                secretKeyRef:
                  name: {{ $p.adminSecret }}
                  key: {{ $p.adminAccessKeyKey | default "access-key-id" }}
            - name: ADMIN_SECRET_KEY
              valueFrom:
                secretKeyRef:
                  name: {{ $p.adminSecret }}
                  key: {{ $p.adminSecretKeyKey | default "secret-access-key" }}
            {{- end }}
{{- end }}

{{/*
Bucket name for a role (databaseBackup | databaseDisk | databaseData).
Precedence: objectStore.buckets.<role> > legacy values when no objectStore.provider
(backup.s3.bucket, garage.bucket, garage.dataBucket: keeps the bundled Garage
hook's names) > "<bucketPrefix>database-backup" style default.
Names are validated against S3 rules, which camelCase would violate.
Args: dict "root" . "role" "databaseBackup"
*/}}
{{- define "clickhouse.objectStoreBucket" -}}
{{- $v := .root.Values -}}
{{- $os := default (dict) $v.objectStore -}}
{{- $legacy := dict "databaseBackup" $v.backup.s3.bucket "databaseDisk" $v.garage.bucket "databaseData" $v.garage.dataBucket -}}
{{- $kebab := dict "databaseBackup" "database-backup" "databaseDisk" "database-disk" "databaseData" "database-data" -}}
{{- $name := get (default (dict) $os.buckets) .role -}}
{{- if not $name -}}
{{- if $os.provider -}}{{- $name = printf "%s%s" ($os.bucketPrefix | default "") (get $kebab .role) -}}
{{- else -}}{{- $name = get $legacy .role -}}{{- end -}}
{{- end -}}
{{- if and $name (not (regexMatch "^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$" $name)) -}}
{{- fail (printf "bucket name %q for %s is not a valid S3 bucket name (lowercase letters, digits, '.' and '-', 3-63 chars)" $name .role) -}}
{{- end -}}
{{- $name -}}
{{- end }}
