# M4: Deploy, Promote & Roll Back (`qa` → `staging`): Technical Plan

| | |
|---|---|
| **Target repo** | `MohamedEmad-CodeLab/CIRepo` (trial; mirrors `enspct/platform`) · local clone `C:\Users\LENOVO\testDT\CIRepo` |
| **Base** | `main` @ `01b74c6` (M1–M3 done) |
| **Sources** | Linear P-ENS-36 milestone **M4** (tasks 4.1–4.11), **Req 5** and the server-retention part of **Req 4** in the project spec, M4's dependency on **M5 tasks 5.1–5.3**, and issues #3/#4 found while testing M3 |
| **Status** | **Implemented on branch `ci/m4-deploy`; all "done when" tests pass end to end** on a fork (`Abdelrahman4799/CIRepo`) with real self-hosted runners on a Hyper-V VM (T1–T10, §0.1). Also tested locally (33/33) and on a GitHub-hosted Windows Server 2025 + SQL Server Express (31/31). R12 (release retention, issue #3) was fixed by Mohamed Emad in #39 (ENS-12) |
| **Date** | 2026-12-22 |

---

## 0. Implementation status (2026-12-22)

| Area | Files | State |
|---|---|---|
| Deploy engine (backup → migrations → switch + health → switch back; rollback; retention; lock) | `.github/deploy/DeployLib.psm1`, `Deploy-Release.ps1` | ✅ Written, **33/33 local checks passed** against the real `build-2` package and a local SQL Server (throwaway DB) |
| Environment setup (folders + ACLs, scheduled task, DB + 2 logins, secrets file) | `.github/deploy/Initialize-Environment.ps1` | ✅ Written; runs on the VM only (needs admin + Mixed Mode SQL) |
| Runner guard (Task 5.2 on a personal repo) | `.github/deploy/runner-job-started.ps1`, `Install-RunnerHook.ps1` | ✅ 11/11 allow/refuse cases checked locally |
| Deploy workflow (`deployment: false` + own deployment record with the real build SHA) | `.github/workflows/deploy-env.yml` | ✅ Tested on real self-hosted runners (T1–T10). Two fixes found there, see §0.1 |
| qa auto deploy | `release.yml` → job `deploy-qa` (skip-if-older) | ✅ |
| Promote to staging (Engineering starter + qa passed + package exists + env reviewers) | `promote-staging.yml`, `.github/scripts/promote-check.sh`, `engineering-actor.sh` | ✅ |
| Rollback | `rollback.yml` | ✅ |
| Sandbox (dry-run package from a branch, for failure tests) | `sandbox-deploy.yml` | ✅ |
| GitHub release retention fix (issue #3) | `.github/scripts/retention.sh` | ✅ Fixed by Mohamed Emad in #39 (ENS-12): protects the last 2 deployments per environment that ever reached success. Rollback uses the packages kept on the server, so it does not depend on GitHub releases |
| Temporary package artifact (issue #4) | `release.yml`: `retention-days: 1` | ✅ |
| API serves the web files | — | ⏸ Deferred (needs the .NET 10 SDK to build and test; not required by M4) |

### 0.1 End-to-end results on real self-hosted runners (2026-12-22)

Fork `Abdelrahman4799/CIRepo` (public, so environments and required reviewers work on GitHub Free) with three runners (`deploy-qa`, `deploy-staging`, `deploy-sandbox`) on a Hyper-V VM: Windows Server 2025, SQL Server 2022 Developer (Mixed Mode), set up with `Initialize-Environment.ps1` and `Install-RunnerHook.ps1`.

| Test | Covers | Result |
|---|---|---|
| T1 Merge → `qa` automatically | AT1, R2 | ✅ `build-4` deployed, health shows the SHA, deployment `qa` = success |
| T2 Two merges seconds apart | R5 | ✅ No overlap; the older build was skipped (a newer one was already deployed); `qa` ends on the newest |
| T3 Promote by a non-Engineering user | AT2, R3 | ✅ Refused before `staging` |
| T4 Promote a build never on `qa` / a missing build | AT2, R3, R4 | ✅ Both refused ("has not passed qa" / "no release package") |
| T5 Promote with the tag empty | R3, R4, R6 | ✅ Waits for the `staging` reviewer; after approval deploys the build `qa` runs, backup written first |
| T6 Roll back `qa` | AT5, R10 | ✅ Previous build, no backup or migrations, a row written through the app is kept, `staging` unaffected |
| T7 Migration that fails on existing data (`sandbox`) | AT3, R7 | ✅ Rolled back, old app keeps running, migration history unchanged |
| T8 App that crashes on start (`sandbox`) | AT4, R8 | ✅ Switched back automatically; the `deploy-logs` artifact holds the crash message |
| T9 Pull request with a job on `deploy-qa` | R14 | ✅ The runner guard refused it before any step ran |
| T10 `qa` logins against `staging` / `sandbox` | R15, R16 | ✅ Refused by SQL Server (Msg 916); each environment's job gets only its own secrets |

**Fixed during these tests (both only show on real runners):**
- **Environment secrets in the reusable workflow:** the DB connection secrets were empty in `deploy-env.yml` although the environment's variables arrived. A called workflow gets its environment's secrets only when the caller passes `secrets: inherit` (actions/runner#4453). Added to the four callers.
- **Deployment record:** the JSON body piped from Windows PowerShell on the runner service reached GitHub as invalid ("Problems parsing JSON"). It is now written to a file and passed with `--input <file>`.

Not covered on the VM (covered by the local and Windows Server tests): a partly applied migration restored from the backup, and server retention deleting old releases (too few builds deployed yet).

**Changes from the original plan below:**
- **D1:** a local Hyper-V VM, for testing only.
- **D2/D3:** a **scheduled task** per environment instead of a Windows service and a `current` junction. A service needs a new NuGet package and a lockfile update. The task's action is pointed at the release folder on each switch, so there's no junction to replace.
- **Runner guard:** a job-started hook on each runner refuses anything that isn't a deploy workflow. That's the Task 5.2 protection on a personal repo, which has no runner groups.

---

## 1. Requirements

Every requirement M4 must meet, with an ID used in the rest of this plan.

### 1.1 Environments & triggers
| ID | Requirement | Source |
|---|---|---|
| **R1** | Two Windows environments in GitHub: `qa` and `staging` | 4.1, Req 5 |
| **R2** | `qa` deploys **automatically** on every green `main` | 4.2, Req 5 |
| **R3** | `staging` deploys **only by manual promotion**, **after `qa` passed**, **with Engineering team approval** | 4.3, Req 5 |
| **R4** | **Never rebuild** on promote: deploy the existing package; **fail if it's missing** | 4.4, Req 5 |
| **R5** | **One deploy at a time per environment**: no overlap, a running deploy is **never cancelled**, a waiting deploy **jumps to the newest build** | 4.5, Req 5 |

### 1.2 Deploy steps (strict order)
| ID | Requirement | Source |
|---|---|---|
| **R6** | Step 1: **DB backup** before deploy, **mandatory on `staging`** | 4.6, Req 5 |
| **R7** | Step 2: **apply SQL migrations before switching app code**. On failure: **stop, old app keeps running**; if **partly applied → restore the backup** | 4.7, Req 5 |
| **R8** | Step 3: **switch to the new release**, check that **live health shows the new SHA within a time limit**. On failure: **switch back to the previous SHA automatically and show the logs** | 4.8, Req 5 |
| **R9** | The health page shows the **SHA of the running build** | 4.9 |

### 1.3 Rollback & clean-up
| ID | Requirement | Source |
|---|---|---|
| **R10** | **Rollback** to an **earlier verified** package, **without restoring the DB** and **without losing post-release data** | 4.10, Req 5 |
| **R11** | **Server retention**: limit kept **releases and DB backups**; **never delete** the deployed build or **rollback-eligible** builds | 4.11, Req 4 |
| **R12** | GitHub release retention must also protect deployed and rollback builds. Fixes **issue #3**: the previous deployment becomes `inactive` and loses protection | Req 4, M3 issue #3 |

### 1.4 Dependencies from M5 (must be done before or with M4)
| ID | Requirement | Source |
|---|---|---|
| **R13** | Self-hosted GitHub runners on the shared Windows server, **one per environment**, used **only for deploy jobs** | 5.1 |
| **R14** | PR Gate jobs can **never** use these runners (labels + runner groups) | 5.2, Req 3 |
| **R15** | `qa` and `staging` isolated on the shared host: **own database, app process and port, credentials and config, disk clean-up** | 5.3, Req 5 |
| **R16** | Least-privilege job permissions; **environment-scoped secrets** (a `qa` job can't read `staging` secrets) | 5.4, 5.5 (applied to deploy jobs) |

### 1.5 "Done when" (acceptance tests)
| ID | Test |
|---|---|
| **AT1** | A green merge reaches `qa` with **no manual step** |
| **AT2** | `staging` **can't** be deployed **without Engineering approval**, or **before `qa` passed** |
| **AT3** | A **failed migration leaves the old app running** |
| **AT4** | A **failed health check switches back** to the previous release automatically |
| **AT5** | A **rollback works without restoring the database** |

**Out of scope (spec):** merge queue, per-PR previews, `v*.x` branches, multi-server rolling upgrades, canaries, nightly performance, mobile, distributed cache. **Alerts (5.6/5.7)** belong to M5. M4 only has to **surface logs** (R8).

---

## 2. What already exists (M1–M3)

| Item | State | Used by M4 for |
|---|---|---|
| `release.yml` → immutable GitHub Release `build-<N>` with `cirepo-build-<N>-<sha7>.zip`, `.zip.sha256`, `manifest.json` | ✅ | The **only** thing M4 deploys (R4) |
| Package layout: `app/` (self-contained win-x64), `web/`, `db/migrations.sql` (idempotent, tested twice on SQL Server), `config/appsettings.Production.template.json`, `install.ps1`, `SHA256SUMS` | ✅ | Install + migrate |
| `install.ps1`: checksum, unpack to `<root>\releases\<name>`, never overwrite, copies server config | ✅ | Reused as the install step |
| `/health` returns `{status, sha}` from `Build:Sha` (filled in at package time) | ✅ **R9 already met** | Health check in R8 |
| App doesn't run migrations at startup | ✅ | The deploy controls migrations |
| Retention (`retention.sh`) | ⚠️ protection bug (issue #3) | R12: fixed in #39 (ENS-12) |
| API serves the built web files | ❌ | Added in §6 so one process per env serves both |
| Anything for deploys (environments, runners, workflows, scripts) | ❌ | This plan |

---

## 3. Decisions and prerequisites

| # | Decision | Choice in this plan | Why |
|---|---|---|---|
| D1 | Trial deploy host | **A local Hyper-V VM** (Windows Server 2025 evaluation + SQL Server Developer), for testing the CI/CD only. **Not** the laptop itself | Free and resettable with checkpoints. Self-hosted runners execute repo code, so they need a disposable machine |
| D2 | How the app runs | **One scheduled task per environment** (`cirepo-qa`, `cirepo-staging`, `cirepo-sandbox`) running `CiRepo.Api.exe` as LOCAL SERVICE, started at boot, each on **its own port** (qa `5081`, staging `5082`, sandbox `5089`) | No app change and no IIS. A Windows service would need `Microsoft.Extensions.Hosting.WindowsServices` |
| D3 | How "switch release" works | Stop the task, point its action at `releases\<package>\app`, start it. `state.json` records current + verified history | Switching and switching back is a restart. No junction to remove |
| D4 | Where secrets live | **GitHub environment secrets** (`qa` / `staging`), written to the env's server config on each deploy, with an ACL limited to that env's service account | R16: qa jobs can't read staging secrets. Config isn't stored in the repo |
| D5 | `staging` approval | **Two layers:** (a) the `staging` environment has **required reviewers = Engineering** (works on public CIRepo; on private `enspct/platform` it needs Enterprise); (b) an **`approve` job** that always checks the person who started the run is in `ENGINEERING_REVIEWERS` (works on any plan) | R3 now, and still works on GitHub Team later |
| D6 | What "`qa` passed" means | The build has a **successful `qa` deployment** (health verified). **Optional** QA sign-off: environment variable `QA_SIGNOFF_REQUIRED=true` + a `qa-passed` status set by QA | Open question B8 (how QA signs off) stays configurable |
| D7 | Atomic migrations | Run `migrations.sql` inside **`SET XACT_ABORT ON; BEGIN TRAN … COMMIT`**. **Also** compare `__EFMigrationsHistory` before and after; if rows changed and the step failed, **restore the backup** | Most failures roll back cleanly (no partial apply); restoring the backup covers DDL that can't be rolled back (R7) |
| D8 | Backups | `BACKUP DATABASE … WITH COPY_ONLY, CHECKSUM, COMPRESSION` (no compression on Express) to `<env-root>\backups`. **Mandatory on staging** (fail if it fails). **Also taken on qa** but non-fatal | R6. A qa backup still allows a restore after a partial migration |
| D9 | Testing failure paths without breaking `main` | A third environment **`sandbox`** (own service, port `5089`, own DB). Only sandbox may deploy a **dry-run artifact** from a branch | AT3, AT4 and AT5 can be tested with deliberately broken builds without merging them (this also solves the "failing main" problem from M3, item D) |

**Prerequisites (owner: Mohamed Emad as repo admin):** repo admin to create environments, secrets and runners; the VM (D1); SQL Server installed on the VM; outbound HTTPS from the VM to GitHub (the runner needs it. "Offline" only applies to installing the package).

---

## 4. Architecture

```
 merge to main
      │
      ▼
 release.yml ── verify ─ sonar ─ vuln ─ migrations ─► package ─► install-test ─► publish (build-N, immutable)
                                                                                      │
                                                                                      ▼
                                                             deploy-qa  (calls deploy-env.yml, env=qa)
                                                                                      │   runs-on: [self-hosted, windows, deploy-qa]
                                                                                      ▼
 promote-staging.yml (manual, input: build tag) ─► checks ─► approve ─► deploy-env.yml (env=staging)
 rollback.yml        (manual, input: env, target) ─────────────────► deploy-env.yml (mode=rollback)
 sandbox-deploy.yml  (manual, any branch, dry-run artifact) ───────► deploy-env.yml (env=sandbox)

 Windows host
   D:\apps\cirepo\qa\        releases\<pkg>\  current → releases\<pkg>  previous.txt  config\  backups\  logs\  state.json
   D:\apps\cirepo\staging\   (same layout, separate service, port, DB, account, ACLs)
   D:\apps\cirepo\sandbox\   (same layout)
   Services: cirepo-qa :5081   cirepo-staging :5082   cirepo-sandbox :5089
   SQL Server: databases cirepo_qa, cirepo_staging, cirepo_sandbox; one login per env
   Runners:   runner-qa  (labels: self-hosted, windows, deploy-qa)
              runner-stg (labels: self-hosted, windows, deploy-staging)
              runner-sbx (labels: self-hosted, windows, deploy-sandbox)   ← may share with qa
```

### 4.1 Environment isolation (R15)
| Item | `qa` | `staging` | `sandbox` |
|---|---|---|---|
| Folder | `D:\apps\cirepo\qa` | `D:\apps\cirepo\staging` | `D:\apps\cirepo\sandbox` |
| Windows service / account | `cirepo-qa` / `svc-cirepo-qa` | `cirepo-staging` / `svc-cirepo-stg` | `cirepo-sandbox` / `svc-cirepo-sbx` |
| Port | 5081 | 5082 | 5089 |
| Database / login | `cirepo_qa` / `cirepo_qa_app` (+ `cirepo_qa_deploy`) | `cirepo_staging` / `cirepo_stg_app` (+ `_deploy`) | `cirepo_sandbox` / … |
| GitHub environment secrets | `APP_DB_CONNECTION`, `DEPLOY_DB_CONNECTION` | separate values | separate values |
| Runner | `runner-qa`, runs as a local account with rights **only** on the qa folder, service and DB | `runner-stg` (same, staging only) | `runner-sbx` |
| Disk clean-up | own retention run | own | own |

The `_app` login gets data read/write only. The `_deploy` login gets `db_ddladmin` + `db_backupoperator` (+ `dbcreator` only if restore needs it). Least privilege (R16).

### 4.2 Deploy state on the server
`<env-root>\state.json`, updated **only** after a verified deploy:
```json
{ "current":  { "tag": "build-7", "sha": "…", "package": "cirepo-build-7-abc1234", "verifiedAt": "…" },
  "history":  [ { "tag": "build-6", "sha": "…", "package": "…", "verifiedAt": "…" }, … ] }
```
"Verified" = health returned the package's SHA. **Rollback targets = `history`** (newest first). This is the source of truth for automatic switch-back (R8), manual rollback (R10) and server retention (R11). GitHub deployments mirror it for visibility and for GitHub release retention (R12).

---

## 5. GitHub configuration (R1, R13, R14, R16)

1. **Environments** (Settings → Environments): `qa`, `staging`, `sandbox`.
   - `qa`: deployment branches = `main` only. Secrets `APP_DB_CONNECTION`, `DEPLOY_DB_CONNECTION`. Variables `INSTALL_ROOT=D:\apps\cirepo\qa`, `SERVICE_NAME=cirepo-qa`, `APP_PORT=5081`, `DB_NAME=cirepo_qa`, `HEALTH_TIMEOUT_SEC=90`, `KEEP_RELEASES=5`, `KEEP_BACKUPS=5`, `BACKUP_REQUIRED=false`.
   - `staging`: deployment branches = `main` only. **Required reviewers = Engineering** (D5a). Same secrets and variables with staging values, `BACKUP_REQUIRED=true`.
   - `sandbox`: any branch. Its own values.
2. **Runners** (Settings → Actions → Runners → New self-hosted runner, Windows x64), installed **as a Windows service** under a dedicated local account, one per environment, with labels `deploy-qa`, `deploy-staging` and `deploy-sandbox`.
3. **Keeping PR jobs off the runners (R14):**
   - PR Gate jobs use `runs-on: ubuntu-24.04` (already true).
   - **CIRepo is public and owned by a personal account, so runner groups aren't available, and a fork PR could edit a workflow to target a self-hosted label.** Required mitigations for the trial:
     - Settings → Actions → General → **"Require approval for all external contributors"**.
     - Runners **only accept jobs from the `main` branch's deploy workflows**: each deploy job checks `github.ref == 'refs/heads/main'` and `github.workflow` is one of the deploy workflows, and stops at once otherwise (defence in depth).
     - **Better: make the trial repo private** while self-hosted runners are attached.
   - On `enspct/platform` (organization): put the runners in a **runner group restricted to the selected workflows** (`deploy-env.yml` on `main`). That's the real fix for 5.2.
4. **Permissions (R16):** each workflow defaults to `permissions: contents: read`. Deploy jobs add `deployments: write` (and `actions: read` to download the sandbox artifact). Only jobs that reference `environment:` get that environment's secrets.

---

## 6. Repository changes

### 6.1 New and changed files
| File | Purpose | Reqs |
|---|---|---|
| `.github/workflows/deploy-env.yml` (**new**, reusable `workflow_call`) | The single deploy engine: inputs `environment`, `tag` or `artifact-run-id`, `mode` (`deploy`/`rollback`); runs the steps in §7 on the env's runner | R2–R11, R16 |
| `.github/workflows/release.yml` (**change**) | Add job **`deploy-qa`** after `publish`: `uses: ./.github/workflows/deploy-env.yml` with `environment: qa`, `tag: build-N` | R2, AT1 |
| `.github/workflows/promote-staging.yml` (**new**, `workflow_dispatch`, input `tag`, defaults to the build currently on qa) | Checks (§7.4), `approve` job, then calls `deploy-env.yml` (`staging`) | R3, R4, AT2 |
| `.github/workflows/rollback.yml` (**new**, `workflow_dispatch`, inputs `environment`, optional `target` tag) | Calls `deploy-env.yml` with `mode: rollback` | R10, AT5 |
| `.github/workflows/sandbox-deploy.yml` (**new**, `workflow_dispatch` on any branch) | Runs the release dry run for the branch, then deploys its artifact to `sandbox` | Test harness (D9) |
| `.github/deploy/Deploy-Release.ps1` (**new**) | Orchestrates one deploy or rollback on the host (§7) | R6–R11 |
| `.github/deploy/DeployLib.psm1` (**new**) | Functions: `Get-Package`, `Invoke-DbBackup`, `Invoke-Migrations`, `Restore-DbBackup`, `Switch-Release`, `Wait-Health`, `Write-State`, `Invoke-ServerRetention`, `Get-Logs` | same |
| `.github/deploy/Initialize-Environment.ps1` (**new**, run once per env by an admin) | Creates folders and ACLs, service account, Windows service, firewall rule (localhost only, or LAN if needed), DB, logins and permissions | R15 |
| `.github/scripts/retention.sh` (**change**) | Protection = builds in **any env's `state.json` history**, mirrored as GitHub deployments: protect the last 2 deployments **that ever had `success`**, not only those whose *latest* status is `success` | R12 (issue #3) |
| `.github/workflows/release.yml` (**change**) | `package` artifact `retention-days: 1` (issue #4) | Req 4 |
| `apps/api/src/CiRepo.Api/Program.cs` (**change**) | Serve the web files: `UseDefaultFiles()` + `UseStaticFiles()` from `WebRootPath` = `../web` (set via `--webroot` or `WEBROOT` config), plus `MapFallbackToFile("index.html")` for non-`/api` routes | One process per env serves API + web |
| `apps/api/tests/CiRepo.Api.Tests/*` (**add**) | Test: static index is served; `/health` still returns the SHA | AT safety |
| `.github/CODEOWNERS` | Already covers `/.github/` → deploy code needs Engineering approval | — |
| `docs/deploy-runbook.md` (**new**) | Host setup, adding an env, manual rollback, recovering a stuck deploy | Ops |

### 6.2 Concurrency (R5)
In `deploy-env.yml`:
```yaml
concurrency:
  group: deploy-${{ inputs.environment }}
  cancel-in-progress: false
```
GitHub runs one job per group. With `cancel-in-progress: false`, a running deploy is **not** cancelled. Only **one** run can wait: a newer waiting run **replaces** the older waiting one, so the waiting deploy jumps to the newest build. That's exactly R5.

Two more measures, because a human can still press "Cancel" or a job can time out:
- `timeout-minutes` set generously (30), and the deploy script uses a **`deploy.lock`** file in the env root plus **resumable steps**: the next deploy finds a stale lock, logs it, and checks/repairs state before continuing.
- Runbook rule: **never cancel a running deploy**. Use rollback instead.

---

## 7. Deploy engine (`Deploy-Release.ps1`): step by step

Runs on the env's self-hosted runner, with secrets passed as environment variables (never on the command line or in logs).

### 7.1 Preparation
1. **Guard:** confirm the runner label matches `inputs.environment` and the ref is `main` (except `sandbox`). Take `deploy.lock`.
2. **Get the package (R4):**
   - `tag` → `gh release download <tag> -p '*.zip' -p '*.sha256' -p manifest.json`. **Release or asset missing → fail. Nothing is ever built here.**
   - `artifact-run-id` (sandbox only) → download the dry-run `package` artifact.
3. **Verify:** `.zip.sha256`, then `install.ps1 -Package … -InstallRoot <env-root>` (checksums every file, never overwrites). If the package is already in `releases\` (re-deploy or rollback), skip unpacking and re-verify `SHA256SUMS`.
4. **Write server config:** render `config\appsettings.Production.json` from the template, filling `ConnectionStrings:Default` from `APP_DB_CONNECTION` and the URLs (`http://localhost:<APP_PORT>`). ACL: env service account + admins only. Copy it into the release's `app\`.
5. Record `previous` = `state.json.current` (may be empty on the first deploy).

### 7.2 Step 1: backup (R6)
- `BACKUP DATABASE [<DB_NAME>] TO DISK='<env-root>\backups\<db>-<tag>-<utc>.bak' WITH COPY_ONLY, CHECKSUM, INIT [, COMPRESSION]`, then `RESTORE VERIFYONLY`.
- **staging (`BACKUP_REQUIRED=true`): any error → stop the deploy, app unchanged.**
- qa: error → warning, and remember "no backup" (a partial migration then can't be restored automatically → mark the env **needs-attention** and fail loudly).
- Skipped automatically in **rollback mode** (R10: rollback never touches the DB).

### 7.3 Step 2: migrations (R7)
1. Read `__EFMigrationsHistory` (rows → `before`).
2. Run `sqlcmd -b -I` with the wrapper `SET XACT_ABORT ON; BEGIN TRAN; :r db\migrations.sql; COMMIT;` using `DEPLOY_DB_CONNECTION`.
3. **Success** → go on to step 3.
4. **Failure:**
   - Read `__EFMigrationsHistory` (`after`) and check `@@TRANCOUNT`/script output.
   - `after == before` (transaction rolled back): **stop. The old app was never stopped and keeps running.** Fail the job with the sqlcmd output.
   - `after != before` or uncertain (**partly applied**): **restore the backup**:
     `ALTER DATABASE … SET SINGLE_USER WITH ROLLBACK IMMEDIATE; RESTORE DATABASE … FROM DISK=… WITH REPLACE; ALTER DATABASE … SET MULTI_USER`. The old app reconnects automatically. Fail the job. (No backup on qa → fail with **needs-attention**.)
- **Rollback mode:** this step is **skipped** (R10).

### 7.4 Promotion checks (in `promote-staging.yml`, before calling the engine) (R3, R4)
1. The tag `build-N` and its release asset **exist** (else fail: "package missing, nothing is rebuilt").
2. **`qa` passed:** GitHub deployments for env `qa` have a **`success`** status for this tag's SHA (the deploy engine writes it only after health was verified). If `QA_SIGNOFF_REQUIRED=true`, a `qa-passed` commit status must also exist on that SHA.
3. **`approve` job** (D5b): fails unless `github.actor` is in `ENGINEERING_REVIEWERS`. On `enspct/platform`, swap this for a team-membership check (`gh api orgs/enspct/teams/engineering/memberships/<actor>`) using a GitHub App token with `members:read`.
4. The `staging` environment's **required reviewers** (D5a) pause the deploy job until an Engineering member approves it in the GitHub UI.

### 7.5 Step 3: switch + health (R8, R9)
1. `Stop-Service cirepo-<env>` (wait for it to stop; time-out → kill the process).
2. Point the junction `current` → `releases\<new package>` (keep `previous` noted).
3. `Start-Service`.
4. **Wait for health:** poll `http://localhost:<APP_PORT>/health` every 2 s until `sha == manifest.sha`, up to `HEALTH_TIMEOUT_SEC`.
5. **Success:**
   - Update `state.json`: current → new, old current → `history`.
   - Create a GitHub deployment status `success` (environment URL = health URL).
   - Release the lock.
6. **Failure (automatic switch back):**
   1. Collect logs: service stdout/stderr files (`<env-root>\logs\<package>\*.log`), the last 200 lines of the Windows Application event log for the service, and the health responses seen.
   2. Stop the service, point `current` back to `previous`, start it, and **wait for health to report the previous SHA**.
   3. Upload the logs as a workflow artifact `deploy-logs-<env>-<tag>`, print the key lines as `::error` annotations, set the GitHub deployment status to `failure`, and fail the job.
   4. If there's no `previous` (first deploy) or the switch-back also fails → status `error`, env marked **needs-attention**, and logs surfaced the same way.
- Migrations are **not** undone on switch-back. That's safe because PR Gate task 2.14 only allows expand-only migrations, so old code still works with the new schema.

### 7.6 Rollback mode (R10)
- Input `target` (optional): must be in `state.json.history` (= previously **verified** on this env). Default = `history[0]`.
- Steps: get or verify the package (already on disk, or re-download the immutable release) → **skip backup, skip migrations** → switch + health (7.5) → update state, with the rolled-back-from build kept in history.
- Data saved after the release is untouched, because the DB isn't modified.

### 7.7 Server retention (R11)
Runs at the end of every successful deploy, per env:
- **Protected:** `current` + the newest `KEEP_ROLLBACK` (default 2) entries of `history`, plus anything currently being deployed.
- **Releases:** keep protected + the newest `KEEP_RELEASES`; delete other `releases\<pkg>` folders (never one that `current` points to).
- **Backups:** keep the newest `KEEP_BACKUPS` `.bak` files and always the one taken for the current deploy; delete older ones.
- **Logs:** keep 30 days.
- **Disk guard:** before downloading, check free space (≥ 3 × package size + DB size). If short, run retention first; if still short, fail before touching anything.

### 7.8 GitHub release retention fix (R12)
`retention.sh` protects the SHAs of **all builds in any env's verified history**. It reads them from GitHub deployments, protecting each env's last 2 deployments that **ever** had a `success` status (any status in the history, not only the latest). Release objects for protected builds are kept even when they're older than `RELEASE_KEEP`.

---

## 8. Test plan (maps to "done when")

All failure tests run on **`sandbox`** with branch builds (D9), so `main` is never broken. Each test is then repeated once on `qa` with a real merge.

| Test | How | Pass when |
|---|---|---|
| **AT1** Green merge → `qa` | Merge any small PR | Release run shows `deploy-qa` ✅. `http://host:5081/health` returns the new SHA. GitHub deployment `qa` = success. No human action |
| **R5** Serialization | Merge 3 PRs quickly (or dispatch 3 sandbox deploys) | Deploys never overlap, the running one completes, the middle one is **skipped** (replaced), and the newest one deploys |
| **R4** Missing package | `promote-staging` with a non-existent tag | Fails at "package missing", no build job runs |
| **AT2a** No approval | `promote-staging` by a user not in `ENGINEERING_REVIEWERS` | `approve` job fails. Staging is untouched |
| **AT2b** Before `qa` passed | Promote a tag that never succeeded on qa (e.g. after AT4 on qa) | Fails at "qa not passed" |
| **AT2c** Happy path | An Engineering member promotes the qa build and approves the environment | Staging health = that SHA. The backup file exists |
| **AT3** Failed migration | Sandbox build with a migration containing `migrationBuilder.Sql("SELECT * FROM NoSuchTable")` | Job fails at step 2. The service was never stopped. `/health` still returns the old SHA. `__EFMigrationsHistory` unchanged |
| **AT3b** Partial migration | Sandbox migration with non-transactional DDL, then an error | Backup restored automatically. The DB matches the backup. The old app is still healthy |
| **AT4** Failed health | Sandbox build whose app exits on start (e.g. `throw` when `FAIL_START=1`, set only for this test via config) | Health times out → automatic switch back → `/health` returns the previous SHA. Logs artifact + annotations present. Deployment = failure |
| **AT5** Rollback | After a successful deploy, insert a row via `POST /api/items`, then run `rollback.yml` | Health returns the previous SHA. **The inserted row still exists**. No restore in the log |
| **R11** Retention | Deploy 7 builds with `KEEP_RELEASES=3` | Only protected + newest remain. `current` and the rollback targets are never deleted. Backups trimmed |
| **R12** Release retention | `RELEASE_KEEP=1`, with qa current = build-N and previous = build-N-1 | Both releases kept even though older ones are deleted |
| **R14** PR can't use runners | A PR modifies a workflow to `runs-on: [self-hosted, deploy-qa]` | The job never runs on the host (approval required / guard step stops it). On an org repo: the runner group rejects it |
| **R16** Secret isolation | A `qa` job tries to print `${{ secrets.… }}` defined only on staging | Empty. Not available |

---

## 9. Implementation order

| # | Work item | Depends on | Est. |
|---|---|---|---|
| 1 | Provision the VM + SQL Server (D1); create the 3 DBs, logins and service accounts with `Initialize-Environment.ps1` | VM access | 0.5 d |
| 2 | Register 3 self-hosted runners (labels, service accounts); repo Actions settings (fork approval); environments + secrets + variables (§5) | 1, admin | 0.5 d |
| 3 | `Program.cs` serves web files + tests | — | 0.25 d |
| 4 | `DeployLib.psm1` + `Deploy-Release.ps1` (§7.1–7.3, 7.5) | 1 | 1.5 d |
| 5 | `deploy-env.yml` reusable workflow + `sandbox-deploy.yml`; run AT3, AT3b and AT4 on sandbox | 2, 4 | 0.75 d |
| 6 | `release.yml` → `deploy-qa`; AT1 + R5 | 5 | 0.25 d |
| 7 | `promote-staging.yml` (checks, approve, environment reviewers); AT2a–c, R4 | 6 | 0.5 d |
| 8 | `rollback.yml` + rollback mode; AT5 | 5 | 0.5 d |
| 9 | Server retention (§7.7) + `retention.sh` fix (§7.8) + artifact retention (issue #4); R11, R12 | 5 | 0.5 d |
| 10 | Security checks R14, R16; `docs/deploy-runbook.md` | all | 0.5 d |
| | **Total** | | **≈ 5.75 days** (the Linear target for M4 is 2026-12-28) |

Each item goes through the normal PR flow (title `ci(ENS-xx): …`, PR Gate, Engineering approval because `/.github/` is code-owned).

---

## 10. Risks and open questions

| # | Risk / question | Mitigation / who decides |
|---|---|---|
| Q1 | **Public repo + self-hosted runners** is a known risk: fork PRs can target the runner | Make CIRepo private during M4, or keep the fork-approval setting + guard steps; on `enspct/platform` use runner groups (§5.3). **Decision: Mohamed Emad** |
| Q2 | Trial VM: who provides it, where, and the budget | Mohamed Emad / Mohamed Abbas |
| Q3 | QA sign-off (old open question B8): is "deployed and healthy on qa" enough, or must QA approve? | Plan supports both (`QA_SIGNOFF_REQUIRED`). **Decision: team** |
| Q4 | `staging` approval on private `enspct/platform` (GitHub Team has no required reviewers) | The D5b `approve` job + App token team check works on Team. Enterprise is optional |
| Q5 | Brief downtime during switch (stop → start, a few seconds) | Accepted (no zero-downtime requirement in the spec). IIS/blue-green is a later option |
| Q6 | SQL Server **Express** has no backup compression and a 10 GB DB limit | Use Developer for the trial; decide the edition for real servers |
| Q7 | Someone presses **Cancel** on a running deploy | Lock file + resumable steps + runbook rule (§6.2) |
| Q8 | Non-transactional migration statements | Covered by the history diff + backup restore (§7.3); expand-only rules already limit risk |
| Q9 | Health only checks SHA, not DB connectivity | Optional: add `/health?deep=1` that also opens a DB connection, used by the deploy check |

---

## 11. Moving it to `enspct/platform` later

Same files, different settings:
- Runner group restricted to `deploy-env.yml` on `main`.
- The `approve` job uses a team-membership check.
- No environment required reviewers unless Enterprise.
- Real host paths, ports, DB names and secrets per environment.
- `ENGINEERING_REVIEWERS` replaced by `@enspct/engineering`.
