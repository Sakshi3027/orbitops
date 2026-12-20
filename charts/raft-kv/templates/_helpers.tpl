{{- define "rk.name" -}}{{ .Release.Name }}{{- end }}
{{- define "rk.peers" -}}{{ .Release.Name }}-peers{{- end }}
{{- define "rk.selector" -}}
app.kubernetes.io/name: raft-kv
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}
{{- define "rk.labels" -}}
{{ include "rk.selector" . }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}
