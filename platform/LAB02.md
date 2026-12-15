# Lab 02: the app on EKS, delivered through Jenkins and Argo CD

Lab 01 runs the app on EC2 behind load balancers. Lab 02 runs the same app on Kubernetes
and delivers it the way a platform team supports many services: one shared pipeline,
security gates every service gets for free, and Git as the record of what runs where.

## How a change reaches prod

1. A change is merged to `main` in [cybserve-lab-app](https://github.com/toluadec-dotcom/cybserve-lab-app).
   Jenkins checks for new commits every 2 minutes. It polls because it only accepts
   connections from the admin's IP address, so GitHub can't call it.
2. The app's `Jenkinsfile` is a few lines of settings. The stages come from the shared
   library [cybserve-jenkins-library](https://github.com/toluadec-dotcom/cybserve-jenkins-library),
   so every service runs the same gates and a fix to the pipeline is made once.
3. Each build runs in a short-lived pod in the `jenkins` namespace. Each tool runs in
   its own image, pinned by version. The Jenkins controller runs no builds itself.
4. The gates below run in order. Any failure stops the build.
5. The image is built and pushed to ECR by digest, scanned, given an SBOM and signed.
6. Jenkins writes the new digest to `envs/dev/image.yaml` in
   [cybserve-lab-gitops](https://github.com/toluadec-dotcom/cybserve-lab-gitops). Argo CD
   sees the commit and rolls dev. Jenkins waits until dev reports the new version.
7. k6 load-tests dev. Too many errors or a slow 95th percentile fails the build. Jenkins
   then checks dev still runs this commit; if a newer commit reached dev during the test,
   the results are mixed and this build stops.
8. A person approves the release in Jenkins. It waits up to 4 hours, holding no build
   pod while it waits, then times out.
9. Jenkins checks the signature again on the exact digest, then writes it to
   `envs/prod/image.yaml`. Argo CD rolls prod. Jenkins waits for prod to report it, then
   tags the digest `prod-<build>` in ECR so the clean-up rule keeps it.

Builds can overlap, and two rules keep releases in order. (The one build node fits one
build pod, so a second build's pod waits until it's free; a build waiting for approval
holds no pod.) Jenkins milestones: approving a build stops any older build still waiting for approval, and an
older build approved later stops at that point; a build that has passed approval is
never stopped by a newer one. And the GitOps step won't move an environment back to an
older build number, so two releases racing to Git can't leave the older one running.
These rules, the dev re-check after k6 and the `prod-<build>` tag were added after
build 5 started; build 6 is their first run.

Prod runs the same bytes that were tested in dev: the digest is promoted, not rebuilt.

## The gates

| Gate | Tool | Fails the build when |
|---|---|---|
| Secrets in Git history | gitleaks | any secret is found in any commit |
| Code | Bandit | a medium or high finding |
| Code | Semgrep (`p/python` rules) | any finding |
| Dependencies | pip-audit | a pinned package has a known vulnerability |
| Dockerfile | Trivy config | a high or critical misconfiguration |
| Tests | pytest | a test fails, or coverage drops below 80% |
| Image | Trivy image | a high or critical vulnerability that has a fix |
| SBOM | Trivy (CycloneDX) | (kept with the build as evidence) |
| Signature | cosign with a KMS key | signing fails; at release, verification fails |
| Performance | k6 | over 1% errors, 95th percentile over 400 ms, checks under 99%, or a newer build reached dev during the test |
| Release | Jenkins approval | nobody approves within 4 hours |
| Release order | Jenkins milestones and the GitOps step | a newer build was approved first, or the environment already runs a newer build |
| Admission | Kubernetes admission policy | a pod in `lab-dev` or `lab-prod` names any image other than the app repository by digest |
| Admission | Kyverno | a pod's image isn't signed by the pipeline's KMS key |

The platform repo has its own gates in GitHub Actions: `terraform fmt` and `validate`
for every stack, gitleaks over the full history, and Trivy IaC scanning. Accepted
findings are listed in `.trivyignore.yaml`, each with the reason and what would remove it.

## Why it's built this way

- **Shared library, short Jenkinsfile.** Every service that calls the library gets the
  same gates, and a new service needs about ten lines. The platform, not the service,
  chooses the library version. The cluster only admits images signed with the
  pipeline's key, which any Jenkins job can use today (see known limits).
- **Rootless BuildKit.** No Docker daemon and no privileged container. Kaniko was
  archived in June 2025, so it isn't used.
- **Deploy by digest through Git.** Tags can be moved; digests can't. The pipeline only
  ever writes `image.yaml`. People change `values.yaml` by pull request. Git history
  shows who released what, when, and from which build.
- **Argo CD pulls.** No cluster credentials sit in Jenkins. If someone changes the
  cluster by hand, Argo CD puts it back (self-heal).
- **cosign with KMS.** The signing key never leaves KMS, and its key policy lets only the
  build pods' role sign. Jenkins checks the signature again before prod. Signatures are
  not sent to the public transparency log, because that would publish details of
  private images; the trade-off is noted under known limits.
- **ECR as the artifact store.** Immutable tags, scan on push. The clean-up rule keeps the
  last 20 builds and the last 20 prod releases, and removes untagged images after 7 days.
  In a larger setup an artifact repository (Artifactory or Nexus) plays this part.
- **EKS Pod Identity.** Each workload's service account maps to an IAM role, with no
  stored keys. Dev and prod share the app role, which can read one database secret; build pods can push to one ECR repository and sign with
  one key; the load balancer controller and external-dns get only what they need. The
  Lab 01 GitHub pipeline's role is denied every EKS API action, any write to the Lab 02
  image repository, any use of the Lab 02 KMS keys, and every Systems Manager way of
  running commands on a server (Run Command, Session Manager, State Manager, Automation).
  It still has broad EC2 rights in the same account, such as stopping a node, so a
  separate AWS account per lab is the stronger answer.
- **Locked-down pods.** The app namespaces only accept pods that meet the "restricted"
  Pod Security level: non-root, no privilege escalation, all Linux capabilities dropped,
  a seccomp profile. The chart also makes the root filesystem read-only. A network
  policy lets only the load balancer and the pipeline's tests reach the app.
- **The cluster checks every app image.** In `lab-dev` and `lab-prod`, a built-in
  Kubernetes admission policy accepts only the app's ECR repository, by digest, and
  Kyverno accepts only digests signed by the pipeline's KMS key, using the public key
  alone. Both fail closed: if Kyverno is down, new app pods wait.
- **Builds run on their own nodes.** Build pods need seccomp and AppArmor unconfined, so
  they run on a separate node group. A taint keeps the apps and platform services off
  it (the per-node agents, such as networking, still run there). An admission rule in
  the `jenkins` namespace makes every pod Jenkins starts use those nodes, and refuses
  privileged containers, host paths, and the host's network, process and IPC
  namespaces, including in debug containers. The Jenkins controller is exempt: the
  rule checks who created the pod (the StatefulSet controller), not a label a job could
  copy. Tested at 08:22 in a scratch namespace, including the exemption, and switched
  on for `jenkins` at 10:11, once build 5 (which ran the older library, whose build pods
  didn't select the build nodes) had released.
- **Dev isn't on the internet.** The pipeline tests it inside the cluster. Prod is public
  behind the Lab 01 web application firewall.
- **One database per environment** on the shared RDS instance. Dev and prod are kept
  apart by configuration, not by permission: both sign in as the same user (see known
  limits).
- **Kubernetes Secrets encrypted with this account's KMS key**, on top of EKS's own
  encryption.

## Running it

From CloudShell, in this repo:

```bash
terraform -chdir=platform/eks init -backend-config=bucket=<state bucket>
terraform -chdir=platform/eks apply
platform/k8s/create-env-databases.sh
platform/k8s/env-values.sh dev  > ../cybserve-lab-gitops/envs/dev/values.yaml
platform/k8s/env-values.sh prod > ../cybserve-lab-gitops/envs/prod/values.yaml
# commit and push the GitOps repo, create the jenkins/gitops-deploy-key secret, then:
ADMIN_CIDR=<your IP>/32 GITOPS_DIR=../cybserve-lab-gitops platform/k8s/bootstrap.sh
```

Jenkins and Argo CD are only reachable from `ADMIN_CIDR`. Get their admin passwords from
the cluster when you need them:

```bash
kubectl -n jenkins get secret jenkins -o jsonpath='{.data.jenkins-admin-password}' | base64 -d; echo
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d; echo
```

## Running cost

About $0.45 an hour while it's up, at on-demand London prices: the EKS control plane
($0.10), three t3.large nodes (about $0.28 together) and two load balancers (about
$0.06). It shares the Lab 01 VPC, NAT gateways and database, which are costed there.

## Known limits

- **Every job shares one build identity.** All Jenkins jobs run as the same service
  account, so a Jenkinsfile that left the library out could still sign an image and
  use the GitOps deploy key. The cluster only checks that the pipeline's key signed it,
  not which job. In production: an identity and credentials per job or folder, and
  signatures that record the job that built the image.
- **The build nodes have no Pod Security level.** The `jenkins` namespace has to allow
  unconfined seccomp and AppArmor for BuildKit. The admission rule refuses privileged
  and host access, but a build pod can still run as root and add Linux capabilities, on
  nodes shared by every job. In production: a hardened build runtime (for example,
  builds in their own short-lived VMs) and a node per trust level.
- **Version checks compare the Git commit.** A rebuild of a commit that's already
  deployed passes them at once, before Argo CD has rolled the new pods, so k6 may test
  the old build (build 6 was such a rebuild). To see which build runs, look at the pods:
  the chart labels each one with its image tag (`kubectl -n lab-dev get pods -L
  app.kubernetes.io/version`). In production: the app reports its build, or the
  pipeline waits for Argo CD to show the release commit synced and healthy first.
- **Prod can't be restarted from its stage.** "Restart from stage" on Deploy to prod
  loses the digest the earlier stages found, so the signature check fails and nothing is
  released. Start a new build instead.
- **Release order uses Jenkins build numbers.** The GitOps step compares the build number
  in each environment's `image.yaml`. If the Jenkins job were ever recreated, its numbers
  would restart and releases would be refused until a reviewed GitOps commit reset
  that file.
- **One RDS instance, and the master user.** Lab 01, dev and prod share one instance and
  the app signs in as the RDS master user, so dev could reach prod's database if it was
  told to. In production: an instance per environment and a least-privilege user per
  service, ideally with IAM database authentication.
- **Public cluster endpoint.** Every call still needs IAM, but the endpoint is reachable
  from anywhere so CloudShell can use it. In production: private endpoint only, reached
  through a VPN or a CloudShell VPC environment.
- **No transparency log for signatures.** Verification relies on the KMS public key alone.
- **One approver.** In this lab the same person writes and approves a change. In a team,
  approval belongs to a separate group.
- **Polling, not webhooks.** Up to 2 minutes before a build starts, and a few minutes
  before Argo CD sees a release commit. Both only accept connections from the admin's
  IP address, so GitHub can't call them.
- **Admin access by one IP address.** If the home broadband address changes, run the
  bootstrap again with the new address.
- **Public images pulled anonymously.** Docker Hub allows 100 anonymous pulls per 6 hours
  per IP. A team would pull through an ECR pull-through cache or an artifact repository.

## Evidence

Pipeline runs and drill results are recorded in [DRILLS.md](DRILLS.md).
