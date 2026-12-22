# Runbook: rebuild, roll back, rotate

The claim this repository makes is that the server is disposable. This is how I test that claim, and what to do on the days it turns out to be wrong.

Every command here runs in AWS CloudShell in us-east-1, signed in to the console as an administrator. Nothing needs a key on a laptop. The scripts come from this repository:

```bash
git clone https://github.com/mcman2017/aws-infra.git
cd aws-infra
```

## The drill

Do it when nothing is wrong. There are two versions, and they measure different things.

### 1. Write down the starting point

```bash
curl -s https://theclamlife.com/deploy.json
aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names theclamlife-web \
  --query 'AutoScalingGroups[0].Instances[].[InstanceId,AvailabilityZone,LifecycleState,HealthStatus]' \
  --output table
```

Note what the site reports: `sha`, `deployed_at` (when the live channel was last pointed at a commit) and `instance_launched_at`.

### 2. Watch the site from outside

In a second terminal, anywhere:

```bash
while true; do
  printf '%s %s\n' "$(date -u +%T)" "$(curl -s -o /dev/null -m 5 -w '%{http_code}' https://theclamlife.com/)"
  sleep 2
done
```

Every line that is not `200` is downtime a visitor would have seen.

### 3a. The planned replacement

This is what happens every week by itself, and after any change to the launch template.

```bash
aws autoscaling start-instance-refresh --auto-scaling-group-name theclamlife-web
bash scripts/wait-for-host.sh theclamlife-web
```

The group starts a new instance, waits for its ready signal and only then terminates the old one. Expected: the watcher shows `200` all the way through, with at most a blip when the address moves.

### 3b. The failure

This is the honest test: the server is gone and nobody was warned.

```bash
instance=$(aws autoscaling describe-auto-scaling-groups \
  --auto-scaling-group-names theclamlife-web \
  --query 'AutoScalingGroups[0].Instances[0].InstanceId' --output text)
aws ec2 terminate-instances --instance-ids "$instance"
bash scripts/wait-for-host.sh theclamlife-web
```

Expected: the watcher shows errors from within seconds until the new host takes the address. Nothing is serving in between, and that is the price of running one instance.

### 4. Measure

`wait-for-host.sh` prints the seconds from the start until the group has settled on one healthy host. The watcher gives the seconds a visitor could not load the page. Write both down with the date. Those two numbers are the recovery time of this design, measured and not estimated.

### 5. Check the new host

```bash
# The same sha and deployed_at as before, a new instance_launched_at.
curl -s https://theclamlife.com/deploy.json
curl -s https://next.theclamlife.com/deploy.json

# The headers are still there.
curl -sI https://theclamlife.com/ | grep -i -E '^(strict-transport-security|content-security-policy|x-content-type-options|referrer-policy|permissions-policy)'

# Systems Manager can reach it, and the address has moved to it.
aws ssm describe-instance-information \
  --filters Key=tag:Role,Values=web \
  --query 'InstanceInformationList[].[InstanceId,PingStatus]' --output table
aws ec2 describe-addresses \
  --filters Name=tag:Name,Values=theclamlife-web \
  --query 'Addresses[0].InstanceId' --output text

# A second converge should change nothing: look for changed=0 in the recap.
bash scripts/run-on-host.sh theclamlife-converge
```

## When a new host does not come up

The group keeps trying, and during a planned replacement the old host keeps serving. So there is time to look.

```bash
aws autoscaling describe-scaling-activities \
  --auto-scaling-group-name theclamlife-web --max-items 5 \
  --query 'Activities[].[StartTime,StatusCode,Description]' --output table
```

A new instance registers with Systems Manager a minute or two after launch, long before it is in service. It then has thirty minutes to report ready before the group gives up on it and starts another. Use that window. Open a shell from the EC2 console (select the instance, Connect, Session Manager) or from CloudShell with `aws ssm start-session --target <instance id>`, then:

```bash
sudo tail -n 80 /var/log/cloud-init-output.log
```

The first-boot script prints a line before each step, so the last line says where it stopped. The usual causes, most likely first:

- A commit on `main` that breaks the playbook. Fix it with another commit. The next attempt clones `main` again and picks the fix up; the group does not need to be touched.
- GitHub, the Amazon Linux repositories or the container registry not answering. Wait.
- Caddy refusing its configuration. `sudo docker logs caddy-caddy-1` says why.

## Roll back a release

Site content is rolled back by pointing a channel at an older commit. Nothing is rebuilt.

