{{- define "artex.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "artex.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default .Chart.Name .Values.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "artex.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "artex.selectorLabels" -}}
app.kubernetes.io/name: {{ include "artex.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: panel
{{- end -}}

{{- define "artex.labels" -}}
helm.sh/chart: {{ include "artex.chart" . }}
{{ include "artex.selectorLabels" . }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end -}}

{{- define "artex.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "artex.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end -}}

{{- define "artex.image" -}}
{{- if .Values.image.digest -}}
{{- printf "%s@%s" .Values.image.repository .Values.image.digest -}}
{{- else -}}
{{- printf "%s:%s" .Values.image.repository (default .Chart.AppVersion .Values.image.tag) -}}
{{- end -}}
{{- end -}}

{{/* Renders a list of objects-or-strings through tpl, one YAML document each. */}}
{{- define "artex.renderTpl" -}}
{{- $ctx := .ctx -}}
{{- range .items }}
---
{{- if typeIs "string" . }}
{{ tpl . $ctx }}
{{- else }}
{{ tpl (toYaml .) $ctx }}
{{- end }}
{{- end }}
{{- end -}}

{{/* Takes (dict "root" $ "policy" <tetragon.policies entry> "override" bool). override: the policy
     uses Override on a security_* kprobe, which Tetragon refuses under kprobe_multi
     (generickprobe.go validateOverride). */}}
{{- define "artex.tetragonOptions" -}}
options:
  - name: policy-mode
    value: {{ .policy.mode | default .root.Values.tetragon.mode | quote }}
  {{- if .override }}
  - name: disable-kprobe-multi
    value: "true"
  {{- end }}
podSelector:
  matchLabels:
    {{- include "artex.selectorLabels" .root | nindent 4 }}
{{- end -}}

{{/* ARTEX reads the key from a provider-specific variable (agent/provider.go FromEnv);
     ARTEX_LLM_API_KEY is only used by bedrock-gateway. A wrong name leaves the engine idle. */}}
{{- define "artex.llmKeyEnv" -}}
{{- $p := .Values.llm.gateway.provider -}}
{{- if has $p (list "openai" "openai-responses") -}}OPENAI_API_KEY
{{- else if eq $p "anthropic" -}}ANTHROPIC_API_KEY
{{- else if eq $p "bedrock-gateway" -}}ARTEX_LLM_API_KEY
{{- end -}}
{{- end -}}

{{- define "artex.validate" -}}
{{- $prov := .Values.llm.gateway.provider -}}
{{- if not (has $prov (list "openai" "openai-responses" "anthropic" "bedrock-gateway" "ollama")) -}}
{{- fail "llm.gateway.provider must be one of openai, openai-responses, anthropic, bedrock-gateway, ollama" -}}
{{- end -}}
{{- if and .Values.llm.gateway.existingSecret (eq $prov "ollama") -}}
{{- fail "llm.gateway.existingSecret is ignored by provider ollama (ARTEX never sends a key to it)" -}}
{{- end -}}
{{- if not .Values.database.existingSecret -}}
{{- fail "database.existingSecret is required (a Secret with a libpq URI, e.g. the CNPG <cluster>-app Secret)" -}}
{{- end -}}
{{- if not .Values.llm.gateway.baseURL -}}
{{- fail "llm.gateway.baseURL is required: this chart only supports LLM access through a gateway" -}}
{{- end -}}
{{- if not (has .Values.tetragon.mode (list "monitor" "enforce")) -}}
{{- fail "tetragon.mode must be monitor or enforce" -}}
{{- end -}}
{{- range $name, $p := .Values.tetragon.policies -}}
{{- if not (has ($p.mode | default "") (list "" "monitor" "enforce")) -}}
{{- fail (printf "tetragon.policies.%s.mode must be empty, monitor or enforce" $name) -}}
{{- end -}}
{{- end -}}
{{- if and .Values.cilium.networkPolicy.enabled (not .Values.llm.gateway.endpointSelector) (not .Values.llm.gateway.fqdns) -}}
{{- fail "cilium.networkPolicy needs llm.gateway.endpointSelector or llm.gateway.fqdns, otherwise the panel cannot reach the gateway" -}}
{{- end -}}
{{- if and .Values.cilium.networkPolicy.enabled (not .Values.database.endpointSelector) -}}
{{- fail "cilium.networkPolicy needs database.endpointSelector, otherwise the panel cannot reach PostgreSQL" -}}
{{- end -}}
{{- if .Values.otel.enabled -}}
{{- if not .Values.otel.endpoint -}}
{{- fail "otel.endpoint is required when otel.enabled is true" -}}
{{- end -}}
{{- if and .Values.otel.captureContent (not (has (.Values.otel.captureContent | upper) (list "NO_CONTENT" "SPAN_ONLY" "SPAN_AND_EVENT"))) -}}
{{- fail "otel.captureContent must be empty, NO_CONTENT, SPAN_ONLY, or SPAN_AND_EVENT" -}}
{{- end -}}
{{- if and .Values.cilium.networkPolicy.enabled (not .Values.otel.endpointSelector) (not .Values.otel.fqdns) -}}
{{- fail "cilium.networkPolicy needs otel.endpointSelector or otel.fqdns when otel.enabled is true" -}}
{{- end -}}
{{- end -}}
{{- end -}}
