# Repository rulesets

Rulesets are repository settings, so a file here does nothing until it is applied. These JSON files are the
reviewed source of truth. When you change one, re-apply it.

| File | Applies to | Rules |
|---|---|---|
| [main.json](main.json) | the default branch (`main`) | Pushes must go through a PR (0 approvals, squash or rebase only). The `ci-ok` check from [ci.yml](../workflows/ci.yml) must pass. Linear history; no force pushes; no deletion. Repo admins may bypass only when merging a PR, never to push directly. |

`integration_id` `15368` pins `ci-ok` to GitHub Actions, so no other app can post that status. Approvals are 0 because
a solo maintainer can't approve their own PR. Raise the count, and turn on `require_code_owner_review`, once there is a
second maintainer (or Phase 7's reviewer agent).

## Apply

UI: **Settings → Rules → Rulesets → New ruleset → Import a ruleset**, then pick the file.

CLI (needs repo admin):

```bash
# create
gh api -X POST repos/archistrate/archistrate-platform/rulesets --input .github/rulesets/main.json
# update: find the id, then PUT
gh api repos/archistrate/archistrate-platform/rulesets --jq '.[] | "\(.id) \(.name)"'
gh api -X PUT repos/archistrate/archistrate-platform/rulesets/<id> --input .github/rulesets/main.json
```

Apply the ruleset only after `ci.yml` is on `main` and has run once. Until then, GitHub has never seen a `ci-ok` check,
and every PR would wait on it.
