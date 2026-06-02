#!/usr/bin/env bash
# Collect Recon metrics for Overview vs Disk Usage reconciliation.
# Targets CDP 7.1.9 / Ozone Recon APIs only (port 9889).
# Requires: curl, jq, valid Kerberos ticket (kinit).
#
# Usage:
#   ./collect-recon-gap.sh
#   RECON=https://node2.example.com:9889 ./collect-recon-gap.sh

set -euo pipefail

RECON="${RECON:-https://node2.ecs1-sy-rf.coelab.cloudera.com:9889}"
OUT="${OUT:-recon-gap-$(date +%Y%m%d).json}"
CURL_OPTS=(-k -s --negotiate -u :)

WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

FAILED=0

# Binary units (KiB, MiB, GiB, TiB, PiB).
human_bytes() {
  local b="${1:-0}"
  if [[ -z "${b}" || "${b}" == "null" || ! "${b}" =~ ^-?[0-9]+$ ]]; then
    echo "n/a"
    return
  fi
  if (( b < 0 )); then
    echo "n/a"
    return
  fi
  awk -v b="${b}" '
    BEGIN {
      split("B KiB MiB GiB TiB PiB EiB", u, " ")
      i = 1
      v = b + 0
      while (v >= 1024 && i < 7) { v /= 1024; i++ }
      if (i == 1) printf "%d %s", v, u[i]
      else printf "%.2f %s", v, u[i]
    }
  '
}

print_summary() {
  local physical logical replica capacity open_rep del_rep del_cnt keys status ratio
  physical="$(jq -r '.cluster_state.storageReport.used // 0' "${OUT}")"
  capacity="$(jq -r '.cluster_state.storageReport.capacity // 0' "${OUT}")"
  logical="$(jq -r '.namespace_logical.size // 0' "${OUT}")"
  replica="$(jq -r '.namespace_replica.sizeWithReplica // -1' "${OUT}")"
  open_rep="$(jq -r '.open_keys_summary.totalReplicatedDataSize // 0' "${OUT}")"
  del_rep="$(jq -r '.delete_pending_summary.totalReplicatedDataSize // 0' "${OUT}")"
  del_cnt="$(jq -r '.deleted_containers_sample_count // 0' "${OUT}")"
  keys="$(jq -r '.cluster_state.keys // 0' "${OUT}")"
  status="$(jq -r '.namespace_logical.status // "?"' "${OUT}")"

  if [[ "${replica}" == "-1" || "${replica}" == "null" ]]; then
    replica="n/a"
  else
    replica="$(human_bytes "${replica}")"
  fi

  if [[ "${logical}" =~ ^[0-9]+$ ]] && (( logical > 0 )); then
    ratio="$(awk -v p="${physical}" -v l="${logical}" 'BEGIN { printf "%.1fx", p / l }')"
  else
    ratio="n/a"
  fi

  echo "SUMMARY: capacity=$(human_bytes "${capacity}") | Overview physical=$(human_bytes "${physical}") | Disk Usage logical=$(human_bytes "${logical}") | logical replicated=${replica} | physical÷logical=${ratio} | keys=${keys} | open-keys replicated=$(human_bytes "${open_rep}") | delete-pending replicated=$(human_bytes "${del_rep}") | deleted-containers sample=${del_cnt} | namespace=${status}"
}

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

  if [[ "${http_code}" == "200" ]] && [[ -s "${outfile}" ]] \
      && jq -e . "${outfile}" > "${WORKDIR}/${name}.json" 2>/dev/null; then
    echo "OK   ${name} ${url}" >&2
    return 0
  fi

  echo "FAIL ${name}: HTTP ${http_code} ${url}" >&2
  [[ -s "${outfile}" ]] && head -c 200 "${outfile}" | tr '\n' ' ' >&2 && echo >&2
  FAILED=$((FAILED + 1))
  echo 'null' > "${WORKDIR}/${name}.json"
  return 1
}

