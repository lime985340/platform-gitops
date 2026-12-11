#!/bin/sh

set -eu

q_secret_scope="${Q_SECRET_SCOPE:-all}"
case "$q_secret_scope" in
  all|atmo-api-dev|atmo-api-prod|q-interior-dev|oci-q-interior-dev|q-interior-prod|oci-q-interior-prod) ;;
  *) echo "Unsupported Q_SECRET_SCOPE: $q_secret_scope" >&2; exit 1 ;;
esac

: "${SEALED_SECRETS_CERT:?SEALED_SECRETS_CERT must point to the controller public certificate}"

if [ ! -f "$SEALED_SECRETS_CERT" ]; then
  echo "SEALED_SECRETS_CERT does not point to a file" >&2
  exit 1
fi
printf 'SEALED_SECRETS_CERT_SHA256='; sha256sum "$SEALED_SECRETS_CERT" | awk '{print $1}'
command -v kubectl >/dev/null 2>&1 || {
  echo "kubectl is required" >&2
  exit 1
}

command -v kubeseal >/dev/null 2>&1 || {
  echo "kubeseal is required" >&2
  exit 1
}

command -v jq >/dev/null 2>&1 || {
  echo "jq is required" >&2
  exit 1
}

needs_gitlab_registry=true
case "$q_secret_scope" in
  atmo-api-dev|atmo-api-prod|oci-q-interior-dev|oci-q-interior-prod) needs_gitlab_registry=false ;;
esac

if [ "$needs_gitlab_registry" = true ]; then
  : "${GITLAB_REGISTRY_USERNAME:?GITLAB_REGISTRY_USERNAME is required}"
  : "${GITLAB_REGISTRY_TOKEN:?GITLAB_REGISTRY_TOKEN is required}"
fi
if [ "$q_secret_scope" = all ]; then
  : "${SECURE_FILES_DIR:?SECURE_FILES_DIR must point to the downloaded GitLab Secure Files directory}"
fi

umask 077
tmp_dir="$(mktemp -d)"
registry_config="$tmp_dir/registry-config.json"

cleanup() {
  rm -rf "$tmp_dir"
}

trap cleanup EXIT INT TERM

if [ "$needs_gitlab_registry" = true ]; then
  if ! jq -n \
    '{auths: {"registry.gitlab.com": {
      username: env.GITLAB_REGISTRY_USERNAME,
      password: env.GITLAB_REGISTRY_TOKEN,
      auth: ((env.GITLAB_REGISTRY_USERNAME + ":" + env.GITLAB_REGISTRY_TOKEN) | @base64)
    }}}' \
    > "$registry_config"; then
    echo "Failed to create the temporary registry configuration" >&2
    exit 1
  fi

  if [ ! -s "$registry_config" ]; then
    echo "Temporary registry configuration is empty" >&2
    exit 1
  fi

  unset GITLAB_REGISTRY_USERNAME GITLAB_REGISTRY_TOKEN
fi

# Keep the generated config only until all registry SealedSecrets are created.

reject_placeholder_file() {
  file_path="$1"
  variable_name="$2"

  if [ -f "$file_path" ] && grep -Eq 'REPLACE_WITH_[A-Z0-9_]+|PLACEHOLDER_ONLY' "$file_path"; then
    echo "${variable_name} contains a placeholder; replace it with the real value before sealing" >&2
    exit 1
  fi
}

update_q_interior_smtp_egress_policy() {
  environment="$1"
  env_file="$2"
  smtp_host="$(awk -F= '
    $1 == "Q_INTERIOR_SMTP_HOST" {
      count++
      sub(/^[^=]*=/, "")
      value = $0
    }
    END {
      if (count != 1 || value == "") exit 1
      print value
    }
  ' "$env_file")" || {
    echo "Q_INTERIOR_SMTP_HOST is missing or duplicated; leaving the onprem SMTP policy unchanged"
    return 0
  }

  printf '%s' "$smtp_host" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$' || {
    echo "Q_INTERIOR_SMTP_HOST must be a DNS hostname" >&2
    exit 1
  }
  policy="clusters/onprem/platform/policies/allow-q-interior-api-$environment-mail-egress.yaml"
  test -f "$policy" || {
    echo "Missing onprem SMTP egress policy: $policy" >&2
    exit 1
  }
  sed -i -E "s/(matchName: ).*/\\1$smtp_host/" "$policy"
  grep -Fq "matchName: $smtp_host" "$policy"
}

