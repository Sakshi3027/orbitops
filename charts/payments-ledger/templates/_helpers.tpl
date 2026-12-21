{{- define "ledger.labels" -}}
app.kubernetes.io/part-of: payments-ledger
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ .Values.image.tag | default .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end }}

{{- define "ledger.dbSecret" -}}
{{ .Values.database.existingSecret | default (printf "%s-db" .Release.Name) }}
{{- end }}

{{- define "ledger.adminSecret" -}}
{{ .Values.adminToken.existingSecret | default (printf "%s-admin" .Release.Name) }}
{{- end }}

{{/* restricted pod security; the jvm and tomcat only need /tmp to be writable */}}
{{- define "ledger.podSpecCommon" -}}
serviceAccountName: {{ .Values.serviceAccount.name }}
automountServiceAccountToken: {{ ne (len .Values.serviceAccount.annotations) 0 }}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  seccompProfile:
    type: RuntimeDefault
volumes:
  - name: tmp
    emptyDir: {}
{{- end }}

{{- define "ledger.containerSecurity" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop: ["ALL"]
volumeMounts:
  - name: tmp
    mountPath: /tmp
{{- end }}

{{- define "ledger.jvmEnv" -}}
- name: JAVA_TOOL_OPTIONS
  value: "-XX:MaxRAMPercentage={{ .Values.jvm.maxRAMPercentage }} {{ .Values.jvm.extraOpts }}"
- name: DB_USER
  valueFrom:
    secretKeyRef: { name: {{ include "ledger.dbSecret" . }}, key: username }
- name: DB_PASSWORD
  valueFrom:
    secretKeyRef: { name: {{ include "ledger.dbSecret" . }}, key: password }
- name: KAFKA_BOOTSTRAP
  value: {{ .Values.kafka.bootstrap | quote }}
{{- end }}

{{/* spring boot turns on the liveness and readiness health groups by itself on kubernetes */}}
{{- define "ledger.probes" -}}
startupProbe:
  httpGet: { path: /actuator/health/liveness, port: http }
  periodSeconds: 3
  timeoutSeconds: 5
  failureThreshold: 100    # jvm start plus flyway migrations, on a busy node
readinessProbe:
  httpGet: { path: /actuator/health/readiness, port: http }
  periodSeconds: 5
  timeoutSeconds: 5
livenessProbe:
  httpGet: { path: /actuator/health/liveness, port: http }
  periodSeconds: 10
  # one second is the default, and a gc pause on a starved node is longer
  timeoutSeconds: 5
  failureThreshold: 3
{{- end }}
