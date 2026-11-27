/** Null-safe accessors for untyped JSON plus a canonical serializer used for hashing. */
public inherited sharing class NxOpsJson {
    public static Map<String, Object> parse(String s) {
        if (String.isBlank(s)) {
            return new Map<String, Object>();
        }
        return (Map<String, Object>) JSON.deserializeUntyped(s);
    }

    public static Map<String, Object> obj(Object o) {
        return o == null ? new Map<String, Object>() : (Map<String, Object>) o;
    }

    public static List<Object> arr(Object o) {
        return o == null ? new List<Object>() : (List<Object>) o;
    }

    public static String str(Map<String, Object> m, String k) {
        Object v = m == null ? null : m.get(k);
        return v == null ? null : String.valueOf(v);
    }

    public static Decimal dec(Map<String, Object> m, String k) {
        Object v = m == null ? null : m.get(k);
        return v == null ? null : Decimal.valueOf(String.valueOf(v));
    }

    public static Integer intVal(Map<String, Object> m, String k) {
        Decimal d = dec(m, k);
        return d == null ? null : d.intValue();
    }

    public static Boolean bool(Map<String, Object> m, String k) {
        Object v = m == null ? null : m.get(k);
        return v == null ? false : Boolean.valueOf(v);
    }

    public static Date dateVal(Map<String, Object> m, String k) {
        String s = str(m, k);
        return String.isBlank(s) ? null : Date.valueOf(s);
    }

    /** Deterministic JSON: object keys sorted recursively. Used for plan hashing. */
    public static String canonical(Object o) {
        if (o == null) {
            return 'null';
        }
        if (o instanceof Map<String, Object>) {
            Map<String, Object> m = (Map<String, Object>) o;
            List<String> keys = new List<String>(m.keySet());
            keys.sort();
            List<String> parts = new List<String>();
            for (String k : keys) {
                parts.add(JSON.serialize(k) + ':' + canonical(m.get(k)));
            }
            return '{' + String.join(parts, ',') + '}';
        }
        if (o instanceof List<Object>) {
            List<String> parts = new List<String>();
            for (Object v : (List<Object>) o) {
                parts.add(canonical(v));
            }
            return '[' + String.join(parts, ',') + ']';
        }
        if (o instanceof String) {
            return JSON.serialize(o);
        }
        return String.valueOf(o);
    }

    public static String truncate(String s, Integer max) {
        return s == null ? null : s.abbreviate(max);
    }
}