append_sealed() {
  output="$1"
  sealed_manifest="$2"

  if [ -s "$output" ]; then
    printf '%s\n' '---' >> "$output"
  fi

  cat "$sealed_manifest" >> "$output"
}

seal_env_secret() {
  output="$1"
  namespace="$2"
  name="$3"
  env_file="$4"
  plain_manifest="$tmp_dir/${namespace}-${name}.yaml"
  sealed_manifest="$tmp_dir/${namespace}-${name}-sealed.yaml"

  if [ -z "$env_file" ] || [ ! -f "$env_file" ]; then
    echo "Missing environment file for ${namespace}/${name}" >&2
    exit 1
  fi

  kubectl create secret generic "$name" \
    --namespace "$namespace" \
    --from-env-file "$env_file" \
    --dry-run=client \
    --output yaml > "$plain_manifest"

  kubeseal \
    --cert "$SEALED_SECRETS_CERT" \
    --format yaml \
    < "$plain_manifest" > "$sealed_manifest"

  append_sealed "$output" "$sealed_manifest"
  echo "Generated encrypted SealedSecret ${namespace}/${name}"
}

seal_env_secret_if_configured() {
  output="$1"
  namespace="$2"
  name="$3"
  env_file="$4"

  if [ -z "$env_file" ]; then
    echo "Skipping optional SealedSecret ${namespace}/${name}"
    return 0
  fi

  reject_placeholder_file "$env_file" "${namespace}/${name}"
  seal_env_secret "$output" "$namespace" "$name" "$env_file"
}

seal_file_secret() {
  output="$1"
  namespace="$2"
  name="$3"
  key="$4"
  file_path="$5"
  plain_manifest="$tmp_dir/${namespace}-${name}.yaml"
  sealed_manifest="$tmp_dir/${namespace}-${name}-sealed.yaml"

  if [ ! -f "$file_path" ]; then
    echo "Missing environment file for ${namespace}/${name}" >&2
    exit 1
  fi

  kubectl create secret generic "$name" \
    --namespace "$namespace" \
    --from-file="${key}=${file_path}" \
    --dry-run=client \
    --output yaml > "$plain_manifest"

  kubeseal \
    --cert "$SEALED_SECRETS_CERT" \
    --format yaml \
    < "$plain_manifest" > "$sealed_manifest"

  append_sealed "$output" "$sealed_manifest"
  echo "Generated encrypted SealedSecret ${namespace}/${name}"
}

seal_registry_secret() {
  output="$1"
  namespace="$2"
  if [ "$needs_gitlab_registry" != true ]; then
    return 0
  fi
  plain_manifest="$tmp_dir/${namespace}-gitlab-regcred.yaml"
  sealed_manifest="$tmp_dir/${namespace}-gitlab-regcred-sealed.yaml"

  kubectl create secret generic gitlab-regcred \
    --namespace "$namespace" \
    --type kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson="$registry_config" \
    --dry-run=client \
    --output yaml > "$plain_manifest"

  kubeseal \
    --cert "$SEALED_SECRETS_CERT" \
    --format yaml \
    < "$plain_manifest" > "$sealed_manifest"

  append_sealed "$output" "$sealed_manifest"
  echo "Generated encrypted SealedSecret ${namespace}/gitlab-regcred"
}

if [ "$q_secret_scope" = q-interior-dev ] || [ "$q_secret_scope" = oci-q-interior-dev ]; then
  q_dev_cluster=onprem
  if [ "$q_secret_scope" = oci-q-interior-dev ]; then
    q_dev_cluster=oci-osaka
  fi
  q_dev_api_output="clusters/$q_dev_cluster/workloads/q-interior/api/environments/dev/sealed-secrets.yaml"
  q_dev_web_output="clusters/$q_dev_cluster/workloads/q-interior/web/environments/dev/sealed-secrets.yaml"
  q_db_env="${Q_INTERIOR_API_DEV_ENV:-}"
  reject_placeholder_file "$q_db_env" "Q_INTERIOR_API_DEV_ENV"
  if [ "$q_dev_cluster" = onprem ]; then
    update_q_interior_smtp_egress_policy dev "$q_db_env"
  fi
  : > "$q_dev_api_output"
  seal_env_secret \
    "$q_dev_api_output" \
    q-interior-api-dev \
    q-interior-db-secret \
    "$q_db_env"
  seal_env_secret_if_configured \
    "$q_dev_api_output" \
    q-interior-api-dev \
    q-interior-publicdata-secret \
    "${Q_INTERIOR_API_DEV_PUBLICDATA_ENV:-}"
  seal_registry_secret "$q_dev_api_output" q-interior-api-dev
  : > "$q_dev_web_output"
  seal_registry_secret "$q_dev_web_output" q-interior-web-dev
  exit 0