- **Live.** Run the `promote` workflow in the site repository with the earlier commit's full hash. The summary of the promotion that went wrong shows what the site served before it.
- **Preview.** It follows `main` of the site repository, so revert the commit there.
- **Without GitHub.** From CloudShell:

```bash
aws ssm put-parameter --name /theclamlife/site/live --value <earlier sha> --overwrite
bash scripts/run-on-host.sh theclamlife-site-sync
```

The host keeps the five most recent releases on disk besides the ones in use. Anything older is downloaded again from S3, where releases are never deleted.

## Roll back an infrastructure change

Revert the commit with a pull request and merge it. The apply workflow runs Terraform and asks the host to converge. There is no other mechanism and no state to restore by hand.

If the host itself is in a bad way after the revert, replace it: section 3a.

## Patch now

Do not wait for the weekly replacement. Start one (section 3a). The new host starts from the newest Amazon Linux 2023 image AWS has published at that moment.

## Rotate the TLS certificate, same key

Do this before the certificate expires, or when Cloudflare asks. An expired certificate takes the site down in Full (strict) mode, and nothing in this repository warns about it. I chose Cloudflare's fifteen-year default for that reason. A shorter life would only be better with something renewing it automatically, and that something would need a stored Cloudflare token that can issue certificates for the zone.

1. In Cloudflare, under SSL/TLS, Origin Server, create a certificate with "use my private key and CSR". The request is the value of `/theclamlife/tls/csr`.
2. Save the new certificate to a file and replace the parameter:

   ```bash
   aws ssm put-parameter --name /theclamlife/tls/cert --type String --overwrite --value file://cert.pem
   bash scripts/run-on-host.sh theclamlife-converge
   ```

3. Confirm on the host, through Session Manager:

   ```bash
   sudo openssl x509 -in /etc/caddy/tls/cert.pem -noout -issuer -enddate
   ```

4. Revoke the old certificate in Cloudflare.

The host installs a certificate only if it matches the key and has not expired. A wrong paste is reported in the converge output and ignored; the site keeps the certificate it had.

## Replace the TLS key

Only if the key may have been exposed. The host can create the key but can never overwrite or delete it, so this starts with an administrator.

1. In Cloudflare, set the encryption mode to Full. Between steps 3 and 5 the host serves a self-signed certificate, which Full (strict) would reject.
2. Delete all three parameters. Leaving one behind leaves a request or a certificate that belongs to the old key.

   ```bash
   aws ssm delete-parameters --names /theclamlife/tls/key /theclamlife/tls/csr /theclamlife/tls/cert
   ```

3. `bash scripts/run-on-host.sh theclamlife-converge`. The host generates a new key and a new signing request.
4. Issue a certificate from the new request and store it, as in the section above.
5. Converge again, confirm the certificate on the host, set the mode back to Full (strict) and revoke the old certificate.

## When the drift workflow fails

- **Cloudflare ranges.** The job prints the difference. Edit `terraform/cloudflare.auto.tfvars` to match the published list, update the review date in its header, and open a pull request. The plan shows exactly which firewall rules appear and disappear. The host is not replaced.
- **Origin pull CA.** Cloudflare has published a new client certificate, or the committed one is close to expiry. Download the new file from the URL in `ansible/roles/caddy/files/Caddyfile`, check its fingerprint against Cloudflare's documentation, and replace `authenticated_origin_pull_ca.pem`. During a changeover the file may hold both certificates, one after the other. Update the comment in the Caddyfile and merge; the host reloads Caddy when it converges.
- **Host age.** The live host is more than nine days old, so replacements are failing. Start with "When a new host does not come up".

## Where the pins are

| Pin | Where | How it moves |
|---|---|---|
| GitHub Actions, by commit | `.github/workflows/` | Dependabot pull request |
| Caddy image, by digest | `ansible/roles/caddy/files/compose.yaml` | Dependabot pull request |
| Compose plugin, version and sha256 | `ansible/roles/docker/defaults/main.yml` | by hand, both values together |
| Terraform | `terraform/versions.tf`, and `TERRAFORM_VERSION` in two workflows | by hand |
| AWS provider | `terraform/versions.tf` and `terraform/.terraform.lock.hcl` | by hand, then `terraform providers lock` for each platform |
| tflint, Trivy, actionlint, version and sha256 | top of `plan.yml` and `lint.yml` | by hand, both values together |
| tflint AWS rule set | `terraform/.tflint.hcl` | by hand |
| yamllint, ansible-lint, cfn-lint | `lint.yml` | by hand |
