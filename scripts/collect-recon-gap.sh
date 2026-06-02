#!/usr/bin/env bash
# Collect Recon metrics for Overview vs Disk Usage reconciliation.
# Requires: curl, jq, valid Kerberos ticket (kinit).
#
# Usage:
#   ./collect-recon-gap.sh
#   RECON=https://other-host:9889 ./collect-recon-gap.sh
#   OUT=recon-gap-custom.json ./collect-recon-gap.sh

set -euo pipefail

RECON="${RECON:-https://node2.ecs1-sy-rf.coelab.cloudera.com:9889}"
OUT="${OUT:-recon-gap-$(date +%Y%m%d).json}"
CURL_OPTS=(-k -s --negotiate -u :)

WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

FAILED=0

# Save JSON body; return 0 only on HTTP 200 + valid JSON.
fetch_api() {
  local name="$1"
  local path="$2"
  local outfile="${WORKDIR}/${name}.raw"
  local meta="${WORKDIR}/${name}.meta"
  local url="${RECON}/api/v1${path}"

  local http_code
  http_code="$(
    curl "${CURL_OPTS[@]}" -w '%{http_code}' -o "${outfile}" "${url}" 2>"${meta}" || true
  )"

  if [[ ! -s "${outfile}" ]]; then
    echo "FAIL ${name}: empty body (HTTP ${http_code}) ${url}" >&2
    if [[ -s "${meta}" ]]; then
      sed 's/^/  curl: /' "${meta}" >&2
    fi
    echo 'null' > "${WORKDIR}/${name}.json"
    FAILED=$((FAILED + 1))
    return 1
  fi

  if ! jq -e . "${outfile}" > "${WORKDIR}/${name}.json" 2>"${meta}"; then
    echo "FAIL ${name}: not valid JSON (HTTP ${http_code}) ${url}" >&2
    echo "  body preview:" >&2
    head -c 400 "${outfile}" | tr '\n' ' ' >&2
    echo >&2
    if [[ -s "${meta}" ]]; then
      sed 's/^/  jq: /' "${meta}" >&2
    fi
    jq -n \
      --arg name "${name}" \
      --arg url "${url}" \
      --arg http_code "${http_code}" \
      --arg body "$(head -c 2000 "${outfile}")" \
      '{_error: $name, http_code: ($http_code|tonumber?), url: $url, body_preview: $body}' \
      > "${WORKDIR}/${name}.json"
    FAILED=$((FAILED + 1))
    return 1
  fi

  if [[ "${http_code}" != "200" ]]; then
    echo "WARN ${name}: HTTP ${http_code} ${url}" >&2
    FAILED=$((FAILED + 1))
    return 1
  fi

  echo "OK   ${name} ${url}" >&2
  return 0
}

# Disk Usage API: newer Recon uses /namespace/usage; CDP 7.1.x often has /namespace/du (HDDS-13130).
fetch_namespace_usage() {
  local name="$1"
  local with_replica="${2:-false}"
  local segment raw meta http_code url
  local outfile="${WORKDIR}/${name}.raw"

  for segment in usage du; do
    url="${RECON}/api/v1/namespace/${segment}"
    meta="${WORKDIR}/${name}.meta"

    local curl_args=("${CURL_OPTS[@]}" -G -w '%{http_code}' -o "${outfile}")
    curl_args+=(--data-urlencode 'path=/')
    curl_args+=(--data-urlencode 'files=false')
    curl_args+=(--data-urlencode 'sortSubPaths=false')
    if [[ "${with_replica}" == "true" ]]; then
      curl_args+=(--data-urlencode 'replica=true')
    fi

    http_code="$(curl "${curl_args[@]}" "${url}" 2>"${meta}" || true)"

    if [[ "${http_code}" == "200" ]] && [[ -s "${outfile}" ]] \
        && jq -e . "${outfile}" > "${WORKDIR}/${name}.json" 2>"${meta}"; then
      jq --arg api_path "/api/v1/namespace/${segment}" \
        '. + {_api_path: $api_path}' "${WORKDIR}/${name}.json" \
        > "${WORKDIR}/${name}.json.tmp"
      mv "${WORKDIR}/${name}.json.tmp" "${WORKDIR}/${name}.json"
      echo "OK   ${name} ${url}" >&2
      return 0
    fi

    if [[ -s "${outfile}" ]]; then
      echo "SKIP ${name}: HTTP ${http_code} ${url}" >&2
      head -c 120 "${outfile}" | tr '\n' ' ' >&2
      echo >&2
    else
      echo "SKIP ${name}: empty body (HTTP ${http_code}) ${url}" >&2
    fi
  done

  echo "FAIL ${name}: no working namespace endpoint (tried /namespace/usage and /namespace/du)" >&2
  jq -n \
    --arg name "${name}" \
    '{_error: $name, tried: ["/api/v1/namespace/usage", "/api/v1/namespace/du"]}' \
    > "${WORKDIR}/${name}.json"
  FAILED=$((FAILED + 1))
  return 1
}

echo "Recon: ${RECON}" >&2
echo "Output: ${OUT}" >&2

