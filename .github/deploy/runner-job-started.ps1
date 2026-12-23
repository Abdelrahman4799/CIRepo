# Runner guard (M5 task 5.2), installed on the deploy host by Install-RunnerHook.ps1 and run by the
# runner BEFORE every job (ACTIONS_RUNNER_HOOK_JOB_STARTED). A non-zero exit fails the job before any of
# its steps run. The copy on the host is used, never the repo's, so a branch cannot change it.
#   qa / staging runners: only release.yml, promote-staging.yml and rollback.yml from main.
#   sandbox runner:       only sandbox-deploy.yml and rollback.yml, from any branch, started by hand.
#   Never a pull_request job.
$ErrorActionPreference = 'Stop'
$cfg = Get-Content (Join-Path $PSScriptRoot 'hook-config.json') -Raw | ConvertFrom-Json
$repo = $cfg.repository
$wf = "$env:GITHUB_WORKFLOW_REF"
$evt = "$env:GITHUB_EVENT_NAME"
$base = "$repo/.github/workflows/"

$reason = $null
if ($env:GITHUB_REPOSITORY -ne $repo) { $reason = "repository $env:GITHUB_REPOSITORY is not $repo" }
elseif ($evt -like 'pull_request*') { $reason = "pull request jobs never run on deploy runners" }
elseif ($cfg.environment -eq 'sandbox') {
  $ok = ($evt -eq 'workflow_dispatch') -and ($wf -like "${base}sandbox-deploy.yml@*" -or $wf -like "${base}rollback.yml@*")
  if (-not $ok) { $reason = "the sandbox runner only runs sandbox-deploy.yml or rollback.yml started by hand" }
} else {
  $main = '@refs/heads/main'
  $ok = ($evt -eq 'push' -and $wf -eq "${base}release.yml$main") -or
        ($evt -eq 'workflow_dispatch' -and ($wf -eq "${base}promote-staging.yml$main" -or $wf -eq "${base}rollback.yml$main"))
  if (-not $ok) { $reason = "the $($cfg.environment) runner only runs release.yml, promote-staging.yml or rollback.yml from main" }
}

if ($reason) {
  Write-Host "::error::Job refused by the deploy runner guard: $reason (workflow: $wf, event: $evt)."
  exit 1
}
Write-Host "Deploy runner guard: allowed ($wf, $evt)."
