#!/usr/bin/env bash
# ==============================================================================
# test-scripts.sh
# Automated regression test suite for ComputeClass observability CLI scripts.
# Tests trace-pod-scaleup.sh and monitor-hard-stockouts.sh against mock datasets.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TRACE_SCRIPT="$SCRIPT_DIR/trace-pod-scaleup.sh"
MONITOR_SCRIPT="$SCRIPT_DIR/monitor-hard-stockouts.sh"
VERIFY_MINCAP_SCRIPT="$SCRIPT_DIR/verify-minimum-capacity.sh"
TRACE_MOCK_DIR="$SCRIPT_DIR/mock-data/scenario-traceability"
STOCKOUT_MOCK_DIR="$SCRIPT_DIR/mock-data/scenario-hard-stockout"
MINCAP_MOCK_DIR="$SCRIPT_DIR/mock-data/scenario-min-capacity"

TOTAL_TESTS=0
PASSED_TESTS=0
FAILED_TESTS=0

assert_eq() {
  local test_name="$1"
  local actual="$2"
  local expected="$3"
  TOTAL_TESTS=$((TOTAL_TESTS + 1))
  if [[ "$actual" == "$expected" ]]; then
    echo "  [PASS] $test_name"
    PASSED_TESTS=$((PASSED_TESTS + 1))
  else
    echo "  [FAIL] $test_name: expected '$expected', got '$actual'"
    FAILED_TESTS=$((FAILED_TESTS + 1))
  fi
}

assert_contains() {
  local test_name="$1"
  local haystack="$2"
  local needle="$3"
  TOTAL_TESTS=$((TOTAL_TESTS + 1))
  if [[ "$haystack" == *"$needle"* ]]; then
    echo "  [PASS] $test_name"
    PASSED_TESTS=$((PASSED_TESTS + 1))
  else
    echo "  [FAIL] $test_name: string did not contain '$needle'"
    FAILED_TESTS=$((FAILED_TESTS + 1))
  fi
}

echo "================================================================================"
echo "Starting GKE ComputeClass Observability Script Test Suite"
echo "================================================================================"

# ------------------------------------------------------------------------------
# Test Suite 1: trace-pod-scaleup.sh (Human Report Mode)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 1: trace-pod-scaleup.sh --mock (Text Report)"
TRACE_TEXT_OUT=$("$TRACE_SCRIPT" --mock "$TRACE_MOCK_DIR")

assert_contains "Trace output contains Pod info" "$TRACE_TEXT_OUT" "ml-workloads/worker-job-8x"
assert_contains "Trace output contains Event ID" "$TRACE_TEXT_OUT" "scaleup-evt-c4a2e1-88f1"
assert_contains "Trace output identifies skipped Priority 0" "$TRACE_TEXT_OUT" "Priority [identifier: \"0\"] was skipped"
assert_contains "Trace output shows OutOfResources backoff reason" "$TRACE_TEXT_OUT" "Reason:        OutOfResources"
assert_contains "Trace output extracts UTC backoff timestamp" "$TRACE_TEXT_OUT" "Backoff Until: 2026-09-17 20:45:00 UTC"
assert_contains "Trace output selects winning Priority 1" "$TRACE_TEXT_OUT" "Priority [identifier: \"1\"] selected for scale-up"
assert_contains "Trace output verifies ccc_priority_index annotation" "$TRACE_TEXT_OUT" "ccc_priority_index = \"1\""
assert_contains "Trace status is VERIFIED" "$TRACE_TEXT_OUT" "Traceability Status: VERIFIED"

# ------------------------------------------------------------------------------
# Test Suite 2: trace-pod-scaleup.sh (JSON Mode)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 2: trace-pod-scaleup.sh --mock --json"
TRACE_JSON_OUT=$("$TRACE_SCRIPT" --mock "$TRACE_MOCK_DIR" --json)

