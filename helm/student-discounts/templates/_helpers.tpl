{{- define "sd.service" -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ .name }}
spec:
  type: ClusterIP
  selector:
    app: {{ .name }}
  ports:
    - name: {{ .portName }}
      port: {{ .port }}
      targetPort: {{ .portName }}
{{- end -}}

{{- define "sd.secretEnv" -}}
- name: {{ .name }}
  valueFrom:
    secretKeyRef:
      name: {{ default "sd-first-secrets" .secret }}
      key: {{ .key }}
{{- end -}}

{{- define "sd.pvc" -}}
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: {{ .name }}
spec:
  accessModes:
    - ReadWriteOnce
  resources:
    requests:
      storage: {{ .size }}
{{- end -}}

{{- define "sd.httpProbes" -}}
startupProbe:
  httpGet:
    path: {{ .path }}
    port: {{ .port }}
  periodSeconds: 3
  timeoutSeconds: 5
  failureThreshold: 160
readinessProbe:
  httpGet:
    path: {{ .path }}
    port: {{ .port }}
  periodSeconds: 5
  timeoutSeconds: 5
{{- end -}}

{{- define "sd.replicatedStrategy" -}}
replicas: {{ .replicas }}
strategy:
  {{- if gt (int .replicas) 1 }}
  type: RollingUpdate
  rollingUpdate:
    maxSurge: 1
    maxUnavailable: 0
  {{- else }}
  type: Recreate
  {{- end }}
{{- end -}}

{{- define "sd.replicaPlacement" -}}
topologySpreadConstraints:
  - maxSkew: 1
    minDomains: 2
    topologyKey: kubernetes.io/hostname
    whenUnsatisfiable: DoNotSchedule
    labelSelector:
      matchLabels:
        app: {{ . }}
{{- end -}}

{{- define "sd.replicaBudget" -}}
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ . }}
spec:
  minAvailable: 1
  selector:
    matchLabels:
      app: {{ . }}
{{- end -}}

{{- define "sd.javaTelemetry" -}}
- name: POD_UID
  valueFrom:
    fieldRef:
      fieldPath: metadata.uid
- name: OTEL_SERVICE_NAME
  value: {{ .name }}
- name: OTEL_RESOURCE_ATTRIBUTES
  value: service.instance.id=$(POD_UID),deployment.environment.name={{ .profile }}
- name: OTEL_EXPORTER_OTLP_ENDPOINT
  value: http://otel-collector.{{ .telemetry.namespace }}.svc:4318
- name: OTEL_EXPORTER_OTLP_PROTOCOL
  value: http/protobuf
- name: OTEL_PROPAGATORS
  value: tracecontext
- name: OTEL_TRACES_SAMPLER
  value: parentbased_traceidratio
- name: OTEL_TRACES_SAMPLER_ARG
  value: {{ .telemetry.sampleRate | toString | quote }}
- name: OTEL_METRIC_EXPORT_INTERVAL
  value: "15000"
- name: OTEL_EXPORTER_OTLP_TIMEOUT
  value: "3000"
- name: OTEL_BSP_MAX_QUEUE_SIZE
  value: "1024"
- name: OTEL_BLRP_MAX_QUEUE_SIZE
  value: "1024"
- name: OTEL_INSTRUMENTATION_MICROMETER_ENABLED
  value: "true"
- name: OTEL_INSTRUMENTATION_JDBC_QUERY_SANITIZATION_ENABLED
  value: "true"
- name: OTEL_INSTRUMENTATION_JDBC_EXPERIMENTAL_CAPTURE_QUERY_PARAMETERS
  value: "false"
{{- end -}}

{{- define "sd.kafkaClient" -}}
- name: KAFKA_KEY_PASSWORD
  valueFrom:
    secretKeyRef:
      name: sd-kafka-{{ . }}
      key: user.password
- name: KAFKA_TRUST_PASSWORD
  valueFrom:
    secretKeyRef:
      name: sd-kafka-cluster-ca-cert
      key: ca.password
- name: SPRING_KAFKA_SECURITY_PROTOCOL
  value: SSL
- name: SPRING_KAFKA_SSL_KEY_STORE_LOCATION
  value: file:/run/sd-kafka/user.p12
- name: SPRING_KAFKA_SSL_KEY_STORE_PASSWORD
  value: $(KAFKA_KEY_PASSWORD)
- name: SPRING_KAFKA_SSL_KEY_STORE_TYPE
  value: PKCS12
- name: SPRING_KAFKA_SSL_TRUST_STORE_LOCATION
  value: file:/run/sd-kafka-ca/ca.p12
- name: SPRING_KAFKA_SSL_TRUST_STORE_PASSWORD
  value: $(KAFKA_TRUST_PASSWORD)
- name: SPRING_KAFKA_SSL_TRUST_STORE_TYPE
  value: PKCS12
{{- end -}}
