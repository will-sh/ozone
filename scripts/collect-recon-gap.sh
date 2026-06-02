#!/usr/bin/env bash
# Collect Recon metrics for Overview vs Disk Usage reconciliation.
# Requires: curl, jq, valid Kerberos ticket (kinit).
#
# Recon HTTPS port is usually 9889 (not 9888).
#
# Usage:
#   ./collect-recon-gap.sh
#   RECON=https://node2.example.com:9889 ./collect-recon-gap.sh
#   OUT=recon-gap-custom.json ./collect-recon-gap.sh

set -euo pipefail

RECON="${RECON:-https://node2.ecs1-sy-rf.coelab.cloudera.com:9889}"
OUT="${OUT:-recon-gap-$(date +%Y%m%d).json}"
CURL_OPTS=(-k -s --negotiate -u :)

WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

REQUIRED_FAILED=0
OPTIONAL_FAILED=0

write_null() {
  local name="$1"
  echo 'null' > "${WORKDIR}/${name}.json"
}

# Args: name path [optional]
# Returns 0 only on HTTP 200 + valid JSON. Optional failures do not affect exit code.
fetch_api() {
  local name="$1"
  local path="$2"
  local optional="${3:-false}"
  local outfile="${WORKDIR}/${name}.raw"
  local meta="${WORKDIR}/${name}.meta"
  local url="${RECON}/api/v1${path}"

  local http_code
  http_code="$(
    curl "${CURL_OPTS[@]}" -w '%{http_code}' -o "${outfile}" "${url}" 2>"${meta}" || true
  )"

  if [[ ! -s "${outfile}" ]]; then
    echo "FAIL ${name}: empty body (HTTP ${http_code}) ${url}" >&2
    [[ -s "${meta}" ]] && sed 's/^/  curl: /' "${meta}" >&2
    write_null "${name}"
    if [[ "${optional}" == "true" ]]; then
      OPTIONAL_FAILED=$((OPTIONAL_FAILED + 1))
    else
      REQUIRED_FAILED=$((REQUIRED_FAILED + 1))
    fi
    return 1
  fi

  if ! jq -e . "${outfile}" > "${WORKDIR}/${name}.json" 2>/dev/null; then
    echo "SKIP ${name}: not JSON (HTTP ${http_code}) ${url}" >&2
    write_null "${name}"
    if [[ "${optional}" == "true" ]]; then
      OPTIONAL_FAILED=$((OPTIONAL_FAILED + 1))
    else
      REQUIRED_FAILED=$((REQUIRED_FAILED + 1))
    fi
    return 1
  fi

  if [[ "${http_code}" != "200" ]]; then
    echo "SKIP ${name}: HTTP ${http_code} ${url}" >&2
    write_null "${name}"
    if [[ "${optional}" == "true" ]]; then
      OPTIONAL_FAILED=$((OPTIONAL_FAILED + 1))
    else
      REQUIRED_FAILED=$((REQUIRED_FAILED + 1))
    fi
    return 1
  fi

  echo "OK   ${name} ${url}" >&2
  return 0
}

fetch_optional() {
  fetch_api "$1" "$2" true
}

# Disk Usage: newer Recon /namespace/usage; CDP 7.1.x /namespace/du (HDDS-13130).
fetch_namespace_usage() {
  local name="$1"
  local with_replica="${2:-false}"
  local segment meta http_code url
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
        && jq -e . "${outfile}" > "${WORKDIR}/${name}.json" 2>/dev/null; then
      jq --arg api_path "/api/v1/namespace/${segment}" \
        '. + {_api_path: $api_path}' "${WORKDIR}/${name}.json" \
        > "${WORKDIR}/${name}.json.tmp"
      mv "${WORKDIR}/${name}.json.tmp" "${WORKDIR}/${name}.json"
      echo "OK   ${name} ${url}" >&2
      return 0
    fi

    echo "SKIP ${name}: HTTP ${http_code} ${url}" >&2
  done

  echo "FAIL ${name}: no /namespace/usage or /namespace/du" >&2
  jq -n --arg name "${name}" \
    '{_error: $name, tried: ["/api/v1/namespace/usage", "/api/v1/namespace/du"]}' \
    > "${WORKDIR}/${name}.json"
  REQUIRED_FAILED=$((REQUIRED_FAILED + 1))
  return 1
}

echo "Recon: ${RECON}" >&2
echo "Output: ${OUT}" >&2

fetch_api cluster_state '/clusterState'
fetch_namespace_usage namespace_logical false
fetch_namespace_usage namespace_replica true

fetch_optional open_keys_summary '/keys/open/summary'
# MPU summary added in newer Recon; absent on CDP 7.1.9
fetch_optional open_mpu_summary '/keys/open/mpu/summary'
fetch_optional delete_pending_summary '/keys/deletePending/summary'

# pendingDeletion API added later; try blocks/deletePending on older Recon
if ! fetch_optional pending_scm '/pendingDeletion?component=scm'; then
  fetch_optional pending_scm_blocks '/blocks/deletePending?limit=100'
fi
if ! fetch_optional pending_om '/pendingDeletion?component=om'; then
  : # OM pending sizes only on /pendingDeletion; delete_pending_summary covers keys
