# Observability and traceability for GKE ComputeClasses

This example demonstrates how to monitor, trace, and troubleshoot multi-priority ComputeClass provisioning in GKE `1.36.4-gke.1391000+`.

When running multi-tier priority ladders across Spot and On-Demand instances, platform administrators and application teams need clear answers to three operational questions:
1. Which priority tier actually provisioned the nodes supporting my workload?
2. Did any priority rule experience a zonal or regional capacity stockout, and when does the backoff cooldown expire?
3. If pods remain Pending, did the autoscaler hit a hard stockout across all candidate tiers?

---

## Example manifests

The configuration in this folder defines a cost-effective, multi-tier ladder:
- [observability-class.yaml](./observability-class.yaml): A ComputeClass with three explicit priorities:
  - **Priority 0 (`identifier: "0"`)**: Spot `n4-standard-8` (primary, cost-optimized).
  - **Priority 1 (`identifier: "1"`)**: On-Demand `n4-standard-8` (secondary, reliable same-family fallback).
  - **Priority 2 (`identifier: "2"`)**: On-Demand `c4-standard-8` (tertiary, cross-family compute-optimized fallback).
  - `whenUnsatisfiable: DoNotScaleUp`: Fails predictably when all priorities are exhausted instead of silently launching unapproved default machine types.
- [observability-deploy.yaml](./observability-deploy.yaml): A sample Deployment requesting `cloud.google.com/compute-class: observability-class`.
- [scripts/trace-pod-scaleup.sh](./scripts/trace-pod-scaleup.sh): Helper script to trace the path from a pending pod to its allocated node.
- [scripts/monitor-hard-stockouts.sh](./scripts/monitor-hard-stockouts.sh): Helper script to monitor stockout events and backoff timers.
- [scripts/verify-minimum-capacity.sh](./scripts/verify-minimum-capacity.sh): Helper script to audit proactive minimumCapacity floor fulfillment and shortfall events.

---

## Live status inspection and priority mapping

Starting with GKE `1.36.4-gke.1391000+`, the `ComputeClass` custom resource reports granular health, utilization, and backoff states per priority tier under `status.priorityStatuses[]`.

### Mapping `spec.priorities` to `status.priorityStatuses`

Each entry in `status.priorityStatuses[]` carries an `identifier` field:
- For configured priority rules, `identifier` corresponds to the 0-based index in `spec.priorities` (`"0"`, `"1"`, `"2"`, etc.).
- When `whenUnsatisfiable: ScaleUpAnyway` is configured on the ComputeClass, GKE appends **two** additional entries, not one:
  - An implicit **numeric** rung whose identifier is one past the last index of `spec.priorities` (on a class with a single rule, that is `identifier: "1"`). This rung carries the generic fallback's provisioning conditions, such as `NodeProvisioningInProgress`.
  - A synthetic entry with `identifier: "ScaleUpAnyway"`, which in practice is observed with an empty `conditions` list.

  Because of this, **do not dereference `spec.priorities[<identifier>]` directly** — under `ScaleUpAnyway` a numeric identifier can index past the end of the array. Treat any numeric identifier `>= len(spec.priorities)` as the generic fallback rung.

You can inspect the live status using `kubectl`:

```bash
kubectl get computeclass observability-class -o jsonpath='{range .status.priorityStatuses[*]}Priority [{.identifier}]:{"\n"}{range .conditions[*]}  - Condition: {.type}={.status} ({.message}){"\n"}{end}{end}'
```

Example status output during normal operation:

```yaml
status:
  conditions:
  - type: Health
    status: "True"
    reason: Health
    message: Crd is healthy.
    lastTransitionTime: "2026-09-18T17:02:57Z"
  priorityStatuses:
  - identifier: "0"
    conditions: []
    resourceInfo:
    - name: cpu
      unit: Cores
      currentCount: 2
      targetCount: 2
      currentUtilizationPercentage: 16
      measuredAt: "2026-09-18T17:06:52Z"
    - name: memory
      unit: GiB
      currentCount: 6
      targetCount: 6
      currentUtilizationPercentage: 11
      measuredAt: "2026-09-18T17:06:52Z"
    scalingEventsHistory:
      provisionedNodesCount: 1
      consolidatedNodesCount: 0
      migratedNodesCount: 0
      measuredSince: "2026-09-18T17:03:06Z"
      measuredAt: "2026-09-18T17:06:52Z"
  - identifier: "1"
    conditions: []
    resourceInfo: []
```

