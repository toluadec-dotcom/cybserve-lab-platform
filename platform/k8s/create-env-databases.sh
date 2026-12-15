#!/usr/bin/env bash
# Creates one database per Kubernetes environment (lab_dev, lab_prod) on the shared
# Lab 01 RDS instance, so dev and prod data are kept apart. This is separation by
# configuration only: both sign in as the same RDS user. Must run before the first
# pipeline run: the app's readiness check needs its database.
#
# The SQL runs on a Lab 01 app server through SSM Run Command, over TLS, with the
# RDS-managed secret. No SSH, and the database port is never opened to CloudShell.
# Safe to run again. Run from the root of this repo after the eks stack is applied.
set -euo pipefail
REGION=eu-west-2
DB_HOST=$(terraform -chdir=platform/eks output -raw db_address)
SECRET_ARN=$(terraform -chdir=platform/eks output -raw db_secret_arn)
IID=$(aws ec2 describe-instances --region "$REGION" \
  --filters Name=tag:aws:autoscaling:groupName,Values=lab01-app Name=instance-state-name,Values=running \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)
[ "$IID" != "None" ] || { echo "no running lab01-app server" >&2; exit 1; }

# The Python runs on the server. Names are fixed here, never taken from input.
read -r -d '' PY <<EOF || true
import json, boto3, pymysql
s = json.loads(boto3.client("secretsmanager", region_name="$REGION").get_secret_value(SecretId="$SECRET_ARN")["SecretString"])
c = pymysql.connect(host="$DB_HOST", user=s["username"], password=s["password"],
    ssl_ca="/etc/pki/rds/global-bundle.pem", ssl_verify_cert=True, ssl_verify_identity=True)
with c, c.cursor() as cur:
    for db in ("lab_dev", "lab_prod"):
        cur.execute(f"CREATE DATABASE IF NOT EXISTS {db} CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci")
    cur.execute("SHOW DATABASES LIKE 'lab\\\\_%'")
    print("databases:", sorted(r[0] for r in cur.fetchall()))
EOF

PARAMS=$(jq -n --arg py "$PY" '{commands: ["python3.11 - <<'"'"'PYEOF'"'"'\n" + $py + "\nPYEOF"]}')
CID=$(aws ssm send-command --region "$REGION" --instance-ids "$IID" \
  --document-name AWS-RunShellScript --comment "lab02: create env databases" \
  --parameters "$PARAMS" --query Command.CommandId --output text)
aws ssm wait command-executed --region "$REGION" --command-id "$CID" --instance-id "$IID" || true
STATUS=$(aws ssm get-command-invocation --region "$REGION" --command-id "$CID" --instance-id "$IID" \
  --query Status --output text)
aws ssm get-command-invocation --region "$REGION" --command-id "$CID" --instance-id "$IID" \
  --query '[StandardOutputContent,StandardErrorContent]' --output text
[ "$STATUS" = Success ] || { echo "SSM command finished as $STATUS" >&2; exit 1; }