fi

fetch_optional deleted_containers '/containers/deleted?limit=1000'

for stub in pending_scm_blocks; do
  [[ -f "${WORKDIR}/${stub}.json" ]] || write_null "${stub}"
done

if jq -e '._error' "${WORKDIR}/namespace_logical.json" >/dev/null 2>&1; then
  if fetch_api storage_distribution '/storageDistribution' true; then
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
          sizeWithReplica: -1
        }
      ' > "${WORKDIR}/namespace_logical.json"
    echo "OK   namespace_logical (fallback storageDistribution)" >&2
    REQUIRED_FAILED=$((REQUIRED_FAILED - 1))
  fi
fi

deleted_stats="$(
  jq -n \
    --slurpfile deleted "${WORKDIR}/deleted_containers.json" \
    '
      if ($deleted[0] | type) == "array" then
        {
          count: ($deleted[0] | length),
          used_bytes: (
            $deleted[0]
            | map(.usedBytes // .used_bytes // 0)
            | add // 0
          ),
          has_used_bytes_field: (
            $deleted[0] | map(has("usedBytes") or has("used_bytes")) | any
          )
        }
      else
        {count: 0, used_bytes: 0, has_used_bytes_field: false}
      end
    '
)"

jq -n \
  --arg collected_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg recon_base "${RECON}" \
  --argjson required_failed "${REQUIRED_FAILED}" \
  --argjson optional_failed "${OPTIONAL_FAILED}" \
  --argjson deleted_stats "${deleted_stats}" \
  --slurpfile cluster_state "${WORKDIR}/cluster_state.json" \
  --slurpfile namespace_logical "${WORKDIR}/namespace_logical.json" \
  --slurpfile namespace_replica "${WORKDIR}/namespace_replica.json" \
  --slurpfile open_keys_summary "${WORKDIR}/open_keys_summary.json" \
  --slurpfile open_mpu_summary "${WORKDIR}/open_mpu_summary.json" \
  --slurpfile delete_pending_summary "${WORKDIR}/delete_pending_summary.json" \
  --slurpfile pending_scm "${WORKDIR}/pending_scm.json" \
  --slurpfile pending_om "${WORKDIR}/pending_om.json" \
  --slurpfile pending_scm_blocks "${WORKDIR}/pending_scm_blocks.json" \
  --slurpfile deleted_containers "${WORKDIR}/deleted_containers.json" \
  '{
    collected_at: $collected_at,
    recon_base: $recon_base,
    required_fetch_failures: $required_failed,
    optional_fetch_failures: $optional_failed,
    cluster_state: $cluster_state[0],
    namespace_logical: $namespace_logical[0],
    namespace_replica: $namespace_replica[0],
    open_keys_summary: $open_keys_summary[0],
    open_mpu_summary: $open_mpu_summary[0],
    delete_pending_summary: $delete_pending_summary[0],
    pending_deletion_scm: $pending_scm[0],
    pending_deletion_om: $pending_om[0],
    pending_deletion_scm_blocks: $pending_scm_blocks[0],
    deleted_containers_sample: (
      if ($deleted_containers[0] | type) == "array" then $deleted_containers[0] else [] end
    ),
    deleted_containers_sample_count: $deleted_stats.count,
    deleted_containers_sample_used_bytes: $deleted_stats.used_bytes,
    deleted_containers_has_used_bytes: $deleted_stats.has_used_bytes_field,
    notes: {
      port: "Recon API is on 9889; 9888 is connection refused on this cluster",
      overview_ozone_used: "cluster_state.storageReport.used (bytes, physical scmUsed)",
      disk_usage_logical: "namespace_logical.size at path=/ (bytes, like hdfs dfs -du)",
      namespace_api: "tries /namespace/usage then /namespace/du",
      optional_404: "open/mpu/summary and pendingDeletion may 404 on CDP 7.1.9; script continues"
    }
  }' > "${OUT}"

echo "Wrote ${OUT}" >&2
jq '{
  required_fetch_failures: .required_fetch_failures,
  optional_fetch_failures: .optional_fetch_failures,
  namespace_api: .namespace_logical._api_path,
  storage_used_bytes: .cluster_state.storageReport.used,
  storage_capacity_bytes: .cluster_state.storageReport.capacity,
  logical_size_bytes: .namespace_logical.size,
  replicated_size_bytes: .namespace_replica.sizeWithReplica,
  namespace_status: .namespace_logical.status,
  open_keys: .open_keys_summary,
  delete_pending_keys: .delete_pending_summary,
  deleted_containers_sample_count: .deleted_containers_sample_count,
  deleted_containers_has_used_bytes: .deleted_containers_has_used_bytes
}' "${OUT}"

if [[ "${OPTIONAL_FAILED}" -gt 0 ]]; then
  echo "Note: ${OPTIONAL_FAILED} optional endpoint(s) unavailable on this Recon version (expected on CDP 7.1.9)." >&2
fi
if [[ "${REQUIRED_FAILED}" -gt 0 ]]; then
  echo "Failed: ${REQUIRED_FAILED} required endpoint(s). Check RECON URL/port (9889) and kinit." >&2
  exit 2
fi