---

## Provisioning suspended versus provisioning constrained

When GCE encounters capacity constraints, quota exhaustion, or stockouts, GKE sets specific condition types under the affected `status.priorityStatuses[]` entry. Understanding the distinction between these conditions is essential for capacity management:

| Condition type | Severity | Scope | Meaning and autoscaler behavior |
|---|---|---|---|
| `ProvisioningSuspended` | High | Entire priority tier | The priority tier is unavailable across all configured zones (`reason` values include `OutOfResources`, `QuotaExceeded`, `IpSpaceExhausted`, `ReservationCapacityExceeded`, `InvalidReservation`, `CapacityConstrained`). For reactive failures, the cluster autoscaler backs off the tier until the UTC timestamp in `message`: `NodeProvisioning associated with this priority failed due to the <Reason> error. Backing off the priority until YYYY-MM-DD HH:MM:SS UTC.` For proactive synchronous capacity filtering (`reason: CapacityConstrained`), `message` reports `No matching configuration is available (0/N available) due to active capacity cooldowns across requested zones.` with **no `until` timestamp** because Compute Engine availability is re-polled every 10–20 seconds rather than governed by a fixed local timer. |
| `ProvisioningConstrained` | High / Medium | Zonal / node pool | A subset of node pools or hardware configurations for this priority is unavailable while healthy zones or shapes remain active (`reason` values mirror `ProvisioningSuspended`). For reactive failures, `message` reports `NodeProvisioning of the node pools associated with this priority failed due to the <Reason> error. In backoff until YYYY-MM-DD HH:MM:SS UTC.` (if multiple zones or node pools in the priority are in backoff simultaneously, `until` reflects the **latest** expiration timestamp across them). For `reason: CapacityConstrained`, `message` reports `A subset (M/N) of configurations are excluded due to active capacity cooldowns across requested zones.` with no fixed `until` timestamp. |
| `NodeProvisioningInProgress` | Informational | Priority tier | The cluster autoscaler has requested new instances from Compute Engine for this priority tier (`reason` values: `PodPending`, `ActiveMigration`, `MinimumCapacity`, `CapacityBuffer`, `ProvisioningRequest`, `CapacityRequest`, `NodePoolMinSize`; message includes `{NodePool: <pool>, MachineType: <type>, Zones: <zone>}`). Cleared automatically once nodes join as Ready. |
| `MinCapacityProvisioning` | Informational | Priority tier | Proactive `minimumCapacity.targetNodeCount` node provisioning has started (`reason: ProvisioningStarted`). |
| `MinCapacityProvisioned` | Informational | Priority tier | Tracks proactive `minimumCapacity.targetNodeCount` fulfillment (`status: "False", reason: ProvisioningInProgress` during scale-up; `status: "True", reason: ProvisioningComplete` once floor is satisfied). |
| `RuleMisconfigured` | High | Priority tier | The priority configuration contains contradictory or unsupported parameters (such as invalid sysctls, missing accelerator drivers, or a machine type unavailable in the auto-provisioned zones). |

### Class-level conditions

In addition to the per-priority conditions above, the top-level `status.conditions[]` array reports the health of the ComputeClass as a whole:

| Condition type | Meaning |
|---|---|
| `Health` | Overall object health. `status: "True"` with `message: Crd is healthy.` in steady state; flips to `status: "False"` with `message: Crd is not healthy.` when any rule is invalid. |
| `CrdMisconfigured` | At least one priority rule is invalid. Carries a specific `reason` (for example `UnavailableMachineType`) and a message naming the offending machine type and the zone that was checked. |
| `UnableToProvision` | Every declared priority is unable to provision and `whenUnsatisfiable: ScaleUpAnyway` is not in effect. |

`Health` is the single most useful field to alert on, because it is one boolean covering every rule in the ladder:

```bash
kubectl get computeclass observability-class -o json | jq -r '
  .status.conditions[]? | select(.type=="Health") | "Health=\(.status) (\(.message))"
'
```

### Viewing active backoff timers and remaining cooldown duration

Each reactive backoff condition records when the cooldown started in `lastTransitionTime` and when it expires in `until YYYY-MM-DD HH:MM:SS UTC` (reflecting the longest active timer across the 5-minute priority rule cooldown, cumulative prolongation across sequentially failing rules, and exponential `5m -> 10m -> 20m -> 30m` Compute Engine MIG, resource, subnet IP, and reservation backoffs).

To calculate both total applied backoff (`until - lastTransitionTime`) and live remaining time (`until - now`) per priority rule:

```bash
kubectl get computeclass observability-class -o json | jq -r '
  now as $now |
  .status.priorityStatuses[]? as $p |
  $p.conditions[]? |
  select((.type == "ProvisioningSuspended" or .type == "ProvisioningConstrained") and .status == "True") |
  (.lastTransitionTime // "" | sub("\\.[0-9]+Z$"; "Z") | try fromdateiso8601 catch null) as $start |
  (([.message // "" | capture("until (?<u_ts>[0-9-]+ [0-9:]+) UTC").u_ts + "Z" | sub(" "; "T") | try fromdateiso8601 catch null] | first) // null) as $until |
  if $until != null then
    (($until - $now) | if . < 0 then 0 else (. | floor) end) as $rem_s |
    (if $start != null then (($until - $start) | floor) else null end) as $total_s |
    "Priority \($p.identifier) [\(.type) / \(.reason)]: applied=\(if $total_s != null then "\($total_s / 60 | floor)m" else "unknown" end), remaining=\($rem_s / 60 | floor)m\($rem_s % 60)s (started=\(.lastTransitionTime), until=\($until | todateiso8601))"
  else
    "Priority \($p.identifier) [\(.type) / \(.reason)]: no fixed timer — re-evaluated every 10-20s (started=\(.lastTransitionTime))"
  end
'
```

---

## Node placement verification via annotations

When GKE provisions a node pool via node auto-provisioning for a ComputeClass, it tags the node with two metadata elements:
1. Label: `cloud.google.com/compute-class: <compute-class-name>` (applied at node creation)
2. Annotation: `ccc_priority_index: "<value>"` (patched ~60s after node creation and updated if rules drift or the ComputeClass is deleted)

### Annotation values contract

The `ccc_priority_index` annotation contract defines the exact mechanism that created the node:

| Annotation value | Classification | Description |
|---|---|---|
| `"0"`, `"1"`, `"2"`, etc. | Primary / Fallback Tier | The node was provisioned by the corresponding 0-based rule in `spec.priorities`. |
| `"ccc_scale_up_anyway"` | Generic Fallback | All defined priorities failed, and GKE provisioned a default node (typically `e2`) because `whenUnsatisfiable: ScaleUpAnyway` was enabled. |
| `"ccc_no_rule_matching"` | Configuration Drift / Unmatched Pool | The ComputeClass still exists, but no rule in it currently matches this node. This includes the drift case where the priority rule that originally created the node was **removed from `spec.priorities`**, as well as nodes in unmanaged pools. |
| `"ccc_deleted"` | Orphaned Node | **The ComputeClass object itself has been deleted**, and the node it provisioned has outlived it. |

> **Note on drift detection:** editing a rule out of `spec.priorities` moves affected nodes to `ccc_no_rule_matching`, *not* `ccc_deleted`. `ccc_deleted` is reserved for nodes whose entire ComputeClass object is gone. Verified on GKE `1.36.4-gke.1391000`.

### Querying node placement across the cluster

To inspect all nodes running under ComputeClasses and their provisioned priority tiers:

```bash
kubectl get nodes \
  -o custom-columns=NAME:.metadata.name,CCC:.metadata.labels.cloud\.google\.com/compute-class,PRIORITY_INDEX:.metadata.annotations.ccc_priority_index,ZONE:.metadata.labels.topology\.kubernetes\.io/zone,TYPE:.metadata.labels.node\.kubernetes\.io/instance-type
```

Example output:

```
NAME                                       CCC                   PRIORITY_INDEX  ZONE           TYPE
gke-demo-nap-n4-standard-8-spot-a1b2c3    observability-class   0               us-central1-a  n4-standard-8
gke-demo-nap-n4-standard-8-spot-d4e5f6    observability-class   0               us-central1-b  n4-standard-8
gke-demo-nap-n4-standard-8-od-987654      observability-class   1               us-central1-a  n4-standard-8
```

In this output, pods placed on `gke-demo-nap-n4-standard-8-od-987654` are running on Priority 1 (On-Demand), indicating that Priority 0 (Spot) was unavailable at the time of scale-up.

---

## End-to-end traceability workflow

To trace a workload from creation to node placement, follow this step-by-step workflow:

```
[Pending Pod] -> [CA Visibility decision.scaleUp] -> [ComputeClass Status] -> [Node ccc_priority_index]
```

![End-to-end traceability flow](./assets/traceability-flow.png)

1. **Pending pod creation**:
   A workload is deployed with `nodeSelector: cloud.google.com/compute-class: observability-class`. Because no existing node has sufficient spare capacity, the pod enters `Pending`.
2. **Cluster Autoscaler evaluation**:
   The autoscaler evaluates candidate node pools corresponding to `spec.priorities[0]` (Spot `n4-standard-8`).
   - If capacity is available, GCE provisions the instance group.
   - If Spot stockout occurs, the autoscaler attempts `spec.priorities[1]` (On-Demand `n4-standard-8`).
   - If both fail, it attempts `spec.priorities[2]` (On-Demand `c4-standard-8`).
3. **Visibility log emission**:
   The autoscaler logs a `decision.scaleUp` event to Google Cloud Logging under `log_id("container.googleapis.com/cluster-autoscaler-visibility")`.
4. **Status update**:
   The ComputeClass controller updates `status.priorityStatuses[]`. If Priority 0 failed, it records `ProvisioningSuspended: True` or `ProvisioningConstrained: True` for identifier `"0"`.
5. **Node registration and annotation**:
   When the node joins the cluster, it carries the `cloud.google.com/compute-class` label, and the controller patches `metadata.annotations.ccc_priority_index: "1"` (or `"0"` / `"2"`) roughly 60 seconds after node creation.
6. **Workload scheduling**:
   kube-scheduler schedules the pending pod onto the newly created node.

You can automate this entire inspection with the included script:

```bash
./scripts/trace-pod-scaleup.sh \
  --pod <pod-name> \
  --namespace default \
  --project <project-id> \
  --cluster <cluster-name> \
  [--context <kube-context>]
```

---

## Hard stockout detection workflow

![Hard stockout detection flow](./assets/hard-stockout-flow.png)

A **hard stockout** occurs when all candidate priority tiers in a ComputeClass fail to provision capacity or enter backoff cooldown simultaneously.

### Symptoms of a hard stockout

When a hard stockout occurs:
1. Pods remain stuck in `Pending` phase indefinitely.
2. Pod events record a `Warning FailedScaleUp`:
   ```
   Warning  FailedScaleUp  pod didn't trigger scale-up: 3 max node group size reached, 1 GCE out of resources
   ```

   > **Caution:** pod events are not a reliable diagnosis of *why* the ladder failed. When a priority rule is misconfigured (for example, a machine type unavailable in the region), the autoscaler reports the last predicate that failed against **existing** nodes, producing a misleading event such as:
   >
   > ```
   > Warning  NotTriggerScaleUp  pod didn't trigger scale-up: 8 node(s) had untolerated taint(s)
   > ```
   >
   > Taints are unrelated to the actual failure. Always confirm the cause against `status.conditions[]` and `status.priorityStatuses[].conditions[]` on the ComputeClass rather than the pod event.
3. The ComputeClass status shows `ProvisioningSuspended: True` across multiple priority identifiers.
4. Cluster Autoscaler Visibility logs emit `noDecisionStatus.noScaleUp`:
   ```json
   {
     "noDecisionStatus": {
       "noScaleUp": {
         "unhandledPodGroups": [
           {
             "napFailureReasons": [
               {
                 "messageId": "scale.up.error.out.of.resources",
                 "parameters": ["n4-standard-8", "us-central1-a"]
               }
             ]
           }
         ]
       }
     }
   }
   ```

