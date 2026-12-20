{{- define "conveyor.labels" -}}
app.kubernetes.io/name: conveyor
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "conveyor.selector" -}}
app.kubernetes.io/name: conveyor
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{- define "conveyor.image" -}}
{{ .Values.image.repository }}:{{ .Values.image.tag | default .Chart.AppVersion }}
{{- end }}

{{- define "conveyor.secretName" -}}
{{ .Values.database.existingSecret | default (printf "%s-db" .Release.Name) }}
{{- end }}

{{/* the restricted pod security profile, which the app namespaces enforce */}}
{{- define "conveyor.podSecurity" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  seccompProfile:
    type: RuntimeDefault
{{- end }}

{{- define "conveyor.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
{{- end }}

{{/* shared container env; $role is "api" or "worker" */}}
{{- define "conveyor.env" -}}
- name: DATABASE_URL
  valueFrom:
    secretKeyRef:
      name: {{ include "conveyor.secretName" .ctx }}
      key: {{ .ctx.Values.database.secretKey }}
- name: CONVEYOR_ADDR
  value: "0.0.0.0:8080"
- name: CONVEYOR_QUEUES
  value: {{ if eq .role "api" }}""{{ else }}{{ .ctx.Values.worker.queues | quote }}{{ end }}
- name: CONVEYOR_LEASE_MS
  value: {{ .ctx.Values.worker.leaseMs | quote }}
- name: CONVEYOR_DRAIN_MS
  value: {{ .ctx.Values.worker.drainMs | quote }}
- name: HOSTNAME
  valueFrom:
    fieldRef:
      fieldPath: metadata.name
{{- with .ctx.Values.otel.endpoint }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: {{ . | quote }}
- name: OTEL_RESOURCE_ATTRIBUTES
  value: "k8s.pod.name=$(HOSTNAME),conveyor.role={{ $.role }}"
{{- end }}
- name: RUST_LOG
  value: {{ .ctx.Values.logLevel | quote }}
{{- with .ctx.Values.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end }}
