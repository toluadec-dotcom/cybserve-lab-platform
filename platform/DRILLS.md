# Drills

Each drill was run against the live lab on 15 December 2026. Times are UTC.

## Drill 1: rebuild compute, keep the data

1. Add some items: `curl -s -X POST https://lab.cybserve.co.uk/api/items -H 'Content-Type: application/json' -d '{"name":"before rebuild"}'`
2. Record the count: `curl -s https://lab.cybserve.co.uk/api/stats`
3. Destroy compute: `cd platform/compute && terraform destroy -var state_bucket=$BUCKET`
4. Rebuild it: `terraform apply -var state_bucket=$BUCKET`
5. Check the count again. Same number: the data lives in the shared stack.

Result: before, at 02:46:02, `{"count":3,"last_id":3}`. Destroy removed all 29 compute
resources (both load balancers, WAF, Auto Scaling groups, the DNS alias). Apply created
29. After, at 02:52:27, `{"count":3,"last_id":3}`, with the same three items and their
original timestamps.

## Drill 2: restore the database from a snapshot

1. `aws rds create-db-snapshot --db-instance-identifier lab01-mysql --db-snapshot-identifier lab01-drill-$(date +%Y%m%d)`
2. Wait: `aws rds wait db-snapshot-available --db-snapshot-identifier <id>`
3. Restore to a new instance in the same subnet group and security group:
   `aws rds restore-db-instance-from-db-snapshot --db-instance-identifier lab01-mysql-restore --db-snapshot-identifier <id> --db-subnet-group-name lab01-db --vpc-security-group-ids <db sg> --db-parameter-group-name lab01-mysql84 --db-instance-class db.t3.micro --no-multi-az --no-publicly-accessible`
   (Without the parameter group, the copy uses the default one and accepts plain-text
   logins. The drill on 15 December ran before the 8.4 upgrade, with 8.0 defaults.)
4. Compare the two databases from inside the VPC. There is no SSH, so the check runs on
   an app server through SSM Run Command (`AWS-RunShellScript`): a short Python script
   reads the database secret and runs `SELECT COUNT(*), MAX(id), MAX(created_at)` on both.
5. Delete the restored instance when done.

Result: at 02:55:23 both returned `(3, 3, 2026-12-15 02:45:40)`.

Traps:
- A restore always creates a new instance with a new endpoint. Anything holding the old
  address must be changed, which is why apps should read the address from
  configuration, not code.
- The restored copy does not inherit Multi-AZ, deletion protection or the Secrets
  Manager link for its password. Here it came back with Multi-AZ off, deletion
  protection off and no managed secret; it still accepted the password that was current
  when the snapshot was taken. For a real recovery, pass `--multi-az` and
  `--deletion-protection` on the restore, then run `aws rds modify-db-instance
  --manage-master-user-password` (on restore, that option applies to Oracle only).

## Drill 3: lose a zone's servers

Terminate one web and one app instance in the same zone, abruptly
(`aws ec2 terminate-instances`), while a client calls `/api/stats` twice a second for
five minutes. That request goes through every tier: public load balancer, nginx,
internal load balancer, Flask, RDS.

| | Run 1 | Run 2, after the fix |
|---|---|---|
| Health checks | every 15 s, 3 failures to mark unhealthy | every 5 s, 2 failures |
| nginx retry on 502/503/504 from the internal load balancer | no | once |
| Terminated at | 02:58:04 | 03:35:26 |
| First error | 2 s later | 2 s later |
| 502s, mixed with successes | 02:58:06 to 02:58:12 | 03:35:28 to 03:35:35 |
| Requests that hung for 10 s, then failed | 2 (02:58:13, 02:58:23) | 1 (03:35:36) |
| Every request succeeding again from | about 30 s after the kill | about 21 s after the kill |
| Requests that failed | 11 of 501 | 11 of 518 |

The test client is curl with a 10-second limit (`-m 10`), sending one request at a
time; "hung" means curl gave up after 10 seconds with no answer. While a request hangs
it sends no others. Real users arriving in parallel would see more failures during the hang phase.
Both times the Auto Scaling groups replaced the two instances.

What this shows:
- The load balancer does not retry a failed request on another target, so an
  abrupt loss always costs the requests already heading to the dead server.
- The first errors come about 2 seconds after the loss, before any health check can
  react. Faster health checks shortened the bad period from about 30 to about 21
  seconds, mostly by ending the 10-second hangs sooner. They did not reduce the 502s.
- A request sent to an instance that has already gone hangs, probably for the load
  balancer's 10-second connection timeout. curl's own limit is also 10 seconds, so this
  drill can't tell the two apart.
