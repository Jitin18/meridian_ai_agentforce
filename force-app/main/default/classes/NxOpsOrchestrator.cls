/**
 * Meridian Orchestrator: a durable, Salesforce-native state machine.
 *
 *   CLASSIFY -> INVESTIGATE -> PLAN -> VALIDATE -> (AWAIT_APPROVAL) -> EXECUTE -> VERIFY -> DONE
 *                    ^                                                   |
 *                    +------------- replan (bounded by Max_Replans) -----+
 *   Any stage -> HALTED (escalated to a human) on permanent errors, policy blocks or the loop guard.
 *
 * One stage runs per transaction (NxOpsOrchestrationJob). Each stage has two phases:
 *   gather(): callouts + SOQL only, no DML (Apex forbids callouts after uncommitted DML)
 *   apply():  all DML for the stage
 * Between them the incident row is locked and its State_Version__c compared with the version read
 * at the start; a mismatch means another worker advanced the incident, so this worker exits
 * without writing. The cursor (Stage__c) and all agent outputs live in Salesforce records, so
 * orchestration survives session loss, worker restarts and multi-day approval waits.
 */
public without sharing class NxOpsOrchestrator {
    public static final Set<String> RUNNABLE = new Set<String>{ 'CLASSIFY', 'INVESTIGATE', 'PLAN', 'VALIDATE', 'EXECUTE', 'VERIFY' };
    public static final Map<String, String> STATUS_FOR_STAGE = new Map<String, String>{
        'CLASSIFY' => 'NEW', 'INVESTIGATE' => 'INVESTIGATING', 'PLAN' => 'PLANNING', 'VALIDATE' => 'VALIDATING',
        'AWAIT_APPROVAL' => 'AWAITING_APPROVAL', 'EXECUTE' => 'EXECUTING', 'VERIFY' => 'VERIFYING',
        'DONE' => 'RESOLVED', 'HALTED' => 'ESCALATED'
    };

    public class RunResult {
        public String stageRan;
        public String nextStage;
        public Boolean continueChain = false;
        public Integer delayMinutes = 0;
        public Boolean stale = false;
        public Integer stateVersion;
    }

    // ------------------------------------------------------------------------------------------ engine
    public static RunResult runStage(Id incidentId) {
        Recovery_Incident__c inc = loadIncident(incidentId);
        RunResult rr = new RunResult();
        rr.stageRan = inc.Stage__c;
        rr.nextStage = inc.Stage__c;
        if (!RUNNABLE.contains(inc.Stage__c)) {
            return rr;
        }
        Stage st = nz(inc.Step_Count__c) >= NxOpsSettings.intValue('Max_Steps', 30)
            ? (Stage) new HaltStage('Loop guard: step limit reached; automated orchestration stopped.')
            : stageFor(inc.Stage__c);
        st.init(inc);
        try {
            st.gather();
        } catch (NxOpsIntegrationException e) {
            st.gatherFailed = true;
            if (e.isTransient) {
                st.transientError = e.errorCode + ': ' + e.getMessage();
            } else {
                st.haltReason = 'Integration error ' + e.errorCode + ': ' + e.getMessage();
            }
        } catch (NxOpsSecurityException e) {
            st.gatherFailed = true;
            st.securityBlocked = true;
            st.haltReason = 'Security control blocked ' + inc.Stage__c + ': ' + e.getMessage();
            st.audit('SECURITY', 'CONTROL_BLOCKED', e.getMessage(), null);
        } catch (Exception e) {
            st.gatherFailed = true;
            st.haltReason = 'Unexpected ' + e.getTypeName() + ': ' + e.getMessage();
        }

        Recovery_Incident__c locked = [
            SELECT Id, Stage__c, State_Version__c FROM Recovery_Incident__c WHERE Id = :incidentId FOR UPDATE
        ];
        if (locked.Stage__c != inc.Stage__c || nz(locked.State_Version__c) != nz(inc.State_Version__c)) {
            rr.stale = true;
            return rr;
        }
        Savepoint sp = Database.setSavepoint();
        try {
            if (st.gatherFailed) {
                st.onGatherFailure();
            } else {
                st.apply();
            }
            finalizeStage(st, rr);
        } catch (Exception e) {
            Database.rollback(sp);
            update new Recovery_Incident__c(Id = inc.Id, Stage__c = 'HALTED', Status__c = 'FAILED',
                Last_Error__c = NxOpsJson.truncate('Commit failed: ' + e.getMessage(), 255),
                State_Version__c = nz(inc.State_Version__c) + 1);
            insert NxOpsAudit.build(inc.Id, 'ERROR', 'COMMIT_FAILED', e.getMessage(),
                new Map<String, Object>{ 'stage' => inc.Stage__c, 'type' => e.getTypeName() });
            rr.nextStage = 'HALTED';
            rr.continueChain = false;
        }
        return rr;
    }

    private static void finalizeStage(Stage st, RunResult rr) {
        Recovery_Incident__c inc = st.inc;
        Recovery_Incident__c upd = st.incUpdate;
        String next = st.nextStage;
        if (st.transientError != null && st.haltReason == null) {
            Integer attempt = nz(inc.Stage_Attempt__c) + 1;
            if (attempt >= NxOpsSettings.intValue('Max_Stage_Attempts', 3)) {
                st.haltReason = 'Retries exhausted (' + attempt + '): ' + st.transientError;
            } else {
                next = inc.Stage__c;
                upd.Stage_Attempt__c = attempt;
                upd.Last_Error__c = NxOpsJson.truncate(st.transientError, 255);
                rr.delayMinutes = Math.min(10, (Integer) Math.pow(2, attempt));
                rr.continueChain = true;
                st.audit('ERROR', 'TRANSIENT_RETRY_SCHEDULED', 'Attempt ' + attempt + ' failed; retry in '
                    + rr.delayMinutes + ' min: ' + st.transientError, null);
            }
        }
        if (st.haltReason != null) {
            next = 'HALTED';
            upd.Status__c = st.haltStatus;
            upd.Last_Error__c = NxOpsJson.truncate(st.haltReason, 255);
            rr.continueChain = false;
            st.audit('ROUTING', 'ESCALATED_TO_HUMAN', st.haltReason, new Map<String, Object>{ 'stage' => inc.Stage__c });
        } else if (st.transientError == null) {
            if (next != inc.Stage__c) {
                upd.Stage_Attempt__c = 0;
            }
            rr.continueChain = RUNNABLE.contains(next) && !st.pause;
            if (st.selfRetryDelay != null) {
                rr.delayMinutes = st.selfRetryDelay;
            }
        }
        upd.Stage__c = next;
        if (upd.Status__c == null) {
            upd.Status__c = STATUS_FOR_STAGE.get(next);
        }
        upd.State_Version__c = nz(inc.State_Version__c) + 1;
        upd.Step_Count__c = nz(inc.Step_Count__c) + 1;
        update upd;
        if (next != inc.Stage__c) {
            st.audit('ROUTING', 'STAGE_TRANSITION', inc.Stage__c + ' -> ' + next, null);
        }
        insert st.audits;
        rr.nextStage = next;
        rr.stateVersion = upd.State_Version__c.intValue();
    }

    private static Stage stageFor(String stage) {
        switch on stage {
            when 'CLASSIFY' { return new ClassifyStage(); }
            when 'INVESTIGATE' { return new InvestigateStage(); }
            when 'PLAN' { return new PlanStage(); }
            when 'VALIDATE' { return new ValidateStage(); }
            when 'EXECUTE' { return new ExecuteStage(); }
            when else { return new VerifyStage(); }
        }
    }

    // ------------------------------------------------------------------------------------------ stages
    public abstract class Stage {
        public Recovery_Incident__c inc;
        public Recovery_Incident__c incUpdate;
        public NxOpsAgentContext ctx;
        public String nextStage;
        public String transientError;
        public String haltReason;
        public String haltStatus = 'ESCALATED';
        public Boolean pause = false;
        public Boolean gatherFailed = false;
        public Boolean securityBlocked = false;
        public Integer selfRetryDelay;
        public List<Audit_Event__c> audits = new List<Audit_Event__c>();

        public void init(Recovery_Incident__c incident) {
            inc = incident;
            incUpdate = new Recovery_Incident__c(Id = incident.Id);
            ctx = new NxOpsAgentContext(incident);
            nextStage = incident.Stage__c;
        }

        public abstract void gather();
        public abstract void apply();

        public virtual void onGatherFailure() {
        }

        public void audit(String category, String action, String message, Object details) {
            audits.add(NxOpsAudit.build(inc.Id, category, action, message, details));
        }

        protected Integer round() {
            return nz(inc.Replan_Count__c);
        }
    }

    public class HaltStage extends Stage {
        private String reason;

        public HaltStage(String reason) {
            this.reason = reason;
        }

        public override void gather() {
        }

        public override void apply() {
            haltReason = reason;
        }
    }

    /** Agent 0 (classification): impact analysis, severity and context-aware routing. */
    public class ClassifyStage extends Stage {
        private Boolean noImpact = false;
        private Map<String, Object> classification;
        private Delivery_Commitment__c commitment;
        private Decimal shortfall;
        private Decimal revenueAtRisk;
        private String productId;
        private NxOpsAgentResult result;

        public override void gather() {
            result = new NxOpsAgentResult('ORCHESTRATOR');
            result.startedAt = System.now();
            if (inc.Incident_Type__c != 'SUPPLIER_DELAY') {
                haltReason = 'Incident type ' + inc.Incident_Type__c + ' is not automated in this release; routed to a human.';
                return;
            }
            Map<String, Object> res = ctx.client.get(NxOpsEnterpriseClient.ERP, '/v1/purchase-orders/'
                + EncodingUtil.urlEncode(inc.Purchase_Order_Id__c, 'UTF-8') + '/impacted-orders', null);
            List<Object> impacted = NxOpsJson.arr(res.get('impacted_orders'));
            if (impacted.isEmpty()) {
                noImpact = true;
                return;
            }
            Map<String, Object> primary;
            Decimal best = -1;
            List<String> orderIds = new List<String>();
            for (Object o : impacted) {
                Map<String, Object> m = NxOpsJson.obj(o);
                orderIds.add(NxOpsJson.str(m, 'order_id'));
                Decimal exposure = NxOpsJson.dec(m, 'dependent_qty') * NxOpsJson.dec(m, 'unit_price');
                if (exposure > best) {
                    best = exposure;
                    primary = m;
                }
            }
            String erpOrder = NxOpsJson.str(primary, 'order_id');
            List<Delivery_Commitment__c> dcs = [
                SELECT Id, Account__c, Order__c, Service_Tier__c, Max_Delay_Days__c, Promised_Date__c
                FROM Delivery_Commitment__c WHERE ERP_Order_Id__c = :erpOrder LIMIT 1
            ];
            commitment = dcs.isEmpty() ? null : dcs[0];
            shortfall = NxOpsJson.dec(primary, 'dependent_qty');
            revenueAtRisk = (shortfall * NxOpsJson.dec(primary, 'unit_price')).setScale(2);
            Integer delayDays = (inc.Expected_Date__c != null && inc.Revised_Date__c != null)
                ? inc.Expected_Date__c.daysBetween(inc.Revised_Date__c) : 0;
            String tier = commitment == null ? 'STANDARD' : commitment.Service_Tier__c;
            productId = String.isBlank(inc.Product_Id__c) ? NxOpsJson.str(primary, 'product_id') : inc.Product_Id__c;
            classification = new Map<String, Object>{
                'incident_id' => inc.Name,
                'incident_type' => inc.Incident_Type__c,
                'severity' => NxOpsRouter.severity(revenueAtRisk, delayDays, tier),
                'affected_order_ids' => orderIds,
                'primary_order_id' => erpOrder,
                'required_agents' => NxOpsRouter.requiredAgents(inc.Incident_Type__c),
                'investigation_groups' => NxOpsRouter.investigationGroups(inc.Incident_Type__c),
                'execution_mode' => 'INVESTIGATION',
                'approval_required' => null,
                'approval_determined_by' => 'NxOpsApprovalPolicy after planning',
                'ship_from_warehouse_id' => NxOpsJson.str(primary, 'ship_from_warehouse_id'),
                'product_id' => productId,
                'component_id' => NxOpsJson.str(primary, 'component_id'),
                'ordered_qty' => primary.get('ordered_qty'),
                'allocated_qty' => primary.get('allocated_qty'),
                'unit_price' => primary.get('unit_price'),
                'unit_standard_cost' => primary.get('unit_standard_cost'),
                'production_lead_days' => primary.get('production_lead_days'),
                'supply_delay_days' => delayDays,
                'customer_service_tier' => tier,
                'customer_commitment_found' => commitment != null,
                'routing_rules_version' => NxOpsRouter.VERSION
            };
            result.output = classification;
            result.input = new Map<String, Object>{ 'purchase_order_id' => inc.Purchase_Order_Id__c,
                'event_id' => inc.Source_Event_Id__c };
            result.toolCalls = ctx.client.calls;
        }

        public override void apply() {
            result.completedAt = System.now();
            if (noImpact) {
                result.summary = 'No open customer order depends on ' + inc.Purchase_Order_Id__c + '.';
                insert NxOpsOrchestrator.toTask(inc.Id, result, 'CLASSIFY', round(), 'G0', 0);
                incUpdate.Resolution_Summary__c = result.summary + ' Closed without action.';
                incUpdate.Resolved_At__c = System.now();
                incUpdate.Dedupe_Key__c = null;
                nextStage = 'DONE';
                audit('ROUTING', 'NO_CUSTOMER_IMPACT', result.summary, null);
                return;
            }
            if (haltReason != null) {
                return;
            }
            result.summary = 'Severity ' + classification.get('severity') + '; ' + shortfall.intValue() + ' units short on '
                + classification.get('primary_order_id') + '; routing to ' + String.join(NxOpsRouter.requiredAgents(inc.Incident_Type__c), ', ') + '.';
            insert NxOpsOrchestrator.toTask(inc.Id, result, 'CLASSIFY', round(), 'G0', 0);
            incUpdate.Context_JSON__c = JSON.serialize(classification);
            incUpdate.Severity__c = (String) classification.get('severity');
            incUpdate.ERP_Order_Id__c = (String) classification.get('primary_order_id');
            incUpdate.Product_Id__c = productId;
            incUpdate.Shortfall_Qty__c = shortfall;
            incUpdate.Revenue_At_Risk__c = revenueAtRisk;
            incUpdate.Required_Agents__c = String.join(NxOpsRouter.requiredAgents(inc.Incident_Type__c), ';');
            if (commitment != null) {
                incUpdate.Delivery_Commitment__c = commitment.Id;
                incUpdate.Customer__c = commitment.Account__c;
                incUpdate.Affected_Order__c = commitment.Order__c;
                if (commitment.Promised_Date__c != null) {
                    incUpdate.Resolution_Deadline__c = Datetime.newInstance(commitment.Promised_Date__c, Time.newInstance(0, 0, 0, 0));
                }
            }
            nextStage = 'INVESTIGATE';
            audit('ROUTING', 'INCIDENT_CLASSIFIED', result.summary, classification);
        }
    }

    /** Fan-out to specialist agents in dependency groups, with deterministic conditional skips. */
    public class InvestigateStage extends Stage {
        private List<NxOpsAgentResult> results = new List<NxOpsAgentResult>();
        private Map<String, Agent_Task__c> existing = new Map<String, Agent_Task__c>();
        private Map<String, String> groupOf = new Map<String, String>();
        private Map<String, Integer> seqOf = new Map<String, Integer>();

        public override void gather() {
            for (Agent_Task__c t : NxOpsOrchestrator.tasksFor(inc.Id, 'INVESTIGATE', round())) {
                existing.put(t.Agent_Type__c, t);
                if (t.Task_Status__c == 'COMPLETED') {
                    ctx.findings.put(t.Agent_Type__c, NxOpsJson.parse(t.Output_Payload__c));
                }
            }
            List<List<String>> groups = NxOpsRouter.investigationGroups(inc.Incident_Type__c);
            Integer seq = 0;
            for (Integer g = 0; g < groups.size(); g++) {
                Boolean groupFailed = false;
                for (String agent : groups[g]) {
                    seq++;
                    groupOf.put(agent, 'G' + (g + 1));
                    seqOf.put(agent, seq);
                    Agent_Task__c prior = existing.get(agent);
                    if (prior != null && (prior.Task_Status__c == 'COMPLETED' || prior.Task_Status__c == 'SKIPPED')) {
                        continue; // completed in an earlier attempt of this round: reuse, do not re-run
                    }
                    String reason = NxOpsRouter.skipReason(agent, ctx);
                    NxOpsAgentResult r = reason != null
                        ? NxOpsAgentResult.skipped(agent, reason)
                        : NxOpsAgentResult.execute(NxOpsRouter.agentFor(agent), ctx);
                    results.add(r);
                    if (r.status == 'COMPLETED') {
                        ctx.findings.put(agent, r.output);
                    } else if (r.status == 'FAILED') {
                        groupFailed = true;
                        if (r.transientError) {
                            transientError = agent + ' ' + r.errorCode + ': ' + r.errorMessage;
                        } else {
                            haltReason = agent + ' agent failed permanently: ' + r.errorCode + ' ' + r.errorMessage;
                        }
                    }
                }
                if (groupFailed) {
                    break; // later groups depend on earlier ones
                }
            }
        }

        public override void apply() {
            List<Agent_Task__c> inserts = new List<Agent_Task__c>();
            List<Agent_Task__c> updates = new List<Agent_Task__c>();
            for (NxOpsAgentResult r : results) {
                Agent_Task__c t = NxOpsOrchestrator.toTask(inc.Id, r, 'INVESTIGATE', round(), groupOf.get(r.agentType), seqOf.get(r.agentType));
                Agent_Task__c prior = existing.get(r.agentType);
                if (prior != null) {
                    Agent_Task__c u = stripMasterDetail(t);
                    u.Id = prior.Id;
                    u.Retry_Count__c = nz(prior.Retry_Count__c) + 1;
                    updates.add(u);
                } else {
                    inserts.add(t);
                }
                String action = r.status == 'COMPLETED' ? 'AGENT_COMPLETED' : (r.status == 'SKIPPED' ? 'AGENT_SKIPPED' : 'AGENT_FAILED');
                audit('AGENT', action, r.agentType + ': ' + r.summary,
                    new Map<String, Object>{ 'group' => groupOf.get(r.agentType), 'tool_calls' => r.toolCalls, 'duration_ms' => r.durationMs });
            }
            insert inserts;
            update updates;
            if (transientError == null && haltReason == null) {
                nextStage = 'PLAN';
            }
        }
    }

    /** Deterministic optimization: engine proposes, Salesforce persists a versioned, hashed plan. */
    public class PlanStage extends Stage {
        private NxOpsStrategyService.Result result;
        private Integer version;

        public override void gather() {
            NxOpsOrchestrator.loadFindings(ctx, inc.Id, round());
            AggregateResult ar = [SELECT MAX(Plan_Version__c) v FROM Recovery_Plan__c WHERE Incident__c = :inc.Id];
            Decimal maxV = (Decimal) ar.get('v');
            version = (maxV == null ? 0 : maxV.intValue()) + 1;
            result = NxOpsStrategyService.plan(ctx, version, Date.today());
            if (result.failure != null) {
                haltReason = result.failure;
            }
        }

        public override void apply() {
            if (result.plan == null) {
                return;
            }
            List<Recovery_Plan__c> old = [
                SELECT Id FROM Recovery_Plan__c WHERE Incident__c = :inc.Id
                AND Status__c IN ('DRAFT', 'PENDING_APPROVAL', 'CHANGES_REQUESTED', 'BLOCKED')
            ];
            for (Recovery_Plan__c p : old) {
                p.Status__c = 'SUPERSEDED';
            }
            update old;
            insert result.plan;
            for (Recovery_Strategy_Option__c o : result.options) {
                o.Recovery_Plan__c = result.plan.Id;
            }
            insert result.options;
            incUpdate.Active_Plan__c = result.plan.Id;
            nextStage = 'VALIDATE';
            audit('PLAN', 'PLAN_PROPOSED', 'v' + version + ' ' + result.plan.Strategy_Code__c + ' cost $'
                + result.plan.Estimated_Cost__c.format() + ', ETA ' + result.plan.Estimated_Delivery_Date__c,
                new Map<String, Object>{ 'engine_version' => result.plan.Engine_Version__c,
                    'engine_input_hash' => result.plan.Engine_Input_Hash__c, 'plan_hash' => result.plan.Plan_Hash__c,
                    'feasible_count' => result.engineResponse.get('feasible_count'),
                    'candidates' => result.options.size() });
        }
    }

    /** Finance + Compliance validation, then the deterministic approval gate. */
    public class ValidateStage extends Stage {
        private Recovery_Plan__c plan;
        private NxOpsAgentResult fin;
        private NxOpsAgentResult comp;
        private NxOpsApprovalPolicy.Decision decision;

        public override void gather() {
            plan = NxOpsOrchestrator.loadPlan(inc.Active_Plan__c);
            ctx.plan = plan;
            NxOpsOrchestrator.loadFindings(ctx, inc.Id, round());
            fin = NxOpsAgentResult.execute(new NxOpsFinanceAgent(), ctx);
            comp = NxOpsAgentResult.execute(new NxOpsComplianceAgent(), ctx);
            decision = NxOpsApprovalPolicy.evaluate(plan,
                NxOpsJson.bool(comp.output, 'supplier_substitution'), NxOpsJson.bool(comp.output, 'commitment_change'));
        }

        public override void apply() {
            insert new List<Agent_Task__c>{
                NxOpsOrchestrator.toTask(inc.Id, fin, 'VALIDATE', round(), 'V1', 10),
                NxOpsOrchestrator.toTask(inc.Id, comp, 'VALIDATE', round(), 'V1', 11)
            };
            Boolean finOk = NxOpsJson.bool(fin.output, 'verified');
            String compStatus = NxOpsJson.str(comp.output, 'status');
            Recovery_Plan__c upd = new Recovery_Plan__c(Id = plan.Id,
                Approval_Tier__c = decision.tier,
                Approval_Required__c = decision.approvalRequired,
                Approval_Reasons__c = NxOpsJson.truncate(String.join(decision.reasons, ';'), 255),
                Compliance_Status__c = compStatus,
                Compliance_Findings__c = NxOpsJson.truncate(JSON.serialize(comp.output.get('findings')), 32000),
                Finance_Verified__c = finOk);
            if (!finOk || compStatus != 'PASS') {
                upd.Status__c = 'BLOCKED';
                update upd;
                haltReason = 'Validation failed (finance verified=' + finOk + ', compliance=' + compStatus + '); human review required.';
                audit('PLAN', 'PLAN_BLOCKED', haltReason, new Map<String, Object>{ 'finance' => fin.output.get('issues') });
                return;
            }
            if (decision.approvalRequired) {
                upd.Status__c = 'PENDING_APPROVAL';
                upd.Approval_Status__c = 'PENDING';
                update upd;
                incUpdate.Approval_Required__c = true;
                nextStage = 'AWAIT_APPROVAL';
                pause = true;
                audit('APPROVAL', 'APPROVAL_REQUESTED', 'Tier ' + decision.tier + ' approval required: ' + String.join(decision.reasons, ', '),
                    new Map<String, Object>{ 'plan_version' => plan.Plan_Version__c, 'plan_hash' => plan.Plan_Hash__c });
                return;
            }
            upd.Status__c = 'APPROVED';
            upd.Approval_Status__c = 'APPROVED';
            update upd;
            insert new Plan_Approval__c(Recovery_Plan__c = plan.Id, Decision__c = 'APPROVED', Auto_Approved__c = true,
                Comments__c = 'Auto-approved: within AUTO tier and no approval triggers.', Plan_Version__c = plan.Plan_Version__c,
                Plan_Hash__c = plan.Plan_Hash__c, Approval_Tier__c = 'AUTO', Decided_At__c = System.now(), Valid__c = true);
            insert NxOpsExecutionAgent.buildLogs(plan);
            nextStage = 'EXECUTE';
            audit('APPROVAL', 'AUTO_APPROVED', 'Plan v' + plan.Plan_Version__c + ' auto-approved under tier AUTO.', null);
        }
    }

    /** Authorized execution through the allowlisted Execution Agent. */
    public class ExecuteStage extends Stage {
        private Recovery_Plan__c plan;
        private List<Execution_Log__c> logs = new List<Execution_Log__c>();
        private Execution_Log__c transientFail;
        private Execution_Log__c permanentFail;
        private Integer externalCalls = 0;

        public override void gather() {
            plan = NxOpsOrchestrator.loadPlan(inc.Active_Plan__c);
            List<Plan_Approval__c> approvals = [
                SELECT Id, Decision__c, Valid__c, Plan_Version__c, Plan_Hash__c FROM Plan_Approval__c
                WHERE Recovery_Plan__c = :plan.Id
            ];
            NxOpsExecutionAgent.assertAuthorized(plan, inc, approvals);
            Integer maxAttempts = NxOpsSettings.intValue('Max_Execution_Attempts', 3);
            logs = NxOpsOrchestrator.logsFor(plan.Id);
            for (Execution_Log__c log : logs) {
                if (log.Execution_Status__c != 'PENDING' && log.Execution_Status__c != 'FAILED_TRANSIENT') {
                    continue; // idempotent re-entry: completed actions are never re-sent
                }
                if (log.Action_Type__c == 'CREATE_CASE') {
                    continue; // Salesforce-internal; performed in apply() once external actions succeeded
                }
                NxOpsExecutionAgent.executeExternal(log, ctx.client, maxAttempts, inc.Name);
                if (log.Execution_Status__c == 'FAILED_TRANSIENT') {
                    transientFail = log;
                    break;
                }
                if (log.Execution_Status__c == 'FAILED_PERMANENT') {
                    permanentFail = log;
                    break;
                }
            }
            externalCalls = ctx.client.calls;
        }

        public override void onGatherFailure() {
            if (securityBlocked && plan != null) {
                update new Recovery_Plan__c(Id = plan.Id, Status__c = 'BLOCKED', Approval_Status__c = 'INVALIDATED');
            }
        }

        public override void apply() {
            List<Case> cases = new List<Case>();
            Map<Integer, Execution_Log__c> caseLogs = new Map<Integer, Execution_Log__c>();
            if (transientFail == null && permanentFail == null) {
                for (Execution_Log__c log : logs) {
                    if (log.Action_Type__c == 'CREATE_CASE' && log.Execution_Status__c == 'PENDING') {
                        caseLogs.put(cases.size(), log);
                        cases.add(NxOpsExecutionAgent.buildCase(log, inc, plan));
                    }
                }
                insert cases;
                for (Integer i : caseLogs.keySet()) {
                    Execution_Log__c log = caseLogs.get(i);
                    log.Execution_Status__c = 'SUCCEEDED';
                    log.Attempt_Count__c = nz(log.Attempt_Count__c) + 1;
                    log.External_Reference__c = cases[i].Id;
                    log.Executed_At__c = System.now();
                    log.Response_Summary__c = 'Case created for account team follow-up (no external message sent).';
                }
            }
            update logs;
            for (Execution_Log__c log : logs) {
                if (log.Partial_Success_Detected__c && log.Execution_Status__c == 'SUCCEEDED') {
                    audit('EXECUTION', 'PARTIAL_SUCCESS_DETECTED', log.Action_Type__c + ' had committed on a prior attempt ('
                        + log.External_Reference__c + '); not re-sent.', new Map<String, Object>{ 'idempotency_key' => log.Idempotency_Key__c });
                }
            }
            NxOpsAgentResult r = new NxOpsAgentResult('EXECUTION');
            r.startedAt = System.now();
            r.completedAt = r.startedAt;
            r.toolCalls = externalCalls;
            r.output = new Map<String, Object>{ 'plan_version' => plan.Plan_Version__c, 'actions' => summarize(logs) };
            Agent_Task__c task = NxOpsOrchestrator.toTask(inc.Id, r, 'EXECUTE', round(), 'X', 20);
            task.Task_Key__c = null; // multiple execution passes are expected
            if (transientFail != null) {
                Integer attempt = nz(transientFail.Attempt_Count__c);
                selfRetryDelay = Math.min(10, (Integer) Math.pow(2, attempt));
                task.Task_Status__c = 'FAILED';
                task.Error_Code__c = transientFail.Error_Code__c;
                task.Summary__c = transientFail.Action_Type__c + ' transient failure (attempt ' + attempt + '); retry in ' + selfRetryDelay + ' min.';
                insert task;
                update new Recovery_Plan__c(Id = plan.Id, Status__c = 'EXECUTING');
                audit('EXECUTION', 'ACTION_RETRY_SCHEDULED', task.Summary__c, new Map<String, Object>{
                    'idempotency_key' => transientFail.Idempotency_Key__c, 'error' => transientFail.Error_Details__c });
                return;
            }
            if (permanentFail != null) {
                task.Task_Status__c = 'FAILED';
                task.Error_Code__c = permanentFail.Error_Code__c;
                task.Summary__c = permanentFail.Action_Type__c + ' failed permanently: ' + permanentFail.Error_Code__c;
                insert task;
                compensateAndReplan();
                return;
            }
            task.Summary__c = 'All ' + logs.size() + ' allowlisted action(s) executed; verifying outcomes.';
            insert task;
            update new Recovery_Plan__c(Id = plan.Id, Status__c = 'EXECUTING');
            nextStage = 'VERIFY';
            audit('EXECUTION', 'ACTIONS_EXECUTED', task.Summary__c, r.output);
        }

        /**
         * Compensation policy for partial execution: completed inventory transfers and purchase orders
         * are RETAINED (they still reduce the shortfall and cancelling would only re-create the gap);
         * the remaining shortfall is re-investigated with fresh data and a NEW plan version is
         * produced, which requires a new approval. Cancellation is available via
         * NxOpsExecutionAgent.compensate() when an incident is abandoned.
         */
        private void compensateAndReplan() {
            Decimal covered = 0;
            List<String> retained = new List<String>();
            for (Execution_Log__c log : logs) {
                if (log.Execution_Status__c == 'SUCCEEDED' &&
                    (log.Action_Type__c == 'TRANSFER_INVENTORY' || log.Action_Type__c == 'CREATE_PURCHASE_ORDER')) {
                    covered += NxOpsJson.dec(NxOpsJson.parse(log.Request_JSON__c), 'quantity');
                    retained.add(log.Action_Type__c + ':' + log.External_Reference__c);
                }
            }
            update new Recovery_Plan__c(Id = plan.Id, Status__c = 'FAILED');
            Decimal remaining = nzd(inc.Shortfall_Qty__c) - covered;
            audit('EXECUTION', 'COMPENSATION_DECISION', 'Retained ' + retained.size() + ' completed action(s) covering '
                + covered.intValue() + ' units; remaining shortfall ' + remaining.intValue() + '.',
                new Map<String, Object>{ 'retained' => retained, 'failed_action' => permanentFail.Action_Type__c,
                    'error_code' => permanentFail.Error_Code__c });
            Integer replans = nz(inc.Replan_Count__c);
            if (replans >= NxOpsSettings.intValue('Max_Replans', 2)) {
                haltReason = 'Execution failed and replan limit (' + replans + ') reached: ' + permanentFail.Error_Code__c;
                return;
            }
            incUpdate.Replan_Count__c = replans + 1;
            incUpdate.Shortfall_Qty__c = remaining;
            nextStage = 'INVESTIGATE';
            audit('PLAN', 'REPLAN_STARTED', 'Replan ' + (replans + 1) + ': refreshing inventory, supplier and logistics data.', null);
        }
    }

    /** Verifies each executed action against the system of record before closing. */
    public class VerifyStage extends Stage {
        private Recovery_Plan__c plan;
        private List<Execution_Log__c> logs;

        public override void gather() {
            plan = NxOpsOrchestrator.loadPlan(inc.Active_Plan__c);
            logs = NxOpsOrchestrator.logsFor(plan.Id);
            for (Execution_Log__c log : logs) {
                if (log.Execution_Status__c == 'SUCCEEDED') {
                    NxOpsExecutionAgent.verify(log, ctx.client);
                }
            }
        }

        public override void apply() {
            update logs;
            List<String> failed = new List<String>();
            List<String> done = new List<String>();
            for (Execution_Log__c log : logs) {
                if (log.Execution_Status__c == 'VERIFIED') {
                    done.add(log.Action_Type__c + (log.External_Reference__c == null ? '' : ' ' + log.External_Reference__c));
                } else {
                    failed.add(log.Action_Type__c + ' (' + log.Execution_Status__c + ')');
                }
            }
            NxOpsAgentResult r = new NxOpsAgentResult('EXECUTION');
            r.startedAt = System.now();
            r.completedAt = r.startedAt;
            r.toolCalls = ctx.client.calls;
            r.output = new Map<String, Object>{ 'verified' => done, 'not_verified' => failed };
            r.summary = 'Verification: ' + done.size() + ' verified, ' + failed.size() + ' not verified.';
            Agent_Task__c task = NxOpsOrchestrator.toTask(inc.Id, r, 'VERIFY', round(), 'X', 30);
            task.Task_Key__c = null;
            if (!failed.isEmpty()) {
                task.Task_Status__c = 'FAILED';
                insert task;
                haltReason = 'Outcome verification failed: ' + String.join(failed, ', ');
                return;
            }
            insert task;
            update new Recovery_Plan__c(Id = plan.Id, Status__c = 'EXECUTED');
            if (inc.Delivery_Commitment__c != null) {
                update new Delivery_Commitment__c(Id = inc.Delivery_Commitment__c,
                    Status__c = nz(plan.Delay_Days__c) > 0 ? 'AT_RISK' : 'ACTIVE');
            }
            incUpdate.Resolved_At__c = System.now();
            incUpdate.Dedupe_Key__c = null;
            incUpdate.Resolution_Summary__c = 'Recovered with ' + plan.Strategy_Code__c + ' (plan v' + plan.Plan_Version__c
                + ', cost $' + plan.Estimated_Cost__c.format() + ', ETA ' + plan.Estimated_Delivery_Date__c + ', margin '
                + plan.Original_Margin_Pct__c + '% -> ' + plan.Revised_Margin_Pct__c + '%). Verified: ' + String.join(done, '; ') + '.';
            nextStage = 'DONE';
            audit('EXECUTION', 'OUTCOME_VERIFIED', r.summary, r.output);
        }
    }

    // ------------------------------------------------------------------------------------------ helpers
    public static Recovery_Incident__c loadIncident(Id incidentId) {
        return [
            SELECT Id, Name, Incident_Type__c, Severity__c, Status__c, Stage__c, Stage_Attempt__c, Step_Count__c,
                State_Version__c, Replan_Count__c, Source_Event_Id__c, Dedupe_Key__c, Supplier_Id__c, Purchase_Order_Id__c,
                Product_Id__c, ERP_Order_Id__c, Expected_Date__c, Revised_Date__c, Affected_Order__c, Customer__c,
                Delivery_Commitment__c, Active_Plan__c, Shortfall_Qty__c, Revenue_At_Risk__c, Required_Agents__c,
                Excluded_Strategies__c, Context_JSON__c, Detected_At__c
            FROM Recovery_Incident__c WHERE Id = :incidentId
        ];
    }

    public static Recovery_Plan__c loadPlan(Id planId) {
        if (planId == null) {
            throw new NxOpsSecurityException('Incident has no active plan.');
        }
        return [
            SELECT Id, Name, Incident__c, Plan_Version__c, Status__c, Strategy_Code__c, Strategy_Type__c, Estimated_Cost__c,
                Estimated_Delivery_Date__c, Delay_Days__c, Original_Margin_Pct__c, Revised_Margin_Pct__c, Revenue_At_Risk__c,
                Risk_Level__c, Risk_Pct__c, Approval_Tier__c, Approval_Required__c, Approval_Reasons__c, Approval_Status__c,
                Plan_Hash__c, Actions_JSON__c, Engine_Version__c, Engine_Input_Hash__c, Compliance_Status__c, Finance_Verified__c
            FROM Recovery_Plan__c WHERE Id = :planId
        ];
    }

    public static List<Agent_Task__c> tasksFor(Id incidentId, String stage, Integer round) {
        return [
            SELECT Id, Agent_Type__c, Task_Status__c, Output_Payload__c, Retry_Count__c
            FROM Agent_Task__c WHERE Incident__c = :incidentId AND Stage__c = :stage AND Round__c = :round
        ];
    }

    public static void loadFindings(NxOpsAgentContext ctx, Id incidentId, Integer round) {
        for (Agent_Task__c t : tasksFor(incidentId, 'INVESTIGATE', round)) {
            if (t.Task_Status__c == 'COMPLETED') {
                ctx.findings.put(t.Agent_Type__c, NxOpsJson.parse(t.Output_Payload__c));
            }
        }
    }

    public static List<Execution_Log__c> logsFor(Id planId) {
        return [
            SELECT Id, Incident__c, Recovery_Plan__c, Action_Type__c, Sequence__c, Idempotency_Key__c, Execution_Status__c,
                Attempt_Count__c, External_Reference__c, Request_JSON__c, Response_Summary__c, Error_Code__c, Error_Details__c,
                Executed_At__c, Verified_At__c, Partial_Success_Detected__c
            FROM Execution_Log__c WHERE Recovery_Plan__c = :planId ORDER BY Sequence__c
        ];
    }

    public static Agent_Task__c toTask(Id incidentId, NxOpsAgentResult r, String stage, Integer round, String grp, Integer seq) {
        return new Agent_Task__c(
            Incident__c = incidentId,
            Agent_Type__c = r.agentType,
            Stage__c = stage,
            Round__c = round,
            Task_Status__c = r.status,
            Task_Key__c = incidentId + '|' + stage + '|' + r.agentType + '|' + round,
            Parallel_Group__c = grp,
            Sequence__c = seq,
            Input_Payload__c = NxOpsJson.truncate(JSON.serialize(r.input), 131000),
            Output_Payload__c = NxOpsJson.truncate(JSON.serialize(r.output), 131000),
            Summary__c = NxOpsJson.truncate(r.summary, 255),
            Skip_Reason__c = NxOpsJson.truncate(r.skipReason, 255),
            Started_At__c = r.startedAt,
            Completed_At__c = r.completedAt,
            Duration_Ms__c = r.durationMs,
            Tool_Calls__c = r.toolCalls,
            Retry_Count__c = 0,
            Error_Code__c = NxOpsJson.truncate(r.errorCode, 80),
            Error_Message__c = r.errorMessage
        );
    }

    private static Agent_Task__c stripMasterDetail(Agent_Task__c t) {
        Map<String, Object> fields = t.getPopulatedFieldsAsMap().clone();
        fields.remove('Incident__c');
        fields.remove('Task_Key__c');
        Agent_Task__c out = new Agent_Task__c();
        for (String f : fields.keySet()) {
            if (f != 'Id') {
                out.put(f, fields.get(f));
            }
        }
        return out;
    }

    private static List<Object> summarize(List<Execution_Log__c> logs) {
        List<Object> out = new List<Object>();
        for (Execution_Log__c l : logs) {
            out.add(new Map<String, Object>{ 'seq' => l.Sequence__c, 'type' => l.Action_Type__c, 'status' => l.Execution_Status__c,
                'attempts' => l.Attempt_Count__c, 'ref' => l.External_Reference__c, 'error' => l.Error_Code__c });
        }
        return out;
    }

    public static Integer nz(Decimal d) {
        return d == null ? 0 : d.intValue();
    }

    public static Decimal nzd(Decimal d) {
        return d == null ? 0 : d;
    }
}