fi

if [ "$q_secret_scope" = q-interior-prod ] || [ "$q_secret_scope" = oci-q-interior-prod ]; then
  q_prod_cluster=onprem
  if [ "$q_secret_scope" = oci-q-interior-prod ]; then
    q_prod_cluster=oci-osaka
  fi
  q_prod_api_output="clusters/$q_prod_cluster/workloads/q-interior/api/environments/prod/sealed-secrets.yaml"
  q_prod_web_output="clusters/$q_prod_cluster/workloads/q-interior/web/environments/prod/sealed-secrets.yaml"
  q_db_env="${Q_INTERIOR_API_PROD_ENV:-}"
  : "${q_db_env:?Q_INTERIOR_API_PROD_ENV must be supplied from the GitHub Secret Manager bundle}"
  reject_placeholder_file "$q_db_env" "Q_INTERIOR_API_PROD_ENV"
  if [ "$q_prod_cluster" = onprem ]; then
    update_q_interior_smtp_egress_policy prod "$q_db_env"
  fi
  : > "$q_prod_api_output"
  seal_env_secret \
    "$q_prod_api_output" \
    q-interior-api-prod \
    q-interior-db-secret \
    "$q_db_env"
  seal_env_secret_if_configured \
    "$q_prod_api_output" \
    q-interior-api-prod \
    q-interior-publicdata-secret \
    "${Q_INTERIOR_API_PROD_PUBLICDATA_ENV:-}"
  seal_registry_secret "$q_prod_api_output" q-interior-api-prod
  : > "$q_prod_web_output"
  seal_registry_secret "$q_prod_web_output" q-interior-web-prod
  exit 0
fi

if [ "$q_secret_scope" = atmo-api-dev ]; then
  dev_api_output="clusters/onprem/workloads/atmo/api/environments/dev/sealed-secrets.yaml"
  : > "$dev_api_output"
  seal_env_secret "$dev_api_output" atmo-api-dev atmo-db-secret "${ATMO_API_DEV_DB_ENV:-}"
  seal_env_secret "$dev_api_output" atmo-api-dev atmo-jwt-secret "${ATMO_API_DEV_JWT_ENV:-}"
  seal_env_secret "$dev_api_output" atmo-api-dev atmo-oauth-secret "${ATMO_API_DEV_OAUTH_ENV:-}"
  seal_env_secret "$dev_api_output" atmo-api-dev atmo-publicdata-secret "${ATMO_API_DEV_PUBLICDATA_ENV:-}"
  exit 0
fi

if [ "$q_secret_scope" = atmo-api-prod ]; then
  prod_api_output="clusters/onprem/workloads/atmo/api/environments/prod/sealed-secrets.yaml"
  : > "$prod_api_output"
  seal_env_secret "$prod_api_output" atmo-api-prod atmo-db-secret "${ATMO_API_PROD_DB_ENV:-}"
  seal_env_secret "$prod_api_output" atmo-api-prod atmo-jwt-secret "${ATMO_API_PROD_JWT_ENV:-}"
  seal_env_secret "$prod_api_output" atmo-api-prod atmo-oauth-secret "${ATMO_API_PROD_OAUTH_ENV:-}"
  seal_env_secret "$prod_api_output" atmo-api-prod atmo-publicdata-secret "${ATMO_API_PROD_PUBLICDATA_ENV:-}"
  exit 0
fi