assert_eq "JSON field traceabilityVerified is true" \
  "$(echo "$TRACE_JSON_OUT" | jq -r '.priorityAnalysis.traceabilityVerified')" "true"

assert_eq "JSON winningPriorityIdentifier is '1'" \
  "$(echo "$TRACE_JSON_OUT" | jq -r '.priorityAnalysis.winningPriorityIdentifier')" "1"

assert_eq "JSON nodeCccPriorityIndex is '1'" \
  "$(echo "$TRACE_JSON_OUT" | jq -r '.priorityAnalysis.nodeCccPriorityIndex')" "1"

assert_eq "JSON skipped priority count is 1" \
  "$(echo "$TRACE_JSON_OUT" | jq -r '.priorityAnalysis.skippedPriorities | length')" "1"

assert_eq "JSON skipped priority 0 reason is OutOfResources" \
  "$(echo "$TRACE_JSON_OUT" | jq -r '.priorityAnalysis.skippedPriorities[0].suspendedCondition.reason')" "OutOfResources"

assert_eq "JSON skipped priority 0 backoffUntil matches" \
  "$(echo "$TRACE_JSON_OUT" | jq -r '.priorityAnalysis.skippedPriorities[0].backoffUntil')" "2026-09-17 20:45:00 UTC"

# ------------------------------------------------------------------------------
# Test Suite 3: monitor-hard-stockouts.sh (Critical Stockout Scenario)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 3: monitor-hard-stockouts.sh --mock (Hard Stockout Text Report)"
MONITOR_TEXT_OUT=$("$MONITOR_SCRIPT" --mock "$STOCKOUT_MOCK_DIR")

assert_contains "Hard stockout status is CRITICAL" "$MONITOR_TEXT_OUT" "STATUS:                     CRITICAL - HARD STOCKOUT ACTIVE"
assert_contains "Calculated earliest backoff expiry" "$MONITOR_TEXT_OUT" "Earliest Backoff Expiry:    2026-09-17 20:50:00 UTC"
assert_contains "Reports 1 priority suspended" "$MONITOR_TEXT_OUT" "Suspended Rules (Full):     1"
assert_contains "Reports 1 priority constrained" "$MONITOR_TEXT_OUT" "Constrained Rules (Zonal):  1"
assert_contains "Reports 12 unsatisfied pods" "$MONITOR_TEXT_OUT" "Total Unsatisfied Pods:     12"
assert_contains "Reports CA Visibility reason" "$MONITOR_TEXT_OUT" "No Scale-Up Reason:         no.scale.up.in.backoff"
assert_contains "Reports Warning FailedScaleUp event" "$MONITOR_TEXT_OUT" "GCE out of resources"

# ------------------------------------------------------------------------------
# Test Suite 4: monitor-hard-stockouts.sh (Critical Stockout JSON Mode)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 4: monitor-hard-stockouts.sh --mock --json (Hard Stockout)"
MONITOR_JSON_OUT=$("$MONITOR_SCRIPT" --mock "$STOCKOUT_MOCK_DIR" --json)

assert_eq "JSON isHardStockout is true" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.evaluation.isHardStockout')" "true"

assert_eq "JSON severity is CRITICAL" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.evaluation.severity')" "CRITICAL"

assert_eq "JSON suspendedPriorities count is 1" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.evaluation.suspendedPriorities')" "1"

assert_eq "JSON constrainedPriorities count is 1" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.evaluation.constrainedPriorities')" "1"

assert_eq "JSON activePriorities count is 1" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.evaluation.activePriorities')" "1"

assert_eq "JSON earliestBackoffExpiration is 2026-09-17 20:50:00 UTC" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.evaluation.earliestBackoffExpiration')" "2026-09-17 20:50:00 UTC"

assert_eq "JSON totalUnhandledPods is 12" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.workloadImpact.totalUnhandledPods')" "12"

