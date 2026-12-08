# Setup checklist (delete before submitting, or keep out of the final repo)

## 1. Replace placeholders
```bash
grep -rn "rakibwdev/devops-task\|OWNER" --exclude-dir=.git .
```
- `Dockerfile` (`org.opencontainers.image.source`), `terraform/envs/*.tfvars` (`image`, `github_repo`), `README.md`.
- Lowercase `rakibwdev/devops-task` for the image path (GHCR requires lowercase).

## 2. Verify locally (in this order)
- [ ] `pip install -r requirements-dev.txt && pytest` (passes)
- [ ] `docker compose up --build -d` -> `curl localhost:8080/` ; `docker image ls devops-task` (**record the size in README**)
- [ ] `cp .env.example .env`, edit password, then run the monitoring stack and open Grafana :3000
- [ ] Generate traffic + `/error`, confirm dashboards fill, the Loki panel shows `level=error`, and Prometheus alerts fire
- [ ] Take **screenshots** of the 3 dashboards into `docs/` and link them in README
- [ ] Kubernetes demo; paste real output of the rolling update + `rollout undo` into README
- [ ] `./scripts/system_health.sh` + `shellcheck scripts/*.sh`

## 3. Things I could not run for you (no Docker / Terraform / AWS in my sandbox)
Dockerfile build, Compose stacks, Terraform plan/apply, kind, and the GitHub workflows are written but
**untested end to end**. What I did verify: app tests pass (94% coverage), ruff clean, the app logs JSON and shuts
down gracefully on SIGTERM, `system_health.sh` is shellcheck-clean and exercised (exit codes, JSON, rotation),
all YAML/JSON/HCL parses, and the SSM payload builds correctly with `jq`. Expect to fix small things on first run, e.g.:
- Dockerfile: if `distroless/python3-debian12` ships a different Python minor than 3.11, align the builder image tag.
- Grafana/Loki/Alloy: if a container restarts, read `docker compose logs <service>` (config syntax differs between versions).
- Terraform: run `terraform fmt -recursive` then `terraform validate` (the PR workflow enforces `fmt -check`).

## 4. AWS (do the real run if you can, then destroy)
1. Create a budget alarm ($1-5).
2. `terraform/bootstrap` -> state bucket. Then init + plan + apply staging.
3. GitHub repo: make GHCR package public after the first push; create environment `staging`;
   secret `AWS_ROLE_ARN` (from `terraform output`), variables `AWS_REGION`, `DEPLOY_ENV=staging`.
4. Order: first apply needs an existing image, so push to main once (build job works without AWS), set the
   `image` tfvar to that tag, apply, set the secrets, then re-run the workflow for a full deploy.
5. Capture evidence (plan, apply, green workflow run, a forced-failure rollback run, CloudWatch logs), then
   `terraform destroy`.

## 5. Git hygiene (graded)
Work on branches and open PRs so `pr.yml` runs. Suggested atomic commits:
1. `feat(app): add FastAPI service with metrics and JSON logs` + tests
2. `build: add Dockerfile and compose`
3. `ci: add PR workflow` then `ci: add build, push and deploy workflow`
4. `feat(infra): add Terraform for EC2, IAM, CloudWatch, S3 backend`
5. `feat(k8s): add kustomize manifests and HPA`
6. `feat(observability): add Prometheus, Loki, Alloy, Grafana stack`
7. `feat(scripts): add system_health.sh and systemd timer`
8. `docs: add README, screenshots and evidence`
