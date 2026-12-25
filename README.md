# aws-infra

The infrastructure behind [theclamlife.com](https://theclamlife.com) and [bluesailnyc.com](https://bluesailnyc.com): one small EC2 instance behind Cloudflare, described completely in this repository.

I kept it small on purpose. The whole thing is one CloudFormation template, about a dozen Terraform files, seven short Ansible roles, four workflows and one list of sites, and I can explain every file on a whiteboard. Where I traded something away to keep it that small, the decision records in `docs/adr/` say what and why.

Which sites the host serves is one file, [`sites.yml`](sites.yml): a key and a domain for each. Terraform, Ansible and the scripts on the host all read it. Each site's own source, and the workflows that deploy it, live in a repository of their own; for theclamlife.com that is `mcman2017/theclamlife.com`, and for bluesailnyc.com it is `mcman2017/nyc-blue-sail.com`. That repository is named for the company's other domain, which Cloudflare redirects to bluesailnyc.com before a request reaches this host.

The project is named for the first site, so everything in the account is called `theclamlife`, whichever site it serves.

## What is here

```mermaid
flowchart LR
  visitor(["Visitor"])
  cf["Cloudflare edge"]

  subgraph account ["AWS account, us-east-1"]
    address["Elastic IP"]
    subgraph asg ["Auto Scaling group of one"]
      host["EC2 t4g.small, Amazon Linux 2023<br/>Caddy in one container"]
    end
    releases[("S3: releases,<br/>one prefix per site")]
    parameters[("Parameter Store:<br/>channel pointers, TLS keys")]
    tfstate[("S3: Terraform state")]
  end

  subgraph github ["GitHub"]
    infra["aws-infra<br/>plan and apply"]
    site["site repositories<br/>deploy and promote"]
  end

  visitor -->|"HTTPS"| cf
  cf -->|"TCP 443 with Cloudflare's client certificate"| address
  address --> host
  infra -->|"OIDC roles, Terraform"| tfstate
  site -->|"OIDC roles, one archive per commit"| releases
  site -->|"OIDC roles, move a pointer"| parameters
  host -->|"reads"| releases
  host -->|"reads"| parameters
  host -->|"clones main every 30 minutes"| infra
```

- **Network.** A VPC of its own with two public subnets in two zones. No NAT gateway, no load balancer.
- **Host.** One `t4g.small` in an Auto Scaling group of exactly one. It keeps nothing that is not also in Git, S3 or Parameter Store, and it is replaced every seven days.
- **Web server.** Caddy in a single container, serving each site's static files from disk.
- **Edge.** Cloudflare terminates public TLS, caches the fingerprinted assets and is the only thing allowed to reach the host. Pages carry `Cache-Control: no-transform`, which tells it to pass them on as they are and add no scripts of its own.

## The request path

1. A visitor asks Cloudflare for one of the sites, say `https://theclamlife.com/`. Plain HTTP is redirected to HTTPS at the edge; the origin has no port 80.
2. Cloudflare connects to the Elastic IP on port 443. The security group accepts that port only from [Cloudflare's published ranges](terraform/cloudflare.auto.tfvars).
3. Caddy asks for a client certificate and only accepts one signed by Cloudflare's origin pull CA. Anything else fails the TLS handshake before a single HTTP byte.
4. Caddy picks the site and the channel by host name, and answers with that domain's own certificate. For every domain in `sites.yml` the apex serves the site's live release, `next` serves its preview with a noindex header, `www` redirects to the apex, and any other name gets a closed connection.
5. HTML is always revalidated. Files under `/assets/` carry a content hash in their name and are cached for a year. `/deploy.json` says which commit the channel serves, when the channel was last pointed at it and when the host was launched. It is never cached.

## The deploy path

Site content and infrastructure travel separately.

**Site content** (workflows in each site's repository). Below, `<site>` is the site's key in `sites.yml`, `theclamlife` or `bluesail`:

1. A push to `main` builds the site, runs its checks and packs the result as one archive named for the commit.
2. The archive is uploaded to `s3://<artifact bucket>/releases/<site>/<sha>.tar.gz`. The upload is write-once: S3 refuses to replace an existing release.
3. The workflow sets the parameter `/theclamlife/sites/<site>/preview` to that commit and runs the Systems Manager document `theclamlife-site-sync` on the host.
4. On the host, `site-sync` downloads the archive, unpacks it to `/srv/sites/<site>/releases/<sha>/` and switches the symbolic link `/srv/sites/<site>/preview` with a rename, so a request sees the old release or the new one and never a mix.
5. The workflow asks `https://next.<domain>/deploy.json` which commit it serves and fails unless the answer is the new one.
6. Promotion is a second workflow, started by hand and approved in a GitHub environment. It sets `/theclamlife/sites/<site>/live` to a commit that already has a release and runs the same sync. Rolling back is the same button with an older commit.

Each repository deploys with two roles of its own, and those roles can write under its own key and nowhere else. See [ADR 0004](docs/adr/0004-one-host-several-sites.md).

**Infrastructure** (workflows in this repository):

1. A pull request gets formatting and validation checks, tflint, a Trivy configuration scan and a `terraform plan` in the job summary. The plan runs with a role that can read and cannot change anything but the state lock.
2. A merge to `main` plans again, waits for approval in the `production` environment and applies.
3. The workflow then waits until the Auto Scaling group has settled on one healthy host and asks that host to converge from `main`.
4. Independently of any workflow, the host checks this repository every thirty minutes and applies `ansible/local.yml` when `main` has moved.

## Security posture

What is in place:

- **The origin answers only Cloudflare.** Port 443 from Cloudflare's ranges, plus Cloudflare's client certificate. No port 80, no port 22, and the SSH daemon is switched off.
- **Access is through Systems Manager.** Session Manager for a shell, Run Command for the two fixed documents. Neither needs an inbound port, and every use leaves a record in CloudTrail.
- **No stored cloud credentials.** GitHub Actions signs in with OIDC. Each job has its own role: plan can read, apply is limited to the services Terraform manages and can only create roles that carry a permissions boundary, a site's deploy can write that site's bucket prefix and one parameter, and its promotion can write one other parameter.
- **The host's role is short.** Be managed by Systems Manager, read its releases, read parameters under `/theclamlife/`, create each site's TLS key and signing request once without being able to overwrite them, take the one Elastic IP, and report to its own Auto Scaling group.
- **The TLS keys never leave AWS.** Each site's key is generated on the host and stored in Parameter Store as an encrypted SecureString. On the host it is a file only root can read. No CI role can read that parameter path.
- **A site's workflows can publish only that site.** Releases and channel pointers are separated by site key in S3 and in Parameter Store, and each repository's roles are limited to its own key.
- **Metadata service.** IMDSv2 only with a hop limit of one, so the container cannot reach the instance role.
- **The container is boxed in.** Read-only root filesystem, every capability dropped except binding port 443, no privilege escalation, content mounted read-only.
- **Releases cannot be swapped.** An archive is written once, and the host refuses an archive that contains anything but plain files and directories.
- **Patching is replacement.** No instance lives much past seven days, and each new one starts from the newest Amazon Linux 2023 image. A weekly job fails if the live host is older than nine days.
- **Response headers.** The same for every site: HSTS for one year on each host, a Content-Security-Policy that allows only same-origin scripts, styles, images and fonts, `nosniff`, a referrer policy, a permissions policy and `frame-ancestors 'none'`.
- **Spend.** The bootstrap stack creates a 10 dollar monthly budget for the account. It sends alerts only once an address is given in the stack's `AlertEmail` parameter; until then it is a number in the console.

What I know is weak, and accept for now:

- **`main` controls the host.** The host runs whatever `ansible/local.yml` on `main` says, as root. Branch protection and review on this repository are therefore part of the security boundary, and so is my GitHub account. See [ADR 0003](docs/adr/0003-stateless-host-converges-from-git.md).
- **Cloudflare's client certificate is shared.** It proves that a connection comes from Cloudflare, not that it comes from my zone. Another Cloudflare customer who learns the address could send requests through their own zone and would see the same public site, without my Cloudflare rules in front. A client certificate of my own, uploaded to Cloudflare for each zone, would close that. It is one more certificate and key to issue, upload and renew by hand, and I have not taken that on yet.
- **The apply role is broad inside its services.** It can do anything in EC2 and Auto Scaling in one region, for the whole account and not only for this project's resources. That includes starting an instance that carries the host's role, so whoever can get an apply approved can reach whatever the host can reach.
- **One instance.** If it or its zone fails, every site on it is down until the group has built a replacement. I expect that to take about ten minutes; the rebuild drill is how I measure it.
- **The sites share the host.** One Caddy process, one host role, one disk. CI keeps one site's workflows away from another site's pages, and nothing on the host separates the sites from each other. That is right for static sites with one owner. It would not be for tenants.
- **Logs stay on the host.** They are capped, and they are gone when the host is replaced. Nothing ships them anywhere and nothing alerts on them.

## What it costs

Prices for us-east-1, December 2026, for a month of 730 hours.

| Item | Sizing | Rate | During the T4g trial | After it |
|---|---|---|---:|---:|
| EC2 `t4g.small` | 730 hours | $0.0168 an hour; 750 hours a month free until 31 Dec 2027 | $0.00 | $12.26 |
| EBS gp3 disk | 10 GB | $0.08 per GB-month | $0.80 | $0.80 |
| Public IPv4 address | 1 Elastic IP | $0.005 an hour | $3.65 | $3.65 |
| S3, releases and Terraform state | a few megabytes | $0.023 per GB-month | $0.00 | $0.00 |
| Data transfer out | far below the free allowance | first 100 GB a month free, then $0.09 per GB | $0.00 | $0.00 |
| Systems Manager, Parameter Store, Budgets | | no charge at this scale | $0.00 | $0.00 |
| **Total** | | | **$4.45** | **$16.71** |

The weekly replacement runs two instances side by side for a few minutes, which adds about an hour of instance time a month. The instance uses standard CPU credits, not unlimited, so a busy process slows the host down and cannot add to the bill.

A second site adds nothing to the table. It shares the instance and the address, and its releases are a few more megabytes in a bucket that is already there.

For comparison, an EKS control plane alone is $73.00 a month, a NAT gateway is $32.85 and an Application Load Balancer is $16.43, each before it does any work.

## How to rebuild

From an account with nothing in it to served sites. The first step is done by hand, once. Everything after it is a workflow or a paste. Steps 5 to 8 are done once for each site.

1. **Bootstrap stack.** In the AWS console, in us-east-1, create a CloudFormation stack named `theclamlife-bootstrap` from `bootstrap/bootstrap.yaml` (upload the file). The subject parameters default to this repository and the repository of theclamlife.com; a fork needs its own. `BlueSailRepoSubject` is the same thing for `nyc-blue-sail.com`, the repository of bluesailnyc.com: left empty, that site's two roles are not created. Set `CreateOidcProvider` to `false` if the account already trusts GitHub. Tick the box that acknowledges named IAM resources. The stack's Outputs tab then shows the role ARNs and two bucket names.
2. **Approval gates.** In this repository create an environment named `production`, add yourself as a required reviewer and limit it to the `main` branch. In each site repository do the same for an environment named `live`. The apply workflow refuses to run unless this repository is public, because the host clones it without credentials, and unless `production` has a required reviewer.
3. **Secrets, this repository.** `AWS_ROLE_ARN_PLAN`, `AWS_ROLE_ARN_APPLY`, `TF_STATE_BUCKET` and `ARTIFACT_BUCKET`, copied from the stack outputs. Nothing here is a credential. They are secrets because each value contains the account ID. Setting them arms the pipeline: until they exist, the apply workflow skips itself.
4. **First apply.** Run the `apply` workflow on `main`, read the plan in its summary, approve. Terraform is done in a few minutes. The first host then needs roughly ten more to boot, converge and take the address, and the workflow waits for it.
5. **Certificate.** The host has stored a signing request for the site at `/theclamlife/tls/<site>/csr` in Parameter Store. In the site's zone at Cloudflare, under SSL/TLS, Origin Server, create a certificate with "use my private key and CSR" and paste the request. Keep the default validity of 15 years; the runbook says why. Store the certificate Cloudflare returns as a String parameter named `/theclamlife/tls/<site>/cert`. Run the `apply` workflow again; its last step makes the host install the certificate.
6. **Cloudflare.** In the same zone, turn on Authenticated Origin Pulls and Always Use HTTPS, set the encryption mode to Full (strict), and add a proxied `A` record for `next` that points at the Elastic IP. Choose Full (strict) yourself: on Automatic, Cloudflare picks the mode after scanning the origin. The address is in the EC2 console under Elastic IPs; it is kept out of the workflow logs. Always Use HTTPS and the encryption mode apply to the whole zone; if another host in the zone cannot meet them, set them per host name with a rule instead. Authenticated Origin Pulls can stay on for the zone, because an origin that does not ask for the certificate ignores it.
7. **Secrets, site repository.** `AWS_ROLE_ARN_PREVIEW`, `AWS_ROLE_ARN_PROMOTE` and `ARTIFACT_BUCKET`, with the two role ARNs taken from that site's own outputs. The next push to its `main` deploys to `https://next.<domain>`.
8. **Go live.** Run the site repository's `promote` workflow and approve it. While its last step is polling, point the proxied `A` records for the apex and `www` at the Elastic IP.

After that, a lost host rebuilds itself and no step above is repeated. The drill for proving it, with rollback and certificate rotation, is in [docs/runbooks/rebuild.md](docs/runbooks/rebuild.md).

## Adding a site

1. Add its key and domain to `sites.yml`. The key is lower-case letters and digits, and it never changes afterwards.
2. Add a preview role and a promote role for its repository to `bootstrap/bootstrap.yaml`, copied from an existing pair with the key changed, and update the stack by hand.
3. Merge. The apply creates the site's two channel parameters and lets the host store a key and a signing request under the new name. The host then converges, makes both, and starts answering for the new domain with a self-signed certificate.
4. Do steps 5 to 8 above for the new site. Its repository uses the same two workflows as the others, with its own key and domain in them.

The order matters in one place. Until the apply has run, the host is not allowed to store the new site's key, so a converge in between stops at that step and leaves the running sites as they were. The next converge after the apply succeeds.

I have used this split before: CloudFormation for the few long-lived things, Terraform from CI for everything that follows the code.

## Repository map

```
bootstrap/
  bootstrap.yaml          the one stack created by hand: OIDC trust, CI roles,
                          permissions boundary, two buckets, budget
sites.yml                 the sites this host serves: a key and a domain each
terraform/
  versions.tf             Terraform, provider and state backend
  main.tf                 provider, shared names and tags, the list of sites
  variables.tf            the four inputs
  cloudflare.auto.tfvars  reviewed copy of Cloudflare's IPv4 ranges
  network.tf              VPC, two public subnets, routes
  security.tf             the firewall
  iam.tf                  what the host may do
  compute.tf              Elastic IP, launch template, Auto Scaling group
  ssm.tf                  each site's channel parameters, the two command documents
  outputs.tf
  first-boot.sh.tftpl     user data: converge, prove it, then take the address
ansible/
  local.yml               the playbook the host applies to itself
  roles/base              packages, time, journal cap, no SSH, patching policy
  roles/docker            Docker and the pinned Compose plugin
  roles/tls               key, signing request and certificate for each site
  roles/site              site-sync and its timer
  roles/caddy             compose.yaml, the Caddyfile template, Cloudflare's client CA
  roles/selfcheck         local health check that can ask for a replacement
  roles/converge          the ansible-pull timer and on-demand script
scripts/
  plan-summary.sh         terraform plan into the job summary
  wait-for-host.sh        wait until the group has one healthy host
  run-on-host.sh          run a command document on the host and wait
tests/
  test_host_scripts.py    site-sync and selfcheck run against stand-ins: what
                          they do when a step fails
.github/
  workflows/plan.yml      pull requests: format, scan, validate, lint, plan
  workflows/apply.yml     main: plan, approval, apply, wait, converge
  workflows/lint.yml      YAML, Ansible, CloudFormation, workflows, shell, the
                          Caddyfile as rendered for the sites in sites.yml,
                          and the tests of the two host scripts
  workflows/drift.yml     weekly: Cloudflare ranges, client CA, age of the host
  dependabot.yml          proposes new pins for the Actions and the Caddy image
docs/
  adr/                    four decisions and what each one cost
  runbooks/rebuild.md     the rebuild drill, rollback, certificate rotation
```

## How it was written

I set the requirements, made the trade-off calls and reviewed every file. An AI coding agent drafted the design to those requirements and wrote most of the code and the first drafts of these documents. Its commits carry a co-author line.

## License

MIT. See [LICENSE](LICENSE).