assert_eq "JSON caVisibilityReason is no.scale.up.in.backoff" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.workloadImpact.caVisibilityReason')" "no.scale.up.in.backoff"

assert_eq "JSON Priority 0 appliedSeconds is 1200 (20m)" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.priorityDetails.suspendedRules[0].appliedSeconds')" "1200"

assert_eq "JSON Priority 1 constrained appliedSeconds is 600 (10m)" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.priorityDetails.constrainedRules[0].appliedSeconds')" "600"

assert_eq "JSON Priority 0 timerMode is fixed_until" \
  "$(echo "$MONITOR_JSON_OUT" | jq -r '.priorityDetails.suspendedRules[0].timerMode')" "fixed_until"

assert_contains "Text report prints Priority 0 applied backoff timer" "$MONITOR_TEXT_OUT" "applied=20m (1200s)"

# ------------------------------------------------------------------------------
# Test Suite 4b: monitor-hard-stockouts.sh (Live Future Remaining Countdown & CapacityConstrained)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 4b: monitor-hard-stockouts.sh --mock (Future Countdown & CapacityConstrained No-Timer)"
TMP_MOCK_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_MOCK_DIR"' EXIT
NOW_EPOCH=$(date -u +%s)
START_ISO=$(date -u -d "@$((NOW_EPOCH - 120))" +"%Y-%m-%dT%H:%M:%SZ")
UNTIL_UTC=$(date -u -d "@$((NOW_EPOCH + 180))" +"%Y-%m-%d %H:%M:%S UTC")
cat > "$TMP_MOCK_DIR/computeclass.json" <<EOF_MOCK
{
  "apiVersion": "cloud.google.com/v1",
  "kind": "ComputeClass",
  "metadata": { "name": "countdown-profile" },
  "spec": {
    "priorities": [ { "machineFamily": "c4" }, { "machineFamily": "n4" } ],
    "whenUnsatisfiable": "DoNotScaleUp"
  },
  "status": {
    "priorityStatuses": [
      {
        "identifier": "0",
        "conditions": [
          {
            "type": "ProvisioningSuspended",
            "status": "True",
            "lastTransitionTime": "$START_ISO",
            "reason": "OutOfResources",
            "message": "NodeProvisioning associated with this priority failed due to the OutOfResources error. Backing off the priority until $UNTIL_UTC. Cloud provider error: ZONE_RESOURCE_POOL_EXHAUSTED."
          }
        ]
      },
      {
        "identifier": "1",
        "conditions": [
          {
            "type": "ProvisioningSuspended",
            "status": "True",
            "lastTransitionTime": "$START_ISO",
            "reason": "CapacityConstrained",
            "message": "No matching configuration is available (0/3 available) due to active capacity cooldowns across requested zones."
          }
        ]
      }
    ]
  }
}
EOF_MOCK
echo "[]" > "$TMP_MOCK_DIR/visibility-logs.json"
echo '{"items":[]}' > "$TMP_MOCK_DIR/pod-events.json"

COUNTDOWN_TEXT_OUT=$("$MONITOR_SCRIPT" --mock "$TMP_MOCK_DIR")
COUNTDOWN_JSON_OUT=$("$MONITOR_SCRIPT" --mock "$TMP_MOCK_DIR" --json)

assert_eq "Future countdown Priority 0 appliedSeconds is 300 (5m)" \
  "$(echo "$COUNTDOWN_JSON_OUT" | jq -r '.priorityDetails.suspendedRules[0].appliedSeconds')" "300"

REM_SECS=$(echo "$COUNTDOWN_JSON_OUT" | jq -r '.priorityDetails.suspendedRules[0].remainingSeconds')
assert_eq "Future countdown Priority 0 remainingSeconds in (150..180]" \
  "$(if [[ "$REM_SECS" -gt 150 && "$REM_SECS" -le 180 ]]; then echo "true"; else echo "false ($REM_SECS)"; fi)" "true"

