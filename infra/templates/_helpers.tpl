{{- define "mediamesh-infra.labels" -}}
app: {{ .name }}
app.kubernetes.io/name: {{ .name }}
app.kubernetes.io/instance: {{ .name }}
app.kubernetes.io/version: {{ .version | quote }}
app.kubernetes.io/component: {{ .component | quote }}
app.kubernetes.io/part-of: mediamesh
app.kubernetes.io/managed-by: {{ .release.Service }}
{{- end -}}
