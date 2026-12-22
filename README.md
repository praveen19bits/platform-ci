# platform-ci

Shared CI/CD (DevSecOps) pipeline for every Spring Boot service. Service repos don't contain pipeline logic. Each one calls [`spring-boot-ci.yml`](.github/workflows/spring-boot-ci.yml) with about 15 lines.

This repo is **public** on purpose: a public service repo can only call reusable workflows from a public repo, and free GitHub code scanning (the Security tab) only works on public repos.

## What the pipeline does

| Stage | Tool | Fails the build when |
|---|---|---|
| Secrets scan | gitleaks (full git history) | a credential is found in any commit |
| SAST | CodeQL `security-extended` | never (it reports to the Security tab) |
| Build & test | `mvn verify` | a test fails |
| Dependency + config scan | Trivy `fs` (vuln, secret, misconfig), hadolint | a fixable HIGH/CRITICAL CVE is found, or a Dockerfile warning |
| Image scan | Trivy `image` on the built image, **before push** | a fixable HIGH/CRITICAL CVE is in the image |
| SBOM | Trivy CycloneDX (build artifact + signed attestation) | — |
| Push + sign | `docker push`, cosign keyless sign + SBOM attest | main branch only |
| Deploy | commits `image.repository/tag/digest` to `ops/gitops/envs/<env>/<service>/values.yaml` | main branch only |

ArgoCD sees that commit and rolls out the new version. CI never talks to the cluster.

## Onboard a service
Run [`scripts/onboard-service.ps1`](scripts/onboard-service.ps1) to do steps 1-6 below for you (repo creation, template copy, pom.xml `finalName`, GH secrets, push, and the ops repo `values.yaml` scaffold). Try it with `-DryRun` first:
```powershell
.\scripts\onboard-service.ps1 -ServiceName <service> -ServiceRepoPath <path-to-its-checkout> -OpsRepoPath <path-to-ops-checkout> -DryRun
```
It never guesses at secret values or force-pushes; see the script's own comment-based help (`Get-Help .\scripts\onboard-service.ps1 -Full`) for every switch. The ops repo's `values.yaml` schema is scaffolded from what this README documents — compare it against the ops repo's `docs/03-onboard-new-service.md` and an existing service before relying on it.

Manual steps, in the same order:
1. Create the service's GitHub repo first (**public**, same reason as this repo — see above), e.g. `gh repo create <org>/<service> --public`. Nothing in steps 2-5 can happen without it: you can't add repo secrets or push a workflow file to a repo that doesn't exist yet.
2. Copy from [`templates/`](templates/) into the service repo: `Dockerfile`, `.dockerignore`, `caller-ci.yml` → `.github/workflows/ci.yml` (set `service-name`), `dependabot.yml` → `.github/dependabot.yml`.
3. In `pom.xml`, set `<finalName>app</finalName>` and make the app listen on port 8080 with actuator `health` exposed.
4. Add the repo secrets `DOCKERHUB_TOKEN` and `OPS_REPO_TOKEN` (`DOCKERHUB_USERNAME` is a plain `with:` input in `caller-ci.yml`, not a secret).
5. In the ops repo, run `scripts/new-service.ps1 -Name <service>`.

You don't have to wait for step 4 before your first push: `image` and `deploy` in [`spring-boot-ci.yml`](.github/workflows/spring-boot-ci.yml) check whether `DOCKERHUB_TOKEN`/`OPS_REPO_TOKEN` are set and just skip the push/sign/deploy stages when they aren't — secrets-scan, build-test and the dependency/config scan still run and still gate the build. So committing before the secrets exist does not fail the pipeline; it only means nothing gets pushed or deployed yet.

The full guide is in the ops repo: `docs/03-onboard-new-service.md` and `docs/04-devsecops-pipeline.md`.

## Verify an image signature
```bash
cosign verify docker.io/<dockerhub-user>/<service>:<tag> \
  --certificate-identity-regexp '^https://github.com/praveen19bits/platform-ci/.github/workflows/spring-boot-ci.yml@' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```
The identity is this reusable workflow. A valid signature proves the image was built and scanned by this pipeline.

## Changing the pipeline
Callers use `@main`, so a change here applies to every service on its next run. Test changes on a branch first: point one service's `uses:` at `@your-branch`. When you have many services, switch callers to a release tag such as `@v1`.
