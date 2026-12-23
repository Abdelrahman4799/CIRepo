# Deploy runbook (M4): test VM, `qa`, `staging`, `sandbox`

This is for **testing the CI/CD on a local Hyper-V VM**, not for production. When the work moves to
`enspct/platform`, the workflows and scripts stay the same. Only the host, the runners and the GitHub
settings change (see the end of this page).

## What runs where

| Piece | Where | File |
|---|---|---|
| Build, checks, package, publish `build-N` | GitHub-hosted runners | `.github/workflows/release.yml` |
| Deploy to `qa` after every green `main` build | `qa` runner on the VM | `release.yml` → `deploy-env.yml` |
| Promote a build to `staging` (manual, Engineering) | `staging` runner on the VM | `promote-staging.yml` → `deploy-env.yml` |
| Roll back an environment (manual, Engineering) | that environment's runner | `rollback.yml` → `deploy-env.yml` |
| Deploy a branch's dry-run package (tests) | `sandbox` runner | `sandbox-deploy.yml` → `deploy-env.yml` |
| Deploy steps on the host | VM, Windows PowerShell 5.1 | `.github/deploy/Deploy-Release.ps1` + `DeployLib.psm1` |
| One-time environment setup | VM, as admin | `.github/deploy/Initialize-Environment.ps1` |
| Runner guard (only deploy workflows may run) | VM, before every job | `.github/deploy/runner-job-started.ps1` via `Install-RunnerHook.ps1` |

Deploy order on the host: **1. back up the database** (required on `staging`) → **2. apply migrations**
in one transaction (old app keeps running; a partly applied migration restores the backup) → **3. switch**
to the new release and wait for `/health` to show the new SHA. If it doesn't, it **switches back
automatically** and uploads the logs. A rollback does step 3 only.

---

## 1. Create the VM (once, about 1–2 hours)

1. Turn on Hyper-V on the laptop (PowerShell as admin, then reboot):
   ```powershell
   Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
   ```
2. Download the **Windows Server 2025 evaluation** ISO (Microsoft Evaluation Center, free for 180 days).
3. Hyper-V Manager → New VM:
   - Generation 2, 2 vCPU, 6 GB RAM, 80 GB disk.
   - Network: **Default Switch**.
   - Install Windows Server (Desktop Experience).
4. Inside the VM, as admin:
   ```powershell
   winget install --id Git.Git --scope machine
   winget install --id GitHub.cli --scope machine
   ```
   Then install **SQL Server 2022 (or later) Developer** edition:
   - choose **Mixed Mode** (SQL Server and Windows authentication);
   - add yourself as SQL admin.
5. Take a Hyper-V **checkpoint** named `clean`.

## 2. Prepare the three environments (on the VM, as admin)

Copy the repo's `.github\deploy` folder to the VM (e.g. `C:\cirepo-setup\deploy`), then run:

```powershell
cd C:\cirepo-setup\deploy
.\Initialize-Environment.ps1 -Environment qa      -Port 5081
.\Initialize-Environment.ps1 -Environment staging -Port 5082
.\Initialize-Environment.ps1 -Environment sandbox -Port 5089
```

Each run creates, for that environment only:
- a folder `C:\apps\cirepo\<env>` (releases, config, backups, logs), locked with ACLs;
- a scheduled task `cirepo-<env>` that runs the app as LOCAL SERVICE and starts it at boot;
- a database `cirepo_<env>` with two SQL logins:
  - `_deploy`, the owner, used for backup, migrations and restore;
  - `_app`, which can only read and write data.

The new passwords go to `C:\ProgramData\cirepo-setup\<env>-secrets.txt`, which only admins can read.
Copy them into GitHub (step 3), then **delete the file**. The script also prints the variables to set.

## 3. GitHub settings (repo admin: Mohamed Emad)

**Repository**
- **Make the repo private** while self-hosted runners are attached. On a public repo, an outside pull request could try to run code on the VM. The runner guard refuses it, but private is safer.
- Settings → Actions → General: "Require approval for all external contributors".
- Repository variable **`QA_DEPLOY_ENABLED=true`**: set it only after the `qa` runner is online (step 4). Until then, merges build and publish as before, without a `qa` deploy.
- Repository variables already in use: `ENGINEERING_REVIEWERS`. New and optional:
  - `QA_SIGNOFF_REQUIRED` (`true` = QA must sign off before promotion).

**Environments** (Settings → Environments)

