@IsTest
private class NxOpsExecutionTest {
    private static Recovery_Plan__c awaitingApproval(Recovery_Incident__c inc) {
        Recovery_Plan__c p = NxOpsTestFactory.planned(inc, 'AWAIT_APPROVAL');
        update new Recovery_Plan__c(Id = p.Id, Status__c = 'PENDING_APPROVAL', Approval_Status__c = 'PENDING',
            Approval_Tier__c = 'MANAGER', Approval_Required__c = true);
        return p;
    }

    @IsTest
    static void managerApprovalBindsToVersionAndStartsExecution() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('AWAIT_APPROVAL');
        Recovery_Plan__c p = awaitingApproval(inc);
        User mgr = NxOpsTestFactory.userWith('NxOps_Operations_Manager');
        NxOpsEnterpriseMock.install();
        NxOpsApprovalService.DecisionResult res;
        Test.startTest();
        System.runAs(mgr) {
            res = NxOpsIncidentConsoleController.decide(p.Id, 'APPROVED', 'Hybrid is cheapest feasible.');
        }
        Test.stopTest(); // runs the queued EXECUTE stage
        System.assert(res.success, res.message);
        Plan_Approval__c a = [SELECT Decision__c, Approver__c, Plan_Version__c, Plan_Hash__c, Valid__c FROM Plan_Approval__c];
        System.assertEquals(mgr.Id, a.Approver__c);
        System.assertEquals(p.Plan_Hash__c, a.Plan_Hash__c);
        System.assertEquals(1, a.Plan_Version__c);
        System.assertEquals(3, [SELECT COUNT() FROM Execution_Log__c WHERE Execution_Status__c = 'SUCCEEDED'], 'transfer + PO + case');
        System.assertEquals('VERIFY', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c, 'approval resumed the durable workflow');
    }

    @IsTest
    static void userWithoutPermissionCannotApproveAndAttemptIsAudited() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('AWAIT_APPROVAL');
        Recovery_Plan__c p = awaitingApproval(inc);
        User viewer = NxOpsTestFactory.userWith('NxOps_Agent_Runtime');
        NxOpsApprovalService.DecisionResult res;
        Test.startTest();
        System.runAs(viewer) {
            res = NxOpsApprovalService.decide(p.Id, 'APPROVED', null, null);
        }
        Test.stopTest();
        System.assertEquals(false, res.success);
        System.assertEquals(0, [SELECT COUNT() FROM Plan_Approval__c]);
        System.assertEquals(1, [SELECT COUNT() FROM Audit_Event__c WHERE Action__c = 'UNAUTHORIZED_APPROVAL_ATTEMPT']);
        System.assertEquals('AWAIT_APPROVAL', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
    }

    @IsTest
    static void directorTierNeedsDirector() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('AWAIT_APPROVAL');
        Recovery_Plan__c p = awaitingApproval(inc);
        update new Recovery_Plan__c(Id = p.Id, Approval_Tier__c = 'DIRECTOR');
        User mgr = NxOpsTestFactory.userWith('NxOps_Operations_Manager');
        User dir = NxOpsTestFactory.userWith('NxOps_Director');
        Boolean mgrOk;
        Boolean dirOk;
        Test.startTest();
        System.runAs(mgr) {
            mgrOk = NxOpsApprovalService.decide(p.Id, 'APPROVED', null, null).success;
        }
        System.runAs(dir) {
            dirOk = NxOpsApprovalService.decide(p.Id, 'REJECTED', 'Too expensive.', null).success;
        }
        Test.stopTest();
        System.assertEquals(false, mgrOk);
        System.assert(dirOk);
        System.assertEquals('HALTED', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
    }

    @IsTest
    static void changesRequestedExcludesStrategyAndReplans() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('AWAIT_APPROVAL');
        Recovery_Plan__c p = awaitingApproval(inc);
        User mgr = NxOpsTestFactory.userWith('NxOps_Operations_Manager');
        NxOpsEnterpriseMock.install();
        Test.startTest();
        System.runAs(mgr) {
            System.assert(NxOpsApprovalService.decide(p.Id, 'CHANGES_REQUESTED', 'Avoid SUP-311 this quarter.', null).success);
        }
        Test.stopTest(); // runs the queued INVESTIGATE stage (round 1)
        inc = [SELECT Stage__c, Replan_Count__c, Excluded_Strategies__c FROM Recovery_Incident__c];
        System.assertEquals('PLAN', inc.Stage__c, 'data was refreshed before replanning');
        System.assertEquals(4, [SELECT COUNT() FROM Agent_Task__c WHERE Stage__c = 'INVESTIGATE' AND Round__c = 1]);
        System.assertEquals(1, inc.Replan_Count__c);
        System.assert(inc.Excluded_Strategies__c.contains('HYBRID_WH-MEM_SUP-311'));
    }

    @IsTest
    static void tamperedPlanCannotBeApprovedOrExecuted() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('AWAIT_APPROVAL');
        Recovery_Plan__c p = awaitingApproval(inc);
        update new Recovery_Plan__c(Id = p.Id, Estimated_Cost__c = 1.00); // edited after proposal
        User mgr = NxOpsTestFactory.userWith('NxOps_Operations_Manager');
        NxOpsApprovalService.DecisionResult res;
        Test.startTest();
        System.runAs(mgr) {
            res = NxOpsApprovalService.decide(p.Id, 'APPROVED', null, null);
        }
        Test.stopTest();
        System.assertEquals(false, res.success);
        System.assertEquals('BLOCKED', [SELECT Status__c FROM Recovery_Plan__c].Status__c);
        System.assertEquals(1, [SELECT COUNT() FROM Audit_Event__c WHERE Action__c = 'PLAN_INTEGRITY_FAILURE']);
    }

    @IsTest
    static void editingApprovedPlanInvalidatesApprovalAndBlocksExecution() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        Recovery_Plan__c p = NxOpsTestFactory.approved(inc);
        update new Recovery_Plan__c(Id = p.Id, Actions_JSON__c = p.Actions_JSON__c.replace('5000', '50000'));
        System.assertEquals('INVALIDATED', [SELECT Approval_Status__c FROM Recovery_Plan__c].Approval_Status__c);
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals(0, NxOpsEnterpriseMock.writeKeys.size(), 'no business action was sent');
        System.assertEquals('HALTED', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
        System.assert([SELECT COUNT() FROM Audit_Event__c WHERE Category__c = 'SECURITY'] >= 2);
    }

    @IsTest
    static void approvalForOldVersionDoesNotAuthorizeNewVersion() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        Recovery_Plan__c p = NxOpsTestFactory.approved(inc);
        Plan_Approval__c a = [SELECT Id FROM Plan_Approval__c];
        a.Plan_Version__c = 0; // approval recorded against a different version
        update a;
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals(0, NxOpsEnterpriseMock.writeKeys.size());
        System.assertEquals('BLOCKED', [SELECT Status__c FROM Recovery_Plan__c].Status__c);
    }

    @IsTest
    static void approvedPlanExecutesAllowlistedActionsWithIdempotencyKeys() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.RunResult r = NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('VERIFY', r.nextStage);
        System.assertEquals(1, NxOpsEnterpriseMock.count('POST /v1/inventory/transfers'));
        System.assertEquals(1, NxOpsEnterpriseMock.count('POST /v1/purchase-orders'));
        List<Execution_Log__c> logs = [SELECT Action_Type__c, Execution_Status__c, Idempotency_Key__c, External_Reference__c
                                       FROM Execution_Log__c ORDER BY Sequence__c];
        for (Execution_Log__c l : logs) {
            System.assertEquals('SUCCEEDED', l.Execution_Status__c, l.Action_Type__c);
            System.assertNotEquals(null, l.External_Reference__c);
        }
        System.assertEquals(new Set<String>{ logs[0].Idempotency_Key__c, logs[1].Idempotency_Key__c },
            new Set<String>(NxOpsEnterpriseMock.writeKeys));
        Case c = [SELECT AccountId, Priority, Description FROM Case];
        System.assertEquals('High', c.Priority);
        System.assert(c.Description.contains('No customer message has been sent'));
    }

    @IsTest
    static void reExecutionNeverResendsCompletedActions() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        Recovery_Plan__c p = NxOpsTestFactory.approved(inc);
        Execution_Log__c first = [SELECT Id FROM Execution_Log__c WHERE Sequence__c = 1];
        first.Execution_Status__c = 'SUCCEEDED';
        first.External_Reference__c = 'TRF-PRIOR';
        update first;
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals(0, NxOpsEnterpriseMock.count('POST /v1/inventory/transfers'), 'completed transfer not re-sent');
        System.assertEquals(1, NxOpsEnterpriseMock.count('POST /v1/purchase-orders'));
    }

    @IsTest
    static void partialSuccessDetectedOnRetryViaIdempotencyLookup() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        Execution_Log__c t = [SELECT Id, Idempotency_Key__c, Request_JSON__c FROM Execution_Log__c WHERE Sequence__c = 1];
        t.Execution_Status__c = 'FAILED_TRANSIENT'; // previous attempt got a 503 after the ERP had committed
        t.Attempt_Count__c = 1;
        update t;
        NxOpsEnterpriseMock.install();
        NxOpsEnterpriseMock.preCommit('create_transfer', t.Idempotency_Key__c, NxOpsJson.parse(t.Request_JSON__c));
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        t = [SELECT Execution_Status__c, Partial_Success_Detected__c, External_Reference__c, Attempt_Count__c FROM Execution_Log__c WHERE Id = :t.Id];
        System.assertEquals('SUCCEEDED', t.Execution_Status__c);
        System.assert(t.Partial_Success_Detected__c);
        System.assert(t.External_Reference__c.startsWith('TRF-MOCK'));
        System.assertEquals(0, NxOpsEnterpriseMock.count('POST /v1/inventory/transfers'), 'found by lookup, not re-posted');
        System.assertEquals(1, [SELECT COUNT() FROM Audit_Event__c WHERE Action__c = 'PARTIAL_SUCCESS_DETECTED']);
    }

    @IsTest
    static void transientActionFailureRetriesWithBackoff() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        NxOpsEnterpriseMock.install();
        NxOpsEnterpriseMock.faults.put('create_transfer', 'TRANSIENT');
        Test.startTest();
        NxOpsOrchestrator.RunResult r = NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('EXECUTE', r.nextStage);
        System.assert(r.continueChain);
        System.assertEquals(2, r.delayMinutes);
        Execution_Log__c t = [SELECT Execution_Status__c, Attempt_Count__c FROM Execution_Log__c WHERE Sequence__c = 1];
        System.assertEquals('FAILED_TRANSIENT', t.Execution_Status__c);
        System.assertEquals(0, NxOpsEnterpriseMock.count('POST /v1/purchase-orders'), 'stops at first failure');
    }

    @IsTest
    static void permanentFailureRetainsCompletedWorkAndReplans() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        NxOpsEnterpriseMock.install();
        NxOpsEnterpriseMock.faults.put('create_purchase_order', 'PERMANENT');
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Replan_Count__c, Shortfall_Qty__c FROM Recovery_Incident__c];
        System.assertEquals('INVESTIGATE', inc.Stage__c, 'refresh data and replan');
        System.assertEquals(1, inc.Replan_Count__c);
        System.assertEquals(3000, inc.Shortfall_Qty__c, '8000 - 5000 transferred');
        System.assertEquals('FAILED', [SELECT Status__c FROM Recovery_Plan__c].Status__c);
        System.assertEquals('SUCCEEDED', [SELECT Execution_Status__c FROM Execution_Log__c WHERE Sequence__c = 1].Execution_Status__c);
        System.assertEquals(1, [SELECT COUNT() FROM Audit_Event__c WHERE Action__c = 'COMPENSATION_DECISION']);
        System.assertEquals(0, [SELECT COUNT() FROM Case], 'customer case not created for a failed plan');
    }

    @IsTest
    static void replanLimitEscalates() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        update new Recovery_Incident__c(Id = inc.Id, Replan_Count__c = 2);
        NxOpsEnterpriseMock.install();
        NxOpsEnterpriseMock.faults.put('create_transfer', 'PERMANENT');
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('HALTED', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
    }

    @IsTest
    static void verificationConfirmsOutcomesAndResolvesIncident() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('VERIFY');
        Recovery_Plan__c p = NxOpsTestFactory.approved(inc);
        update new Recovery_Incident__c(Id = inc.Id, Stage__c = 'VERIFY');
        NxOpsEnterpriseMock.install();
        Account acct = [SELECT Id FROM Account LIMIT 1];
        Case c = new Case(AccountId = acct.Id, Subject = 'x', Status = 'New', Origin = 'Web');
        insert c;
        List<Execution_Log__c> logs = [SELECT Id, Action_Type__c, Idempotency_Key__c, Request_JSON__c FROM Execution_Log__c ORDER BY Sequence__c];
        for (Execution_Log__c l : logs) {
            l.Execution_Status__c = 'SUCCEEDED';
            if (l.Action_Type__c == 'CREATE_CASE') {
                l.External_Reference__c = c.Id;
            } else {
                String op = l.Action_Type__c == 'TRANSFER_INVENTORY' ? 'create_transfer' : 'create_purchase_order';
                Map<String, Object> ent = NxOpsEnterpriseMock.preCommit(op, l.Idempotency_Key__c, NxOpsJson.parse(l.Request_JSON__c));
                l.External_Reference__c = (String) (op == 'create_transfer' ? ent.get('transfer_id') : ent.get('po_id'));
            }
        }
        update logs;
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        inc = [SELECT Stage__c, Status__c, Resolution_Summary__c, Dedupe_Key__c, Resolved_At__c FROM Recovery_Incident__c];
        System.assertEquals('DONE', inc.Stage__c);
        System.assertEquals('RESOLVED', inc.Status__c);
        System.assertEquals(null, inc.Dedupe_Key__c);
        System.assert(inc.Resolution_Summary__c.contains('HYBRID_WH-MEM_SUP-311'));
        System.assertEquals(3, [SELECT COUNT() FROM Execution_Log__c WHERE Execution_Status__c = 'VERIFIED']);
        System.assertEquals('EXECUTED', [SELECT Status__c FROM Recovery_Plan__c].Status__c);
    }

    @IsTest
    static void verificationFailureEscalates() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('VERIFY');
        NxOpsTestFactory.approved(inc);
        update new Recovery_Incident__c(Id = inc.Id, Stage__c = 'VERIFY');
        Execution_Log__c l = [SELECT Id FROM Execution_Log__c WHERE Sequence__c = 1];
        l.Execution_Status__c = 'SUCCEEDED';
        l.External_Reference__c = 'TRF-DOES-NOT-EXIST';
        update l;
        NxOpsEnterpriseMock.install();
        Test.startTest();
        NxOpsOrchestrator.runStage(inc.Id);
        Test.stopTest();
        System.assertEquals('HALTED', [SELECT Stage__c FROM Recovery_Incident__c].Stage__c);
        System.assertEquals('VERIFICATION_FAILED', [SELECT Execution_Status__c FROM Execution_Log__c WHERE Id = :l.Id].Execution_Status__c);
    }

    @IsTest
    static void compensationCancelsConfirmedTransfers() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        NxOpsEnterpriseMock.install();
        List<Execution_Log__c> logs = [SELECT Id, Incident__c, Recovery_Plan__c, Action_Type__c, Sequence__c, Idempotency_Key__c,
            Request_JSON__c, Execution_Status__c, External_Reference__c FROM Execution_Log__c ORDER BY Sequence__c];
        Map<String, Object> ent = NxOpsEnterpriseMock.preCommit('create_transfer', logs[0].Idempotency_Key__c, NxOpsJson.parse(logs[0].Request_JSON__c));
        logs[0].Execution_Status__c = 'SUCCEEDED';
        logs[0].External_Reference__c = (String) ent.get('transfer_id');
        Test.startTest();
        List<Execution_Log__c> comp = NxOpsExecutionAgent.compensate(logs, new NxOpsEnterpriseClient());
        Test.stopTest();
        System.assertEquals(1, comp.size());
        System.assertEquals('SUCCEEDED', comp[0].Execution_Status__c);
        System.assertEquals('COMPENSATED', logs[0].Execution_Status__c);
        System.assertEquals('CANCELLED', ent.get('status'));
    }

    @IsTest
    static void nonAllowlistedActionIsRefused() {
        Recovery_Plan__c p = new Recovery_Plan__c(Plan_Version__c = 1,
            Actions_JSON__c = '[{"seq":1,"action_type":"DELETE_ORDER","params":{}}]');
        try {
            NxOpsExecutionAgent.buildLogs(p);
            System.assert(false, 'expected security exception');
        } catch (NxOpsSecurityException e) {
            System.assert(e.getMessage().contains('allowlist'));
        }
    }
}