- Hiding the rest from users needs retries in the client, for requests that are safe
  to repeat. Planned changes are different: an instance refresh takes each server out
  of the load balancer first. During the rolling deploy from 03:24 to 03:34, all 1,108
  requests succeeded.

## Drill 4: database failover

Force a Multi-AZ failover (`aws rds reboot-db-instance --force-failover`) while a client
calls `/api/stats` twice a second for seven minutes. Run on MySQL 8.4 after the upgrade,
while the app Auto Scaling group used EC2 health checks (before drill 5's change).

Result:
- Failover requested at 03:54:48, with the primary in eu-west-2a. RDS logged "failover
  started" at 03:55:06, "instance restarted" at 03:55:24 and "failover completed" at
  03:55:31. The primary ended in eu-west-2b.
- Requests failed from 03:55:05 to 03:55:19: 6 got a 500 and 2 hung for 10 seconds.
  Every request from 03:55:29 succeeded. 8 of 712 failed.
- No web or app server was replaced.
- Data intact: 3 items, last id 3, before (03:48:46) and after (04:13:22). No writes
  ran during the failover, so this doesn't test in-flight writes.
- The app opens a new connection for each request, so it followed the new primary as
  soon as its DNS name pointed there.

Trap: the endpoint name stays the same in a Multi-AZ failover, but the address behind
it changes. Clients that cache DNS for a long time, or hold connections in a pool,
keep failing until they reconnect.

## Drill 5: the app process dies and stays dead

After the review, the app target group check moved from `/api/ready` to `/api/live` and
the app Auto Scaling group went back to load balancer health checks (see README, Health
checks). This drill checks that a dead app gets replaced. `systemctl stop app` on one app
server through SSM Run Command: a manual stop, so systemd doesn't restart it. A client
calls `/api/stats` twice a second for seven minutes.

Result:
- Stopped at 04:04:39. The target was unhealthy by 04:04:51.
- 3 of 763 requests failed (502s at 04:04:42, 04:04:46 and 04:04:48).
- At 04:06:25 the Auto Scaling group took the instance out of service "in response to an
  ELB system health check failure" and launched a replacement at 04:06:27. It was
  healthy by 04:10:39.

Trap: the Auto Scaling group noticed about a minute and a half after the load balancer
did. Routing reacts in seconds; replacement takes minutes.

## Upgrade: MySQL 8.0 to 8.4, in place

MySQL 8.0 left RDS standard support on 31 July 2026, so the instance was on paid
Extended Support. `shared` changed `engine_version` to 8.4 with
`allow_major_version_upgrade`, and a new 8.4 parameter group that requires TLS.

Before, at 03:35:09: MySQL 8.0.46, TLS 1.3 from the app with the certificate checked,
`require_secure_transport` off, and a plain-text login accepted.

During: apply started at 03:41:09. Requests to `/api/stats` failed (HTTP 500) from
03:43:15 to 03:45:38, 2 minutes 23 seconds. The app servers' readiness checks
failed for that time, but no server was replaced: at the time, app servers were only
replaced on EC2 health. Since drill 5 they're replaced on `/api/live`, which doesn't
check the database, so the result would be the same.

After, at 03:48:46: MySQL 8.4.11, 3 items with the same last id, TLS 1.3,
`require_secure_transport` on, and a plain-text login refused (MySQL error 3159).

Traps:
- RDS took its own snapshot before upgrading, and the upgrade still meant a few minutes
  of downtime, Multi-AZ or not. Both copies are upgraded together.
- Existing users, including the master user, keep `mysql_native_password` after the
  upgrade. New users get `caching_sha2_password`. Checked at 04:13:22: the master user
  (`dbadmin`) still uses `mysql_native_password` on 8.4.11, and still signs in over
  TLS 1.3. MySQL 9 drops that plugin, so move the user to `caching_sha2_password` before
  the next major upgrade.

## Lab 02: the first pipeline runs

The first builds of `cybserve-lab-app` on 15 December. Three of the first four stopped,
each for a real reason, and each fix went in as a normal commit.

| Build | Started | Stopped at | Why | Fix |
|---|---|---|---|---|
| 1 | 06:39 | Build image | The Dockerfile passed a value to a pip option that takes none (`--require-virtualenv=false`) | Removed it, and locked every dependency, including indirect ones, with hashes (`pip-compile --generate-hashes`) |
| 2 | 06:43 | Image scan (Trivy) | 14 high-severity findings with fixes available: 9 in Debian packages (glibc, OpenSSL, zstd) and 5 in libraries bundled inside pip | Two-stage image, Debian security updates applied, pip removed from the image that runs, base image pinned by digest |
| 3 | 06:49 | Dev readiness | Every gate passed, the image was signed and Argo CD rolled dev, but pods never became ready: the app user couldn't read the RDS certificate bundle (`ADD --chmod` had created its folder as 0644) | Folder created as 0755 first, and a build step that loads the bundle as the app user, so this fails the build next time |
| 4 | 06:57 | Approval (timed out at 07:31) | All gates passed. k6: 2,164 requests, 0 failed, 95th percentile 70 ms, 3,246 of 3,246 checks. Nobody approved within the 30-minute window, so the build aborted and nothing reached prod | Approval now waits up to 4 hours; the time limits sit on the stages that hold a build pod |
| 5 | 07:35 | Released to prod (10:10) | After the review round 5 fixes. All gates passed; image tagged `build-5-62c6898cc6b6`; dev confirmed by 20 answers in a row from the new version; k6: 2,244 requests, 0 failed, 95th percentile 42 ms, 3,366 of 3,366 checks. Approved at 10:04. The prod stage's pod then couldn't be scheduled (below) | The pipeline library now sends every build pod, prod stage included, to the build node group |
| 6 | 10:10 | Waiting for approval | First run of the new library (381bf1f): milestones, the GitOps order check, the re-check after k6. Same app commit, rebuilt, so a new digest (`sha256:7164156c…`). Dev release committed at 10:13:05. The checks after it passed (20 answers in a row at 10:13:18; k6 2,248 requests, 95th percentile 43 ms, 3,372 of 3,372 checks; re-check at 10:14:32), but dev was already serving this commit from build 5, so they can't show build 6's pods answered: the first matching answer came about 2 seconds after the commit. Dev pods labelled `build-6-62c6898cc6b6` were running by 10:25 | The version checks compare the commit (known limit in LAB02) |

The gate in build 2 is the point of the exercise: the image built and pushed, and the
scan refused it before it was signed or deployed.

## Lab 02: isolation and drift

**Pod Security.** At 07:01:35, a plain busybox pod in `lab-dev` was refused:
`violates PodSecurity "restricted:latest": allowPrivilegeEscalation != false`.

**Network policy, found wrong and fixed.** At 07:01:40, a pod in the `default` namespace
reached the dev app (`{"status":"alive",…}`). The policy allowed the whole VPC range,
`10.20.0.0/16`, as "the load balancer", but with the VPC CNI every pod also has an address
in that range, so the rule let every pod in. The policy now allows only the load
balancer's public subnets (`10.20.1.0/24`, `10.20.2.0/24`) and the `jenkins` namespace;
dev, which has no load balancer, allows only `jenkins`. Kubelet health probes come from the
node's own address, which the VPC CNI always allows. Retest at 07:05:01, with the new
policy confirmed in place: from `default`, timed out after 5 seconds. Requests from
`jenkins` are allowed under both versions and still answered.

**Drift.** At 07:05:23 the dev Deployment was scaled from 2 to 5 by hand. Argo CD put it
back to 2 at 07:05:27 (self-heal), 4 seconds later. Git decides what runs.

**Who can sign.** The signing key's policy gives `kms:Sign` to the build pods' role only;
the account statement leaves it out, so no IAM policy can grant it. At 07:30:08 the account
administrator (`tolu-admin`, AdministratorAccess) tried to sign with the key and got
`AccessDeniedException ... is not authorized to perform: kms:Sign`. Build 5's pods signed
with the same key a few minutes later.

**The cluster refuses images not signed with the pipeline's key.** Server-side dry runs at
07:49:24, each sent through every admission check without creating anything:

| Pod image (namespace `lab-dev`) | Result |
|---|---|
| Build 5's digest, signed by the pipeline | Admitted |
| Build 2's digest: in the app repository, but never signed (the image scan stopped it) | Refused by Kyverno: "The app image must be signed by the pipeline's KMS key" |
| `public.ecr.aws/docker/library/busybox:1.37` | Refused by the admission policy: "lab-dev and lab-prod run only …/lab02/app, by digest" |
| The app image by tag (`build-5-62c6898cc6b6`), not digest | Refused by the admission policy |

**The Lab 01 pipeline can't reach into Lab 02.** IAM policy simulator for
`lab01-gha-apply` at 07:53:34: `ssm:SendCommand` and `ssm:StartSession` on a Lab 02 node,
`eks:CreateAccessEntry`, `eks:AssociateAccessPolicy`, and `kms:PutKeyPolicy`, `kms:Sign`
and `kms:Decrypt` on a Lab 02 key all return `explicitDeny`.

**Init and debug containers are checked too (08:10).** Server-side dry runs in `lab-dev`
after both rules were extended:

| Test | Result |
|---|---|
| Signed app image, no init container | Admitted |
| Signed app image, with build 2's unsigned digest as an init container | Refused by Kyverno |
| Signed app image, with busybox as an init container | Refused by the admission policy |
| Debug container (busybox) added to a running dev pod | Refused by the admission policy |
| Debug container using build 2's unsigned digest | Refused by Kyverno |
| Debug container using build 5's signed digest | Admitted |
| The live dev Deployment re-submitted unchanged | Admitted |

A debug container must also meet Pod Security "restricted": the first attempts, without
a security context, were refused by Pod Security before either check ran.

**The Lab 01 pipeline can't run commands on any server (08:10).** IAM policy simulator for
`lab01-gha-apply`: `ssm:SendCommand`, `ssm:StartSession`, `ssm:CreateAssociation`,
`ssm:UpdateAssociation`, `ssm:StartAutomationExecution` and `ssm:StartAssociationsOnce`
all return `explicitDeny`. `ec2:DescribeInstances`, `autoscaling:StartInstanceRefresh`
and `ssm:GetParameter` are still allowed.

**The build pod rule works, tested 08:22 to 08:24, before it was switched on for `jenkins`.** The `jenkins` rule was tested
before being switched on, with a test binding on a scratch namespace that was then
deleted. Dry runs:

| Pod | Result |
|---|---|
| On the build nodes, nothing special | Admitted |
| No `workload: builds` node selector | Refused |
| A privileged container | Refused |
| A host path volume | Refused |
| `hostNetwork: true` | Refused |
| `hostPID: true` | Refused |
| A privileged debug container added to a running pod | Refused |
| An unprivileged debug container | Admitted |

A throwaway StatefulSet with no node selector got its pod (event `SuccessfulCreate`), so
the exemption for pods the StatefulSet controller creates works on EKS; that's how the
Jenkins controller pod is made. `kubectl auth can-i` for Jenkins' service account:
`create statefulsets` no, `create pods` yes, `create pods/ephemeralcontainers` yes.

**Prod's first release (build 5), 10:04 to 10:13.** Approved in Jenkins at 10:04:28.
The prod stage's pod stayed Pending: `0/3 nodes are available: 1 node(s) had untolerated
taint(s), 2 Insufficient cpu`. Build 5 ran the library from before the build node group
existed, so its pod had no toleration for the build node, and the main nodes no longer
had 1.35 vCPU free after Kyverno was added (1,140m and 740m of 1,930m requested). As a
one-off fix during the live release, the build node's taint was removed by hand
(`kubectl taint node … workload=builds:NoSchedule-`) at about 10:08, the pod was
scheduled there within seconds, and the taint was added back by hand at 10:08:03. EKS
doesn't restore a taint removed by hand, so it was checked at 10:25: the build node has
exactly `workload=builds:NoSchedule`, and only the four DaemonSet pods (aws-node,
ebs-csi-node, eks-pod-identity-agent, kube-proxy) run on it, so nothing else landed in
the window. The exact removal and re-add times are in the EKS audit log, which is on.
A narrower fix next time: add a toleration to that one Pending pod (Kubernetes allows
adding tolerations to an existing pod), so no other pod could use the node. Then:

- 10:09:07 cosign verified the signature on the digest again.
- 10:09:09 Jenkins committed the release to `envs/prod/image.yaml` (`6e5d973`).
- 10:10:33 prod served `62c6898cc6b6` 20 times in a row; build 5 finished SUCCESS.
- Argo CD `lab-prod`: Synced and Healthy at `6e5d973`; both prod pods admitted by the
  image checks and running on the main nodes.
- From outside, through the prod load balancer at 10:13: `/api/whoami` returned
  `62c6898cc6b6`; a script-injection test got 403 from the WAF; plain HTTP got a 301 to
  HTTPS; the certificate verified.

Build 5's prod image has no `prod-5` tag (its library predates that step), so until a
later release replaces it, it is kept by the last-20-builds rule, not the prod rule.

The lesson: a capacity shortfall showed up only at release time. Next step: a cluster
autoscaler or spare capacity on the main nodes, and an alert on pods stuck in Pending.

DNS trap seen here: Route 53 had the `k8s` record at 10:12, but CloudShell's resolver
still answered "no such name" because it had looked the name up a few minutes earlier,
before external-dns created it, and cached the negative answer. Testing through the load
balancer's address (`curl --resolve`) showed prod was already serving.

**Build pod rule switched on (10:11).** Applied to `jenkins` right after build 5
finished. Server-side dry runs: a pod on the build nodes was admitted; a pod without the
`workload: builds` node selector was refused. The Jenkins controller pod was still
running. Build 6's first pod started just before the rule went live, so its prod-stage
pod will be the first build pod the rule checks.
