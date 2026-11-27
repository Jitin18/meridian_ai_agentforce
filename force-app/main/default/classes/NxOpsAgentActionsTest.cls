@IsTest
private class NxOpsAgentActionsTest {
    @IsTest
    static void agentActionsAreReadOnlyAndGrounded() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('AWAIT_APPROVAL');
        NxOpsTestFactory.planned(inc, 'AWAIT_APPROVAL');
        String name = [SELECT Name FROM Recovery_Incident__c].Name;
        NxOpsIncidentBriefAction.Request br = new NxOpsIncidentBriefAction.Request();
        br.incidentNumber = name;
        NxOpsIncidentBriefAction.Request listReq = new NxOpsIncidentBriefAction.Request();
        NxOpsRecoveryOptionsAction.Request orq = new NxOpsRecoveryOptionsAction.Request();
        orq.incidentNumber = name;
        NxOpsAgentFindingsAction.Request fr = new NxOpsAgentFindingsAction.Request();
        fr.incidentNumber = name;
        fr.agentType = 'inventory';
        NxOpsAgentFindingsAction.Request bad = new NxOpsAgentFindingsAction.Request();
        bad.incidentNumber = name;
        bad.agentType = 'ROOT';
        User agentUser = NxOpsTestFactory.userWith('NxOps_Agent_Runtime');
        NxOpsIncidentBriefAction.Response b;
        NxOpsRecoveryOptionsAction.Response o;
        List<NxOpsAgentFindingsAction.Response> f;
        Integer dmlUsed;
        Test.startTest();
        System.runAs(agentUser) {
            Integer dmlBefore = Limits.getDmlStatements();
            b = NxOpsIncidentBriefAction.run(new List<NxOpsIncidentBriefAction.Request>{ br, listReq })[0];
            o = NxOpsRecoveryOptionsAction.run(new List<NxOpsRecoveryOptionsAction.Request>{ orq })[0];
            f = NxOpsAgentFindingsAction.run(new List<NxOpsAgentFindingsAction.Request>{ fr, bad });
            dmlUsed = Limits.getDmlStatements() - dmlBefore;
        }
        Test.stopTest();
        System.assertEquals(0, dmlUsed, 'agent actions perform no DML');
        System.assert(b.found);
        System.assert(b.brief.contains('HYBRID_WH-MEM_SUP-311'));
        System.assertEquals('HYBRID_WH-MEM_SUP-311', o.recommended);
        System.assert(o.options.contains('UNAPPROVED_SUPPLIER'));
        System.assert(f[0].found);
        System.assertEquals(false, f[1].found);
    }

    @IsTest
    static void unknownIncidentIsReportedNotInvented() {
        NxOpsIncidentBriefAction.Request r = new NxOpsIncidentBriefAction.Request();
        r.incidentNumber = 'INC-99999';
        NxOpsRecoveryOptionsAction.Request o = new NxOpsRecoveryOptionsAction.Request();
        o.incidentNumber = 'INC-99999';
        System.runAs(NxOpsTestFactory.userWith('NxOps_Agent_Runtime')) {
            System.assertEquals(false, NxOpsIncidentBriefAction.run(new List<NxOpsIncidentBriefAction.Request>{ r })[0].found);
            System.assertEquals(false, NxOpsRecoveryOptionsAction.run(new List<NxOpsRecoveryOptionsAction.Request>{ o })[0].found);
            System.assert(NxOpsIncidentBriefAction.brief(null).brief.contains('No open incidents'));
        }
    }

    @IsTest
    static void consoleViewAssemblesIncident() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        NxOpsTestFactory.approved(inc);
        NxOpsAudit.record(inc.Id, 'ROUTING', 'TEST', 'hello', null);
        User mgr = NxOpsTestFactory.userWith('NxOps_Operations_Manager');
        NxOpsIncidentConsoleController.IncidentView v;
        Test.startTest();
        System.runAs(mgr) {
            v = NxOpsIncidentConsoleController.getIncidentView(inc.Id);
        }
        Test.stopTest();
        System.assertEquals(4, v.tasks.size());
        System.assertNotEquals(null, v.plan);
        System.assert(v.options.size() > 3);
        System.assertEquals(1, v.approvals.size());
        System.assertEquals(3, v.logs.size());
        System.assertEquals(false, v.canApprove, 'plan not pending');
    }

    @IsTest
    static void consoleSurfacesSecurityErrorsSafely() {
        Recovery_Incident__c inc = NxOpsTestFactory.classified('EXECUTE');
        Recovery_Plan__c p = NxOpsTestFactory.approved(inc);
        Boolean refused = false;
        System.runAs(NxOpsTestFactory.userWith('NxOps_Operations_Manager')) {
            try {
                NxOpsIncidentConsoleController.decide(p.Id, 'APPROVED', null);
            } catch (AuraHandledException e) {
                refused = true;
            }
        }
        System.assert(refused, 'plan that is not awaiting approval cannot be decided');
    }
}
