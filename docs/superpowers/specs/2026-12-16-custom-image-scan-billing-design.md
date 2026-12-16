# Custom Image Scan + Billing Wiring Design

## Goal

Let any user who can already launch a scan paste an arbitrary Docker image
(public or on a private registry) as a scan target directly from the
dashboard Launchpad, alongside the existing topology-based target picker.
Wire actual token billing into scan creation so this new path — and the
existing topology path, which never charged anything — both debit and
(on failure) refund the company's token balance.

This spans three repos: `Aegis-AI-Dashboard`, `Aegis-AI-Brain`
(`brain-schema`), `Aegis-AI-Worker-Deployer` (`deployer-crew`).

## Current State (found during investigation)

- The Launchpad (`LaunchpadForm.tsx`) only lets a user pick from containers
  already discovered by telemetry agents. There is no free-text image
  input anywhere in the dashboard.
- The "Nouvelle analyse" card renders unconditionally for `canScan` roles
  in `Dashboard.tsx`, even when zero agents are connected, producing a
  confusing "Impossible de charger la topologie" error instead of the
  "Aucun agent connecté" empty state already shown one section above it.
- `StartScan` (`grpc_services/scans.py`) never calls billing. `BillingService`
  (`grpc_services/billing.py`) has `GetBalance`, `AdjustTokens`,
  `PreFlightCheck` (cost = `ip_count*1 + api_count*3 + webapp_count*5`,
  `PRICING_MATRIX`), and `GetUsageStats`, but nothing in the codebase calls
  any of them from the scan lifecycle. It's wired scaffolding, never
  connected. This applies to **every** scan today, not just a future
  custom-image one.
- The deployer (`deployer-crew`) has two sandbox paths:
  - "Simple" (`target_image` as a plain string): hardcodes container port
    `80` (`activities.go` `createPod`), no registry auth support.
  - "Topology" (`target_image = "topology:..."` pointing at a MinIO JSON
    artifact): supports arbitrary ports, env vars, commands per workload.
    No registry auth support either (`imagePullSecrets` doesn't exist
    anywhere in the Go code).
- `graph_pentest_workflow.py` (Temporal) is the single source of truth for
  a scan's final status; it already has one `try/except` around the main
  body, with a cleanup step and `_update_status(scan_id, "FAILED")`
  around line 630.

## Non-Goals

- No reusable/saved registry credentials (no vault, no company-level
  registry settings page). Credentials are entered per scan and used once.
- No partial/prorated refunds based on how far a scan got. Full refund on
  any terminal failure, full charge on success.
- No change to the pricing model itself (`PRICING_MATRIX` stays as is).
- No restriction of this feature to a specific role beyond the existing
  `canScan` set (`admin`, `superadmin`, `owner`, `operateur`).
- Not fixing the "simple" sandbox path's hardcoded port 80. Custom-image
  scans always go through the topology path, which already supports
  arbitrary ports — no reason to touch the legacy simple path at all.

## Decisions

1. **Custom image lives in the same Launchpad card**, as a second mode
   next to topology selection, not a separate page or a role-gated screen.
2. **Registry credentials are ephemeral**: entered in the form, sent once
   with the scan-creation request, never persisted to Postgres, excluded
   from debug bundles and logs. They do transit through Temporal's
   workflow history as an activity argument — same trust boundary as
   every other value the workflow already handles (topology JSON, env
   vars), not a new category of exposure, but flagged explicitly here
   because it's more sensitive than existing data. The debug bundle
   collector (`debug_bundle.go`) must be audited to guarantee it never
   serializes registry credentials into its output.