### Detection query

To query Cloud Logging for hard stockout visibility events across the cluster:

```bash
gcloud logging read '
  log_id("container.googleapis.com/cluster-autoscaler-visibility")
  AND (jsonPayload.resultInfo.results.errorMsg.messageId="scale.up.error.out.of.resources"
       OR jsonPayload.noDecisionStatus.noScaleUp:*)
' --limit=20 --format="table(timestamp,jsonPayload.resultInfo.results[0].errorMsg.messageId,jsonPayload.noDecisionStatus.noScaleUp.reason.messageId)"
```

### Cloud Monitoring metrics & MQL queries (1.37+)

GKE exports three ComputeClass autoscaling metrics under the `k8s_entity` monitored resource (`resource.labels.entity_type = "ComputeClass"`).

> **Version gate — read this before you build on them.** These three metrics **require GKE 1.37+ and are rolling out now; the exact patch version has not been announced yet.** Until the rollout reaches your project, querying any of them returns `404 NOT_FOUND` from the Cloud Monitoring API — which is the response for an undefined metric *name*, not the `series=0` you get from a real metric type with no data. Verify before you plan around them:
>
> ```bash
> gcloud monitoring metrics-descriptors list --filter='metric.type~"per_ccc"'
> ```
>
> There is no `--monitoring` component to enable; autoscaler metrics ride under `SYSTEM`. For a scale-up health view that works **today**, on metrics verified to carry data, see [`priority-fulfillment/dashboard-health.json`](../priority-fulfillment/README.md).

- `kubernetes.io/autoscaler/cluster_pending_pods_per_ccc`: Pending Pods awaiting provisioning (or in `UnableToProvision` state). Filter `resource.labels.entity_name = ""` to isolate non-ComputeClass pods.
- `kubernetes.io/autoscaler/cluster_node_provisioning_attempts_count_per_ccc`: Scale-up attempts initiated per ComputeClass.
  - **Asynchronous provisioning rule**: Do not subtract failures from attempts in real time to calculate successes; compare trends over a rolling window (e.g., `rate(10m)`).
- `kubernetes.io/autoscaler/cluster_node_provisioning_failed_attempts_count_per_ccc`: Failed scale-up attempts categorized by `metric.labels.reason`.

#### Top failure reasons per ComputeClass (MQL)
```text
fetch k8s_entity
| metric 'kubernetes.io/autoscaler/cluster_node_provisioning_failed_attempts_count_per_ccc'
| filter resource.entity_type == 'ComputeClass'
| align rate(1h)
| group_by [metric.reason, resource.entity_name], sum(val())
```

The `metric.labels.reason` label reports 15 official failure codes:
- **Capacity & Quota**: `RESOURCE_POOL_EXHAUSTED` (maps to `OutOfResources` in CRD status), `QUOTA_EXCEEDED`, `IP_SPACE_EXHAUSTED` (node subnet primary IP or secondary Pod alias CIDR full).
- **IAM & Policy**: `PERMISSIONS_ERROR`, `VM_EXTERNAL_IP_ACCESS_POLICY_CONSTRAINT`.
- **Reservations & TPUs**: `INVALID_RESERVATION`, `RESERVATION_NOT_FOUND`, `RESERVATION_NOT_READY`, `RESERVATION_CAPACITY_EXCEEDED`, `RESERVATION_INCOMPATIBLE`, `AUTOMATIC_RESERVATIONS_NOT_AVAILABLE`, `AUTOMATIC_RESERVATIONS_NO_CAPACITY`, `UNSUPPORTED_TPU_CONFIGURATION`.
- **Control Plane & Catch-all**: `GkePersistentOperationError`, `OTHER`.

### Historical status inspection via Cloud Audit Logs

Because `kubectl get computeclass` reflects only current live state (conditions clear automatically once `until` passes), Kubernetes Pod events expire after 60 minutes, and `container.googleapis.com/cluster-autoscaler-visibility` logs emit only `no.scale.up.in.backoff` / `no.scale.up.mig.skipped` **without** priority indices or backoff expiration timestamps, use Cloud Audit Logs (`cloudaudit.googleapis.com/activity`, Admin Activity logs enabled by default) to reconstruct historical backoff durations across clusters:

