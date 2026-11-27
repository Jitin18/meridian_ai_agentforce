@IsTest
private class NxOpsOrchestratorTest {
    @IsTest
    static void investigationRunsAgentsInDependencyGroups() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('INVESTIGATE');
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.RunResult r = NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('PLAN', r.nextStage);
        System.assert(r.continueChain);
        Map<String, Agent_Task__c> tasks = new Map<String, Agent_Task__c>();
        for (Agent_Task__c t : [SELECT Agent_Type__c, Task_Status__c, Parallel_Group__c, Output_Payload__c, Tool_Calls__c
                                FROM Agent_Task__c WHERE Stage__c = 'INVESTIGATE']) {
            tasks.put(t.Agent_Type__c, t);
        }
        System.assertEquals(new Set<String>{ 'INVENTORY', 'CUSTOMER', 'SUPPLIER', 'LOGISTICS' }, tasks.keySet());
        for (Agent_Task__c t : tasks.values()) {
            System.assertEquals('COMPLETED', t.Task_Status__c, t.Agent_Type__c);
        }
        System.assertEquals('G1', tasks.get('INVENTORY').Parallel_Group__c);
        System.assertEquals('G2', tasks.get('LOGISTICS').Parallel_Group__c);
        Map<String, Object> inv = NxOpsJson.parse(tasks.get('INVENTORY').Output_Payload__c);
        System.assertEquals(7200, NxOpsJson.intVal(inv, 'total_transferable_atp'), '5000 + 2000 + 200');
        System.assertEquals(false, NxOpsJson.bool(inv, 'sufficient'));
        Map<String, Object> cust = NxOpsJson.parse(tasks.get('CUSTOMER').Output_Payload__c);
        System.assertEquals(true, NxOpsJson.bool(cust, 'sla_at_risk'), 'ready 12-24 > promised 12-18');
        System.assertEquals(250000, NxOpsJson.dec(cust, 'order_revenue'));
        System.assertEquals(0, tasks.get('CUSTOMER').Tool_Calls__c, 'customer agent is Salesforce-native: no callouts');
    }

    @IsTest
    static void supplierSkippedWhenInventorySuffices() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('INVESTIGATE');
        update new Recovery_Incident__c(Id = inc.Id, Shortfall_Qty__c = 6000);
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        Agent_Task__c sup = [SELECT Task_Status__c, Skip_Reason__c FROM Agent_Task__c WHERE Agent_Type__c = 'SUPPLIER'];
        System.assertEquals('SKIPPED', sup.Task_Status__c);
        System.assert(sup.Skip_Reason__c.contains('covers the shortfall'));
        System.assertEquals(0, NxOpsEnterpriseMock.count('GET /v1/suppliers/alternates'), 'no supplier call made');
    }

    @IsTest
    static void transientFailureSchedulesBoundedRetryAndReusesCompletedWork() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('INVESTIGATE');
        NxOpsEnterpriseMock.install();
        NxOpsEnterpriseMock.faults.put('get_alternates', 'TRANSIENT');
        Test.startTest();
        NxOpsOrchestrator.RunResult r = NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Stage_Attempt__c, Last_Error__c FROM Recovery_Incident__c WHERE Id = :inc.Id];
        System.assertEquals('INVESTIGATE', inc.Stage__c, 'stays in stage for retry');
        System.assertEquals(1, inc.Stage_Attempt__c);
        System.assertEquals(2, r.delayMinutes, 'exponential backoff 2^1');
        System.assertEquals('FAILED', [SELECT Task_Status__c FROM Agent_Task__c WHERE Agent_Type__c = 'SUPPLIER'].Task_Status__c);
        System.assertEquals('COMPLETED', [SELECT Task_Status__c FROM Agent_Task__c WHERE Agent_Type__c = 'INVENTORY'].Task_Status__c);
        System.assertEquals('COMPLETED', [SELECT Task_Status__c FROM Agent_Task__c WHERE Agent_Type__c = 'LOGISTICS'].Task_Status__c,
            'agents in the same group are independent: logistics still runs when supplier fails');
    }

    @IsTest
    static void retriesAreExhaustedThenEscalated() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('INVESTIGATE');
        update new Recovery_Incident__c(Id = inc.Id, Stage_Attempt__c = 2);
        NxOpsEnterpriseMock.install();
        NxOpsEnterpriseMock.faults.put('get_atp', 'TRANSIENT');
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Status__c, Last_Error__c FROM Recovery_Incident__c WHERE Id = :inc.Id];
        System.assertEquals('HALTED', inc.Stage__c);
        System.assertEquals('ESCALATED', inc.Status__c);
        System.assert(inc.Last_Error__c.startsWith('Retries exhausted'));
    }

    @IsTest
    static void planStageBuildsVersionedHashedPlanFromEngine() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('PLAN');
        NxOpsTestFactory.investigated(inc);
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Active_Plan__c FROM Recovery_Incident__c WHERE Id = :inc.Id];
        System.assertEquals('VALIDATE', inc.Stage__c);
        Recovery_Plan__c p = NxOpsOrchestrator.loadPlan(inc.Active_Plan__c);
        System.assertEquals('HYBRID_WH-MEM_SUP-311', p.Strategy_Code__c);
        System.assertEquals(7800.00, p.Estimated_Cost__c);
        System.assertEquals(24.88, p.Revised_Margin_Pct__c);
        System.assertEquals(1, p.Plan_Version__c);
        System.assertEquals(NxOpsPlanHasher.hash(p), p.Plan_Hash__c);
        List<Object> actions = (List<Object>) JSON.deserializeUntyped(p.Actions_JSON__c);
        System.assertEquals('CREATE_CASE', NxOpsJson.str(NxOpsJson.obj(actions[actions.size() - 1]), 'action_type'), 'strategic customer => account team case');
        System.assert([SELECT COUNT() FROM Recovery_Strategy_Option__c WHERE Recovery_Plan__c = :p.Id AND Feasible__c = false] >= 3,
            'infeasible options persisted for explainability');
        Map<String, Object> req = NxOpsEnterpriseMock.lastEngineRequest;
        System.assertEquals(8000, NxOpsJson.intVal(req, 'shortfall_qty'));
        System.assertEquals(180000, NxOpsJson.dec(NxOpsJson.obj(req.get('financials')), 'base_fulfillment_cost'));
    }

    @IsTest
    static void excludedStrategyIsNeverSelected() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('PLAN');
        NxOpsTestFactory.investigated(inc);
        update new Recovery_Incident__c(Id = inc.Id, Excluded_Strategies__c = 'HYBRID_WH-MEM_SUP-311');
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        Recovery_Plan__c p = [SELECT Strategy_Code__c FROM Recovery_Plan__c];
        System.assertNotEquals('HYBRID_WH-MEM_SUP-311', p.Strategy_Code__c);
    }

    @IsTest
    static void missingSalesforceDataEscalatesInsteadOfGuessing() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('PLAN');
        NxOpsTestFactory.investigated(inc);
        delete [SELECT Id FROM Delivery_Commitment__c];
        Agent_Task__c cust = [SELECT Id FROM Agent_Task__c WHERE Agent_Type__c = 'CUSTOMER'];
        cust.Output_Payload__c = '{"commitment_found":false}';
        update cust;
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Last_Error__c FROM Recovery_Incident__c WHERE Id = :inc.Id];
        System.assertEquals('HALTED', inc.Stage__c);
        System.assert(inc.Last_Error__c.contains('Missing data'));
        System.assertEquals(0, NxOpsEnterpriseMock.count('POST /v1/strategies/evaluate'), 'engine not called on missing data');
    }

    @IsTest
    static void validateRequiresManagerApprovalForSupplierSubstitution() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('VALIDATE');
        NxOpsTestFactory.planned(inc, 'VALIDATE');
        Test.startTest();
        NxOpsOrchestrator.RunResult r = NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('AWAIT_APPROVAL', r.nextStage);
        System.assertEquals(false, r.continueChain, 'workflow pauses for a human');
        Recovery_Plan__c p = [SELECT Status__c, Approval_Status__c, Approval_Tier__c, Approval_Reasons__c, Compliance_Status__c,
            Finance_Verified__c FROM Recovery_Plan__c];
        System.assertEquals('PENDING_APPROVAL', p.Status__c);
        System.assertEquals('MANAGER', p.Approval_Tier__c, '$7,800 and 24.88% margin => MANAGER');
        System.assert(p.Approval_Reasons__c.contains('SUPPLIER_SUBSTITUTION'));
        System.assertEquals('PASS', p.Compliance_Status__c);
        System.assert(p.Finance_Verified__c, 'Apex recomputation matches engine');
        System.assertEquals(0, [SELECT COUNT() FROM Execution_Log__c], 'nothing executable before approval');
    }

    @IsTest
    static void financeConflictBlocksAutomation() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('VALIDATE');
        NxOpsTestFactory.planned(inc, 'VALIDATE');
        OrderItem oi = [SELECT Id FROM OrderItem LIMIT 1];
        oi.UnitPrice = 5.50; // Salesforce revenue now disagrees with ERP by 10%
        update oi;
        Agent_Task__c cust = [SELECT Id, Output_Payload__c FROM Agent_Task__c WHERE Agent_Type__c = 'CUSTOMER'];
        Map<String, Object> out = NxOpsJson.parse(cust.Output_Payload__c);
        out.put('order_revenue', 275000);
        cust.Output_Payload__c = JSON.serialize(out);
        update cust;
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('BLOCKED', [SELECT Status__c FROM Recovery_Plan__c].Status__c);
        System.assertEquals('HALTED', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
        Map<String, Object> fin = NxOpsJson.parse([SELECT Output_Payload__c FROM Agent_Task__c WHERE Agent_Type__c = 'FINANCE'].Output_Payload__c);
        System.assert(String.valueOf(fin.get('issues')).contains('REVENUE_CONFLICT_SF_VS_ERP'));
    }

    @IsTest
    static void loopGuardHaltsRunawayOrchestration() {
        Recovery_Incident__c inc = NxOpsTestFactory.newIncident('CLASSIFY');
        update new Recovery_Incident__c(Id = inc.Id, Step_Count__c = 30);
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Last_Error__c FROM Recovery_Incident__c WHERE Id = :inc.Id];
        System.assertEquals('HALTED', inc.Stage__c);
        System.assert(inc.Last_Error__c.startsWith('Loop guard'));
    }

    @IsTest
    static void unsupportedIncidentTypeRoutesToHuman() {
        Recovery_Incident__c inc = NxOpsTestFactory.newIncident('CLASSIFY');
        update new Recovery_Incident__c(Id = inc.Id, Incident_Type__c = 'PRICE_CHANGE');
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('HALTED', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
    }

    @IsTest
    static void queueableRunsOneStage() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('INVESTIGATE');
        NxOpsEnterpriseMock.install();
        Test.startTest();
        System.assert(NxOpsOrchestrationJob.enqueue(inc.Id, 'INVESTIGATE', 0, 0));
        Test.stopTest();
        System.assertEquals('PLAN', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
    }
}
