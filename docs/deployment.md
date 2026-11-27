# Deployment

> `force-app` and the `Meridian_Ops_Commander` agent have been deployed to a Developer Edition org
> (239 components, 44/44 Apex tests, 93.5% coverage). Still to be done there: permission set assignment and demo
> seed data (§3), connecting Salesforce to the services (§4–5) and the live end-to-end run (§7).

## 1. Local services

```bash
python3 -m venv .venv && .venv/bin/pip install -r services/requirements.txt
.venv/bin/python -m pytest                       # 30 tests
.venv/bin/python demo/scripts/run_local_slice.py # enterprise half of the slice

# run as HTTP services
export MERIDIAN_API_KEY="$(openssl rand -hex 32)"   # required; there is no default
.venv/bin/uvicorn erp_simulator.app:app --app-dir services --port 8001
.venv/bin/uvicorn optimization_engine.app:app --app-dir services --port 8002
# or both on one port (ERP at /, engine at /engine):
.venv/bin/uvicorn combined_app:app --app-dir services --port 8000
```

Docker: `docker compose up` (file provided; not executed in the authoring environment because Docker was not installed).

## 2. Validate against an org (safe, nothing persisted)

```bash
demo/scripts/validate_salesforce.sh <org-alias>
sf agent validate authoring-bundle -o <org-alias> -n Meridian_Ops_Commander
```

Last result: `Succeeded`, 44/44 Apex tests, 93.5% coverage; Agent Script compiles.

## 3. Persisted deployment (requires explicit approval)

```bash
sf project deploy start --source-dir force-app -o <alias> --test-level RunSpecifiedTests \
  --tests NxOpsEventIngestionTest --tests NxOpsOrchestratorTest --tests NxOpsExecutionTest \
  --tests NxOpsUnitTest --tests NxOpsAgentActionsTest
sf org assign permset -n NxOps_Operations_Manager -o <alias>          # your user (approver)
sf org assign permset -n NxOps_Orchestration_Runtime -o <alias>       # user that runs orchestration
```

Seed the Salesforce side of the demo (idempotent):

```bash
.venv/bin/python demo/scripts/generate_salesforce_seed.py > /tmp/meridian_seed.apex
sf apex run -o <alias> -f /tmp/meridian_seed.apex
```

## 4. Connect Salesforce to the services

Salesforce cannot call `localhost`. Expose the combined app (including its `/v1/admin` endpoints, so use a strong key) on a public HTTPS URL (for example a Cloudflare or ngrok
tunnel, or any small cloud host), then:

1. Setup → Named Credentials → `NxOps_Enterprise_API` → URL `https://<host>`; `NxOps_Optimization_API` → `https://<host>/engine`.
2. Setup → External Credentials → `NxOps_Enterprise_Auth` → principal `NxOps_Principal` → authentication parameter
   `ApiKey` = the value of `MERIDIAN_API_KEY` on the host. (The secret lives only here.)
3. The users that trigger callouts need principal access (granted by `NxOps_Orchestration_Runtime`,
   `NxOps_Operations_Manager`, `NxOps_Director`).

## 5. Run the platform event subscriber as an integration user

Platform Event triggers run as the Automated Process user by default, which cannot be granted the External Credential
principal. Configure `org-config/PlatformEventSubscriberConfig` (see `org-config/README.md`) so
`OperationalDisruptionTrigger` runs as a user holding `NxOps_Orchestration_Runtime`. Schedule the sweeper:

```apex
System.schedule('Meridian sweeper', '0 0,15,30,45 * * * ?', new NxOpsOrchestrationSweeper());
```

## 6. Publish the Agentforce agent (requires approval)

In the `.agent` file, replace `REPLACE_WITH_AGENT_USERNAME` (`access.default_agent_user`) with your org's agent user,
and do not commit that value. Assign the user `NxOps_Agent_Runtime`, then:

```bash
sf project deploy start --source-dir agentforce -o <alias>
sf agent publish authoring-bundle -o <alias> --api-name Meridian_Ops_Commander   # see note below
sf agent activate -o <alias> --api-name Meridian_Ops_Commander
```

Note: `sf agent publish authoring-bundle` (CLI 2.154.4) only looks for the bundle in the **default** package directory.
Make `agentforce` the default in `sfdx-project.json` for the publish, then switch it back. The publish also retrieves
the generated agent metadata plus copies of the three `NxOps*Action` classes into `agentforce/`; delete the class
copies, because `force-app` owns them.

## 7. Live end-to-end run

```bash
.venv/bin/python demo/scripts/run_local_slice.py --sink salesforce --sf-org <alias>   # publishes a REAL Platform Event
```

Then open the new Recovery Incident, add the `Meridian Incident Console` component to its record page, approve plan v1,
and watch it move through EXECUTE → VERIFY → RESOLVED.

## Troubleshooting

| Symptom | Cause / fix |
|---|---|
| Incident stays in CLASSIFY with `CALLOUT_FAILED` | Named Credential URL unreachable or tunnel down — retries back off then escalate |
| `401 UNAUTHORIZED` from services | External Credential `ApiKey` does not match `MERIDIAN_API_KEY` |
| Trigger runs but callouts fail with principal error | Subscriber not configured (§5) |
| `No such column` from agent actions | Running user lacks the Meridian permission set (FLS is enforced with `USER_MODE`) |
| Plan shows `INVALIDATED` | A material field was edited after approval — by design; Meridian must re-plan |
