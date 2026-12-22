# 0002: A CloudFormation bootstrap, then Terraform from GitHub Actions with OIDC

Status: accepted, December 2026. Extended by [0004](0004-one-host-several-sites.md): each site repository now has its own pair of roles, limited to that site.

## Context

Terraform needs two things before it can run for the first time: somewhere to keep its state, and an identity that is allowed to change the account. Something else has to create those.

I also did not want an AWS access key anywhere: not on my laptop, not in GitHub's secrets, not on the server.

## Decision

**One CloudFormation stack, created by hand, once.** `bootstrap/bootstrap.yaml` holds the things that must outlive everything else and almost never change:

- the trust between AWS and GitHub's OIDC issuer
- four roles for CI, each for one job
- a permissions boundary for any role Terraform creates
- the Terraform state bucket and the release bucket
- a monthly budget

**Everything else is Terraform, run only by GitHub Actions.** Nobody runs `terraform apply` from a laptop, because no laptop has credentials that could.

**GitHub Actions signs in with OIDC.** For each job GitHub issues a short-lived signed token that says which repository, branch or environment the job belongs to. AWS checks the signature and those claims against a role's trust policy and returns credentials that last an hour.

| Role | Who can assume it | What it can do |
|---|---|---|
| `theclamlife-gha-plan` | this repository, on a pull request or on `main` | read what Terraform manages, read the state, hold the state lock |
| `theclamlife-gha-apply` | this repository, only in the `production` environment | manage EC2 and Auto Scaling in one region, the project's parameters and documents, and IAM roles named `theclamlife-*` that carry the boundary |
| `theclamlife-gha-site-preview` | the site repository, on `main` | upload a release once, set the preview pointer, run the sync document on the host |
| `theclamlife-gha-site-promote` | the site repository, only in the `live` environment | set the live pointer, check that a release exists, run the sync document on the host |

The trust policies name the repositories by GitHub's numeric IDs as well as by name, so a renamed or recreated repository with the same name does not inherit the trust.

## Why CloudFormation for the bootstrap

It needs no state file and no tooling. The stack can be created from the console by uploading one file, AWS keeps track of what belongs to it, and a failed create rolls itself back. Doing the same step with Terraform would mean a local state file on a laptop and credentials to go with it, which is the thing I set out to avoid.

It also draws a useful line. The bootstrap stack is the complete list of what CI is allowed to do. It changes rarely and by hand, on purpose: a pipeline that could edit its own permissions would not have any.

## Why two roles for Terraform

A pull request should be able to show its plan without being able to change anything. So the plan role can read, and the only thing it can write is the lock object next to the state.

The apply role is trusted only for jobs in the `production` environment, and that environment requires an approval. The approval is therefore in front of the credentials, not just in front of a step in a workflow file that a pull request could edit. The apply workflow checks that the approval rule exists and refuses to run without it.

## Why a permissions boundary

Terraform has to create the host's IAM role, so the apply role must be able to create roles. Without a limit, that is the ability to create an administrator. The apply role may only create or change a role that carries `theclamlife-boundary`, and it is explicitly denied any change to the boundary and to the CI roles themselves. Whatever policy a role is given, the boundary is the most it can ever do: act as a managed instance, use the project's parameters and releases, take an address and report to an Auto Scaling group.

## Consequences

- **Two tools.** CloudFormation for one file, Terraform for the rest. I think the line between them is clear enough to be worth it: one is the substrate, the other follows the code. I have run this split before.
- **Changes to the bootstrap are manual.** They are linted in CI and applied by a person with console access. That is slow, which is the point.
- **The apply role is broad inside its services.** It can do anything in EC2 and Auto Scaling in us-east-1, for the whole account and not only for resources tagged for this project. Narrowing it by tag is possible and would make the policy several times longer. I chose a policy I can read over one that is tighter on paper.
- **The plan is computed twice.** Once with the read-only role, for the reviewer, and again inside the apply job. The saved plan is not handed from one job to the other because the repository is public and a plan file contains the account ID. If `main` changes in between, the apply log shows what was really applied.
- **State holds no secrets, by construction.** The only sensitive value in the system is the TLS key, and Terraform never sees it: the host creates it and stores it in Parameter Store. The state bucket is still private, versioned, encrypted and TLS-only.
- **State locking uses S3 itself.** Terraform writes a lock object with a conditional put, so there is no DynamoDB table to create or explain.
- **Account identifiers are treated as private.** The account ID is not a credential, but it does not need to be public either. Bucket names and role ARNs reach the workflows as GitHub secrets, and the workflows mask the ID in their logs.