assert_eq "CapacityConstrained Priority 1 timerMode is dynamic_poll" \
  "$(echo "$COUNTDOWN_JSON_OUT" | jq -r '.priorityDetails.suspendedRules[1].timerMode')" "dynamic_poll"

assert_eq "CapacityConstrained Priority 1 until is null" \
  "$(echo "$COUNTDOWN_JSON_OUT" | jq -r '.priorityDetails.suspendedRules[1].until')" "null"

assert_contains "CapacityConstrained text report notes 10-20s re-poll" \
  "$COUNTDOWN_TEXT_OUT" "No fixed timer (re-polled every 10-20s)"

# ------------------------------------------------------------------------------
# Test Suite 5: monitor-hard-stockouts.sh (Healthy/Partial Scenario)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 5: monitor-hard-stockouts.sh against scenario-traceability (Partial/Healthy)"
HEALTHY_JSON_OUT=$("$MONITOR_SCRIPT" --mock "$TRACE_MOCK_DIR" --json)

assert_eq "Healthy scenario isHardStockout is false" \
  "$(echo "$HEALTHY_JSON_OUT" | jq -r '.evaluation.isHardStockout')" "false"

assert_eq "Healthy scenario severity is OK" \
  "$(echo "$HEALTHY_JSON_OUT" | jq -r '.evaluation.severity')" "OK"

assert_eq "Healthy scenario activePriorities is 1" \
  "$(echo "$HEALTHY_JSON_OUT" | jq -r '.evaluation.activePriorities')" "1"

# ------------------------------------------------------------------------------
# Test Suite 6: verify-minimum-capacity.sh (Text Report)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 6: verify-minimum-capacity.sh --mock (Shortfall & Reservation Audit Text Report)"
MINCAP_TEXT_OUT=$("$VERIFY_MINCAP_SCRIPT" --ccc meta-tpu-serving-ccc --mock "$MINCAP_MOCK_DIR")

assert_contains "Reports SHORTFALL_UNFULFILLED status" "$MINCAP_TEXT_OUT" "Fulfillment Status:    SHORTFALL_UNFULFILLED"
assert_contains "Reports effective node floor of 4" "$MINCAP_TEXT_OUT" "Effective Node Floor:  4 node(s) required"
assert_contains "Reports Priority 0 reservation name" "$MINCAP_TEXT_OUT" "Reservation=gsc-tpu-cube-res-a"
assert_contains "Reports CRD Condition MinCapacityProvisioned" "$MINCAP_TEXT_OUT" "CRD Condition: MinCapacityProvisioned=True (Reason: ProvisioningComplete)"
assert_contains "Reports formatted synthetic scale-up pod" "$MINCAP_TEXT_OUT" "Priority 1 MinimumCapacity Target (Slot 0)"
assert_contains "Reports formatted synthetic unhandled pod group" "$MINCAP_TEXT_OUT" "Priority 0 MinimumCapacity Target (Slot 1)"
assert_contains "Reports expected floor protection" "$MINCAP_TEXT_OUT" "[EXPECTED] Nodes protected from scale-down by minimumCapacity floor"
assert_contains "Reports floor-protected node name" "$MINCAP_TEXT_OUT" "gke-cls-nap-tpu-res-a-node-01"

# ------------------------------------------------------------------------------
# Test Suite 7: verify-minimum-capacity.sh (JSON Mode)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 7: verify-minimum-capacity.sh --mock --json (Shortfall & Reservation Audit JSON)"
MINCAP_JSON_OUT=$("$VERIFY_MINCAP_SCRIPT" --ccc meta-tpu-serving-ccc --mock "$MINCAP_MOCK_DIR" --json)

assert_eq "JSON status is SHORTFALL_UNFULFILLED" \
  "$(echo "$MINCAP_JSON_OUT" | jq -r '.status')" "SHORTFALL_UNFULFILLED"

