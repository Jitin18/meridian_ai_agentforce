/**
 * Raised for failures talking to enterprise systems. `isTransient` drives retry decisions:
 * transient (timeouts, 408/429/5xx, or server says retryable) are retried with backoff;
 * permanent (validation, auth, not found) are never retried blindly.
 */
public class NxOpsIntegrationException extends Exception {
    public Boolean isTransient = false;
    public Integer httpStatus;
    public String errorCode;

    public static NxOpsIntegrationException of(Integer status, String code, String message, Boolean isTransient) {
        NxOpsIntegrationException e = new NxOpsIntegrationException(message);
        e.httpStatus = status;
        e.errorCode = code;
        e.isTransient = isTransient;
        return e;
    }
}
