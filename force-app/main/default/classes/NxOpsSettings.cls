/** Configuration from Custom Metadata (NxOps_Setting__mdt, NxOps_Approval_Tier__mdt) with safe defaults. */
public inherited sharing class NxOpsSettings {
    @TestVisible
    private static Map<String, String> overrides = new Map<String, String>();

    public class Tier {
        public String code;
        public Integer rank;
        public Decimal maxCost;
        public Decimal minMargin;
        public String permission;

        public Tier(String code, Integer rank, Decimal maxCost, Decimal minMargin, String permission) {
            this.code = code;
            this.rank = rank;
            this.maxCost = maxCost;
            this.minMargin = minMargin;
            this.permission = permission;
        }
    }

    public static String value(String name, String defaultValue) {
        if (overrides.containsKey(name)) {
            return overrides.get(name);
        }
        NxOps_Setting__mdt s = NxOps_Setting__mdt.getInstance(name);
        return (s == null || String.isBlank(s.Value__c)) ? defaultValue : s.Value__c;
    }

    public static Integer intValue(String name, Integer defaultValue) {
        return Integer.valueOf(value(name, String.valueOf(defaultValue)));
    }

    public static Decimal decValue(String name, Decimal defaultValue) {
        return Decimal.valueOf(value(name, String.valueOf(defaultValue)));
    }

    /** Approval tiers ordered by rank (lowest first). Falls back to built-in defaults if CMDT is absent. */
    public static List<Tier> tiers() {
        List<Tier> result = new List<Tier>();
        for (NxOps_Approval_Tier__mdt t : NxOps_Approval_Tier__mdt.getAll().values()) {
            result.add(new Tier(t.DeveloperName, Integer.valueOf(t.Rank__c), t.Max_Recovery_Cost__c,
                t.Min_Revised_Margin_Pct__c, t.Required_Permission__c));
        }
        if (result.isEmpty()) {
            result.add(new Tier('AUTO', 1, 5000, 22, null));
            result.add(new Tier('MANAGER', 2, 25000, 18, 'NxOps_Approve_Manager'));
            result.add(new Tier('DIRECTOR', 3, 250000, -100, 'NxOps_Approve_Director'));
        }
        // insertion sort by rank (small list)
        for (Integer i = 1; i < result.size(); i++) {
            Tier cur = result[i];
            Integer j = i - 1;
            while (j >= 0 && result[j].rank > cur.rank) {
                result[j + 1] = result[j];
                j--;
            }
            result[j + 1] = cur;
        }
        return result;
    }
}