```text
# 1. Inspect historical priority suspension & resourceInfo snapshots (flushed every ~30s)
resource.type="k8s_cluster"
protoPayload.resourceName:"cloud.google.com/v1/computeclasses/COMPUTECLASS_NAME"
protoPayload.methodName:"com.google.cloud.v1.computeclasses.status"

# 2. Verify ccc_priority_index on nodes that have already been scaled down/deleted
resource.type="k8s_cluster"
protoPayload.methodName=("io.k8s.core.v1.nodes.patch" OR "io.k8s.core.v1.nodes.update")
protoPayload.resourceName:"nodes/NODE_NAME"
```
Expand `protoPayload.request.status` in `computeclasses.status` logs to examine historical `priorityStatuses[].conditions`, `resourceInfo` (`targetCount > currentCount` for scale-up vs. `< currentCount` for scale-down), and `scalingEventsHistory` (`provisionedNodesCount` vs. `consolidatedNodesCount`). For priorities using Dynamic Workload Scheduler (`flexStart: {enabled: true}`), where requests queue for ~3 minutes by default (or longer if `capacityCheckWaitTimeSeconds` is configured) before failing and entering backoff, compare `NodeProvisioningInProgress.lastTransitionTime` against the subsequent `ProvisioningSuspended` or `ProvisioningConstrained` `lastTransitionTime` in `computeclasses.status` entries to separate pre-backoff queue latency from post-failure cooldown time.

To compute applied and remaining backoff durations per priority across an incident window in **Log Analytics** (requires upgrading the `_Required` log bucket to use Log Analytics, because Admin Activity logs route exclusively to `_Required`), run:

```sql
SELECT
  timestamp AS log_time,
  proto_payload.audit_log.resource_name,
  JSON_VALUE(priority, '$.identifier') AS priority_id,
  JSON_VALUE(cond, '$.type') AS condition_type,
  JSON_VALUE(cond, '$.reason') AS reason,
  TIMESTAMP(JSON_VALUE(cond, '$.lastTransitionTime')) AS backoff_started_at,
  SAFE.PARSE_TIMESTAMP(
    '%Y-%m-%d %H:%M:%S %Z',
    REGEXP_EXTRACT(JSON_VALUE(cond, '$.message'), r'until ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} UTC)')
  ) AS backoff_until,
  TIMESTAMP_DIFF(
    SAFE.PARSE_TIMESTAMP(
      '%Y-%m-%d %H:%M:%S %Z',
      REGEXP_EXTRACT(JSON_VALUE(cond, '$.message'), r'until ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} UTC)')
    ),
    TIMESTAMP(JSON_VALUE(cond, '$.lastTransitionTime')),
    MINUTE
  ) AS applied_backoff_mins,
  TIMESTAMP_DIFF(
    SAFE.PARSE_TIMESTAMP(
      '%Y-%m-%d %H:%M:%S %Z',
      REGEXP_EXTRACT(JSON_VALUE(cond, '$.message'), r'until ([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} UTC)')
    ),
    timestamp,
    SECOND
  ) AS remaining_at_log_time_secs,
  JSON_VALUE(cond, '$.message') AS backoff_message
FROM
  `PROJECT_ID.global._Required._AllLogs`,
  UNNEST(JSON_QUERY_ARRAY(proto_payload.audit_log.request, '$.status.priorityStatuses')) AS priority,
  UNNEST(JSON_QUERY_ARRAY(priority, '$.conditions')) AS cond
WHERE
  resource.type = "k8s_cluster"
  AND proto_payload.audit_log.method_name LIKE "%com.google.cloud.v1.computeclasses.status%"
  AND JSON_VALUE(cond, '$.type') IN ("ProvisioningSuspended", "ProvisioningConstrained")
  AND JSON_VALUE(cond, '$.status') = "True"
ORDER BY timestamp DESC;
```

