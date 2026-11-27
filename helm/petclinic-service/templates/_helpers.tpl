{{/* Service name. The release name must match, so one service's values cannot be installed as another. */}}
{{- define "petclinic.name" -}}
{{- $name := required "serviceName is required (helm-values/{service}.yaml)" .Values.serviceName -}}
{{- if ne .Release.Name $name -}}
{{- fail (printf "release name %q must equal serviceName %q" .Release.Name $name) -}}
{{- end -}}
{{- $name -}}
{{- end -}}

{{/* Environment, checked against the target namespace. */}}
{{- define "petclinic.environment" -}}
{{- $env := required "environment is required (helm-values/{env}.yaml)" .Values.environment -}}
{{- if not (has $env (list "dev" "prod")) -}}
{{- fail (printf "environment must be dev or prod, got %q" $env) -}}
{{- end -}}
{{- $expected := printf "petclinic-%s" $env -}}
{{- $rehearsal := and (eq $env "dev") .Values.rehearsalNamespace (eq .Release.Namespace .Values.rehearsalNamespace) -}}
{{- if not (or (eq .Release.Namespace $expected) $rehearsal) -}}
{{- fail (printf "environment %s must be released into namespace %s, got %q" $env $expected .Release.Namespace) -}}
{{- end -}}
{{- $env -}}
{{- end -}}

{{/* Settings that may differ per service within an environment, as JSON. */}}
{{- define "petclinic.effective" -}}
{{- $name := include "petclinic.name" . -}}
{{- if or .Values.image.digest .Values.image.tag -}}
{{- fail "set image.digest or image.tag only under perService.{service}.image in the environment file, so one environment cannot inherit another's image" -}}
{{- end -}}
{{- $own := default (dict) (get .Values.perService $name) -}}
{{- range $key, $_ := $own -}}
{{- if not (has $key (list "replicaCount" "autoscaling" "podDisruptionBudget" "image")) -}}
{{- fail (printf "perService.%s.%s is not allowed" $name $key) -}}
{{- end -}}
{{- end -}}
{{- range $key, $_ := (default (dict) $own.image) -}}
{{- if not (has $key (list "digest" "tag")) -}}
{{- fail (printf "perService.%s.image.%s is not allowed" $name $key) -}}
{{- end -}}
{{- end -}}
{{- $base := dict "replicaCount" .Values.replicaCount "autoscaling" (deepCopy .Values.autoscaling) "podDisruptionBudget" (deepCopy .Values.podDisruptionBudget) "image" (dict) -}}
{{- mergeOverwrite $base (deepCopy $own) | toJson -}}
{{- end -}}

{{/* Full image reference. A digest wins over a tag. */}}
{{- define "petclinic.image" -}}
{{- $env := include "petclinic.environment" . -}}
{{- $effective := include "petclinic.effective" . | fromJson -}}
{{- $registry := required "image.registry is required at run time (--set-string image.registry=...)" .Values.image.registry -}}
{{- if contains "/" $registry -}}
{{- fail "image.registry must be a registry host only, without a repository path" -}}
{{- end -}}
{{- $name := required "image.name is required (helm-values/{service}.yaml)" .Values.image.name -}}
{{- $repository := printf "%s/petclinic-%s/%s" $registry $env $name -}}
{{- if $effective.image.digest -}}
{{- if not (regexMatch "^sha256:[0-9a-f]{64}$" $effective.image.digest) -}}
{{- fail "image digest must look like sha256:<64 hex characters>" -}}
{{- end -}}
{{- printf "%s@%s" $repository $effective.image.digest -}}
{{- else -}}
{{- $tag := required (printf "perService.%s.image.digest or .tag is required for environment %s" (include "petclinic.name" .) $env) $effective.image.tag -}}
{{- if eq $tag "latest" -}}
{{- fail "image tag latest is not allowed" -}}
{{- end -}}
{{- printf "%s:%s" $repository $tag -}}
{{- end -}}
{{- end -}}

{{- define "petclinic.selectorLabels" -}}
app.kubernetes.io/name: {{ include "petclinic.name" . }}
{{- end -}}

{{/* Never add release or chart-version labels here: selectors are immutable and pod labels restart pods. */}}
{{- define "petclinic.labels" -}}
{{ include "petclinic.selectorLabels" . }}
app.kubernetes.io/part-of: petclinic
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/component: {{ required "component is required (helm-values/{service}.yaml)" .Values.component }}
{{- end -}}

{{- define "petclinic.configName" -}}
{{- printf "%s-config" (include "petclinic.name" .) -}}
{{- end -}}

{{/* ConfigMap data. Also the input of the pod-template checksum. */}}
{{- define "petclinic.configData" -}}
{{- $env := include "petclinic.environment" . -}}
{{- if .Values.database.enabled -}}
{{- $host := required "database.host is required at run time (--set-string database.host=...)" .Values.database.host -}}
{{- if not (hasPrefix (printf "petclinic-%s-mysql." $env) $host) -}}
{{- fail (printf "database.host must start with petclinic-%s-mysql. for environment %s" $env $env) -}}
{{- end -}}
{{- end -}}
{{- range $key, $value := .Values.config }}
{{ $key }}: {{ tpl (toString $value) $ | quote }}
{{- end -}}
{{- end -}}

{{- define "petclinic.probe" -}}
{{- if eq .type "http" -}}
httpGet:
  path: {{ required "an http probe needs a path" .path }}
  port: http
{{- else if eq .type "tcp" -}}
tcpSocket:
  port: http
{{- else -}}
{{- fail (printf "probe type must be http or tcp, got %q" .type) -}}
{{- end }}
periodSeconds: {{ .periodSeconds }}
timeoutSeconds: {{ .timeoutSeconds }}
failureThreshold: {{ .failureThreshold }}
{{- end -}}