assert_eq "JSON effectiveTargetNodeCount is 4" \
  "$(echo "$MINCAP_JSON_OUT" | jq -r '.effectiveTargetNodeCount')" "4"

assert_eq "JSON globalShortfall is 2" \
  "$(echo "$MINCAP_JSON_OUT" | jq -r '.globalShortfall')" "2"

assert_eq "JSON Priority 0 shortfall is 2" \
  "$(echo "$MINCAP_JSON_OUT" | jq -r '.priorityBreakdown[0].shortfall')" "2"

# ------------------------------------------------------------------------------
# Test Suite 8: Edge Cases (ScaleUpAnyway implicit rung, pre-rollout machineFamily,
#               non-matching format_target, non-numeric priority identifiers)
# ------------------------------------------------------------------------------
echo ""
echo "Suite 8: Edge-Case Regressions"

EDGE_DIR="$TMP_MOCK_DIR/edge"
mkdir -p "$EDGE_DIR/s8a" "$EDGE_DIR/s8b" "$EDGE_DIR/s8c" "$EDGE_DIR/s8d"

# 8a: ScaleUpAnyway implicit numeric rung == len(spec.priorities) with NodeProvisioningInProgress
cat > "$EDGE_DIR/s8a/pod.json" <<'EOF'
{"metadata":{"name":"app-1","namespace":"default"},"spec":{"nodeName":"node-fallback","nodeSelector":{"cloud.google.com/compute-class":"my-ccc"}}}
EOF
cat > "$EDGE_DIR/s8a/nodes.json" <<'EOF'
{"items":[{"metadata":{"name":"node-fallback","annotations":{"ccc_priority_index":"ccc_scale_up_anyway"},"labels":{"node.kubernetes.io/instance-type":"e2-standard-4"}}}]}
EOF
cat > "$EDGE_DIR/s8a/computeclass.json" <<'EOF'
{
  "metadata":{"name":"my-ccc"},
  "spec":{"whenUnsatisfiable":"ScaleUpAnyway","priorities":[{"machineType":"c4-standard-4"},{"machineType":"c3-standard-4"}]},
  "status":{"priorityStatuses":[
    {"identifier":"0","conditions":[{"type":"ProvisioningSuspended","status":"True","reason":"OutOfResources","message":"Backing off until 2026-12-01 22:00:00 UTC."}]},
    {"identifier":"1","conditions":[{"type":"ProvisioningSuspended","status":"True","reason":"OutOfResources","message":"Backing off until 2026-12-01 22:00:00 UTC."}]},
    {"identifier":"2","conditions":[{"type":"NodeProvisioningInProgress","status":"True","reason":"PodPending","message":"1 new nodes will be added"}]},
    {"identifier":"ScaleUpAnyway","conditions":[]}
  ]}
}
EOF
echo '[]' > "$EDGE_DIR/s8a/visibility-logs.json"
S8A_JSON=$("$TRACE_SCRIPT" --mock "$EDGE_DIR/s8a" --pod app-1 --json)
assert_eq "8a: Implicit rung '2' normalizes to ScaleUpAnyway" \
  "$(echo "$S8A_JSON" | jq -r '.priorityAnalysis.winningPriorityIdentifier')" "ScaleUpAnyway"
assert_eq "8a: ScaleUpAnyway traceabilityVerified is true" \
  "$(echo "$S8A_JSON" | jq -r '.priorityAnalysis.traceabilityVerified')" "true"
assert_eq "8a: Implicit rung '2' excluded from skippedPriorities" \
  "$(echo "$S8A_JSON" | jq -c '[.priorityAnalysis.skippedPriorities[].identifier]')" '["0","1"]'

