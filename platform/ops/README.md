# Pause and resume the labs

Both labs together cost about $0.90 an hour (about $21 a day) while they run. `pause.sh`
removes everything that charges by the hour. `resume.sh` brings the labs back with the
same data, the same image signing key and the same code. Both run from AWS CloudShell in
London (eu-west-2), and both are safe to run again if they stop part-way.

## What a pause keeps and removes

| | Pause | Cost while paused |
|---|---|---|
| `dns` stack: Route 53 zone and certificate | Kept | $0.50 a month |
| `ci` stack: GitHub OIDC roles and boundary | Kept | Free |
| Terraform state bucket | Kept | Pennies |
| Image signing key (KMS) | Kept: taken out of the eks state before the destroy, put back by resume | $1 a month |
| GitOps deploy key | Copied to `~/lab-keep` in CloudShell | Free |
| Database | Final snapshot `lab01-mysql-pause-<date>-<time>`, then deleted | Backup storage, at most 20 GB: about $2 a month (London rate not confirmed) |
| RDS log groups | Left by RDS | Pennies |
| Network: VPC, NAT gateways, endpoints | Deleted | None |
| Lab 01: load balancers, WAF, servers | Deleted | None |
| Lab 02: cluster, nodes, load balancers, Jenkins volume, ECR images | Deleted | None |

What doesn't come back as it was:

- **Jenkins build history.** Jenkins starts again at build 1. Build 1 runs by itself
  within 2 minutes of Jenkins starting, from the same app commit, and needs your
  approval for prod.
- **Image digests.** The registry is rebuilt empty, so build 1 makes a new image from
  whatever is on the app repo's `main` then (the same code, if nothing was merged while
  paused). Resume removes `envs/dev/image.yaml` and `envs/prod/image.yaml` from the
  GitOps repo first: the GitOps step won't move an environment to a lower build number.
- **Lab 02 dev and prod are down until build 1 releases.** With no `image.yaml`, Argo
  CD has nothing to deploy. Dev comes back when build 1 reaches it; prod when you
  approve it. Lab 01 is back as soon as `compute` is applied.
- **Admin passwords** for Jenkins and Argo CD are new each time.
- **Logs and backups:** load balancer access logs (they live in the compute stack), the
  EKS control-plane logs, and the database's automated backups. The restored database
  starts a new 7-day point-in-time window.

## Before you start, every time

1. Sign in to the AWS console. Top right, choose **Europe (London)**.
2. Open CloudShell: the `>_` icon in the top bar.
3. Get the code. The first time:
   ```bash
   git clone https://github.com/toluadec-dotcom/cybserve-lab-platform.git
   cd cybserve-lab-platform
   git checkout ops/pause-resume
   ```
   After that: `cd cybserve-lab-platform && git checkout ops/pause-resume && git pull`.
   These scripts exist only on `ops/pause-resume` until pull requests #2 and #3 are
   merged. Once both are on `main`, use `main`.
4. Keep CloudShell awake. It ends the session after 20 to 30 minutes with no keyboard
   or mouse input, and a running script doesn't count. Left-click inside the terminal
   every 10 minutes or so. Use a click, not a key: a key could answer the next question.

## Pause (about 45 to 60 minutes)

1. Run `platform/ops/pause.sh`. It lists what it will delete and asks first.
2. It records the data counts, the app version, the cluster admin and the signing key
   in `~/lab-keep/lab.env`, and copies the GitOps deploy key there.
3. It removes the Lab 02 load balancers, DNS names and Jenkins volume through
   Kubernetes, and waits until AWS shows them gone.
4. Terraform asks four times. Read each plan, then type `yes`:
   - `eks` destroy
   - `compute` destroy
   - `shared` apply, which only turns off deletion protection on the database and
     records the snapshot name
   - `shared` destroy
5. It waits for the snapshot, then lists what is still running. Every line under
   "anything listed here costs money" should say `none`.
6. The next day, check **Billing and Cost Management > Bills**. Charges show up there a
   few hours late.

## Resume (about 75 to 100 minutes, then about 20 minutes in the browser)

1. In the browser you will use for Jenkins and Argo CD, open
   https://checkip.amazonaws.com and note the address. Jenkins and Argo CD only accept
   that address. It is not CloudShell's address.
2. In CloudShell, run:
   ```bash
   ADMIN_CIDR=<that address>/32 platform/ops/resume.sh
   ```
   To bring back Lab 01 only (about $0.45 an hour), add `--lab01-only`. Run it again
   without that later to add Lab 02.
3. Type `yes` to start. Terraform then asks for `shared` (the database restore is the
   slow part: 25 to 40 minutes), `compute` and `eks`. After `compute`, it waits until
   Lab 01 answers and compares the data with what pause recorded.