3. **Billing check+deduct+refund placement (revised after builder check)**:
   - `StartScan` resolves the authoritative workload count up front (for
     a custom image: always 1; for a topology target, including
     `topology:all`, by resolving it to a concrete workload count right
     there — the same resolution the scan needs to do anyway to know what
     it's deploying), computes `estimated_cost` from that count, and
     **atomically checks-and-deducts** in a single DB call (reusing
     `_adjust_tokens_db_sync`, which already refuses the update if
     `balance + amount < 0`). On refusal, abort `StartScan` with
     `FAILED_PRECONDITION` before any scan row or Temporal workflow is
     created. This removes the earlier two-step "pre-flight check, then
     separately deduct inside the workflow" design: splitting the check
     from the deduction left a race where two scans started close
     together could both pass the check before either one deducted,
     double-spending the same balance. A single atomic DB operation
     doesn't have that race.
   - `estimated_cost` (the exact amount actually deducted) is recorded on
     the scan row (or passed into the workflow as a start parameter) so
     the refund later debits/credits the exact same number — no
     recomputation, no drift between what was charged and what gets
     refunded.
   - The refund happens as an activity call right next to the existing
     `_update_status(scan_id, "FAILED")` in the except block, for any
     terminal failure, using the pinned `estimated_cost`.
   - **Known V1 gap, accepted deliberately**: this refund hook only
     covers the workflow's own except block. A worker crash or an
     external Temporal workflow termination that never reaches that
     except block will not trigger a refund. No reconciliation job for
     that case in V1 — consistent with how the rest of this project
     treats worker-crash scenarios as out of scope for the beta. Revisit
     if it becomes a real support burden.
4. **Cost formula for a scan**: number of targeted workloads × `WEBAPP`
   price (5 tokens). A custom image scan is always 1 workload → 5 tokens.
   A topology scan's workload count is resolved once, synchronously, in
   `StartScan` (see Decision 3) — not deferred to "scan time" inside the
   workflow, so the approved amount and the deducted amount are always
   the same number by construction. This reuses `PRICING_MATRIX`
   unchanged; it does not introduce a new tier for "custom image".

## Dashboard Changes (`Aegis-AI-Dashboard`)

- `LaunchpadForm.tsx`: add a mode toggle — "Topologie détectée" (existing
  behavior, default) vs "Image personnalisée". In the custom mode, show:
  - Image reference (`text`, required, e.g. `gitea/gitea:1.22`).
  - Container port (`number`, required, since there's no port-80 default
    to fall back on once we're always going through the topology path).
  - Collapsible "Registre privé ?" section: registry host, username,
    password/token. All optional; omit the field entirely from the
    request payload when left blank.
- `useCreateScan.ts`: extend `CreateScanRequest` with an optional
  `custom_target` object (`image`, `container_port`, `registry` ?
  `{host, username, password}` : undefined). When present, the hook
  builds the single-workload topology JSON client-side (same shape the
  manual test script already builds: `GITEA__security__INSTALL_LOCK`-style
  env is specific to Gitea and does not belong here — only image, port,
  and registry go in generically) and uploads it the same way the backend
  already expects for `topology:` targets, instead of sending raw image
  text as `target_image`.
- Surface the pre-flight balance rejection from `StartScan` as a clear
  inline error (e.g. "Solde de tokens insuffisant pour ce scan (5 tokens
  requis, X disponibles)"), reusing the existing `error` state already
  wired into `LaunchpadForm`'s `Note tone="danger"`.
- `Dashboard.tsx`: gate the "Nouvelle analyse" card on
  `agentSummary.total_agents > 0` (and `!isAgentStatusLoading`) — do not
  render it at all while zero agents are connected, since the "Aucun
  agent connecté" empty state one section above already covers that case.
  This fix is independent of the rest of this design and can ship as its
  own small PR first.

## Brain Changes (`Aegis-AI-Brain` / `brain-schema`)

- `scans.py` `StartScan`: before creating the scan row,
  - resolve the workload count (1 for a custom image; for a topology
    target, resolve `topology:all` or the explicit node-ID list to a
    concrete count right here);
  - compute `estimated_cost` via the same formula `PreFlightCheck`
    already uses;
  - call `_adjust_tokens_db_sync(company_id, -estimated_cost, "scan")` (or
    the equivalent in-process call, not a self-gRPC round trip) — this is
    the check *and* the deduction in one atomic step;
  - on refusal (insufficient balance), `context.abort(FAILED_PRECONDITION,
    ...)` with a message the dashboard can show as-is, before creating
    any scan row or Temporal workflow;
  - on success, persist `estimated_cost` on the scan row and pass it into
    the workflow's start parameters, so the refund step later uses the
    exact same number.
- `graph_pentest_workflow.py`:
  - in the existing failure `except` block, right before/after
    `_update_status(scan_id, "FAILED")`, add a `RefundTokens` activity
    call, amount = positive `estimated_cost` (the value passed in at
    start, not recomputed), reason `"scan_failed_refund"`, tied to
    `scan_id` in the ledger (`TokenLedger` already has a `scan_id` column
    per `billing_pb2.LedgerEntry`).
  - this activity should be idempotent / safe to retry (Temporal activity
    semantics) — guard on `scan_id` + reason in the ledger insert, or make
    `_adjust_tokens_db_sync` tolerant of a duplicate call for the same
    `(scan_id, reason)` pair.
  - only this one failure path refunds in V1 (see Decision 3's accepted
    gap) — no other hook is added for cancellation or crash scenarios.
- Registry credentials, when present on the request, get embedded in the
  single-workload `TopologyWorkload` sent to the deployer (new field, see
  below) — Brain does not store them anywhere itself, just passes them
  through to the `CreateSandbox` activity call.
- Audit `debug_bundle.go`'s Python-side callers / any Brain-side debug
  serialization that might echo the full `SandboxRequest` back into a
  debug bundle or log line, and redact registry credentials there.

## Worker-Deployer Changes (`Aegis-AI-Worker-Deployer` / `deployer-crew`)

- `types.go`: add an optional `Registry *RegistryAuth` field to
  `TopologyWorkload`, shape `{Host, Username, Password string}`.
- `activities.go` / `topology.go`: when a workload carries `Registry`,
  before creating the Pod:
  1. Build a `kubernetes.io/dockerconfigjson` `Secret` in the sandbox
     namespace (name derived from scan ID + workload name, so it's
     automatically cleaned up with the rest of the sandbox namespace on
     scan completion — no separate cleanup path to write).
  2. Set `imagePullSecrets` on the Pod spec to reference that secret.
- No changes needed to the "simple" (non-topology) sandbox path — custom
  image scans always go through `topology:` per the Non-Goals above.
- Confirm `waitForPodReady`'s timeout is adequate for images that can be
  slow on first boot (e.g. a first-run DB migration); if the existing
  topology-path timeout is already longer than the simple path's 1 minute,
  no change needed — verify during implementation, don't assume.
- A bad registry credential must fail fast, not silently wait out the full
  readiness timeout with tokens already debited and a sandbox slot tied
  up: while polling for readiness, also inspect container statuses for
  `ImagePullBackOff` / `ErrImagePull` (the same signal
  `verify-demo-readiness.sh` already greps for elsewhere in this project)
  and treat that as an immediate, distinct failure rather than waiting
  for the generic timeout.

## Open Risks / What's Left to the Builder

- Exact wire format for `custom_target` on the REST `/api/scans` payload
  and the corresponding gRPC `StartScanRequest` proto change (it currently
  only has `target_image`) — needs a small proto addition in
  `Aegis-AI-Proto`, regenerated into both Dashboard (if it uses generated
  types) and Brain.
- Whether `_adjust_tokens_db_sync` needs an explicit DB-level unique
  constraint on `(scan_id, reason)` in `TokenLedger` to make the
  idempotency guarantee real under Temporal activity retries, or whether
  app-level guarding is sufficient for beta.
- Confirm current topology-path pod readiness timeout value empirically
  (not found during this investigation) before relying on it for
  slower-booting images.
