{{/*
Expand the name of the chart.
*/}}
{{- define "caching-fire-go.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
Truncate at 63 chars because some Kubernetes name fields are limited.
*/}}
{{- define "caching-fire-go.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart label value.
*/}}
{{- define "caching-fire-go.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels applied to every resource.
*/}}
{{- define "caching-fire-go.labels" -}}
helm.sh/chart: {{ include "caching-fire-go.chart" . }}
{{ include "caching-fire-go.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{/*
Selector labels used by the Deployment and Service.
*/}}
{{- define "caching-fire-go.selectorLabels" -}}
app.kubernetes.io/name: {{ include "caching-fire-go.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
ServiceAccount name — uses explicit name, or generates one, or uses "default".
*/}}
{{- define "caching-fire-go.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "caching-fire-go.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
Gateway resource name — uses explicit name or falls back to fullname.
*/}}
{{- define "caching-fire-go.gatewayName" -}}
{{- default (include "caching-fire-go.fullname" .) .Values.gateway.name }}
{{- end }}

{{/*
Name of the Gateway the HTTPRoute parentRef points to.
When gateway.create is false, uses gateway.existingGatewayName.
*/}}
{{- define "caching-fire-go.httpRouteParentRef" -}}
{{- if .Values.gateway.create }}
{{- include "caching-fire-go.gatewayName" . }}
{{- else }}
{{- required "gateway.existingGatewayName is required when gateway.create is false" .Values.gateway.existingGatewayName }}
{{- end }}
{{- end }}

{{/*
Name of the Kubernetes Secret the Deployment's envFrom references.
For native secrets this is the fullname; for external secrets it uses
secret.external.targetName when set (ESO writes the synced Secret there).
*/}}
{{- define "caching-fire-go.secretName" -}}
{{- if and (eq .Values.secret.type "external") .Values.secret.external.targetName }}
{{- .Values.secret.external.targetName }}
{{- else }}
{{- include "caching-fire-go.fullname" . }}
{{- end }}
{{- end }}
