# Cybserve lab platform

Two labs on AWS (eu-west-2), built with Terraform, tested by breaking them on purpose.

| | What it is | Delivery |
|---|---|---|
| **Lab 01** | Three-tier app: WAF, public ALB, nginx, internal ALB, Flask, MySQL 8.4 on RDS Multi-AZ. Auto Scaling groups across two zones. | GitHub Actions: plan on pull request, approved apply of the saved plan, OIDC into AWS |
| **Lab 02** | The same app on EKS, delivered the way a platform team runs services: Jenkins shared library, Argo CD, Helm. | Jenkins: secret, code, dependency and image scans; SBOM; KMS-signed images; GitOps deploy to dev; k6 performance gate; approved promotion of the same digest to prod |

Status, 15 December: Lab 01's plan workflow has run on a pull request; its approved
apply runs for the first time when that pull request is merged. Lab 02 released its
first build to prod at 10:10 after approval. Build 6, the first run of the current
pipeline, is waiting for approval; its dev checks couldn't tell it from build 5,
because it rebuilt the same commit.

Both labs share one VPC and one RDS instance; each Lab 02 environment has its own
database on it. Start with [platform/README.md](platform/README.md) (Lab 01 design,
decisions, known limits), [platform/LAB02.md](platform/LAB02.md) (the Kubernetes
delivery path) and [platform/DRILLS.md](platform/DRILLS.md) (what was broken, and what
happened).

## Repositories

| Repo | Holds |
|---|---|
| this one | Terraform for every stack, the Kubernetes platform bootstrap, GitHub Actions |
| [cybserve-jenkins-library](https://github.com/toluadec-dotcom/cybserve-jenkins-library) | The shared Jenkins pipeline every service uses |
| [cybserve-lab-app](https://github.com/toluadec-dotcom/cybserve-lab-app) | The app, its tests, Dockerfile, k6 script and a short Jenkinsfile of settings |
| [cybserve-lab-gitops](https://github.com/toluadec-dotcom/cybserve-lab-gitops) | Helm chart and per-environment settings that Argo CD applies |

## Layout

```
platform/
  dns/       Route 53 zone (delegated from GoDaddy) and certificates
  shared/    VPC, subnets, NAT, endpoints, security groups, RDS
  compute/   Lab 01 load balancers, WAF, launch templates, Auto Scaling groups
  ci/        GitHub OIDC provider, plan and apply roles, permissions boundary
  eks/       Lab 02 EKS cluster, ECR, KMS signing key, pod identities
  k8s/       Lab 02 platform services: load balancer controller, external-dns,
             Argo CD, Jenkins (all pinned, all configuration as code)
  app/, templates/   Lab 01 app and server start-up scripts
```

All code here was written for these labs. MIT licence.