# Disk Usage on CDP 7.1.9: GET /api/v1/namespace/du
fetch_namespace_du() {
  local name="$1"
  local with_replica="${2:-false}"
  local outfile="${WORKDIR}/${name}.raw"
  local meta="${WORKDIR}/${name}.meta"
  local url="${RECON}/api/v1/namespace/du"

  local curl_args=("${CURL_OPTS[@]}" -G -w '%{http_code}' -o "${outfile}")
  curl_args+=(--data-urlencode 'path=/')
  curl_args+=(--data-urlencode 'files=false')
  curl_args+=(--data-urlencode 'sortSubPaths=false')
  if [[ "${with_replica}" == "true" ]]; then
    curl_args+=(--data-urlencode 'replica=true')
  fi

  local http_code
  http_code="$(curl "${curl_args[@]}" "${url}" 2>"${meta}" || true)"

  if [[ "${http_code}" == "200" ]] && [[ -s "${outfile}" ]] \
      && jq -e . "${outfile}" > "${WORKDIR}/${name}.json" 2>/dev/null; then
    echo "OK   ${name} ${url}" >&2
    return 0
  fi

  echo "FAIL ${name}: HTTP ${http_code} ${url}" >&2
  FAILED=$((FAILED + 1))
  echo 'null' > "${WORKDIR}/${name}.json"
  return 1
}

echo "Recon: ${RECON}" >&2
echo "Output: ${OUT}" >&2

fetch_api cluster_state '/clusterState'
fetch_namespace_du namespace_logical false
fetch_namespace_du namespace_replica true
fetch_api open_keys_summary '/keys/open/summary'
fetch_api delete_pending_summary '/keys/deletePending/summary'
fetch_api deleted_containers '/containers/deleted?limit=1000'

deleted_stats="$(
  jq -n \
    --slurpfile deleted "${WORKDIR}/deleted_containers.json" \
    '
      if ($deleted[0] | type) == "array" then
        {
          count: ($deleted[0] | length),
          used_bytes: (
            $deleted[0] | map(.usedBytes // .used_bytes // 0) | add // 0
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
  --argjson fetch_failures "${FAILED}" \
  --argjson deleted_stats "${deleted_stats}" \
  --slurpfile cluster_state "${WORKDIR}/cluster_state.json" \
  --slurpfile namespace_logical "${WORKDIR}/namespace_logical.json" \
  --slurpfile namespace_replica "${WORKDIR}/namespace_replica.json" \
  --slurpfile open_keys_summary "${WORKDIR}/open_keys_summary.json" \
  --slurpfile delete_pending_summary "${WORKDIR}/delete_pending_summary.json" \
  --slurpfile deleted_containers "${WORKDIR}/deleted_containers.json" \
  '{
    collected_at: $collected_at,
    recon_base: $recon_base,
    ozone_version: "CDP 7.1.9",
    fetch_failures: $fetch_failures,
    cluster_state: $cluster_state[0],
    namespace_logical: $namespace_logical[0],
    namespace_replica: $namespace_replica[0],
    open_keys_summary: $open_keys_summary[0],
    delete_pending_summary: $delete_pending_summary[0],
    deleted_containers_sample: (
      if ($deleted_containers[0] | type) == "array" then $deleted_containers[0] else [] end
    ),
    deleted_containers_sample_count: $deleted_stats.count,
    deleted_containers_sample_used_bytes: $deleted_stats.used_bytes,
    deleted_containers_has_used_bytes: $deleted_stats.has_used_bytes_field,
    notes: {
      overview_ozone_used: "cluster_state.storageReport.used (physical scmUsed, bytes)",
      disk_usage_logical: "namespace_logical.size at path=/ (hdfs dfs -du, bytes)",
      disk_usage_api: "/api/v1/namespace/du"
    }
  }' > "${OUT}"

echo "Wrote ${OUT}" >&2
print_summary

if [[ "${FAILED}" -gt 0 ]]; then
  exit 2
fi