fetch_api cluster_state '/clusterState'
fetch_namespace_usage namespace_logical false
fetch_namespace_usage namespace_replica true
OPTIONAL_FAILED=0
fetch_optional() {
  if ! fetch_api "$@"; then
    OPTIONAL_FAILED=$((OPTIONAL_FAILED + 1))
  fi
}

fetch_optional open_keys_summary '/keys/open/summary'
fetch_optional open_mpu_summary '/keys/open/mpu/summary'
fetch_optional delete_pending_summary '/keys/deletePending/summary'
fetch_optional pending_scm '/pendingDeletion?component=scm'
fetch_optional pending_om '/pendingDeletion?component=om'
fetch_optional deleted_containers '/containers/deleted?limit=1000'

# Capacity page fallback (globalNamespace.totalUsedSpace is a broader estimate).
if jq -e '._error' "${WORKDIR}/namespace_logical.json" >/dev/null 2>&1; then
  if fetch_api storage_distribution '/storageDistribution'; then
    jq \
      --slurpfile sd "${WORKDIR}/storage_distribution.json" \
      '
        ($sd[0].globalNamespace // {}) as $gn |
        {
          _api_path: "/api/v1/storageDistribution",
          _fallback: true,
          status: "OK",
          path: "/",
          size: ($gn.totalUsedSpace // 0),
          sizeWithReplica: -1,
          note: "globalNamespace.totalUsedSpace from Capacity API; not identical to Disk Usage logical DU"
        }
      ' > "${WORKDIR}/namespace_logical.json"
    echo "OK   namespace_logical (fallback via storageDistribution)" >&2
    FAILED=$((FAILED - 1))
  fi
fi

deleted_stats="$(
  jq -n \
    --slurpfile deleted "${WORKDIR}/deleted_containers.json" \
    '
      if ($deleted[0] | type) == "array" then
        {
          count: ($deleted[0] | length),
          used_bytes: ($deleted[0] | map(.usedBytes // 0) | add // 0)
        }
      else
        {count: 0, used_bytes: 0}
      end
    '
)"

jq -n \
  --arg collected_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg recon_base "${RECON}" \
  --argjson failed_count "${FAILED}" \
  --argjson deleted_stats "${deleted_stats}" \
  --slurpfile cluster_state "${WORKDIR}/cluster_state.json" \
  --slurpfile namespace_logical "${WORKDIR}/namespace_logical.json" \
  --slurpfile namespace_replica "${WORKDIR}/namespace_replica.json" \
  --slurpfile open_keys_summary "${WORKDIR}/open_keys_summary.json" \
  --slurpfile open_mpu_summary "${WORKDIR}/open_mpu_summary.json" \
  --slurpfile delete_pending_summary "${WORKDIR}/delete_pending_summary.json" \
  --slurpfile pending_scm "${WORKDIR}/pending_scm.json" \
  --slurpfile pending_om "${WORKDIR}/pending_om.json" \
  --slurpfile deleted_containers "${WORKDIR}/deleted_containers.json" \
  '{
    collected_at: $collected_at,
    recon_base: $recon_base,
    fetch_failures: $failed_count,
    cluster_state: $cluster_state[0],
    namespace_logical: $namespace_logical[0],
    namespace_replica: $namespace_replica[0],
    open_keys_summary: $open_keys_summary[0],
    open_mpu_summary: $open_mpu_summary[0],
    delete_pending_summary: $delete_pending_summary[0],
    pending_deletion_scm: $pending_scm[0],
    pending_deletion_om: $pending_om[0],
    deleted_containers_sample: (
      if ($deleted_containers[0] | type) == "array" then $deleted_containers[0] else [] end
    ),
    deleted_containers_sample_count: $deleted_stats.count,
    deleted_containers_sample_used_bytes: $deleted_stats.used_bytes,
    notes: {
      overview_ozone_used: "cluster_state.storageReport.used (physical scmUsed)",
      disk_usage_logical: "namespace_logical.size at path=/ (like hdfs dfs -du)",
      disk_usage_replicated: "namespace_replica.sizeWithReplica",
      deleted_containers: "sample limit=1000; sum usedBytes is sample only",
      namespace_api: "tries /namespace/usage then /namespace/du (CDP 7.1.x often has /du only)"
    }
  }' > "${OUT}"

echo "Wrote ${OUT}" >&2
jq '{
  fetch_failures: .fetch_failures,
  namespace_api: .namespace_logical._api_path,
  namespace_fallback: .namespace_logical._fallback,
  storage_used: .cluster_state.storageReport.used,
  storage_capacity: .cluster_state.storageReport.capacity,
  logical_size: .namespace_logical.size,
  replicated_size: .namespace_replica.sizeWithReplica,
  open_keys: .open_keys_summary,
  deleted_containers_sample_used_bytes: .deleted_containers_sample_used_bytes,
  deleted_containers_sample_count: .deleted_containers_sample_count
}' "${OUT}"

if [[ "${OPTIONAL_FAILED}" -gt 0 ]]; then
  echo "Note: ${OPTIONAL_FAILED} optional endpoint(s) failed (output still written)." >&2
fi
if [[ "${FAILED}" -gt 0 ]]; then
  echo "Completed with ${FAILED} required endpoint failure(s). Check messages above." >&2
  exit 2
fi
