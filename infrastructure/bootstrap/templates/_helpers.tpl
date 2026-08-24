{{/*
Bootstrap chart helpers.
*/}}

{{/*
Resolve the global block with defaults. Usage: {{- $g := include "bootstrap.global" . | fromYaml }}
*/}}
{{- define "bootstrap.global" -}}
repoURL: {{ .Values.global.repoURL | quote }}
targetRevision: {{ .Values.global.targetRevision | quote }}
environment: {{ .Values.global.environment | quote }}
project: {{ .Values.global.project | quote }}
destinationServer: {{ .Values.global.destinationServer | quote }}
valuesRef: {{ .Values.global.valuesRef | default "values" | quote }}
{{- end -}}

{{/*
Standard labels applied to bootstrap-rendered objects.
*/}}
{{- define "bootstrap.labels" -}}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: argocd-bootstrap
argocd.argoproj.io/environment: {{ .Values.global.environment }}
{{- end -}}
