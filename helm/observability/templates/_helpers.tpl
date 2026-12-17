{{- define "sdobs.appNamespace" -}}{{ default .Release.Namespace .Values.appNamespace }}{{- end -}}

{{- define "sdobs.labels" -}}
app: {{ . }}
app.kubernetes.io/part-of: sd-observability
{{- end -}}

{{- define "sdobs.ports" -}}
{{- range . }}
- name: {{ .name }}
  containerPort: {{ .port }}
  {{- with .protocol }}
  protocol: {{ . }}
  {{- end }}
{{- end }}
{{- end -}}

{{- define "sdobs.s3Env" -}}
- name: AWS_ACCESS_KEY_ID
  valueFrom:
    secretKeyRef:
      name: {{ . | quote }}
      key: access-key-id
- name: AWS_SECRET_ACCESS_KEY
  valueFrom:
    secretKeyRef:
      name: {{ . | quote }}
      key: secret-access-key
{{- end -}}
