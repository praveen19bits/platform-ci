<#
.SYNOPSIS
  Onboards a new Spring Boot service onto the shared DevSecOps pipeline, following
  the steps in README.md "Onboard a service", in order.

.DESCRIPTION
  1. Creates the service's GitHub repo (public) if it doesn't exist.
  2. Copies Dockerfile, .dockerignore, ci.yml, dependabot.yml from templates/ into the
     service repo, substituting service-name (and dockerhub-username if not the default).
  3. Patches pom.xml <finalName> to "app" and flags (does not blindly edit) port/actuator
     health config for manual review.
  4. Sets the DOCKERHUB_TOKEN and OPS_REPO_TOKEN repo secrets via gh.
  5. Commits and pushes the service repo.
  6. Runs the ops repo's own scripts/new-service.ps1 -Name <service> -Env <Environment>
     to create gitops/envs/<Environment>/<service>/values.yaml, then commits and pushes it.

  Every GitHub/git mutation is gated by -DryRun: with it set, the script only prints what
  it would do. Nothing destructive runs without you reviewing the dry run first.

.PARAMETER ServiceName
  Repo name = image name = ArgoCD app = Kubernetes namespace for the service.

.PARAMETER ServiceRepoPath
  Local path to the service's existing code checkout. Defaults to ".\<ServiceName>".
  If it isn't a git repo yet, the script runs `git init` there.

.PARAMETER OpsRepoPath
  Local checkout of the ops (GitOps) repo. Required unless -SkipOpsUpdate.

.PARAMETER GitHubOrg
  GitHub org/user that owns both the service repo and this platform-ci repo.

.PARAMETER DockerHubUsername
  Public Docker Hub namespace. Not a secret - passed as a plain workflow input.

.PARAMETER Environment
  ops repo environment folder under gitops/envs/<Environment>/<ServiceName>/values.yaml.
  Matches the ops repo's own -Env default of "local".

.PARAMETER DockerHubToken / OpsRepoToken
  SecureString secret values. If omitted and -SkipSecrets is not set, you're prompted
  (interactively) for each one. Never pass these as plain-text command-line arguments.

.PARAMETER SkipRepoCreate / SkipSecrets / SkipOpsUpdate / SkipPush
  Skip that step entirely (e.g. the repo already exists, secrets are already set,
  there's no ops repo checkout handy, or you want to review changes before pushing).

.PARAMETER Private
  Create the GitHub repo as private instead of public. Only do this if your org's policy
  allows it - see README.md for why this pipeline assumes public service repos
  (reusable-workflow visibility rules, free code scanning).

.PARAMETER DryRun
  Print every action instead of running it. Use this first.

.EXAMPLE
  .\onboard-service.ps1 -ServiceName orders-api -ServiceRepoPath C:\dev-work\orders-api `
      -OpsRepoPath C:\dev-work\ops -DryRun

.EXAMPLE
  .\onboard-service.ps1 -ServiceName orders-api -ServiceRepoPath C:\dev-work\orders-api `
      -OpsRepoPath C:\dev-work\ops
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ServiceName,

    [string]$ServiceRepoPath,

    [string]$OpsRepoPath,

    [string]$GitHubOrg = "praveen19bits",

    [string]$DockerHubUsername = "praveen19bits",

    [string]$Environment = "local",

    [SecureString]$DockerHubToken,

    [SecureString]$OpsRepoToken,

    [switch]$Private,

    [switch]$SkipRepoCreate,

    [switch]$SkipSecrets,

    [switch]$SkipOpsUpdate,

    [switch]$SkipPush,

    [switch]$DryRun
)

$ErrorActionPreference = "Stop"

$script:ManualFollowUps = New-Object System.Collections.Generic.List[string]