# 8b: Pre-rollout inference with empty ccc_priority_index and machineFamily rule
cat > "$EDGE_DIR/s8b/pod.json" <<'EOF'
{"metadata":{"name":"app-1","namespace":"default"},"spec":{"nodeName":"node-c3","nodeSelector":{"cloud.google.com/compute-class":"my-ccc"}}}
EOF
cat > "$EDGE_DIR/s8b/computeclass.json" <<'EOF'
{"metadata":{"name":"my-ccc"},"spec":{"priorities":[{"machineType":"c4-standard-4","spot":false},{"machineFamily":"c3","spot":false}]}}
EOF
cat > "$EDGE_DIR/s8b/nodes.json" <<'EOF'
{"items":[{"metadata":{"name":"node-c3","labels":{"node.kubernetes.io/instance-type":"c3-standard-4","cloud.google.com/gke-spot":"false"}}}]}
EOF
cat > "$EDGE_DIR/s8b/visibility-logs.json" <<'EOF'
[{"jsonPayload":{"decision":{"eventId":"e1","decideTime":"2026-12-01T00:00:00Z","scaleUp":{"triggeringPods":[{"name":"app-1","namespace":"default"}],"increasedMigs":[{"mig":{"nodepool":"nap-c3-standard-4-xyz","zone":"us-central1-a"},"requestedNodes":1}]}}}}]
EOF
S8B_JSON=$("$TRACE_SCRIPT" --mock "$EDGE_DIR/s8b" --pod app-1 --json)
assert_eq "8b: Pre-rollout machineFamily infers winner '1'" \
  "$(echo "$S8B_JSON" | jq -r '.priorityAnalysis.winningPriorityIdentifier')" "1"
assert_eq "8b: Pre-rollout machineFamily marks Priority 0 skipped" \
  "$(echo "$S8B_JSON" | jq -c '[.priorityAnalysis.skippedPriorities[].identifier]')" '["0"]'

# 8c: verify-minimum-capacity.sh preserves non-matching min-nodes-fake-* pod names
cat > "$EDGE_DIR/s8c/computeclass.json" <<'EOF'
{"metadata":{"name":"my-ccc"},"spec":{"minimumCapacity":{"targetNodeCount":2},"priorities":[{"machineType":"n2-standard-4","minimumCapacity":{"targetNodeCount":2}}]}}
EOF
echo '{"items":[]}' > "$EDGE_DIR/s8c/nodes.json"
cat > "$EDGE_DIR/s8c/visibility-logs.json" <<'EOF'
[
  {"jsonPayload":{"decision":{"eventId":"ev1","decideTime":"2026-12-01T00:00:00Z","scaleUp":{"increasedMigs":[{"mig":{"nodepool":"p1","zone":"us-central1-a"},"requestedNodes":2}],"triggeringPods":[{"name":"min-nodes-fake-priority-pod-weird","controller":{"name":"my-ccc"}},{"name":"min-nodes-fake-0","controller":{"name":"my-ccc"}}]}}}},
  {"jsonPayload":{"noDecisionStatus":{"noScaleUp":{"unhandledPodGroups":[{"podGroup":{"totalPodCount":1,"samplePod":{"name":"min-nodes-fake-ccc-pod-weird","controller":{"name":"my-ccc"}}},"rejectedMigs":[{"reason":{"messageId":"no.scale.up.mig.skipped"}}]}]}}}}
]
EOF
S8C_JSON=$("$VERIFY_MINCAP_SCRIPT" --mock "$EDGE_DIR/s8c" --ccc my-ccc --json)
assert_eq "8c: Non-matching trigger target preserved verbatim" \
  "$(echo "$S8C_JSON" | jq -c '.proactiveScaleUpEvents[0].triggerTargets')" '["min-nodes-fake-priority-pod-weird","MinimumCapacity Placeholder (Slot 0)"]'
assert_eq "8c: Non-matching shortfall samplePod preserved" \
  "$(echo "$S8C_JSON" | jq -r '.shortfallDiagnostics[0].samplePod')" "min-nodes-fake-ccc-pod-weird"

