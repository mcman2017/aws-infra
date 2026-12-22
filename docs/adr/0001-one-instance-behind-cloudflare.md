# 0001: One EC2 instance behind Cloudflare

Status: accepted, December 2026

## Context

theclamlife.com is a static site: a few pages, one stylesheet, two small scripts. It gets modest traffic. The domain's DNS is already on Cloudflare and stays there.

I wanted the site on AWS, on a server I run, for a few dollars a month, and built so that I could lose the server at any moment without losing anything.

## Decision

One `t4g.small` instance in an Auto Scaling group of exactly one, in a VPC with two public subnets. Cloudflare sits in front, terminates public TLS and caches the assets. The instance holds an Elastic IP and accepts port 443 from Cloudflare only.

There is no load balancer, no NAT gateway, no container orchestrator and no database.

## Why not EKS

Kubernetes is what I would choose for several services, several people and a need to schedule work across machines. None of that is true here.

The numbers make the same point. Everything in this repository costs $4.45 a month while the T4g trial lasts and $16.71 after it. An EKS control plane is $73.00 a month before the first node. A real cluster also wants a load balancer ($16.43) and, with private subnets, a NAT gateway ($32.85). That is about $120 a month of fixed cost in front of some static files.

The cost I care about more is attention. A cluster brings upgrades on AWS's schedule, add-ons, node groups and an ingress controller. Each is something to patch and something that can fail at a bad time, and none of it would make these pages load faster or stay up longer than one process serving files from disk.

If this grows into several services I will revisit it. I would want to be pushed there by a real need.

## Why not S3 and CloudFront

Candidly: for a static site, a bucket behind a CDN is the better answer, and it is what I would recommend to someone who asked me. It is cheaper than this, it has no operating system to patch, and it does not go down when one machine does.

I chose a server anyway, for two reasons.

The first is that I wanted one. This site is also where I show how I run a machine: least-privilege access, no stored credentials, a host that converges from Git and is replaced weekly, deploys that prove themselves. A bucket would have hidden all of that behind a managed service.

The second is what comes next. The other things I intend to host need compute: small services, not files. I would be standing up a host for them regardless, and I would rather have one well-understood host than a bucket today and a server next month.

I do not think that makes the server the right call for the site alone. It makes it the right call for what I am using the site for.

## Consequences

- **One instance is a single point of failure.** If it dies, the site is down until the group has built its replacement. Planned replacements start the new host first, so they should cost the few seconds it takes the address to move, not minutes. The subnets span two zones, so losing a zone delays the rebuild and does not prevent it.
- **There is an operating system to patch.** I handle that by replacing the host every week from the newest image instead of patching in place. See ADR 0003.
- **A public IPv4 address costs $3.65 a month**, which is most of the bill during the trial. The alternative, a load balancer in front of a private instance, costs several times that.
- **Cloudflare is a hard dependency.** The origin refuses everyone else, so if Cloudflare cannot reach it there is no other way in. I accept that because Cloudflare would be in front of the site in any design, and a closed origin is worth more to me than a fallback path.
- **Moving to EKS or to S3 later is cheap.** The site is a folder of files named for a commit. Nothing about how it is built or released assumes this host.
