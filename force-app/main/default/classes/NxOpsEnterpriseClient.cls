/**
 * The only path from Meridian to external systems. Agents never construct HTTP requests themselves:
 * endpoints are fixed Named Credentials, paths are code constants, and every write carries an
 * Idempotency-Key. Responses are untrusted data and are parsed, never executed or obeyed.
 */
public inherited sharing class NxOpsEnterpriseClient {
    public static final String ERP = 'NxOps_Enterprise_API';
    public static final String ENGINE = 'NxOps_Optimization_API';
    private static final Integer TIMEOUT_MS = 20000;

    public Integer calls = 0;
    public List<String> callLog = new List<String>();

    public Map<String, Object> get(String namedCredential, String path, Map<String, String> params) {
        return send('GET', namedCredential, path + query(params), null, null);
    }

    public Map<String, Object> post(String namedCredential, String path, Object body, String idempotencyKey) {
        return send('POST', namedCredential, path, body, idempotencyKey);
    }

    @TestVisible
    private static String query(Map<String, String> params) {
        if (params == null || params.isEmpty()) {
            return '';
        }
        List<String> keys = new List<String>(params.keySet());
        keys.sort();
        List<String> parts = new List<String>();
        for (String k : keys) {
            if (params.get(k) != null) {
                parts.add(EncodingUtil.urlEncode(k, 'UTF-8') + '=' + EncodingUtil.urlEncode(params.get(k), 'UTF-8'));
            }
        }
        return parts.isEmpty() ? '' : '?' + String.join(parts, '&');
    }

    private Map<String, Object> send(String method, String nc, String path, Object body, String idempotencyKey) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint('callout:' + nc + path);
        req.setMethod(method);
        req.setTimeout(TIMEOUT_MS);
        req.setHeader('Accept', 'application/json');
        if (body != null) {
            req.setHeader('Content-Type', 'application/json');
            req.setBody(JSON.serialize(body, true));
        }
        if (idempotencyKey != null) {
            req.setHeader('Idempotency-Key', idempotencyKey);
        }
        calls++;
        callLog.add(method + ' ' + path);
        HttpResponse res;
        try {
            res = new Http().send(req);
        } catch (CalloutException e) {
            throw NxOpsIntegrationException.of(0, 'CALLOUT_FAILED', e.getMessage(), true);
        }
        Integer status = res.getStatusCode();
        String text = res.getBody();
        if (status >= 200 && status < 300) {
            try {
                return NxOpsJson.parse(text);
            } catch (Exception e) {
                throw NxOpsIntegrationException.of(status, 'INVALID_RESPONSE', 'Response was not a JSON object', false);
            }
        }
        String code = 'HTTP_' + status;
        String message = NxOpsJson.truncate(text, 250);
        Boolean retryable = status == 408 || status == 429 || status >= 500;
        try {
            Map<String, Object> err = NxOpsJson.obj(NxOpsJson.parse(text).get('error'));
            if (err.containsKey('code')) {
                code = NxOpsJson.str(err, 'code');
                message = NxOpsJson.truncate(NxOpsJson.str(err, 'message'), 250);
            }
            // A server can downgrade a 5xx to permanent, but cannot make a 4xx validation error retryable.
            if (err.containsKey('retryable') && status >= 500) {
                retryable = NxOpsJson.bool(err, 'retryable');
            }
        } catch (Exception ignored) {
            // non-JSON error body; keep HTTP-derived classification
        }
        throw NxOpsIntegrationException.of(status, code, message, retryable);
    }
}