| Setting | `qa` | `staging` | `sandbox` |
|---|---|---|---|
| Deployment branches | `main` only | `main` only | all branches |
| Required reviewers | – | **Engineering** (e.g. `MuhammadEmad96`) | – |
| Secret `APP_DB_CONNECTION` | from `qa-secrets.txt` | from `staging-secrets.txt` | from `sandbox-secrets.txt` |
| Secret `DEPLOY_DB_CONNECTION` | from `qa-secrets.txt` | from `staging-secrets.txt` | from `sandbox-secrets.txt` |
| Variable `INSTALL_ROOT` | `C:\apps\cirepo\qa` | `C:\apps\cirepo\staging` | `C:\apps\cirepo\sandbox` |
| Variable `APP_PORT` | `5081` | `5082` | `5089` |
| Variable `TASK_NAME` | `cirepo-qa` | `cirepo-staging` | `cirepo-sandbox` |
| Variable `BACKUP_REQUIRED` | – (`false`) | **`true`** | – |
| Optional | `HEALTH_TIMEOUT_SEC` (90), `KEEP_RELEASES` (5), `KEEP_BACKUPS` (5), `APP_URLS` (`http://127.0.0.1:<port>`) | same | same |

Secrets are per environment, so a `qa` job can never read `staging` secrets (Task 5.5).

## 4. Runners (on the VM, as admin, one per environment)

For each environment:
1. GitHub → Settings → Actions → Runners → **New self-hosted runner** → Windows x64. Download it into its own folder, e.g. `C:\actions-runner\qa`.
2. Configure it with its label, as a service:
   ```powershell
   .\config.cmd --url https://github.com/MohamedEmad-CodeLab/CIRepo --token <token from the page> `
     --name vm-qa --labels deploy-qa --runasservice --windowslogonaccount "NT AUTHORITY\SYSTEM"
   ```
   Use `deploy-staging` / `vm-staging` and `deploy-sandbox` / `vm-sandbox` for the other two.
3. Install the guard, which refuses any job that isn't a deploy workflow:
   ```powershell
   C:\cirepo-setup\deploy\Install-RunnerHook.ps1 -RunnerDir C:\actions-runner\qa -Environment qa -Repository MohamedEmad-CodeLab/CIRepo
   ```

The guard (`runner-job-started.ps1`) runs before every job:
- **`qa` / `staging` runners:** only `release.yml`, `promote-staging.yml` or `rollback.yml` from `main`.
- **`sandbox` runner:** only `sandbox-deploy.yml` or `rollback.yml`, started by hand.
- **Never** a pull request job.

It runs from `C:\ProgramData`, so a branch can't change it. On a personal repo this replaces runner groups (Task 5.2).

**The VM must be on for deploys.** If it's off, the deploy job waits in the queue (up to 24 hours) and runs when the runner is back.

## 5. Everyday use

| I want to… | Do this |
|---|---|
| Deploy to `qa` | Merge a PR. The release run ends with **Deploy to qa**. If builds finish out of order, `qa` never goes back to an older build |
| Promote to `staging` | Actions → **Promote to staging** → Run workflow on `main`, optionally with `build-N` (empty = what `qa` runs). Only an Engineering member can start it, only for a build that passed `qa`. Then an Engineering reviewer approves the `staging` deployment |
| Roll back | Actions → **Roll back** → environment (+ optional `build-N`). Default: the previous older build verified on that environment. No database restore; data is kept |
| See what runs where | Repo home → **Deployments**, or `/health` on the VM (`http://127.0.0.1:5081/health`) |
| QA sign-off (if `QA_SIGNOFF_REQUIRED=true`) | `gh api -X POST repos/MohamedEmad-CodeLab/CIRepo/statuses/<sha> -f state=success -f context=qa-signoff` |

**Never cancel a running deploy.** Use a rollback instead. If a deploy job was killed anyway, the next
deploy finds the stale lock, takes it over, and checks everything again.

## 6. Testing the M4 "done when" list (use `sandbox`, nothing is merged)

Make a branch with the change, run **Release Package** on that branch (a dry run), then run
**Sandbox deploy** with that run's id.