For the node annotation, inspect `protoPayload.request.metadata.annotations["ccc_priority_index"]` — but note it is **not** present on `nodes.create`. GKE writes the annotation roughly a minute *after* the node object is created, as a separate patch, so the create entry shows the node without it. Filter on `nodes.patch`/`nodes.update` as above. Because both a patch and an update can carry the same annotation write, count nodes by `protoPayload.resourceName` rather than by entry if you are tallying provisions.

Run the automated diagnostic script to inspect your ComputeClass in real time:

```bash
./scripts/monitor-hard-stockouts.sh \
  --ccc observability-class \
  --project <project-id> \
  --cluster <cluster-name> \
  [--context <kube-context>]
```

---

## Use case 3: Active migration and config drift rollout stalls

When updating a ComputeClass specification or enabling `spec.activeMigration` to rebalance workloads back to Priority 0 after a stockout clears, node replacement can stall silently due to restrictive PodDisruptionBudgets (PDBs) or `safe-to-evict: false` annotations.

There is **no dedicated migration or config-drift object in `status`**. The `ComputeClass` status tree contains only `conditions`, `priorityStatuses`, and `resourceInfo`. Diagnose migration stalls by combining the fields that do exist:

1. **Distinguish migration from churn.** Compare `scalingEventsHistory.migratedNodesCount` against `consolidatedNodesCount` per priority to separate planned active migration from Spot preemption or low-utilization scale-down:
   ```bash
   kubectl get computeclass observability-class -o json | jq -r '
     .status.priorityStatuses[] |
     "Priority \(.identifier): migrated=\(.scalingEventsHistory.migratedNodesCount // 0) consolidated=\(.scalingEventsHistory.consolidatedNodesCount // 0) provisioned=\(.scalingEventsHistory.provisionedNodesCount // 0)"
   '
   ```
2. **Find nodes stranded on a removed rule.** Nodes whose originating rule was edited out of `spec.priorities` carry `ccc_priority_index: ccc_no_rule_matching`:
   ```bash
   kubectl get nodes -o json | jq -r '
     .items[] | select(.metadata.annotations."ccc_priority_index" == "ccc_no_rule_matching") |
     .metadata.name
   '
   ```
3. **Confirm the target rung can actually absorb the migration.** If Priority 0 is in backoff or misconfigured, migration has nowhere to land — check its `conditions[]` using the backoff query above.
4. **Identify eviction blockers.** PDBs and `safe-to-evict: false` annotations are not reported on the ComputeClass. Use Cluster Autoscaler visibility logs (`noDecisionStatus.noScaleDown`) and `kubectl get pdb -A` to find what is pinning the node.

---

## Use case 4: Reservation realization and spillover forensics

To verify that workloads consumed paid GCE capacity reservations (`reservations.affinity: AnyBestEffort` / `Specific`) rather than spilling over to unreserved On-Demand capacity:
1. Check `status.priorityStatuses[0].conditions[]` (live or in Cloud Audit Logs) for `ReservationCapacityExceeded`, `ReservationNotFound`, `ReservationNotReady`, or `ReservationIncompatible`.
2. Compare `resourceInfo` counts on Priority `"0"` (Reserved) vs. Priority `"1"` (Unreserved On-Demand fallback) to quantify spillover. Note that `resourceInfo` is an **array** of named resources, not a map, so select into it rather than keying into it: `.resourceInfo[] | select(.name=="cpu") | .currentCount`.
3. Monitor `cluster_node_provisioning_failed_attempts_count_per_ccc` filtered by `metric.labels.reason =~ "RESERVATION_.*|AUTOMATIC_RESERVATIONS_.*"`.

---

## Use case 5: Proactive minimumCapacity verification and shortfall diagnostics

When `minimumCapacity.targetNodeCount` is configured at the class level (`spec.minimumCapacity.targetNodeCount`) or per-priority level (`spec.priorities[].minimumCapacity.targetNodeCount`, GKE `1.36.3-gke.1253000+` on explicit `machineType` rules; cannot be combined with `buffers` on the same ComputeClass), Cluster Autoscaler proactively provisions baseline capacity even when **0 user pods** are pending.

