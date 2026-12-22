# Rulesets

`protect-main.json` is the source of truth for the `main` branch ruleset (M1).

Apply it once (needs repo Admin):

```sh
gh api -X POST repos/OWNER/REPO/rulesets --input .github/rulesets/protect-main.json
```

Update it later:

```sh
gh api -X PUT repos/OWNER/REPO/rulesets/RULESET_ID --input .github/rulesets/protect-main.json
```

- `pr-gate` is the last job of `.github/workflows/pr-gate.yml`. `integration_id` 15368 is GitHub Actions.
- No bypass actors: nobody, including admins, can push to `main` directly.
