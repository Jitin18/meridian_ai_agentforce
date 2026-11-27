# Org-specific configuration (not part of the default deploy)

These files contain values that differ per org (usernames), so they are kept out of `force-app`.

## PlatformEventSubscriberConfig

`platformEventSubscriberConfigs/OperationalDisruptionTrigger.platformEventSubscriberConfig-meta.xml.template`
makes `OperationalDisruptionTrigger` run as a named integration user instead of the Automated Process user, so the
orchestration Queueables it enqueues can use the `NxOps_Enterprise_Auth` external-credential principal.

1. Create or choose an integration user and assign `NxOps_Orchestration_Runtime`.
2. Copy the template, drop `.template`, replace `REPLACE_WITH_INTEGRATION_USERNAME`.
3. `sf project deploy start --metadata-dir` / `--source-dir org-config -o <alias>` (after `force-app` is deployed).
