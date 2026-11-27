/**
 * Enterprise Execution Agent: the ONLY component that changes external business state.
 *  - strict action allowlist; request bodies are rebuilt from allowlisted fields (no pass-through)
 *  - execution requires an approval bound to the exact plan version and content hash
 *  - stable idempotency key per (plan, version, action); retries look up prior commits first
 *  - transient vs permanent failures are classified; attempts are bounded
 */
public inherited sharing class NxOpsExecutionAgent {
    public static final Set<String> ALLOWED_ACTIONS = new Set<String>{
        'TRANSFER_INVENTORY', 'CREATE_PURCHASE_ORDER', 'CREATE_CASE', 'ACCEPT_DELAY'
    };

    public static List<Execution_Log__c> buildLogs(Recovery_Plan__c plan) {
        List<Execution_Log__c> logs = new List<Execution_Log__c>();
        for (Object o : (List<Object>) JSON.deserializeUntyped(plan.Actions_JSON__c)) {
            Map<String, Object> a = NxOpsJson.obj(o);
            String type = NxOpsJson.str(a, 'action_type');
            if (!ALLOWED_ACTIONS.contains(type)) {
                throw new NxOpsSecurityException('Action not on the execution allowlist: ' + type);
            }
            Integer seq = NxOpsJson.intVal(a, 'seq');
            logs.add(new Execution_Log__c(
                Incident__c = plan.Incident__c,
                Recovery_Plan__c = plan.Id,
                Action_Type__c = type,
                Sequence__c = seq,
                Idempotency_Key__c = NxOpsPlanHasher.idempotencyKey(plan.Id, plan.Plan_Version__c.intValue(), seq, type),
                Execution_Status__c = 'PENDING',
                Attempt_Count__c = 0,
                Request_JSON__c = JSON.serialize(a.get('params'))
            ));
        }
        return logs;
    }

    public static void assertAuthorized(Recovery_Plan__c plan, Recovery_Incident__c inc, List<Plan_Approval__c> approvals) {
        if (inc.Active_Plan__c != plan.Id) {
            throw new NxOpsSecurityException('Plan ' + plan.Name + ' is not the active plan for the incident.');
        }
        if (plan.Status__c != 'APPROVED' && plan.Status__c != 'EXECUTING') {
            throw new NxOpsSecurityException('Plan status ' + plan.Status__c + ' does not permit execution.');
        }
        if (plan.Approval_Status__c != 'APPROVED') {
            throw new NxOpsSecurityException('Plan approval status is ' + plan.Approval_Status__c + '.');
        }
        String current = NxOpsPlanHasher.hash(plan);
        if (current != plan.Plan_Hash__c) {
            throw new NxOpsSecurityException('Plan content changed after it was hashed; approval no longer applies.');
        }
        for (Plan_Approval__c a : approvals) {
            if (a.Decision__c == 'APPROVED' && a.Valid__c && a.Plan_Version__c == plan.Plan_Version__c && a.Plan_Hash__c == current) {
                return;
            }
        }
        throw new NxOpsSecurityException('No valid approval is bound to plan v' + plan.Plan_Version__c + ' with hash ' + current.left(12) + '.');
    }

    /** Executes one external action, mutating the log in memory (caller commits). */
    public static void executeExternal(Execution_Log__c log, NxOpsEnterpriseClient client, Integer maxAttempts, String reference) {
        Integer attempt = (log.Attempt_Count__c == null ? 0 : log.Attempt_Count__c.intValue()) + 1;
        log.Attempt_Count__c = attempt;
        String type = log.Action_Type__c;
        Map<String, Object> p = NxOpsJson.parse(log.Request_JSON__c);
        try {
            if (type == 'ACCEPT_DELAY') {
                succeed(log, null, 'Delay accepted on ' + NxOpsJson.str(p, 'po_id') + '; no external call.');
                return;
            }
            String path = type == 'TRANSFER_INVENTORY' ? '/v1/inventory/transfers' : '/v1/purchase-orders';
            String entity = type == 'TRANSFER_INVENTORY' ? 'transfer' : 'purchase_order';
            String idField = type == 'TRANSFER_INVENTORY' ? 'transfer_id' : 'po_id';
            if (attempt > 1) {
                // The previous attempt may have committed before its response was lost.
                Map<String, Object> found = NxOpsJson.obj(client.get(NxOpsEnterpriseClient.ERP, path,
                    new Map<String, String>{ 'idempotency_key' => log.Idempotency_Key__c }).get(entity));
                if (!found.isEmpty()) {
                    log.Partial_Success_Detected__c = true;
                    succeed(log, NxOpsJson.str(found, idField), 'Committed by a prior attempt; detected by idempotency-key lookup.');
                    return;
                }
            }
            Map<String, Object> body;
            if (type == 'TRANSFER_INVENTORY') {
                body = new Map<String, Object>{
                    'product_id' => p.get('product_id'), 'from_warehouse_id' => p.get('from_warehouse_id'),
                    'to_warehouse_id' => p.get('to_warehouse_id'), 'quantity' => p.get('quantity'), 'reference' => reference };
            } else {
                body = new Map<String, Object>{
                    'supplier_id' => p.get('supplier_id'), 'component_id' => p.get('component_id'), 'quantity' => p.get('quantity'),
                    'deliver_to_warehouse_id' => p.get('deliver_to_warehouse_id'), 'expedite' => p.get('expedite'), 'reference' => reference };
            }
            Map<String, Object> res = NxOpsJson.obj(client.post(NxOpsEnterpriseClient.ERP, path, body, log.Idempotency_Key__c).get(entity));
            succeed(log, NxOpsJson.str(res, idField), type + ' ' + NxOpsJson.str(res, 'status') + ' qty ' + res.get('quantity'));
        } catch (NxOpsIntegrationException e) {
            log.Error_Code__c = NxOpsJson.truncate(e.errorCode, 80);
            log.Error_Details__c = NxOpsJson.truncate(e.getMessage(), 255);
            log.Execution_Status__c = (e.isTransient && attempt < maxAttempts) ? 'FAILED_TRANSIENT' : 'FAILED_PERMANENT';
        }
    }

    private static void succeed(Execution_Log__c log, String ref, String summary) {
        log.Execution_Status__c = 'SUCCEEDED';
        log.External_Reference__c = ref;
        log.Response_Summary__c = NxOpsJson.truncate(summary, 255);
        log.Executed_At__c = System.now();
        log.Error_Code__c = null;
        log.Error_Details__c = null;
    }

    /** Re-reads the system of record and confirms the action had the intended effect. */
    public static void verify(Execution_Log__c log, NxOpsEnterpriseClient client) {
        String type = log.Action_Type__c;
        Boolean ok = false;
        try {
            if (type == 'ACCEPT_DELAY') {
                ok = true;
            } else if (type == 'CREATE_CASE') {
                ok = [SELECT COUNT() FROM Case WHERE Id = :log.External_Reference__c] == 1;
            } else {
                Map<String, Object> req = NxOpsJson.parse(log.Request_JSON__c);
                Boolean transfer = type == 'TRANSFER_INVENTORY';
                Map<String, Object> ent = NxOpsJson.obj(client.get(NxOpsEnterpriseClient.ERP,
                    (transfer ? '/v1/inventory/transfers/' : '/v1/purchase-orders/') + EncodingUtil.urlEncode(log.External_Reference__c, 'UTF-8'),
                    null).get(transfer ? 'transfer' : 'purchase_order'));
                String expected = transfer ? 'CONFIRMED' : 'SUBMITTED';
                ok = NxOpsJson.str(ent, 'status') == expected
                    && NxOpsJson.intVal(ent, 'quantity') == NxOpsJson.intVal(req, 'quantity');
                log.Response_Summary__c = NxOpsJson.truncate('Verified status=' + NxOpsJson.str(ent, 'status') + ' qty=' + ent.get('quantity'), 255);
            }
        } catch (NxOpsIntegrationException e) {
            log.Error_Code__c = NxOpsJson.truncate(e.errorCode, 80);
            ok = false;
        }
        log.Execution_Status__c = ok ? 'VERIFIED' : 'VERIFICATION_FAILED';
        log.Verified_At__c = ok ? System.now() : null;
    }

    public static Case buildCase(Execution_Log__c log, Recovery_Incident__c inc, Recovery_Plan__c plan) {
        Map<String, Object> p = NxOpsJson.parse(log.Request_JSON__c);
        return new Case(
            AccountId = (Id) p.get('account_id'),
            Subject = NxOpsJson.truncate('Meridian ' + inc.Name + ': supply recovery for ' + inc.ERP_Order_Id__c, 255),
            Description = 'Meridian executed recovery plan v' + plan.Plan_Version__c + ' (' + plan.Strategy_Code__c + ').\n'
                + 'Estimated delivery: ' + plan.Estimated_Delivery_Date__c + ' (delay ' + plan.Delay_Days__c + ' day(s)).\n'
                + 'Account team: confirm the delivery plan with the customer. No customer message has been sent by Meridian.',
            Priority = 'High',
            Origin = 'Web',
            Status = 'New'
        );
    }

    /** Compensation for abandoned incidents: cancels confirmed transfers (POs cannot be auto-cancelled). */
    public static List<Execution_Log__c> compensate(List<Execution_Log__c> logs, NxOpsEnterpriseClient client) {
        List<Execution_Log__c> compensations = new List<Execution_Log__c>();
        for (Execution_Log__c log : logs) {
            if (log.Action_Type__c == 'TRANSFER_INVENTORY' && (log.Execution_Status__c == 'SUCCEEDED' || log.Execution_Status__c == 'VERIFIED')) {
                String key = log.Idempotency_Key__c.left(100) + '-CANCEL';
                Execution_Log__c c = new Execution_Log__c(Incident__c = log.Incident__c, Recovery_Plan__c = log.Recovery_Plan__c,
                    Action_Type__c = 'CANCEL_TRANSFER', Sequence__c = 100 + log.Sequence__c, Idempotency_Key__c = key,
                    Attempt_Count__c = 1, Request_JSON__c = JSON.serialize(new Map<String, Object>{ 'transfer_id' => log.External_Reference__c }));
                try {
                    client.post(NxOpsEnterpriseClient.ERP, '/v1/inventory/transfers/' + EncodingUtil.urlEncode(log.External_Reference__c, 'UTF-8') + '/cancel', null, key);
                    c.Execution_Status__c = 'SUCCEEDED';
                    log.Execution_Status__c = 'COMPENSATED';
                } catch (NxOpsIntegrationException e) {
                    c.Execution_Status__c = e.isTransient ? 'FAILED_TRANSIENT' : 'FAILED_PERMANENT';
                    c.Error_Code__c = e.errorCode;
                }
                compensations.add(c);
            }
        }
        return compensations;
    }
}
