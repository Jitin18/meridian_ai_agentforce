"""Generates idempotent anonymous Apex that seeds the Salesforce side of the demo from the shared seed file.

Creates/updates: Account (by name), Product2 (by ProductCode), standard PricebookEntry, Order + OrderItem,
Delivery_Commitment__c (upsert by ERP_Order_Id__c). Run AFTER force-app is deployed:

  .venv/bin/python demo/scripts/generate_salesforce_seed.py > /tmp/meridian_seed.apex
  sf apex run -o <alias> -f /tmp/meridian_seed.apex
"""
import json
from pathlib import Path

seed = json.loads((Path(__file__).resolve().parents[2] / "demo/seed-data/enterprise_seed.json").read_text())
customers = {c["customer_id"]: c for c in seed["customers"]}
products = {p["product_id"]: p for p in seed["products"]}
order = next(o for o in seed["sales_orders"] if o["order_id"] == "ORD-1001")
c, p = customers[order["customer_id"]], products[order["product_id"]]
y, m, d = order["need_by_date"].split("-")
print(f"""// GENERATED from demo/seed-data/enterprise_seed.json (SIMULATED data). Idempotent.
String acctName = '{c['name']}';
List<Account> accts = [SELECT Id FROM Account WHERE Name = :acctName LIMIT 1];
Account a = accts.isEmpty() ? new Account(Name = acctName) : accts[0];
upsert a;
List<Product2> prods = [SELECT Id FROM Product2 WHERE ProductCode = '{p['product_id']}' LIMIT 1];
Product2 prod = prods.isEmpty() ? new Product2(Name = '{p['name']}', ProductCode = '{p['product_id']}', IsActive = true) : prods[0];
upsert prod;
Id stdPb = [SELECT Id FROM Pricebook2 WHERE IsStandard = true LIMIT 1].Id;
List<PricebookEntry> pbes = [SELECT Id FROM PricebookEntry WHERE Pricebook2Id = :stdPb AND Product2Id = :prod.Id LIMIT 1];
PricebookEntry pbe = pbes.isEmpty() ? new PricebookEntry(Pricebook2Id = stdPb, Product2Id = prod.Id, UnitPrice = {order['unit_price']}, IsActive = true) : pbes[0];
upsert pbe;
List<Delivery_Commitment__c> dcs = [SELECT Id, Order__c FROM Delivery_Commitment__c WHERE ERP_Order_Id__c = '{order['order_id']}' LIMIT 1];
Id orderId = dcs.isEmpty() ? null : dcs[0].Order__c;
if (orderId == null) {{
    Order o = new Order(AccountId = a.Id, EffectiveDate = Date.today(), Status = 'Draft', Pricebook2Id = stdPb,
        Description = 'Meridian demo order {order['order_id']} (SIMULATED)');
    insert o;
    insert new OrderItem(OrderId = o.Id, PricebookEntryId = pbe.Id, Quantity = {order['quantity']}, UnitPrice = {order['unit_price']});
    orderId = o.Id;
}}
upsert new Delivery_Commitment__c(Name = '{order['order_id']} commitment', Account__c = a.Id, Order__c = orderId,
    ERP_Order_Id__c = '{order['order_id']}', Promised_Date__c = Date.newInstance({int(y)}, {int(m)}, {int(d)}),
    Service_Tier__c = '{c['service_tier']}', SLA_Penalty_Per_Day__c = {c['sla_penalty_per_day']},
    Max_Delay_Days__c = {c['max_delay_days']}, Committed_Quantity__c = {order['quantity']}, Status__c = 'ACTIVE')
    Delivery_Commitment__c.ERP_Order_Id__c;
System.debug('Meridian seed complete: account ' + a.Id + ', order ' + orderId);""")