# 8d: monitor-hard-stockouts.sh preserves non-numeric identifiers and excludes implicit rung >= specCount
cat > "$EDGE_DIR/s8d/computeclass.json" <<'EOF'
{
  "metadata":{"name":"my-ccc"},
  "spec":{"priorities":[{"machineType":"c4-standard-4"},{"machineType":"c3-standard-4"}]},
  "status":{"priorityStatuses":[
    {"identifier":"0","conditions":[{"type":"ProvisioningSuspended","status":"True","reason":"OutOfResources","message":"Backing off until 2026-12-01 23:00:00 UTC."}]},
    {"identifier":"custom-rule","conditions":[{"type":"ProvisioningSuspended","status":"True","reason":"OutOfResources","message":"Backing off until 2026-12-01 23:00:00 UTC."}]},
    {"identifier":"2","conditions":[]},
    {"identifier":"ScaleUpAnyway","conditions":[]}
  ]}
}
EOF
echo '[]' > "$EDGE_DIR/s8d/visibility-logs.json"
echo '{"items":[]}' > "$EDGE_DIR/s8d/pod-events.json"
S8D_JSON=$("$MONITOR_SCRIPT" --mock "$EDGE_DIR/s8d" --ccc my-ccc --json)
assert_eq "8d: Non-numeric identifier preserved and implicit rung '2' excluded" \
  "$(echo "$S8D_JSON" | jq -c '[.priorityDetails.suspendedRules[].identifier]')" '["0","custom-rule"]'
assert_eq "8d: totalPriorities counts only declared entries (2)" \
  "$(echo "$S8D_JSON" | jq -r '.evaluation.totalPriorities')" "2"

# 8e: Pre-rollout inference does not misattribute prefix-overlapping machineType (n2-standard-4 vs n2-standard-48)
mkdir -p "$EDGE_DIR/s8e"
cat > "$EDGE_DIR/s8e/pod.json" <<'EOF'
{"metadata":{"name":"app-48","namespace":"default"},"spec":{"nodeName":"node-48","nodeSelector":{"cloud.google.com/compute-class":"my-ccc"}}}
EOF
cat > "$EDGE_DIR/s8e/computeclass.json" <<'EOF'
{"metadata":{"name":"my-ccc"},"spec":{"priorities":[{"machineType":"n2-standard-4","spot":false},{"machineType":"n2-standard-48","spot":false}]}}
EOF
cat > "$EDGE_DIR/s8e/nodes.json" <<'EOF'
{"items":[{"metadata":{"name":"node-48","labels":{"node.kubernetes.io/instance-type":"n2-standard-48","cloud.google.com/gke-spot":"false"}}}]}
EOF
cat > "$EDGE_DIR/s8e/visibility-logs.json" <<'EOF'
[{"jsonPayload":{"decision":{"eventId":"e48","decideTime":"2026-12-01T00:00:00Z","scaleUp":{"triggeringPods":[{"name":"app-48","namespace":"default"}],"increasedMigs":[{"mig":{"nodepool":"nap-n2-standard-48-abcd","zone":"us-central1-a"},"requestedNodes":1}]}}}}]
EOF
S8E_JSON=$("$TRACE_SCRIPT" --mock "$EDGE_DIR/s8e" --pod app-48 --json)
assert_eq "8e: Prefix-overlapping n2-standard-48 infers winner '1' (not '0')" \
  "$(echo "$S8E_JSON" | jq -r '.priorityAnalysis.winningPriorityIdentifier')" "1"

# ------------------------------------------------------------------------------
# Test Summary
# ------------------------------------------------------------------------------
echo ""
echo "================================================================================"
echo "Test Execution Summary: $PASSED_TESTS / $TOTAL_TESTS tests passed"
echo "================================================================================"

if [[ "$FAILED_TESTS" -eq 0 ]]; then
  echo "All tests passed with 100% success rate!"
  exit 0
else
  echo "Error: $FAILED_TESTS tests failed!" >&2
  exit 1
fi
