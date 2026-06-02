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
    echo "WARN ${name}: HTTP ${http_code} (JSON saved) ${url}" >&2
    FAILED=$((FAILED + 1))
  else
    echo "OK   ${name}" >&2
  fi
}

echo "Recon: ${RECON}" >&2
echo "Output: ${OUT}" >&2

fetch_api cluster_state '/clusterState'
# files=false: only root size (matches Disk Usage total); avoids huge payloads
fetch_api namespace_logical '/namespace/usage?path=/&files=false&sortSubPaths=false'
fetch_api namespace_replica '/namespace/usage?path=/&files=false&sortSubPaths=false&replica=true'
fetch_api open_keys_summary '/keys/open/summary'
fetch_api open_mpu_summary '/keys/open/mpu/summary'
fetch_api delete_pending_summary '/keys/deletePending/summary'
fetch_api pending_scm '/pendingDeletion?component=scm'
fetch_api pending_om '/pendingDeletion?component=om'
fetch_api deleted_containers '/containers/deleted?limit=1000'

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
      namespace_query: "files=false (aggregate only; avoids multi-MB JSON)"
    }
  }' > "${OUT}"

echo "Wrote ${OUT}" >&2
jq '{
  fetch_failures: .fetch_failures,
  storage_used: .cluster_state.storageReport.used,
  storage_capacity: .cluster_state.storageReport.capacity,
  logical_size: .namespace_logical.size,
  replicated_size: .namespace_replica.sizeWithReplica,
  open_keys: .open_keys_summary,
  deleted_containers_sample_used_bytes: .deleted_containers_sample_used_bytes,
  deleted_containers_sample_count: .deleted_containers_sample_count
}' "${OUT}"

if [[ "${FAILED}" -gt 0 ]]; then
  echo "Completed with ${FAILED} endpoint warning(s). Check messages above." >&2
  exit 2
fi