function Write-Step {
    param([string]$Message)
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

function Write-Action {
    param([string]$Message)
    if ($DryRun) {
        Write-Host "  [dry-run] would run: $Message" -ForegroundColor Yellow
    } else {
        Write-Host "  $Message" -ForegroundColor DarkGray
    }
}

function Invoke-Checked {
    param(
        [Parameter(Mandatory = $true)][string]$Description,
        [Parameter(Mandatory = $true)][scriptblock]$Action
    )
    Write-Action $Description
    if ($DryRun) { return }
    & $Action
    if ($LASTEXITCODE -ne $null -and $LASTEXITCODE -ne 0) {
        throw "Failed: $Description (exit code $LASTEXITCODE)"
    }
}

function Add-FollowUp {
    param([string]$Message)
    $script:ManualFollowUps.Add($Message) | Out-Null
    Write-Host "  [manual follow-up] $Message" -ForegroundColor Magenta
}

function ConvertFrom-SecureStringPlain {
    param([SecureString]$Secure)
    if (-not $Secure) { return $null }
    $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($Secure)
    try {
        return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

# ---------------------------------------------------------------------------
# 0. Resolve paths and defaults, check prerequisites
# ---------------------------------------------------------------------------
Write-Step "Checking prerequisites"

$repoRoot = Split-Path -Parent $PSScriptRoot
$templatesDir = Join-Path $repoRoot "templates"
if (-not (Test-Path $templatesDir)) {
    throw "Can't find templates/ next to this script at $templatesDir"
}

if (-not $ServiceRepoPath) {
    $ServiceRepoPath = Join-Path (Get-Location) $ServiceName
}
Write-Host "  Service repo path: $ServiceRepoPath"

if (-not $SkipOpsUpdate -and -not $OpsRepoPath) {
    throw "OpsRepoPath is required unless -SkipOpsUpdate is passed."
}

foreach ($tool in @("git", "gh")) {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
        throw "'$tool' is not on PATH. Install it and re-run."
    }
}

if (-not $SkipRepoCreate -or -not $SkipSecrets) {
    # Redirecting a native exe's stderr under $ErrorActionPreference='Stop' turns even a
    # clean exit into a terminating NativeCommandError, so swap to 'Continue' for this call.
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    gh auth status 2>&1 | Out-Null
    $authExit = $LASTEXITCODE
    $ErrorActionPreference = $prevEap
    if ($authExit -ne 0) {
        throw "gh is not authenticated. Run 'gh auth login' first."
    }
}

$repoFull = "$GitHubOrg/$ServiceName"
$visibilityFlag = "--public"
if ($Private) {
    $visibilityFlag = "--private"
    Add-FollowUp "Repo created as private. Confirm this matches org policy (README.md explains why this pipeline assumes public repos: reusable-workflow visibility + free code scanning)."
}

# ---------------------------------------------------------------------------
# 1. Create the service's GitHub repo
# ---------------------------------------------------------------------------
Write-Step "Step 1: Create GitHub repo $repoFull"

if ($SkipRepoCreate) {
    Write-Host "  Skipped (-SkipRepoCreate)."
} else {
    $exists = $false
    if (-not $DryRun) {
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        gh repo view $repoFull 2>&1 | Out-Null
        $exists = ($LASTEXITCODE -eq 0)
        $ErrorActionPreference = $prevEap
    }
    if ($exists) {
        Write-Host "  $repoFull already exists, leaving it as is."
    } else {
        Invoke-Checked "gh repo create $repoFull $visibilityFlag --description `"Spring Boot service, onboarded onto $GitHubOrg/platform-ci`"" {
            gh repo create $repoFull $visibilityFlag --description "Spring Boot service, onboarded onto $GitHubOrg/platform-ci"
        }
    }
}

# ---------------------------------------------------------------------------
# 2. Copy templates into the service repo
# ---------------------------------------------------------------------------
Write-Step "Step 2: Copy templates into $ServiceRepoPath"

if (-not (Test-Path $ServiceRepoPath)) {
    Invoke-Checked "New-Item -ItemType Directory -Force $ServiceRepoPath" {
        New-Item -ItemType Directory -Force -Path $ServiceRepoPath | Out-Null
    }
}

$gitDir = Join-Path $ServiceRepoPath ".git"
if (-not (Test-Path $gitDir)) {
    Invoke-Checked "git init (in $ServiceRepoPath)" {
        git -C $ServiceRepoPath init | Out-Null
    }
}

$remoteUrl = "https://github.com/$repoFull.git"
if (-not $DryRun -and (Test-Path $gitDir)) {
    # 'config --get' (unlike 'remote get-url') exits non-zero silently when unset, with
    # no stderr output to wrap into a terminating NativeCommandError under -Stop.
    $currentRemote = git -C $ServiceRepoPath config --get remote.origin.url
    if ($LASTEXITCODE -ne 0) { $currentRemote = $null }
    if (-not $currentRemote) {
        Invoke-Checked "git remote add origin $remoteUrl" {
            git -C $ServiceRepoPath remote add origin $remoteUrl
        }
    } elseif ($currentRemote -ne $remoteUrl -and ($currentRemote -ne ($remoteUrl -replace '\.git$',''))) {
        Add-FollowUp "origin remote in $ServiceRepoPath is '$currentRemote', not '$remoteUrl'. Verify that's intentional."
    }
} else {
    Write-Action "git remote add origin $remoteUrl (if not already set)"
}

function Copy-Template {
    param([string]$SourceName, [string]$DestRelativePath)
    $src = Join-Path $templatesDir $SourceName
    $dest = Join-Path $ServiceRepoPath $DestRelativePath
    $destDir = Split-Path -Parent $dest
    Invoke-Checked "copy $SourceName -> $DestRelativePath" {
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
        Copy-Item -Path $src -Destination $dest -Force
    }
}

Copy-Template ".dockerignore" ".dockerignore"
Copy-Template "Dockerfile" "Dockerfile"
Copy-Template "dependabot.yml" ".github\dependabot.yml"

$ciDest = Join-Path $ServiceRepoPath ".github\workflows\ci.yml"
Invoke-Checked "render caller-ci.yml -> .github/workflows/ci.yml (service-name=$ServiceName, dockerhub-username=$DockerHubUsername)" {
    $ciContent = Get-Content (Join-Path $templatesDir "caller-ci.yml") -Raw
    $ciContent = $ciContent -replace "service-name:\s*CHANGE-ME(.*)", "service-name: $ServiceName`$1"
    $ciContent = $ciContent -replace "dockerhub-username:\s*praveen19bits(.*)", "dockerhub-username: $DockerHubUsername`$1"
    $destDir = Split-Path -Parent $ciDest
    New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    Set-Content -Path $ciDest -Value $ciContent -NoNewline
}

# ---------------------------------------------------------------------------
# 3. pom.xml / app config checks
# ---------------------------------------------------------------------------
Write-Step "Step 3: Check pom.xml finalName and port/actuator config"

$pomPath = Join-Path $ServiceRepoPath "pom.xml"
if (-not (Test-Path $pomPath)) {
    Add-FollowUp "No pom.xml found at $pomPath yet (service code not checked out there?). Set <finalName>app</finalName> and port 8080 / actuator health manually once it exists."
} elseif ($DryRun) {
    Write-Action "parse and patch <build><finalName> in $pomPath"
} else {
    try {
        [xml]$pom = Get-Content $pomPath -Raw
        $ns = New-Object System.Xml.XmlNamespaceManager($pom.NameTable)
        $ns.AddNamespace("m", $pom.DocumentElement.NamespaceURI)

        $build = $pom.project.build
        if (-not $build) {
            $build = $pom.CreateElement("build", $pom.DocumentElement.NamespaceURI)
            $pom.project.AppendChild($build) | Out-Null
        }
        $finalNameNode = $build.SelectSingleNode("m:finalName", $ns)
        if (-not $finalNameNode) {
            $finalNameNode = $pom.CreateElement("finalName", $pom.DocumentElement.NamespaceURI)
            $build.PrependChild($finalNameNode) | Out-Null
        }
        if ($finalNameNode.InnerText -ne "app") {
            $finalNameNode.InnerText = "app"
            $pom.Save($pomPath)
            Write-Host "  Set <finalName>app</finalName> in $pomPath"
        } else {
            Write-Host "  <finalName> already 'app'."
        }
    } catch {
        Add-FollowUp "Could not safely parse/patch pom.xml ($($_.Exception.Message)). Set <finalName>app</finalName> by hand."
    }

    # Port and actuator health are config (properties/yaml), not pom.xml - only scan, never
    # auto-edit YAML/properties here: a blind text patch risks corrupting app config.
    $configCandidates = @(
        "src\main\resources\application.yml",
        "src\main\resources\application.yaml",
        "src\main\resources\application.properties"
    ) | ForEach-Object { Join-Path $ServiceRepoPath $_ } | Where-Object { Test-Path $_ }

    if (-not $configCandidates) {
        Add-FollowUp "No application.yml/.properties found. Make sure the app listens on port 8080 with actuator 'health' exposed."
    } else {
        foreach ($cfg in $configCandidates) {
            $text = Get-Content $cfg -Raw
            if ($text -notmatch "8080") {
                Add-FollowUp "$cfg doesn't mention port 8080 - verify server.port is 8080 (or defaulted)."
            }
            if ($text -notmatch "health") {
                Add-FollowUp "$cfg doesn't mention actuator 'health' - verify management.endpoint.health / endpoints.web.exposure.include covers it."
            }
        }
    }
}

# ---------------------------------------------------------------------------
# 4. Repo secrets
# ---------------------------------------------------------------------------
Write-Step "Step 4: Set DOCKERHUB_TOKEN and OPS_REPO_TOKEN secrets on $repoFull"

if ($SkipSecrets) {
    Write-Host "  Skipped (-SkipSecrets). Pipeline will still build/test/scan; push+deploy stay disabled until these are set."
} else {
    if (-not $DockerHubToken -and -not $DryRun) {
        Write-Host ""
        Write-Host "  --- secret 1 of 2: DOCKERHUB_TOKEN ---" -ForegroundColor White
        $DockerHubToken = Read-Host -AsSecureString -Prompt "Docker Hub access token for $DockerHubUsername (leave empty to skip)"
    }
    $dhPlainCheck = ConvertFrom-SecureStringPlain $DockerHubToken
    if ($dhPlainCheck) { Write-Host "  Captured a DOCKERHUB_TOKEN value." -ForegroundColor DarkGray }
    else { Write-Host "  No DOCKERHUB_TOKEN value entered - will skip it." -ForegroundColor DarkGray }

    if (-not $OpsRepoToken -and -not $DryRun) {
        Write-Host ""
        Write-Host "  --- secret 2 of 2: OPS_REPO_TOKEN ---" -ForegroundColor White
        $OpsRepoToken = Read-Host -AsSecureString -Prompt "ops-repo PAT (repo scope, used to push gitops updates) (leave empty to skip)"
    }
    $opsPlainCheck = ConvertFrom-SecureStringPlain $OpsRepoToken
    if ($opsPlainCheck) { Write-Host "  Captured an OPS_REPO_TOKEN value." -ForegroundColor DarkGray }
    else { Write-Host "  No OPS_REPO_TOKEN value entered - will skip it." -ForegroundColor DarkGray }

    $dhPlain = $dhPlainCheck
    $opsPlain = $opsPlainCheck
    $dhPlainCheck = $null
    $opsPlainCheck = $null

    if ($dhPlain) {
        Invoke-Checked "gh secret set DOCKERHUB_TOKEN --repo $repoFull" {
            $dhPlain | gh secret set DOCKERHUB_TOKEN --repo $repoFull
        }
    } else {
        Add-FollowUp "DOCKERHUB_TOKEN not set on $repoFull - image push stays disabled until you run: gh secret set DOCKERHUB_TOKEN --repo $repoFull"
    }

    if ($opsPlain) {
        Invoke-Checked "gh secret set OPS_REPO_TOKEN --repo $repoFull" {
            $opsPlain | gh secret set OPS_REPO_TOKEN --repo $repoFull
        }
    } else {
        Add-FollowUp "OPS_REPO_TOKEN not set on $repoFull - gitops deploy commit stays disabled until you run: gh secret set OPS_REPO_TOKEN --repo $repoFull"
    }

    # Don't keep plaintext secrets around longer than needed.
    $dhPlain = $null
    $opsPlain = $null
}

# ---------------------------------------------------------------------------
# 5. Commit and push the service repo
# ---------------------------------------------------------------------------
Write-Step "Step 5: Commit and push $ServiceRepoPath"

if ($SkipPush) {
    Write-Host "  Skipped (-SkipPush). Review the changes in $ServiceRepoPath and push when ready."
} else {
    Invoke-Checked "git -C $ServiceRepoPath add -A" {
        git -C $ServiceRepoPath add -A
    }
    $hasChanges = $true
    if (-not $DryRun) {
        git -C $ServiceRepoPath diff --cached --quiet
        $hasChanges = ($LASTEXITCODE -ne 0)
    }
    if ($hasChanges) {
        Invoke-Checked "git -C $ServiceRepoPath commit -m 'Onboard onto platform-ci pipeline'" {
            git -C $ServiceRepoPath commit -m "Onboard onto platform-ci pipeline" | Out-Null
        }
        Invoke-Checked "git -C $ServiceRepoPath push -u origin HEAD:main" {
            git -C $ServiceRepoPath push -u origin HEAD:main
        }
    } else {
        Write-Host "  Nothing to commit."
    }
}

# ---------------------------------------------------------------------------
# 6. Run the ops repo's own onboarding script to create values.yaml
# ---------------------------------------------------------------------------
Write-Step "Step 6: ops/scripts/new-service.ps1 -Name $ServiceName -Env $Environment"

if ($SkipOpsUpdate) {
    Write-Host "  Skipped (-SkipOpsUpdate)."
} else {
    $opsNewServiceScript = Join-Path $OpsRepoPath "scripts\new-service.ps1"
    if (-not (Test-Path $opsNewServiceScript)) {
        Add-FollowUp "Can't find scripts\new-service.ps1 under $OpsRepoPath. Run it manually: see the ops repo's docs/03-onboard-new-service.md."
    } else {
        $valuesPath = Join-Path $OpsRepoPath "gitops\envs\$Environment\$ServiceName\values.yaml"
        if (Test-Path $valuesPath) {
            Write-Host "  $valuesPath already exists, leaving it as is."
        } else {
            Invoke-Checked "$opsNewServiceScript -Name $ServiceName -Env $Environment" {
                & $opsNewServiceScript -Name $ServiceName -Env $Environment | Out-Null
            }
        }

        if (-not $DryRun -and (Test-Path $valuesPath)) {
            Invoke-Checked "git -C $OpsRepoPath add gitops/envs/$Environment/$ServiceName/values.yaml" {
                git -C $OpsRepoPath add "gitops/envs/$Environment/$ServiceName/values.yaml"
            }
            $opsHasChanges = $true
            git -C $OpsRepoPath diff --cached --quiet
            $opsHasChanges = ($LASTEXITCODE -ne 0)
            if ($opsHasChanges) {
                Invoke-Checked "git -C $OpsRepoPath commit -m 'Onboard $ServiceName ($Environment)'" {
                    git -C $OpsRepoPath commit -m "Onboard $ServiceName ($Environment)" | Out-Null
                }
                if ($SkipPush) {
                    Write-Host "  Not pushing ops repo commit (-SkipPush). Review and push $OpsRepoPath manually."
                } else {
                    Invoke-Checked "git -C $OpsRepoPath push" {
                        git -C $OpsRepoPath push
                    }
                }
            } else {
                Write-Host "  Nothing new to commit in the ops repo (values.yaml already tracked and unchanged)."
            }
        } elseif ($DryRun) {
            Write-Action "git -C $OpsRepoPath add/commit/push gitops/envs/$Environment/$ServiceName/values.yaml"
        }

        Add-FollowUp "image.repository/tag/digest in $valuesPath stay as the ops script's placeholders until the first successful push with DOCKERHUB_TOKEN set - the pipeline's deploy job overwrites them on every release."
    }
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
Write-Step "Done"
if ($DryRun) {
    Write-Host "This was a dry run - nothing was changed. Re-run without -DryRun to apply." -ForegroundColor Yellow
}
if ($script:ManualFollowUps.Count -gt 0) {
    Write-Host ""
    Write-Host "Manual follow-ups:" -ForegroundColor Magenta
    foreach ($item in $script:ManualFollowUps) {
        Write-Host "  - $item" -ForegroundColor Magenta
    }
} else {
    Write-Host "No manual follow-ups flagged." -ForegroundColor Green
}
