/** Test data for Meridian: the core SUPPLIER_DELAY scenario (PO-10082 -> ORD-1001, Harborline Retail). */
@IsTest
public class NxOpsTestFactory {
    public static Map<String, Object> fixtures() {
        StaticResource sr = [SELECT Body FROM StaticResource WHERE Name = 'NxOpsContractFixtures' LIMIT 1];
        return NxOpsJson.parse(sr.Body.toString());
    }

    public static Delivery_Commitment__c customer() {
        Account a = new Account(Name = 'Harborline Retail Group');
        insert a;
        Product2 prod = new Product2(Name = 'Aluminum Cookware Set 10pc', ProductCode = 'PROD-301', IsActive = true);
        insert prod;
        PricebookEntry pbe = new PricebookEntry(Pricebook2Id = Test.getStandardPricebookId(), Product2Id = prod.Id,
            UnitPrice = 5.00, IsActive = true);
        insert pbe;
        Order o = new Order(AccountId = a.Id, EffectiveDate = Date.today(), Status = 'Draft',
            Pricebook2Id = Test.getStandardPricebookId());
        insert o;
        insert new OrderItem(OrderId = o.Id, PricebookEntryId = pbe.Id, Quantity = 50000, UnitPrice = 5.00);
        Delivery_Commitment__c dc = new Delivery_Commitment__c(Name = 'ORD-1001 commitment', Account__c = a.Id, Order__c = o.Id,
            ERP_Order_Id__c = 'ORD-1001', Promised_Date__c = Date.newInstance(2026, 12, 18), Service_Tier__c = 'STRATEGIC',
            SLA_Penalty_Per_Day__c = 2500, Max_Delay_Days__c = 0, Committed_Quantity__c = 50000, Status__c = 'ACTIVE');
        insert dc;
        return dc;
    }

    public static Recovery_Incident__c newIncident(String stage) {
        Recovery_Incident__c inc = new Recovery_Incident__c(Incident_Type__c = 'SUPPLIER_DELAY', Severity__c = 'HIGH',
            Status__c = NxOpsOrchestrator.STATUS_FOR_STAGE.get(stage), Stage__c = stage, State_Version__c = 0, Step_Count__c = 0,
            Stage_Attempt__c = 0, Replan_Count__c = 0, Source_Event_Id__c = 'EVT-T-' + Crypto.getRandomInteger(),
            Dedupe_Key__c = 'SUPPLIER_DELAY|PO-10082', Supplier_Id__c = 'SUP-204', Purchase_Order_Id__c = 'PO-10082',
            Product_Id__c = 'PROD-301', Expected_Date__c = Date.newInstance(2026, 12, 15),
            Revised_Date__c = Date.newInstance(2026, 12, 22), Detected_At__c = System.now());
        insert inc;
        return inc;
    }

    /** Incident as it stands after CLASSIFY. */
    public static Recovery_Incident__c classified(String stage) {
        Delivery_Commitment__c dc = customer();
        Recovery_Incident__c inc = newIncident(stage);
        Map<String, Object> primary = NxOpsJson.obj(NxOpsJson.arr(NxOpsJson.obj(fixtures()
            .get('GET /v1/purchase-orders/PO-10082/impacted-orders')).get('impacted_orders'))[0]);
        Map<String, Object> cls = new Map<String, Object>{
            'incident_type' => 'SUPPLIER_DELAY', 'severity' => 'HIGH', 'primary_order_id' => 'ORD-1001',
            'ship_from_warehouse_id' => primary.get('ship_from_warehouse_id'), 'product_id' => 'PROD-301',
            'component_id' => primary.get('component_id'), 'ordered_qty' => primary.get('ordered_qty'),
            'allocated_qty' => primary.get('allocated_qty'), 'unit_price' => primary.get('unit_price'),
            'unit_standard_cost' => primary.get('unit_standard_cost'), 'production_lead_days' => primary.get('production_lead_days')
        };
        inc.Context_JSON__c = JSON.serialize(cls);
        inc.ERP_Order_Id__c = 'ORD-1001';
        inc.Shortfall_Qty__c = NxOpsJson.dec(primary, 'dependent_qty');
        inc.Revenue_At_Risk__c = 40000;
        inc.Delivery_Commitment__c = dc.Id;
        inc.Customer__c = dc.Account__c;
        inc.Affected_Order__c = dc.Order__c;
        update inc;
        return NxOpsOrchestrator.loadIncident(inc.Id);
    }