Because no user pods are pending during proactive pre-warming, operators cannot rely on `kubectl get pods` or workload pod `FailedScaleUp` events when capacity falls short (for example, when a GCE reservation block has only 1 VM left or a TPU/GPU slice has a degraded host). Additionally, Cluster Autoscaler logs `no.scale.down.node.no.place.to.move.pods` on nodes holding `minimumCapacity` floors—which is expected floor protection (Working As Intended) rather than a scale-down failure.

Use `scripts/verify-minimum-capacity.sh` to audit proactive floor fulfillment, per-priority and per-reservation node counts, proactive scale-up shortfall reasons, and expected scale-down floor protection.

---

## Automation helper scripts

This example includes three zero-dependency (`bash` + `jq`) diagnostic shell scripts in `./scripts`. All scripts support dual evaluation modes:
- **CRD Status Mode (`1.36.4-gke.1391000+` with Enhanced Observability active)**: Reads `status.priorityStatuses[]` directly from the `ComputeClass` API object.
- **Pre-Rollout Live Inference Mode**: On clusters where `status.priorityStatuses[]` is not yet active on the control plane, the scripts automatically correlate `spec.priorities` against live Cluster Autoscaler Visibility logs (`decision.scaleUp` / `noDecisionStatus.noScaleUp`), Node attributes (`node.kubernetes.io/instance-type`, `cloud.google.com/gke-spot`), and Kubernetes Pod Warning events (`FailedScaleUp` / `NotTriggerScaleUp`) scoped strictly to pods targeting the ComputeClass.

### `trace-pod-scaleup.sh`
Performs live end-to-end scale-up traceability across:
- Pod phase, bound node, and `nodeSelector`.
- Cluster Autoscaler visibility decisions (`decision.scaleUp.triggeringPods` and `increasedMigs`).
- Rules that were skipped or constrained, and the winning rule.
- Node labels and `ccc_priority_index` annotation verification.

```bash
./scripts/trace-pod-scaleup.sh \
  --pod observability-workload-7848bdc47c-x89jk \
  --namespace default \
  --project my-gcp-project \
  --cluster my-gke-cluster \
  [--context my-kube-context]
```

### `monitor-hard-stockouts.sh`
Performs targeted stockout detection and runbook generation across:
- Priority rules in `ProvisioningSuspended` / `RuleMisconfigured` (or live-inferred unsatisfiable priorities).
- Unhandled pod groups from Cloud Logging (`noDecisionStatus.noScaleUp.unhandledPodGroups`) scoped to the ComputeClass.
- Pending pods with `FailedScaleUp` or `NotTriggerScaleUp` Kubernetes Warning events.

```bash
./scripts/monitor-hard-stockouts.sh \
  --ccc observability-class \
  --project my-gcp-project \
  --cluster my-gke-cluster \
  [--context my-kube-context]
```

### `verify-minimum-capacity.sh`
Audits declarative `minimumCapacity.targetNodeCount` fulfillment across:
- Effective target floor calculation (`max(spec.minimumCapacity.targetNodeCount, sum(priorities[].minimumCapacity.targetNodeCount))`).
- Live Ready node accounting broken down by Priority Tier and GCE Reservation block (`cloud.google.com/reservation-name`).
- Proactive scale-up decisions (`decision.scaleUp`) and shortfall root causes (`noDecisionStatus.noScaleUp.unhandledPodGroups`).
- Identification of `no.scale.down.node.no.place.to.move.pods` events as expected `minimumCapacity` floor protection (Working As Intended) and detection of orphaned nodes (`ccc_priority_index=ccc_deleted`).

```bash
./scripts/verify-minimum-capacity.sh \
  --ccc observability-class \
  --project my-gcp-project \
  --cluster my-gke-cluster \
  [--context my-kube-context] \
  [--json]
```

---

## Validation instructions

To validate this example on a live GKE cluster:

1. Apply the ComputeClass:
   ```bash
   kubectl apply -f observability-class.yaml
   ```
2. Verify the ComputeClass CRD accepted the configuration:
   ```bash
   kubectl describe computeclass observability-class
   ```
3. Run server-side dry-run validation on the sample workload:
   ```bash
   kubectl apply -f observability-deploy.yaml --dry-run=server
   ```
4. Clean up the ComputeClass when validation is complete:
   ```bash
   kubectl delete -f observability-class.yaml
   ```
