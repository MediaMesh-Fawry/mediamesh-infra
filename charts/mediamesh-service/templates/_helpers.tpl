{{- define "mediamesh-service.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "mediamesh-service.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else if .Values.nameOverride -}}
{{- .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "mediamesh-service.labels" -}}
app.kubernetes.io/name: {{ include "mediamesh-service.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/version: {{ default .Chart.AppVersion .Values.image.tag | quote }}
app.kubernetes.io/component: {{ default "microservice" .Values.component | quote }}
app.kubernetes.io/part-of: mediamesh
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "mediamesh-service.selectorLabels" -}}
app.kubernetes.io/name: {{ include "mediamesh-service.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
