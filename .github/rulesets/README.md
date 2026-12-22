# Rulesets

`protect-main.json` is the source of truth for the `main` branch ruleset (milestone M1).
`CI-Kit/scripts/apply-settings.sh` creates it when missing. An existing `protect-main` is left as it is (`UPDATE_RULESET=1` updates it on purpose).

Manual commands (need repo Admin):

```sh
gh api -X POST repos/OWNER/REPO/rulesets --input .github/rulesets/protect-main.json
gh api -X PUT  repos/OWNER/REPO/rulesets/RULESET_ID --input .github/rulesets/protect-main.json
```

- `pr-gate` is the last job of `.github/workflows/pr-gate.yml`. `integration_id` 15368 is GitHub Actions.
- No bypass actors: nobody, including admins, can push to `main` directly.
