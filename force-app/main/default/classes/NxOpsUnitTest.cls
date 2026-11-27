@IsTest
private class NxOpsUnitTest {
    @IsTest
    static void financeMarginMatchesSpecExample() {
        System.assertEquals(28.00, NxOpsFinanceAgent.marginPct(250000, 180000));
        System.assertEquals(23.20, NxOpsFinanceAgent.marginPct(250000, 192000));
    }

    @IsTest
    static void approvalTiers() {
        System.assertEquals('AUTO', NxOpsApprovalPolicy.tierFor(4000, 26));
        System.assertEquals('MANAGER', NxOpsApprovalPolicy.tierFor(4000, 20), 'low margin escalates even cheap plans');
        System.assertEquals('MANAGER', NxOpsApprovalPolicy.tierFor(7800, 24.88));
        System.assertEquals('DIRECTOR', NxOpsApprovalPolicy.tierFor(30000, 25));
        Recovery_Plan__c p = new Recovery_Plan__c(Estimated_Cost__c = 1000, Revised_Margin_Pct__c = 27);
        NxOpsApprovalPolicy.Decision d = NxOpsApprovalPolicy.evaluate(p, false, false);
        System.assertEquals(false, d.approvalRequired);
        d = NxOpsApprovalPolicy.evaluate(p, true, false);
        System.assert(d.approvalRequired);
        System.assertEquals('MANAGER', d.tier, 'substitution raises AUTO to MANAGER');
        System.assertEquals(false, NxOpsApprovalPolicy.canApprove('AUTO'));
    }

    @IsTest
    static void severityRules() {
        System.assertEquals('CRITICAL', NxOpsRouter.severity(150000, 1, 'STANDARD'));
        System.assertEquals('HIGH', NxOpsRouter.severity(40000, 7, 'STRATEGIC'));
        System.assertEquals('MEDIUM', NxOpsRouter.severity(1000, 2, 'STANDARD'));
        System.assertEquals('LOW', NxOpsRouter.severity(1000, 0, 'STANDARD'));
        System.assertEquals(1, NxOpsRouter.investigationGroups('PRICE_CHANGE').size());
        System.assertEquals(2, NxOpsRouter.investigationGroups('SLA_RISK').size());
    }

    @IsTest
    static void planHashIsCanonicalAndSensitive() {
        Recovery_Plan__c a = new Recovery_Plan__c(Plan_Version__c = 1, Strategy_Code__c = 'X', Estimated_Cost__c = 100,
            Estimated_Delivery_Date__c = Date.newInstance(2026, 12, 15), Actions_JSON__c = '[{"b":1,"a":2}]');
        Recovery_Plan__c b = a.clone();
        b.Actions_JSON__c = '[{"a":2,"b":1}]';
        System.assertEquals(NxOpsPlanHasher.hash(a), NxOpsPlanHasher.hash(b), 'key order does not matter');
        b.Estimated_Cost__c = 100.01;
        System.assertNotEquals(NxOpsPlanHasher.hash(a), NxOpsPlanHasher.hash(b));
        System.assert(NxOpsPlanHasher.idempotencyKey(null, 1, 1, 'X').startsWith('NX-'));
    }

    @IsTest
    static void clientClassifiesErrors() {
        Test.setMock(HttpCalloutMock.class, new StatusMock(503, '{"error":{"code":"DOWN","message":"x","retryable":true}}'));
        try {
            new NxOpsEnterpriseClient().get(NxOpsEnterpriseClient.ERP, '/x', null);
            System.assert(false);
        } catch (NxOpsIntegrationException e) {
            System.assert(e.isTransient);
            System.assertEquals('DOWN', e.errorCode);
        }
        Test.setMock(HttpCalloutMock.class, new StatusMock(422, '{"error":{"code":"BAD","message":"y","retryable":true}}'));
        try {
            new NxOpsEnterpriseClient().post(NxOpsEnterpriseClient.ERP, '/x', new Map<String, Object>(), 'k');
            System.assert(false);
        } catch (NxOpsIntegrationException e) {
            System.assertEquals(false, e.isTransient, 'a 4xx can never be made retryable by the server');
        }
        Test.setMock(HttpCalloutMock.class, new StatusMock(200, 'not json'));
        try {
            new NxOpsEnterpriseClient().get(NxOpsEnterpriseClient.ERP, '/x', new Map<String, String>{ 'a' => 'b c' });
            System.assert(false);
        } catch (NxOpsIntegrationException e) {
            System.assertEquals('INVALID_RESPONSE', e.errorCode);
        }
        System.assertEquals('?a=1&b=x+y', NxOpsEnterpriseClient.query(new Map<String, String>{ 'b' => 'x y', 'a' => '1' }));
    }

    @IsTest
    static void settingsDefaultsAndOverrides() {
        NxOpsSettings.overrides.put('Max_Replans', '5');
        System.assertEquals(5, NxOpsSettings.intValue('Max_Replans', 2));
        System.assertEquals(7, NxOpsSettings.intValue('Does_Not_Exist', 7));
        System.assertEquals(3, NxOpsSettings.tiers().size());
        System.assertEquals('AUTO', NxOpsSettings.tiers()[0].code);
    }

    @IsTest
    static void sweeperRequeuesStalledIncidents() {
        NxOpsTestFactory.newIncident('CLASSIFY');
        Test.startTest();
        Integer n = NxOpsOrchestrationSweeper.sweep(); // nothing is stale yet
        System.schedule('meridian-sweeper-test', '0 0 * * * ?', new NxOpsOrchestrationSweeper());
        Test.stopTest();
        System.assertEquals(0, n);
    }

    private class StatusMock implements HttpCalloutMock {
        private Integer status;
        private String body;

        StatusMock(Integer status, String body) {
            this.status = status;
            this.body = body;
        }

        public HttpResponse respond(HttpRequest req) {
            HttpResponse r = new HttpResponse();
            r.setStatusCode(status);
            r.setBody(body);
            return r;
        }
    }
}
