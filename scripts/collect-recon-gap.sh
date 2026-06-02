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

api() {
  local path="$1"
  curl "${CURL_OPTS[@]}" "${RECON}/api/v1${path}"
}

echo "Recon: ${RECON}" >&2
echo "Output: ${OUT}" >&2

cluster_state="$(api '/clusterState')"
namespace_logical="$(api '/namespace/usage?path=/&files=true&sortSubPaths=true')"
namespace_replica="$(api '/namespace/usage?path=/&files=true&sortSubPaths=true&replica=true')"
open_keys_summary="$(api '/keys/open/summary')"
open_mpu_summary="$(api '/keys/open/mpu/summary')"
delete_pending_summary="$(api '/keys/deletePending/summary')"
pending_scm="$(api '/pendingDeletion?component=scm')"
pending_om="$(api '/pendingDeletion?component=om')"
deleted_containers="$(api '/containers/deleted?limit=1000')"

deleted_used_bytes="$(
  echo "${deleted_containers}" | jq '[.[] | .usedBytes // 0] | add // 0'
)"
deleted_count="$(
  echo "${deleted_containers}" | jq 'length'
)"

jq -n \
  --arg collected_at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg recon_base "${RECON}" \
  --argjson cluster_state "${cluster_state}" \
  --argjson namespace_logical "${namespace_logical}" \
  --argjson namespace_replica "${namespace_replica}" \
  --argjson open_keys_summary "${open_keys_summary}" \
  --argjson open_mpu_summary "${open_mpu_summary}" \
  --argjson delete_pending_summary "${delete_pending_summary}" \
  --argjson pending_scm "${pending_scm}" \
  --argjson pending_om "${pending_om}" \
  --argjson deleted_containers "${deleted_containers}" \
  --argjson deleted_used_bytes "${deleted_used_bytes}" \
  --argjson deleted_count "${deleted_count}" \
  '{
    collected_at: $collected_at,
    recon_base: $recon_base,
    cluster_state: $cluster_state,
    namespace_logical: $namespace_logical,
    namespace_replica: $namespace_replica,
    open_keys_summary: $open_keys_summary,
    open_mpu_summary: $open_mpu_summary,
    delete_pending_summary: $delete_pending_summary,
    pending_deletion_scm: $pending_scm,
    pending_deletion_om: $pending_om,
    deleted_containers_sample: $deleted_containers,
    deleted_containers_sample_count: $deleted_count,
    deleted_containers_sample_used_bytes: $deleted_used_bytes,
    notes: {
      overview_ozone_used: "cluster_state.storageReport.used (physical scmUsed)",
      disk_usage_logical: "namespace_logical.size at path=/ (like hdfs dfs -du)",
      disk_usage_replicated: "namespace_replica.sizeWithReplica",
      deleted_containers: "sample limit=1000; sum usedBytes is sample only"
    }
  }' > "${OUT}"

echo "Wrote ${OUT}" >&2
jq '{
  storage_used: .cluster_state.storageReport.used,
  storage_capacity: .cluster_state.storageReport.capacity,
  logical_size: .namespace_logical.size,
  replicated_size: .namespace_replica.sizeWithReplica,
  open_keys: .open_keys_summary,
  deleted_containers_sample_used_bytes: .deleted_containers_sample_used_bytes,
  deleted_containers_sample_count: .deleted_containers_sample_count
}' "${OUT}"
