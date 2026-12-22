# 0004: One host, several sites

Status: accepted, December 2026

## Context

The host was built for one site, theclamlife.com. A second one now needs a home: nyc-blue-sail.com, the site of Blue Sail Technologies. It is the same kind of thing, a few static pages built and checked by the same builder, with its own repository and its own domain.

[ADR 0001](0001-one-instance-behind-cloudflare.md) chose a server over a bucket partly because other things would follow the first site. Those are small services. This is not one of them: it is another static site, and it fits on the host that is already there. Serving static pages leaves that host idle almost all of the time, and a second instance would double the largest line on the bill, the public IPv4 address, to serve a few more pages.

What I did not want was a second copy of anything: a second Caddyfile block typed by hand, a second set of paths remembered in three places, a second site whose deploys could overwrite the first.

## Decision

**One list of sites.** `sites.yml` at the top of the repository gives each site a key and a domain. Terraform reads it with `yamldecode`, Ansible reads it as a variables file, and Ansible writes it to the host as JSON for the two shell scripts. All three take every per-site name from it.

**The key is the unit of separation.** It is a short fixed name, `theclamlife` or `bluesail`, and every per-site thing is found under it:

| What | Where |
|---|---|
| Releases | `s3://<artifact bucket>/releases/<key>/<sha>.tar.gz` |
| Channel pointers | `/theclamlife/sites/<key>/preview` and `/live` |
| TLS key, signing request, certificate | `/theclamlife/tls/<key>/key`, `/csr`, `/cert` |
| Files on the host | `/srv/sites/<key>/` |
| Certificate on the host | `/etc/caddy/tls/<key>/` |

**Each site has its own channels.** A site is deployed to its preview and promoted to live on its own schedule. `site-sync` walks every site and both channels on each run, and a release that cannot be fetched for one channel leaves every other channel alone.

**Each site has its own certificate.** A domain is a zone at Cloudflare, and a site's origin certificate is issued in its zone. The host creates one key per site, once, and Caddy answers each domain with its own.

**Each repository has its own pair of roles.** The bootstrap stack defines a preview role and a promote role per site. A site's roles may write releases under its own key, move its own two pointers, and run the one sync document. They cannot write another site's releases or pointers.

**Caddy's configuration is generated.** The Caddyfile is a template with one loop. Every site gets the same four blocks: the apex serves live, `next` serves preview, `www` redirects, and any other name under the domain is cut off. The lint workflow renders the template for the sites in `sites.yml` and has the pinned Caddy image validate the result.

**A new host must answer for every site.** The first-boot check makes a TLS handshake for each domain and takes the address only if all of them get a certificate back.

## Trade-offs

**One host is now one failure for every site.** When the instance dies, everything on it is down until the replacement has built itself. That was already the trade in ADR 0001. It now applies to more than one domain.

**The sites are not isolated from each other on the host.** They share one Caddy process, one host role and one disk. The separation above is in CI: it stops one site's workflows from publishing another site's pages. It does nothing against the host itself, which can read every site's releases and every site's key. That is right for a few static sites with one owner. For sites with different owners I would not share a host this way.

**Every site gets the same rules.** One set of security headers, one content security policy, one caching scheme. A site that needs an inline script, a third-party font or an API call does not fit, and making the rules per site would put back the hand-written configuration this decision removes. Such a site belongs behind a different block, or on something else.

**Adding a site touches two places.** `sites.yml`, and a pair of roles in the bootstrap template. CloudFormation has no loop, and I chose not to add a transform to get one: the template is the complete list of what CI may do, and I want to be able to read it top to bottom. The price is a pair of roles written out per site and a stack update by hand.

**A configuration template is harder to check than a file.** The Caddyfile used to be validated as it stood. Now it has to be rendered first, and a mistake in the loop is a mistake in every site. The lint job renders it with Ansible, as the host does, and validates what comes out.

**The project keeps its first name.** Roles, parameters, buckets and tags are all called `theclamlife`, whichever site they serve. Renaming them would mean replacing most of what is in the account for the sake of a label.

**One sync command serves every site.** A deploy asks the host to run `site-sync`, and one run covers every site and fails if any of them has a problem. A site's deploy should not turn red because of another site. So when the run fails, each site's workflow looks for the line the script prints for its own channel, and then, as always, asks the public site which commit it serves. The script prints that line only after the link and `deploy.json` are both in place, and a step that fails ends that site's turn without taking the next site's turn away.

**The watchdog guards the web server, not each site.** The minute-by-minute self-check restarts Caddy, and then asks for a replacement, only when Caddy answers for no site at all. If Caddy is up and one site is missing, the cause is the configuration, and restarting Caddy on a configuration it has refused would take the working sites down too. That case is logged, and the converge run that caused it fails where I can see it.

## How I know it works

The lint workflow renders and validates the Caddyfile for the real list of sites. The rebuild drill in `docs/runbooks/rebuild.md` checks every site after a replacement, and a new host does not take the address until it answers for all of them.

The two scripts that run on the host, `site-sync` and `selfcheck`, have tests in `tests/`. They run copies of the scripts in a scratch folder, with AWS, Docker and Caddy replaced by stand-ins, and check what the scripts do with two sites: when a release is missing, when an archive is not what it should be, and when a step on the host itself fails. That last group exists because a review of this change found one. The loop over the sites had turned off the shell's stop-on-error for everything it called, so a link that could not be switched was reported as served. The tests fail on that version of the script.

The separation between sites is two IAM policies per site, short enough to read. Reading is not proof, so the runbook has a check to run whenever a site is added: ask IAM whether one site's role may write under the other site's key, and expect a refusal.