dev_api_output="clusters/onprem/workloads/atmo/api/environments/dev/sealed-secrets.yaml"
prod_api_output="clusters/onprem/workloads/atmo/api/environments/prod/sealed-secrets.yaml"
dev_web_output="clusters/onprem/workloads/atmo/web/environments/dev/sealed-secrets.yaml"
prod_web_output="clusters/onprem/workloads/atmo/web/environments/prod/sealed-secrets.yaml"
dev_neople_api_output="clusters/onprem/workloads/neople-game-analytics/api/environments/dev/sealed-secrets.yaml"
prod_neople_api_output="clusters/onprem/workloads/neople-game-analytics/api/environments/prod/sealed-secrets.yaml"
dev_neople_web_output="clusters/onprem/workloads/neople-game-analytics/web/environments/dev/sealed-secrets.yaml"
prod_neople_web_output="clusters/onprem/workloads/neople-game-analytics/web/environments/prod/sealed-secrets.yaml"
dev_ontology_agent_output="clusters/onprem/workloads/ontology-asal-agent/api/environments/dev/sealed-secrets.yaml"
prod_ontology_agent_output="clusters/onprem/workloads/ontology-asal-agent/api/environments/prod/sealed-secrets.yaml"
dev_ontology_agent_web_output="clusters/onprem/workloads/ontology-asal-agent/web/environments/dev/sealed-secrets.yaml"
prod_ontology_agent_web_output="clusters/onprem/workloads/ontology-asal-agent/web/environments/prod/sealed-secrets.yaml"

: > "$dev_api_output"
seal_env_secret "$dev_api_output" atmo-api-dev atmo-db-secret "${ATMO_API_DEV_DB_ENV:-}"
seal_env_secret "$dev_api_output" atmo-api-dev atmo-jwt-secret "${ATMO_API_DEV_JWT_ENV:-}"
seal_env_secret "$dev_api_output" atmo-api-dev atmo-oauth-secret "${ATMO_API_DEV_OAUTH_ENV:-}"
seal_env_secret "$dev_api_output" atmo-api-dev atmo-publicdata-secret "${ATMO_API_DEV_PUBLICDATA_ENV:-}"

: > "$prod_api_output"
seal_env_secret "$prod_api_output" atmo-api-prod atmo-db-secret "${ATMO_API_PROD_DB_ENV:-}"
seal_env_secret "$prod_api_output" atmo-api-prod atmo-jwt-secret "${ATMO_API_PROD_JWT_ENV:-}"
seal_env_secret "$prod_api_output" atmo-api-prod atmo-oauth-secret "${ATMO_API_PROD_OAUTH_ENV:-}"
seal_env_secret "$prod_api_output" atmo-api-prod atmo-publicdata-secret "${ATMO_API_PROD_PUBLICDATA_ENV:-}"

: > "$dev_web_output"
seal_registry_secret "$dev_web_output" atmo-web-dev

: > "$prod_web_output"
seal_registry_secret "$prod_web_output" atmo-web-prod

: > "$dev_neople_api_output"
seal_env_secret \
  "$dev_neople_api_output" \
  neople-game-analytics-api-dev \
  neople-game-analytics-api-secret \
  "${NEOPLE_GAME_ANALYTICS_API_DEV_ENV:-}"
seal_env_secret_if_configured \
  "$dev_neople_api_output" \
  neople-game-analytics-api-dev \
  neople-game-analytics-api-db-secret \
  "${NEOPLE_GAME_ANALYTICS_API_DEV_DB_ENV:-}"
seal_registry_secret "$dev_neople_api_output" neople-game-analytics-api-dev

: > "$prod_neople_api_output"
seal_env_secret \
  "$prod_neople_api_output" \
  neople-game-analytics-api-prod \
  neople-game-analytics-api-secret \
  "${NEOPLE_GAME_ANALYTICS_API_PROD_ENV:-}"
seal_env_secret \
  "$prod_neople_api_output" \
  neople-game-analytics-api-prod \
  neople-game-analytics-api-db-secret \
  "${NEOPLE_GAME_ANALYTICS_API_PROD_DB_ENV:-}"
seal_registry_secret "$prod_neople_api_output" neople-game-analytics-api-prod

: > "$dev_neople_web_output"
seal_registry_secret "$dev_neople_web_output" neople-game-analytics-web-dev

: > "$prod_neople_web_output"
seal_registry_secret "$prod_neople_web_output" neople-game-analytics-web-prod

