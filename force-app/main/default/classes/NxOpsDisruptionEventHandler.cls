/**
 * Replay-safe ingestion of Operational_Disruption__e.
 *  1. validate payload (untrusted input)            -> rejected events audited, never processed
 *  2. exact duplicate (same Event_Id__c)            -> ignored, counted
 *  3. correlated event (same open disruption key)   -> merged into the open incident
 *  4. otherwise create a Recovery_Incident__c and start orchestration
 * Uniqueness is enforced by the database (unique external ids), not only by this code, so
 * concurrent or replayed deliveries cannot create duplicate incidents.
 */
public without sharing class NxOpsDisruptionEventHandler {
    public static final Set<String> SUPPORTED_TYPES = new Set<String>{ 'SUPPLIER_DELAY', 'INVENTORY_SHORTAGE', 'SLA_RISK' };
    private static final Pattern ID_PATTERN = Pattern.compile('^[A-Za-z0-9_.:\\-]{1,80}$');
    public static final Integer MAX_TRIGGER_RETRIES = 4;

    public static void handleWithRetry(List<Operational_Disruption__e> events) {
        try {
            handle(events);
        } catch (Exception e) {
            if (EventBus.TriggerContext.currentContext().retries < MAX_TRIGGER_RETRIES) {
                throw new EventBus.RetryableException('Meridian ingestion failed, retrying: ' + e.getMessage());
            }
            insert NxOpsAudit.build(null, 'ERROR', 'EVENT_INGESTION_FAILED', e.getMessage(), null);
        }
    }

    public static void handle(List<Operational_Disruption__e> events) {
        Set<String> eventIds = new Set<String>();
        Set<String> keys = new Set<String>();
        for (Operational_Disruption__e e : events) {
            if (validate(e) == null) {
                eventIds.add(e.Event_Id__c);
                keys.add(dedupeKey(e));
            }
        }
        Map<String, Recovery_Incident__c> byEvent = new Map<String, Recovery_Incident__c>();
        Map<String, Recovery_Incident__c> byKey = new Map<String, Recovery_Incident__c>();
        for (Recovery_Incident__c i : [
            SELECT Id, Source_Event_Id__c, Dedupe_Key__c, Duplicate_Event_Count__c, Revised_Date__c
            FROM Recovery_Incident__c WHERE Source_Event_Id__c IN :eventIds OR Dedupe_Key__c IN :keys
        ]) {
            byEvent.put(i.Source_Event_Id__c, i);
            if (i.Dedupe_Key__c != null) {
                byKey.put(i.Dedupe_Key__c, i);
            }
        }
        List<Recovery_Incident__c> toInsert = new List<Recovery_Incident__c>();
        Map<Id, Recovery_Incident__c> toUpdate = new Map<Id, Recovery_Incident__c>();
        List<Audit_Event__c> audits = new List<Audit_Event__c>();
        Set<String> seen = new Set<String>();
        for (Operational_Disruption__e e : events) {
            String err = validate(e);
            if (err != null) {
                audits.add(NxOpsAudit.build(null, 'SECURITY', 'EVENT_REJECTED', err, new Map<String, Object>{
                    'event_id' => NxOpsJson.truncate(e.Event_Id__c, 80), 'event_type' => NxOpsJson.truncate(e.Event_Type__c, 40) }));
                continue;
            }
            Recovery_Incident__c existing = byEvent.get(e.Event_Id__c);
            if (existing != null || seen.contains(e.Event_Id__c)) {
                if (existing != null) {
                    bump(existing, toUpdate);
                    audits.add(NxOpsAudit.build(existing.Id, 'EVENT', 'DUPLICATE_EVENT_IGNORED', 'Event ' + e.Event_Id__c + ' already processed.', null));
                }
                continue;
            }
            seen.add(e.Event_Id__c);
            String key = dedupeKey(e);
            Recovery_Incident__c open = byKey.get(key);
            if (open != null) {
                Recovery_Incident__c u = bump(open, toUpdate);
                if (open.Id != null && e.Revised_Date__c != null && (open.Revised_Date__c == null || e.Revised_Date__c > open.Revised_Date__c)) {
                    u.Revised_Date__c = e.Revised_Date__c;
                }
                audits.add(NxOpsAudit.build(open.Id, 'EVENT', 'EVENT_CORRELATED', 'Event ' + e.Event_Id__c
                    + ' merged into open incident for ' + key + '.', null));
                continue;
            }
            Integer delay = (e.Expected_Date__c != null && e.Revised_Date__c != null) ? e.Expected_Date__c.daysBetween(e.Revised_Date__c) : 0;
            Recovery_Incident__c inc = new Recovery_Incident__c(
                Incident_Type__c = e.Event_Type__c,
                Severity__c = delay > 3 ? 'HIGH' : 'MEDIUM',
                Status__c = 'NEW',
                Stage__c = 'CLASSIFY',
                State_Version__c = 0,
                Step_Count__c = 0,
                Stage_Attempt__c = 0,
                Replan_Count__c = 0,
                Duplicate_Event_Count__c = 0,
                Source_System__c = NxOpsJson.truncate(e.Source_System__c, 40),
                Source_Event_Id__c = e.Event_Id__c,
                Dedupe_Key__c = key,
                Supplier_Id__c = e.Supplier_Id__c,
                Purchase_Order_Id__c = e.Purchase_Order_Id__c,
                Product_Id__c = e.Product_Id__c,
                Expected_Date__c = e.Expected_Date__c,
                Revised_Date__c = e.Revised_Date__c,
                Detected_At__c = System.now(),
                Event_Payload__c = NxOpsJson.truncate(e.Payload_JSON__c, 32000)
            );
            toInsert.add(inc);
            byKey.put(key, inc);
        }
        List<Recovery_Incident__c> created = new List<Recovery_Incident__c>();
        Database.SaveResult[] results = Database.insert(toInsert, false);
        for (Integer i = 0; i < results.size(); i++) {
            if (results[i].isSuccess()) {
                created.add(toInsert[i]);
                audits.add(NxOpsAudit.build(toInsert[i].Id, 'EVENT', 'INCIDENT_CREATED', toInsert[i].Incident_Type__c
                    + ' from event ' + toInsert[i].Source_Event_Id__c, null));
            } else {
                Boolean duplicate = false;
                for (Database.Error err : results[i].getErrors()) {
                    duplicate = duplicate || err.getStatusCode() == StatusCode.DUPLICATE_VALUE;
                }
                audits.add(NxOpsAudit.build(null, duplicate ? 'EVENT' : 'ERROR', duplicate ? 'DUPLICATE_EVENT_IGNORED' : 'INCIDENT_CREATE_FAILED',
                    'Event ' + toInsert[i].Source_Event_Id__c + ': ' + results[i].getErrors()[0].getMessage(), null));
            }
        }
        update toUpdate.values();
        insert audits;
        for (Recovery_Incident__c inc : created) {
            NxOpsOrchestrationJob.enqueue(inc.Id, 'CLASSIFY', 0, 0);
        }
    }

    private static Recovery_Incident__c bump(Recovery_Incident__c existing, Map<Id, Recovery_Incident__c> toUpdate) {
        if (existing.Id == null) {
            return existing; // created earlier in this batch
        }
        Recovery_Incident__c u = toUpdate.get(existing.Id);
        if (u == null) {
            u = new Recovery_Incident__c(Id = existing.Id, Duplicate_Event_Count__c = NxOpsOrchestrator.nz(existing.Duplicate_Event_Count__c));
            toUpdate.put(existing.Id, u);
        }
        u.Duplicate_Event_Count__c = u.Duplicate_Event_Count__c + 1;
        return u;
    }

    @TestVisible
    private static String validate(Operational_Disruption__e e) {
        if (String.isBlank(e.Event_Id__c) || !ID_PATTERN.matcher(e.Event_Id__c).matches()) {
            return 'Invalid or missing Event_Id__c';
        }
        if (!SUPPORTED_TYPES.contains(e.Event_Type__c)) {
            return 'Unsupported event type';
        }
        for (String v : new List<String>{ e.Supplier_Id__c, e.Purchase_Order_Id__c, e.Product_Id__c, e.Warehouse_Id__c, e.Order_Id__c }) {
            if (v != null && !ID_PATTERN.matcher(v).matches()) {
                return 'Identifier contains disallowed characters';
            }
        }
        if (e.Event_Type__c == 'SUPPLIER_DELAY') {
            if (String.isBlank(e.Purchase_Order_Id__c) || e.Revised_Date__c == null) {
                return 'SUPPLIER_DELAY requires Purchase_Order_Id__c and Revised_Date__c';
            }
            if (e.Expected_Date__c != null && e.Revised_Date__c < e.Expected_Date__c) {
                return 'Revised date precedes expected date';
            }
        }
        return null;
    }

    @TestVisible
    private static String dedupeKey(Operational_Disruption__e e) {
        String subject = e.Purchase_Order_Id__c != null ? e.Purchase_Order_Id__c
            : (e.Order_Id__c != null ? e.Order_Id__c : e.Product_Id__c + '@' + e.Warehouse_Id__c);
        return (e.Event_Type__c + '|' + subject).left(120);
    }
}
