{{- define "svc.selector" -}}
app.kubernetes.io/name: {{ .Release.Name }}
{{- end }}
{{- define "svc.labels" -}}
{{ include "svc.selector" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/version: {{ .Values.image.tag | quote }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