: > "$dev_ontology_agent_output"
seal_env_secret_if_configured \
  "$dev_ontology_agent_output" \
  ontology-asal-agent-api-dev \
  ontology-asal-agent-secrets \
  "${ONTOLOGY_ASAL_AGENT_DEV_ENV:-}"
seal_registry_secret "$dev_ontology_agent_output" ontology-asal-agent-api-dev

: > "$dev_ontology_agent_web_output"
seal_registry_secret "$dev_ontology_agent_web_output" ontology-asal-agent-web-dev

: > "$prod_ontology_agent_output"
seal_env_secret_if_configured \
  "$prod_ontology_agent_output" \
  ontology-asal-agent-api-prod \
  ontology-asal-agent-secrets \
  "${ONTOLOGY_ASAL_AGENT_PROD_ENV:-}"
seal_registry_secret "$prod_ontology_agent_output" ontology-asal-agent-api-prod

: > "$prod_ontology_agent_web_output"
seal_registry_secret "$prod_ontology_agent_web_output" ontology-asal-agent-web-prod

# New application variables are optional until its initial bootstrap is ready.
for q_environment in dev prod; do
  case "$q_environment" in
    dev)
      q_db_env="${Q_INTERIOR_API_DEV_ENV:-}"
      q_publicdata_env="${Q_INTERIOR_API_DEV_PUBLICDATA_ENV:-}"
      ;;
    prod)
      q_db_env="${Q_INTERIOR_API_PROD_ENV:-}"
      q_publicdata_env="${Q_INTERIOR_API_PROD_PUBLICDATA_ENV:-}"
      ;;
  esac
  if [ -n "$q_db_env" ]; then
    reject_placeholder_file "$q_db_env" "Q_INTERIOR_API_${q_environment}_ENV"
    q_cluster=onprem
    if { [ "$q_environment" = dev ] && [ "$q_secret_scope" = oci-q-interior-dev ]; } || \
      { [ "$q_environment" = prod ] && [ "$q_secret_scope" = oci-q-interior-prod ]; }; then
      q_cluster=oci-osaka
    fi
    if [ "$q_cluster" = onprem ]; then
      update_q_interior_smtp_egress_policy "$q_environment" "$q_db_env"
    fi
    q_api_output="clusters/$q_cluster/workloads/q-interior/api/environments/$q_environment/sealed-secrets.yaml"
    q_web_output="clusters/$q_cluster/workloads/q-interior/web/environments/$q_environment/sealed-secrets.yaml"
    : > "$q_api_output"
    seal_env_secret "$q_api_output" "q-interior-api-$q_environment" q-interior-db-secret "$q_db_env"
    seal_env_secret_if_configured \
      "$q_api_output" \
      "q-interior-api-$q_environment" \
      q-interior-publicdata-secret \
      "$q_publicdata_env"
    seal_registry_secret "$q_api_output" "q-interior-api-$q_environment"
    : > "$q_web_output"
    seal_registry_secret "$q_web_output" "q-interior-web-$q_environment"
  fi
done

secret_file_manifest="${SECRET_FILE_MANIFEST:-ci/secret-files.conf}"
if [ ! -f "$secret_file_manifest" ]; then
  echo "Missing Secure Files manifest: $secret_file_manifest" >&2
  exit 1
fi

initialized_outputs=""
while IFS='|' read -r secure_file_name namespace name key output; do
  case "$secure_file_name" in
    ''|'#'*) continue ;;
  esac

  if [ -z "$namespace" ] || [ -z "$name" ] || [ -z "$key" ] || [ -z "$output" ]; then
    echo "Invalid Secure Files manifest row: $secure_file_name" >&2
    exit 1
  fi

  case "$secure_file_name" in
    */*|*\\*|*..*)
      echo "Secure file names must be simple file names: $secure_file_name" >&2
      exit 1
      ;;
  esac

  file_path="$SECURE_FILES_DIR/$secure_file_name"
  if [ ! -f "$file_path" ]; then
    echo "Secure File was not downloaded: $secure_file_name" >&2
    exit 1
  fi

  case " $initialized_outputs " in
    *" $output "*) ;;
    *)
      : > "$output"
      initialized_outputs="$initialized_outputs $output"
      ;;
  esac

  reject_placeholder_file "$file_path" "$namespace/$name"
  seal_file_secret "$output" "$namespace" "$name" "$key" "$file_path"
done < "$secret_file_manifest"
