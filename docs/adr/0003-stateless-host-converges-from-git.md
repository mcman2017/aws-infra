# 0003: A stateless host that converges from Git

Status: accepted, December 2026

## Context

One server is easy to start and easy to neglect. The usual way a single host goes wrong is slowly: someone fixes something by hand, a package is updated on one day and not the next, and after a year nobody can say what is on the machine or rebuild it.

I wanted the opposite. The host should be disposable, and I should be able to prove it by deleting it.

## Decision

**The host keeps nothing of its own.** Everything it needs comes from one of three places:

| What | Where it lives |
|---|---|
| How the host is configured | this repository, `ansible/` |
| What the site contains | release archives in S3, one per commit |
| Which release each channel serves, and the TLS key and certificate | Parameter Store |

**An Auto Scaling group of exactly one keeps a host alive.** It is not there to scale. It is there because it replaces an instance that fails, and because it gives replacement a single, well-tested path: launch from a template, wait for a signal, retire the old one.

**A new host builds itself from Git.** Its first-boot script installs Ansible, runs `ansible-pull` against the `main` branch of this repository, checks that Caddy answers, and only then takes the Elastic IP and tells the group it is in service. A host that cannot finish never receives traffic, and the group throws it away and tries again.

**The host keeps converging.** A timer runs `ansible-pull` every thirty minutes and applies the playbook when `main` has moved. The apply workflow triggers the same thing immediately after a merge, through a Systems Manager document.

**Patching is replacement.** The group retires every instance after seven days. The launch template does not name an image; it names Amazon's public parameter for the newest Amazon Linux 2023 image, which is resolved at each launch. A new kernel arrives the same way as a new library, and there is no in-place upgrade and no reboot to schedule. Amazon Linux 2023 pins a running host to the package set of its image, and Amazon's own advice is to launch the newest image instead of upgrading in place.

**Replacement starts the new host first.** The group launches the replacement, waits for its ready signal and only then terminates the old instance. The address moves when the new host takes it.

## Trade-offs

**`main` controls the host.** This is the important one. The host runs whatever `ansible/local.yml` on `main` says, as root, within half an hour. Anyone who can push to `main` has root on the server and the use of its role. I accept that because I am the only person who can, and I treat the things that protect `main` as part of the server's security: branch protection, required checks, and the security of my GitHub account. With more than one maintainer I would require signed commits and have the host verify them before it applies anything.

**The repository has to be public.** The host clones it with no credentials, so that there is no deploy key on the machine to steal or rotate. That works only because nothing in the repository is secret, which is a discipline I want anyway. The apply workflow checks that an anonymous clone works before it changes anything.

**A new host is slow to arrive.** It installs packages and pulls an image at boot instead of starting from a prepared image, and a burstable instance starts with no CPU credits. I expect about ten minutes, and the rebuild drill measures it. A baked image would boot in a minute or two, and would give me an image pipeline to maintain and a second place where the configuration lives. Because replacement starts the new host first, the slow boot costs time and not availability, except when the old host is already dead.

**Boot depends on other people's services.** GitHub, Amazon's package repositories and Amazon's public container registry all have to answer for a new host to come up. If one of them is down, the replacement fails and is retried, and the old host keeps serving. If the old host is the one that died, the site waits for them.

**A bad commit can stop a host from converging.** On a running host, a run that fails halfway leaves the host partly updated. Every task is written to be safe to repeat, and the timer tries again every thirty minutes until a run succeeds. On a new host, a failed run means that host never takes the address. In both cases the fix is another commit, and there is no rollback other than reverting.

**The address moves, connections do not.** When a new host takes the Elastic IP, connections that Cloudflare had open to the old one are cut. A visitor in that moment may see one failed or slow request.

**Logs and history go with the host.** The journal is capped and local. After a replacement the previous host's logs are gone. For a static site I can live with that; with anything stateful behind it I would ship logs off the machine first.

**The host uses the Ansible that Amazon Linux ships.** That version is old, so the playbook uses only modules built into Ansible itself. It costs a few longer tasks and means there is nothing to install before the first run.

## How I know it works

The rebuild drill in `docs/runbooks/rebuild.md`: terminate the instance, measure how long the site takes to come back, and check that the new host serves the same commit. A weekly workflow also fails if the live host is older than nine days, because that would mean replacement has quietly stopped.