| Test | Branch change | Expected |
|---|---|---|
| Failed migration leaves the old app running | a migration with `migrationBuilder.Sql("SELECT * FROM NoSuchTable")` | Deploy fails at step 2, `/health` still shows the old SHA, `__EFMigrationsHistory` unchanged |
| Failed health check switches back | an app that crashes at start (e.g. `throw` in `Program.cs`) | Health times out, switches back automatically, `/health` shows the old SHA, `deploy-logs-*` artifact attached |
| Rollback without restoring the database | none: deploy two good builds, add a row via `POST /api/items`, run **Roll back** (sandbox) | Previous SHA on `/health`, the row is still there, no backup/restore in the log |
| `staging` needs Engineering and `qa` passed | Promote a build that never ran on `qa`, and/or start it as a non-Engineering user | `check` job fails, `staging` untouched |
| Green merge reaches `qa` | any normal PR | Release run → Deploy to qa ✅, Deployments shows `qa` = that build |

**Done on real self-hosted runners (2026-12-22):** all of the above plus promotion, queueing and the guard passed on a fork with a Hyper-V VM (tests T1–T10). Results are in `docs/M4-technical-plan.md` §0.1.

Already tested before any VM existed:
- **Locally (33/33)**, against the real `build-2` package and a local SQL Server: backup, migrations, failed and partly applied migrations, failed health check with switch back, rollback keeping data, a tampered package refused, the lock, retention and the config check.
- **On a GitHub-hosted Windows Server 2025 with SQL Server Express, mixed mode (31/31)**:
  - `Initialize-Environment.ps1` for all three environments: scheduled tasks as LOCAL SERVICE, ACLs, SQL logins;
  - login isolation: a `qa` login can't open the `staging` DB, and the app login can't change the schema;
  - `Deploy-Release.ps1` exactly as the workflow calls it, with `qa` and `staging` running side by side;
  - backup required on `staging`, failed migration, partly applied migration restored by the deploy login, failed health check switching back, rollback keeping data written by the app;
  - the task restarting the current release on its own (as at boot);
  - the runner guard refusing a non-deploy workflow.
- **Promote and Engineering scripts (6/6)** against this repo, read-only. (Release retention, issue #3, was fixed in #39.)

## 7. When something goes wrong

| Symptom | Meaning / fix |
|---|---|
| `Migrations failed and were rolled back` | Nothing changed; the old app runs. Fix the migration and merge again |
| `…undone by restoring the backup` | Part of the migration ran outside its transaction; the backup was restored. Check the migration |
| `…no backup to restore. The database needs manual repair` | Only possible on `qa`/`sandbox` when the backup failed. Restore by hand from `C:\apps\cirepo\<env>\backups` |
| `Health check failed … switched back … healthy` | The new build didn't start or didn't report its SHA. See the `deploy-logs-*` artifact |
| `… The environment is DOWN` | The previous build also failed to start. Run **Roll back** with an explicit older `build-N`, then check the logs |
| `Server config still has values to set: X` | The app has a new secret setting. Add it to the deploy (`Write-ServerConfig`) and the environment secrets |
| `Another deploy is running` | Only if two runs overlapped outside GitHub's queue. Wait, or delete `deploy.lock` if its process is gone |
| Job refused by the deploy runner guard | A non-deploy workflow targeted a deploy runner. Intended |
| `Secret APP_DB_CONNECTION is not set`, although it is set on the environment | The workflow that calls `deploy-env.yml` lacks `secrets: inherit`. Every caller needs it (actions/runner#4453) |

## 8. Known limits of the test setup (fix on the real server)

- **Runners run as SYSTEM** and the apps run as **LOCAL SERVICE**, shared by all three environments. GitHub secrets are still separate per environment, but on the VM disk one environment could read another's config. On the real server, use one service account per environment and per runner.
- **The app runs as a scheduled task, not a Windows service.** A service needs the `Microsoft.Extensions.Hosting.WindowsServices` package, i.e. an app change and a lockfile update.
- **The API doesn't serve the web files yet.** The package contains `web\`, but the API doesn't host it. Add static file hosting, or IIS, when the web app needs to be reachable.
- **Health only checks the SHA**, not the database connection.

## 9. Moving to `enspct/platform`

The same files carry over. Then:
- **Runners:** install on the real server, registered to `enspct/platform`, in a **runner group** restricted to `deploy-env.yml` on `main`. Keep the guard.
- **Who may promote and roll back:** replace `ENGINEERING_REVIEWERS` with a `@enspct/engineering` membership check, using a GitHub App token.
- **`staging` approval:** on GitHub Team, private repos have no required reviewers on environments. The Engineering-only check in `promote-staging.yml` still applies. Enterprise adds the reviewer step.
- **Per environment:** run `Initialize-Environment.ps1` on the real server and set each environment's secrets and variables.
