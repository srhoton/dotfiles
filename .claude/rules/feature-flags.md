---
paths:
  - "**/sherpa/runtime-config.yml"
  - "**/FeatureFlags.*"
  - "**/*fme*"
  - "**/split.yaml"
---

# Feature Flags (Harness FME)
- Source: Confluence page 4383539215, "Fullbay Next Feature Flags". Port blueprint: `fme_feature_flag` (identifier is the Harness UUID, `$title` is the flag name, `env_<dev|qa|stage|demo|prod>_status` is empty when the flag is not in that environment).
- New feature toggles and gated rollouts go to FME, never to `sherpa/runtime-config.yml`. Operational config (for example `PUBLISH_ENABLED`, `integTestTtlEnabled`) is not a feature flag and stays there. Existing `runtime-config.yml` flags are not migrated.

## Naming, tags, key
- Name `{scope}_{feature}`: the scope is the repo's 3-letter prefix (or `platform` / `cross-domain`), the feature is hyphen-separated words. The name matches `^[A-Za-z][A-Za-z0-9_-]*$`. It lives in one constants place in the code.
- Tags: `domain:<scope>`, `owner:engineering`, `sunset-date:<YYYY-MM-DD|tbd>`.
- Traffic type: account, user or customer. The key the code passes is that entity's registered PUID (ADR 20260120, prefixed base62 ids): `act_` for account, the registered customer or user prefix otherwise, never a legacy numeric id.
- Describe whether the flag is long-lived or a release flag.

## Fail closed
- `control`, any unknown treatment, and an SDK that is not ready or failed to init all mean OFF.
- The OFF path equals today's behaviour (backwards compatible).
- Tests cover on, off, control and not-ready.

## SDKs
- Java: `com.fullbay.fme:idp-fme-lib`. `@Inject SplitClient` and `getTreatment(key, flag)`; set `%test.fme.enabled=false`. Example: `fin-fees-fun` (a `FeatureFlags` constants class, `SplitClient` mocked in tests).
- TypeScript: `@fullbay/idp-fme-node-lib`. Example: `ath-member-fun` (`src/__mocks__/idp-fme-node-lib.js`).
- UIX: `useFeatureFlag` / `useFeatureFlagValue` from aps-common-uix-lib.

## Port actions
- `fme_create_flag`: inputs `name`, `traffic_type`, `description`, `tags`, `comment`. The new flag is in no environment. Only ACTIVE flags are synced into Port, so zero matches does not prove a name is free in Harness: a create that fails with a name-exists or conflict error means pick a new name, not retry.
- `fme_change_nonprod`: runs on the entity (`entityIdentifier` = its Harness UUID); inputs `environment` (dev or qa), `operation`, `definition`, `comment` (the Harness audit reason); operations `add_to_env`, `update`, `kill`, `restore`, `remove_from_env`; no approval.
- `fme_change_prod`: the same for stage, demo and prod; needs Port approval. `/deliver` may only request an `add_to_env` with the pinned OFF definition below, and never approves it.
- Also `fme_set_tags`, `fme_archive_flag` and `fme_archive_flag_prod`.

## Pinned OFF definition
The only `definition` `/deliver` sends, for every environment. `/deliver` Phase 4 step 2a pre-flights the action input names and the `add_to_env` operation with `list_actions` before the first run; re-check this definition against it too when the action definitions change.

```yaml
default_treatment: 'off'
baseline_treatment: 'off'
traffic_allocation: 100
treatments:
- name: 'on'
- name: 'off'
default_rule:
- treatment: 'off'
  size: 100
```