4. It shows the GitOps change (new IDs in `values.yaml`, `image.yaml` removed) and asks
   before committing it and again before pushing it. It pushes with the GitOps deploy
   key, because CloudShell has no GitHub sign-in. The commit carries your name. If the
   push fails, running resume again pushes the same commit.
5. It installs the platform services and waits for Jenkins build 1 to start.
6. In the browser, sign in to Jenkins (`https://jenkins.lab.cybserve.co.uk`, user
   `admin`; resume prints the command for the password). Open **lab-app**, then build
   **#1**. When it stops at **Approve prod**, click **Promote**.
7. When prod has released, run `platform/ops/check.sh`. It compares the data with
   before the pause and lists what is running.

## If it stops part-way

Run the same command again. The scripts:

- ask before removing a Terraform lock left by a stopped run (only say yes if nothing
  else is running Terraform: no other CloudShell tab and no GitHub Actions run)
- take back into the state a database, cluster, node group, log group or image
  repository that a stopped run created but didn't record
- skip what is already done

If Terraform still says something "already exists", import it into the state, then run
again. Example: `terraform -chdir=platform/eks import -var state_bucket=<bucket> -var admin_principal_arn=<ARN> <address> <id>`.

If the `shared` apply ends with "Invalid index" on `db_secret_arn`, RDS hadn't attached
the new password secret when Terraform read it. Run resume again; it reads it afresh.

If pause sits on `kubectl delete ingress` for 10 minutes and stops, the load balancer
controller isn't running to delete the load balancers, so Kubernetes waits for it. Clear
the wait, then delete the load balancers yourself:

1. `kubectl get ingress -A` and, for each one,
   `kubectl -n <namespace> patch ingress <name> --type=merge -p '{"metadata":{"finalizers":null}}'`
2. In **EC2 > Load balancers**, delete those whose names start with `k8s-`; then in
   **EC2 > Target groups**, those starting `k8s-`.
3. Run pause again.

Pause ends by checking that no lab database, cluster, load balancer, server group, NAT
gateway or interface endpoint is left. If one is, it says so and stops instead of saying
"Paused".

## No deploy key

`~/lab-keep` is gone if CloudShell went unused in London for 120 days or the
environment was deleted. To make a new deploy key:

1. `mkdir -p ~/lab-keep && chmod 700 ~/lab-keep && ssh-keygen -t ed25519 -N '' -C jenkins-lab02 -f ~/lab-keep/gitops-deploy-key`
2. On GitHub, signed in as toluadec-dotcom: **cybserve-lab-gitops > Settings > Deploy
   keys > Add deploy key**. Paste the contents of `~/lab-keep/gitops-deploy-key.pub` and
   tick **Allow write access**. Delete the old key from the list.
3. Run resume again.

## Traps

- **Cost.** A pause and a resume each take about an hour of running time. Pause at the
  end of each day you use the labs, rather than leaving them up overnight.
- **What the checks cover.** The "what is running" list covers things that charge by the
  hour. Small monthly items (log groups, keys waiting to be deleted) aren't listed.
- **Old snapshots.** Each pause makes a new one. Once a resume has checked out, delete
  the older ones: **RDS > Snapshots > Manual**, or
  `aws rds delete-db-snapshot --db-snapshot-identifier <name>`. Never delete the newest
  one while the labs are paused: it holds the data.
- **The database password changes.** The restored database gets a new RDS-managed
  secret. The apps read the secret at run time, and resume writes its new ARN into the
  GitOps values.
- **The signing key.** If it was ever deleted, resume stops after the `eks` apply and
  prints the new public key. Put it in `platform/k8s/image-policy.yaml` by pull request,
  then run resume again.
- **Your IP address changes.** Jenkins and Argo CD stop answering. Run
  `ADMIN_CIDR=<new address>/32 platform/ops/admin-ip.sh`.
- **Don't apply `shared` by hand while paused.** A plain `terraform apply` there makes a
  new, empty database, and resume would then keep it instead of restoring the snapshot.
  Only resume.sh should bring `shared` back.
- **Don't run the GitHub `lab01 apply` workflow** while a pause or resume is running.
  It uses the same state and lock. Merging a pull request that touches
  `platform/compute` into `main` starts it (pull request #2 does). While the labs are
  paused, don't approve that run: the network it needs isn't there.
- **Tools.** Terraform has to be 1.17.3, the version that wrote the state; the scripts
  install it into `~/.local/lab-tools/bin` if needed. The Terraform and Helm downloads
  are checked against the checksums published beside them, not against a signature. The AWS provider is about 780 MB
  and CloudShell's home folder holds 1 GB, so the provider is kept in `/tmp` and
  downloaded again in each new session.