    /** Adds completed investigation tasks built from the contract fixtures (as the agents would). */
    public static NxOpsAgentContext investigated(Recovery_Incident__c inc) {
        Map<String, Object> f = fixtures();
        NxOpsAgentContext ctx = new NxOpsAgentContext(inc);
        List<Object> positions = NxOpsJson.arr(NxOpsJson.obj(f.get('GET /v1/inventory/atp?product_id=PROD-301')).get('positions'));
        Integer total = 0;
        List<String> sources = new List<String>();
        for (Object o : positions) {
            Map<String, Object> p = NxOpsJson.obj(o);
            total += NxOpsJson.intVal(p, 'atp');
            if (NxOpsJson.intVal(p, 'atp') > 0) {
                sources.add(NxOpsJson.str(p, 'warehouse_id'));
            }
        }
        sources.sort();
        Map<String, Map<String, Object>> outputs = new Map<String, Map<String, Object>>{
            'INVENTORY' => new Map<String, Object>{ 'positions' => positions, 'total_transferable_atp' => total,
                'shortfall_qty' => inc.Shortfall_Qty__c, 'sufficient' => total >= inc.Shortfall_Qty__c,
                'source_warehouse_ids' => sources, 'destination_warehouse_id' => 'WH-DAL' },
            'SUPPLIER' => new Map<String, Object>{ 'offers' => NxOpsJson.obj(f.get('GET /v1/suppliers/alternates?component_id=COMP-301')).get('offers') },
            'LOGISTICS' => new Map<String, Object>{ 'quotes' => NxOpsJson.obj(f.get('GET /v1/logistics/quotes?to_warehouse_id=WH-DAL')).get('quotes') },
            'CUSTOMER' => new NxOpsCustomerAgent().run(ctx).output
        };
        List<Agent_Task__c> tasks = new List<Agent_Task__c>();
        Integer seq = 0;
        for (String agent : outputs.keySet()) {
            NxOpsAgentResult r = new NxOpsAgentResult(agent);
            r.output = outputs.get(agent);
            r.summary = agent + ' fixture findings';
            ctx.findings.put(agent, r.output);
            tasks.add(NxOpsOrchestrator.toTask(inc.Id, r, 'INVESTIGATE', 0, 'G1', ++seq));
        }
        insert tasks;
        return ctx;
    }

    /** Persists plan v1 from the engine fixture and links it as the active plan. */
    public static Recovery_Plan__c planned(Recovery_Incident__c inc, String stage) {
        NxOpsAgentContext ctx = investigated(inc);
        NxOpsStrategyService.Result res = NxOpsStrategyService.fromEngineResponse(ctx, 1,
            NxOpsJson.obj(fixtures().get('POST /v1/strategies/evaluate')));
        insert res.plan;
        for (Recovery_Strategy_Option__c o : res.options) {
            o.Recovery_Plan__c = res.plan.Id;
        }
        insert res.options;
        update new Recovery_Incident__c(Id = inc.Id, Active_Plan__c = res.plan.Id, Stage__c = stage,
            Status__c = NxOpsOrchestrator.STATUS_FOR_STAGE.get(stage));
        return NxOpsOrchestrator.loadPlan(res.plan.Id);
    }

    /** Plan approved by a human at MANAGER tier, with pending execution logs. */
    public static Recovery_Plan__c approved(Recovery_Incident__c inc) {
        Recovery_Plan__c p = planned(inc, 'EXECUTE');
        update new Recovery_Plan__c(Id = p.Id, Status__c = 'APPROVED', Approval_Status__c = 'APPROVED',
            Approval_Tier__c = 'MANAGER', Approval_Required__c = true, Compliance_Status__c = 'PASS', Finance_Verified__c = true);
        insert new Plan_Approval__c(Recovery_Plan__c = p.Id, Decision__c = 'APPROVED', Approver__c = UserInfo.getUserId(),
            Plan_Version__c = p.Plan_Version__c, Plan_Hash__c = p.Plan_Hash__c, Approval_Tier__c = 'MANAGER',
            Decided_At__c = System.now(), Valid__c = true);
        p = NxOpsOrchestrator.loadPlan(p.Id);
        insert NxOpsExecutionAgent.buildLogs(p);
        return p;
    }

    public static User userWith(String permissionSet) {
        Profile prof = [SELECT Id FROM Profile WHERE Name = 'Standard User' LIMIT 1];
        String unique = 'nxops' + Crypto.getRandomInteger() + '@example.invalid';
        User u = new User(Username = unique, Email = unique, LastName = 'Tester', Alias = 'nxt', TimeZoneSidKey = 'America/Los_Angeles',
            LocaleSidKey = 'en_US', EmailEncodingKey = 'UTF-8', LanguageLocaleKey = 'en_US', ProfileId = prof.Id);
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert u;
            if (permissionSet != null) {
                insert new PermissionSetAssignment(AssigneeId = u.Id,
                    PermissionSetId = [SELECT Id FROM PermissionSet WHERE Name = :permissionSet LIMIT 1].Id);
            }
        }
        return u;
    }
}
