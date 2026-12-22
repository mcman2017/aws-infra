"""Scenario tests for the two shell scripts that run on the host.

site-sync and selfcheck cannot be run for real anywhere but the host: they
read fixed paths under /etc, /srv and /run, and they call AWS, Docker and
Caddy. What can be tested anywhere is what they decide, above all when a
step fails. So each test here:

  * makes a scratch folder and copies the script into it with its fixed
    paths moved under that folder (the copy is checked: if a path is still
    outside, the test stops before running anything);
  * puts stand-ins first on PATH for the commands that reach outside the
    host (aws, docker, openssl s_client) and for two that are told to fail
    on purpose (ln, mv);
  * runs the copy with bash and looks at the exit status, the lines it
    printed and the files it left.

On Linux everything else is the real tool, so GNU date, find, mv, flock and
timeout are exercised as on the host. macOS lacks the GNU forms of those, so
there they get stand-ins too and the tests can still be run on a laptop.

Run with:  python3 -m unittest discover --start-directory tests --verbose

Standard library only, and jq on PATH, as on the host.
"""

import datetime
import io
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import textwrap
import unittest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SITE_SYNC = os.path.join(REPO, "ansible", "roles", "site", "files", "site-sync.sh")
SELFCHECK = os.path.join(REPO, "ansible", "roles", "selfcheck", "files", "selfcheck.sh")

GNU_TOOLS_MISSING = sys.platform == "darwin"

# What the AWS CLI prints for a parameter's LastModifiedDate, and the same
# moment as the scripts should write it.
MODIFIED = "2026-12-22T09:15:30.123000-05:00"
MODIFIED_UTC = "2026-12-22T14:15:30Z"
LAUNCHED = "2026-12-22T10:00:00Z"

A = "a" * 40
B = "b" * 40
C = "c" * 40
D = "d" * 40
E = "e" * 40
F = "f" * 40
G = "9" * 40

TWO_SITES = {
    "bluesail": {"domain": "nyc-blue-sail.com"},
    "theclamlife": {"domain": "theclamlife.com"},
}

# Paths the scripts name. After the copy has been made, none of these may be
# left pointing outside the scratch folder.
FIXED_PATHS = ("/etc/theclamlife", "/srv/sites", "/run/lock", "/run/selfcheck", "/proc/uptime", "HOME=/root")

AWS_STAND_IN = '''\
#!/usr/bin/env python3
"""Stand-in for the three AWS CLI calls the host scripts make."""
import os
import shutil
import sys

top = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
args = sys.argv[1:]
with open(os.path.join(top, "calls.log"), "a", encoding="utf-8") as log:
    log.write("aws " + " ".join(args) + "\\n")


def option(name):
    return args[args.index(name) + 1]


if args[:2] == ["ssm", "get-parameter"]:
    path = os.path.join(top, "params", option("--name").strip("/").replace("/", "__"))
    if not os.path.isfile(path):
        sys.stderr.write("An error occurred (ParameterNotFound) when calling the GetParameter operation\\n")
        sys.exit(254)
    value = open(path, encoding="utf-8").read()
    if option("--query") == "Parameter.Value":
        print(value)
    else:
        print(value + "\\t" + open(os.path.join(top, "modified"), encoding="utf-8").read().strip())
    sys.exit(0)

if args[:2] == ["s3", "cp"]:
    prefix = "s3://test-bucket/"
    if not args[2].startswith(prefix):
        sys.stderr.write("stand-in aws: not the artifact bucket: " + args[2] + "\\n")
        sys.exit(2)
    path = os.path.join(top, "s3", args[2][len(prefix):])
    if not os.path.isfile(path):
        sys.stderr.write("fatal error: An error occurred (404) when calling the HeadObject operation\\n")
        sys.exit(1)
    shutil.copyfile(path, args[3])
    sys.exit(0)

if args[:2] == ["autoscaling", "set-instance-health"]:
    sys.exit(1 if os.path.exists(os.path.join(top, "fail-set-instance-health")) else 0)

sys.stderr.write("stand-in aws: unexpected call: " + " ".join(args) + "\\n")
sys.exit(2)
'''

DOCKER_STAND_IN = '''\
#!/usr/bin/env bash
top=$(cd "$(dirname "$0")/.." && pwd)
echo "docker $*" >>"$top/calls.log"
'''

# openssl s_client -connect HOST:PORT -servername NAME. Offers a certificate
# for the names listed, one to a line, in the file "answering".
OPENSSL_STAND_IN = '''\
#!/usr/bin/env bash
top=$(cd "$(dirname "$0")/.." && pwd)
name=""
while (($#)); do
  if [[ "$1" == "-servername" ]]; then name=$2; fi
  shift
done
if grep -q -x -F -- "$name" "$top/answering" 2>/dev/null; then
  echo "-----BEGIN CERTIFICATE-----"
  exit 0
fi
exit 1
'''

# The real tool, unless the file "fail-<tool>" exists and one of the
# arguments contains the text in it.
FAIL_ON_REQUEST = '''\
#!/usr/bin/env bash
top=$(cd "$(dirname "$0")/.." && pwd)
if [[ -f "$top/fail-{tool}" ]]; then
  for argument in "$@"; do
    if [[ "$argument" == *"$(cat "$top/fail-{tool}")"* ]]; then
      echo "stand-in {tool}: told to fail" >&2
      exit 1
    fi
  done
fi
{tail}
'''

# GNU "mv -T SOURCE DEST": DEST is never treated as a folder to move into.
MV_T_WITHOUT_GNU = '''\
if [[ "$1" == "-T" ]]; then
  exec python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$2" "$3"
fi
exec {real} "$@"
'''

# GNU "date -u -d VALUE +FORMAT" for the two forms the AWS CLI can print.
DATE_WITHOUT_GNU = '''\
#!/usr/bin/env bash
if [[ "$1 $2" == "-u -d" ]]; then
  exec python3 -c 'import datetime, sys
value = sys.argv[1]
if value.startswith("@"):
    moment = datetime.datetime.fromtimestamp(float(value[1:]), datetime.timezone.utc)
else:
    moment = datetime.datetime.fromisoformat(value).astimezone(datetime.timezone.utc)
print(moment.strftime("%Y-%m-%dT%H:%M:%SZ"))' "$3"
fi
exec {real} "$@"
'''

# GNU find's -printf, as the prune step uses it: age and path of each folder.
FIND_WITHOUT_GNU = '''\
#!/usr/bin/env bash
for argument in "$@"; do
  if [[ "$argument" == "-printf" ]]; then
    exec python3 -c 'import os, sys
folder = sys.argv[1]
for name in os.listdir(folder):
    path = os.path.join(folder, name)
    if os.path.isdir(path) and not os.path.islink(path) and not name.startswith("."):
        print("%.6f %s" % (os.stat(path).st_mtime, path))' "$1"
  fi
done
exec {real} "$@"
'''


class Host:
    """A scratch folder that stands in for the host's file system."""

    def __init__(self):
        self.top = tempfile.mkdtemp(prefix="host-scripts.")
        self.root = os.path.join(self.top, "root")
        self.sites_dir = os.path.join(self.root, "srv", "sites")
        self.state_dir = os.path.join(self.root, "run", "selfcheck")
        for folder in (
            os.path.join(self.root, "etc", "theclamlife"),
            self.sites_dir,
            os.path.join(self.root, "run", "lock"),
            self.state_dir,
            os.path.join(self.root, "proc"),
            os.path.join(self.root, "home"),
            os.path.join(self.top, "bin"),
            os.path.join(self.top, "params"),
            os.path.join(self.top, "s3"),
            os.path.join(self.top, "work"),
        ):
            os.makedirs(folder)

        self._write(
            os.path.join(self.root, "etc", "theclamlife", "host.env"),
            "AWS_REGION=us-east-1\nAWS_DEFAULT_REGION=us-east-1\nINSTANCE_ID=i-0123456789abcdef0\n"
            "INSTANCE_LAUNCHED_AT=%s\nGROUP_NAME=theclamlife-web\n" % LAUNCHED,
        )
        self._write(os.path.join(self.top, "modified"), MODIFIED + "\n")
        self._write(os.path.join(self.top, "calls.log"), "")
        self.uptime(3600)
        self.sites(TWO_SITES)
        self.param("/theclamlife/host/bucket", "test-bucket")

        self.real_path = os.environ.get("PATH", os.defpath)
        self._stand_ins()
        self.site_sync = self._copy(SITE_SYNC, "site-sync")
        self.selfcheck_script = self._copy(SELFCHECK, "selfcheck")

    def close(self):
        shutil.rmtree(self.top, ignore_errors=True)

    # ---- building the scratch host

    @staticmethod
    def _write(path, text, executable=False):
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        if executable:
            os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

    def _real(self, tool):
        found = shutil.which(tool, path=self.real_path)
        if not found:
            raise unittest.SkipTest("%s is not installed" % tool)
        return found

    def _stand_ins(self):
        def install(name, text):
            self._write(os.path.join(self.top, "bin", name), text, executable=True)

        self._real("jq")
        install("aws", AWS_STAND_IN)
        install("docker", DOCKER_STAND_IN)
        install("openssl", OPENSSL_STAND_IN)
        install("ln", FAIL_ON_REQUEST.format(tool="ln", tail='exec %s "$@"' % self._real("ln")))
        if GNU_TOOLS_MISSING:
            install("mv", FAIL_ON_REQUEST.format(tool="mv", tail=MV_T_WITHOUT_GNU.format(real=self._real("mv"))))
            install("date", DATE_WITHOUT_GNU.format(real=self._real("date")))
            install("find", FIND_WITHOUT_GNU.format(real=self._real("find")))
            install("flock", "#!/usr/bin/env bash\nexit 0\n")
            install("timeout", '#!/usr/bin/env bash\nshift\nexec "$@"\n')
        else:
            install("mv", FAIL_ON_REQUEST.format(tool="mv", tail='exec %s "$@"' % self._real("mv")))

    def _copy(self, source, name):
        """Copy a script with its fixed paths moved under the scratch root."""
        with open(source, encoding="utf-8") as handle:
            text = handle.read()
        moved = {}
        for fixed in FIXED_PATHS:
            if fixed == "HOME=/root":
                moved[fixed] = "HOME=" + os.path.join(self.root, "home")
            else:
                moved[fixed] = self.root + fixed
            text = text.replace(fixed, moved[fixed])
        for number, line in enumerate(text.splitlines(), 1):
            outside = line
            for inside in moved.values():
                outside = outside.replace(inside, "")
            for fixed in FIXED_PATHS:
                if fixed in outside:
                    raise AssertionError("%s line %d still names %s outside the scratch folder" % (name, number, fixed))
        if self.root not in text:
            raise AssertionError("%s names none of the paths this test moves; has the script changed?" % name)
        copy = os.path.join(self.top, "work", name)
        self._write(copy, text, executable=True)
        return copy

    # ---- what a test can set

    def sites(self, value):
        text = value if isinstance(value, str) else json.dumps(value, indent=2)
        self._write(os.path.join(self.root, "etc", "theclamlife", "sites.json"), text + "\n")

    def remove_sites_file(self):
        os.remove(os.path.join(self.root, "etc", "theclamlife", "sites.json"))

    def param(self, name, value):
        self._write(os.path.join(self.top, "params", name.strip("/").replace("/", "__")), value)

    def channel(self, site, channel, value):
        self.param("/theclamlife/sites/%s/%s" % (site, channel), value)

    def remove_param(self, name):
        os.remove(os.path.join(self.top, "params", name.strip("/").replace("/", "__")))

    def modified(self, text):
        self._write(os.path.join(self.top, "modified"), text + "\n")

    def release(self, site, sha, index=True, link=False):
        """Put an archive in the stand-in bucket, shaped like a deploy's."""
        folder = os.path.join(self.top, "s3", "releases", site)
        os.makedirs(folder, exist_ok=True)

        def add(archive, name, text):
            data = text.encode("utf-8")
            member = tarfile.TarInfo(name)
            member.size = len(data)
            member.mode = 0o644
            archive.addfile(member, io.BytesIO(data))

        with tarfile.open(os.path.join(folder, sha + ".tar.gz"), "w:gz") as archive:
            for name in (".", "./assets"):
                member = tarfile.TarInfo(name)
                member.type = tarfile.DIRTYPE
                member.mode = 0o755
                archive.addfile(member)
            if index:
                add(archive, "./index.html", "<h1>%s %s</h1>\n" % (site, sha))
            add(archive, "./assets/site.css", "body { margin: 0 }\n")
            if link:
                member = tarfile.TarInfo("./leak")
                member.type = tarfile.SYMTYPE
                member.linkname = "/etc/hosts"
                archive.addfile(member)

    def fail(self, tool, text):
        self._write(os.path.join(self.top, "fail-" + tool), text)

    def stop_failing(self, tool):
        os.remove(os.path.join(self.top, "fail-" + tool))

    def answering(self, *domains):
        self._write(os.path.join(self.top, "answering"), "".join(domain + "\n" for domain in domains))

    def uptime(self, seconds):
        self._write(os.path.join(self.root, "proc", "uptime"), "%d.00 %d.00\n" % (seconds, seconds * 2))

    # ---- running

    def _run(self, script, *args):
        env = dict(os.environ)
        env["PATH"] = os.path.join(self.top, "bin") + os.pathsep + self.real_path
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        done = subprocess.run(
            ["bash", script] + list(args),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            universal_newlines=True,
            env=env,
            cwd=self.top,
            timeout=120,
            check=False,
        )
        return done.returncode, done.stdout

    def sync(self):
        return self._run(self.site_sync)

    def selfcheck(self, *args):
        return self._run(self.selfcheck_script, *args)

    # ---- looking

    def link(self, site, channel):
        path = os.path.join(self.sites_dir, site, channel)
        return os.readlink(path) if os.path.islink(path) else None

    def meta_path(self, site, channel):
        return os.path.join(self.sites_dir, site, "meta", channel, "deploy.json")

    def meta(self, site, channel):
        path = self.meta_path(site, channel)
        if not os.path.isfile(path):
            return None
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)

    def served(self, site, channel):
        with open(os.path.join(self.sites_dir, site, channel, "index.html"), encoding="utf-8") as handle:
            return handle.read()

    def releases(self, site):
        return sorted(os.listdir(os.path.join(self.sites_dir, site, "releases")))

    def calls(self, prefix):
        with open(os.path.join(self.top, "calls.log"), encoding="utf-8") as handle:
            return [line.rstrip("\n") for line in handle if line.startswith(prefix)]

    def state(self, name):
        path = os.path.join(self.state_dir, name)
        if not os.path.exists(path):
            return None
        with open(path, encoding="utf-8") as handle:
            return handle.read().strip()


def serving_line(site, channel, sha, verb="(now|already)"):
    """The line each site's deploy workflow looks for, as a pattern."""
    return re.compile(r"^%s %s: %s serving %s$" % (site, channel, verb, sha), re.MULTILINE)


class HostCase(unittest.TestCase):
    def setUp(self):
        self.host = Host()
        self.addCleanup(self.host.close)

    def assertLine(self, pattern, out):
        if isinstance(pattern, str):
            self.assertIn(pattern, out)
        else:
            self.assertRegex(out, pattern)

    def assertNoLine(self, pattern, out):
        if isinstance(pattern, str):
            self.assertNotIn(pattern, out)
        else:
            self.assertNotRegex(out, pattern)


class SiteSyncTest(HostCase):
    def start(self):
        """Two sites in step: theclamlife on A in both channels, bluesail's
        preview on B and its live channel not released yet."""
        host = self.host
        host.release("theclamlife", A)
        host.release("bluesail", B)
        host.channel("theclamlife", "preview", A)
        host.channel("theclamlife", "live", A)
        host.channel("bluesail", "preview", B)
        host.channel("bluesail", "live", "none")
        status, out = host.sync()
        self.assertEqual(status, 0, out)
        return out

    def test_two_sites_are_served_side_by_side(self):
        host = self.host
        out = self.start()

        self.assertEqual(host.link("theclamlife", "live"), "releases/" + A)
        self.assertEqual(host.link("theclamlife", "preview"), "releases/" + A)
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + B)
        self.assertIsNone(host.link("bluesail", "live"))
        self.assertIn("theclamlife " + A, host.served("theclamlife", "live"))
        self.assertIn("bluesail " + B, host.served("bluesail", "preview"))

        self.assertEqual(
            host.meta("theclamlife", "live"),
            {"sha": A, "deployed_at": MODIFIED_UTC, "instance_launched_at": LAUNCHED},
        )
        self.assertEqual(host.meta("bluesail", "preview")["sha"], B)
        self.assertIsNone(host.meta("bluesail", "live"))

        self.assertLine(serving_line("theclamlife", "preview", A, "now"), out)
        self.assertLine(serving_line("theclamlife", "live", A, "now"), out)
        self.assertLine(serving_line("bluesail", "preview", B, "now"), out)
        self.assertLine("bluesail live: nothing released yet", out)

    def test_a_second_run_changes_nothing(self):
        self.start()
        before = os.stat(self.host.meta_path("theclamlife", "live")).st_mtime_ns

        status, out = self.host.sync()

        self.assertEqual(status, 0, out)
        self.assertNotIn("now serving", out)
        self.assertEqual(out.count("already serving"), 3, out)
        self.assertEqual(os.stat(self.host.meta_path("theclamlife", "live")).st_mtime_ns, before)

    def test_the_time_may_come_as_a_count_of_seconds(self):
        host = self.host
        moment = datetime.datetime(2026, 12, 22, 14, 15, 30, tzinfo=datetime.timezone.utc)
        host.modified("%d.123" % moment.timestamp())

        self.start()

        self.assertEqual(host.meta("theclamlife", "live")["deployed_at"], MODIFIED_UTC)

    def test_a_time_that_cannot_be_read_leaves_the_channel_alone(self):
        host = self.host
        self.start()
        host.release("bluesail", C)
        host.channel("bluesail", "preview", C)
        host.modified("not-a-time")

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("bluesail preview: cannot tell when the parameter was last set", out)
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + B)

    def test_a_release_missing_from_the_bucket_leaves_the_rest_serving(self):
        host = self.host
        self.start()
        host.channel("bluesail", "live", C)

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("bluesail live: could not fetch %s; still serving what it had" % C, out)
        self.assertEqual(host.link("theclamlife", "live"), "releases/" + A)
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + B)
        self.assertIsNone(host.link("bluesail", "live"))
        self.assertEqual(host.releases("bluesail"), [B])
        self.assertEqual([name for name in os.listdir(os.path.join(host.sites_dir, "bluesail", "releases")) if "incoming" in name], [])

        # What the sites' workflows go by when the run as a whole has failed:
        # each looks for its own channel's line.
        self.assertLine(serving_line("theclamlife", "preview", A), out)
        self.assertLine(serving_line("bluesail", "preview", B), out)
        self.assertNoLine(serving_line("bluesail", "live", C), out)

    def test_one_site_cannot_be_given_another_sites_release(self):
        host = self.host
        self.start()
        host.channel("theclamlife", "preview", B)

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertEqual(host.link("theclamlife", "preview"), "releases/" + A)
        self.assertNoLine(serving_line("theclamlife", "preview", B), out)

    def test_an_archive_with_a_link_in_it_is_refused(self):
        host = self.host
        self.start()
        host.release("bluesail", D, link=True)
        host.channel("bluesail", "preview", D)

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("not a plain file or directory", out)
        self.assertEqual(host.releases("bluesail"), [B])
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + B)

    def test_an_archive_without_a_front_page_is_refused(self):
        host = self.host
        self.start()
        host.release("bluesail", E, index=False)
        host.channel("bluesail", "preview", E)

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("no index.html", out)
        self.assertEqual(host.releases("bluesail"), [B])
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + B)

    def test_a_pointer_that_is_not_a_commit_is_ignored(self):
        host = self.host
        self.start()
        host.channel("theclamlife", "live", "../../etc")

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("theclamlife live: the parameter does not hold a commit hash", out)
        self.assertEqual(host.link("theclamlife", "live"), "releases/" + A)

    def test_a_missing_parameter_is_reported(self):
        host = self.host
        self.start()
        host.remove_param("/theclamlife/sites/bluesail/live")

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("bluesail live: cannot read the channel parameter", out)
        self.assertLine(serving_line("theclamlife", "live", A), out)

    def test_a_site_key_that_is_not_plain_is_skipped(self):
        host = self.host
        self.start()
        host.sites({"Bad-Key": {"domain": "bad.example"}, "theclamlife": {"domain": "theclamlife.com"}})

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("Bad-Key: not a usable site key; skipping it", out)
        self.assertLine(serving_line("theclamlife", "live", A), out)
        self.assertFalse(os.path.exists(os.path.join(host.sites_dir, "Bad-Key")))

    def test_a_list_of_sites_that_cannot_be_read_stops_the_run(self):
        host = self.host
        self.start()
        host.sites("not json")

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("cannot read the list of sites", out)
        self.assertNotIn("serving", out)

    def test_old_releases_are_removed_and_the_ones_in_use_are_kept(self):
        host = self.host
        self.start()
        numbered = ["%040d" % number for number in range(1, 9)]
        for age, sha in enumerate(numbered):
            host.release("theclamlife", sha)
            host.channel("theclamlife", "preview", sha)
            status, out = host.sync()
            self.assertEqual(status, 0, out)
            stamp = 1798000000 + age * 60
            os.utime(os.path.join(host.sites_dir, "theclamlife", "releases", sha), (stamp, stamp))
        status, out = host.sync()
        self.assertEqual(status, 0, out)

        # In use: A (live) and the eighth (preview). Kept besides: the five
        # newest of the rest. Removed: the two oldest.
        self.assertEqual(host.releases("theclamlife"), sorted([A] + numbered[2:]))
        self.assertEqual(host.link("theclamlife", "live"), "releases/" + A)
        self.assertEqual(host.link("theclamlife", "preview"), "releases/" + numbered[7])
        self.assertEqual(host.releases("bluesail"), [B])

    # ---- steps that fail on the host itself: a full disk, a read-only one

    def behind(self):
        """bluesail's preview serves F and is asked to go to B, which is
        already on disk. theclamlife's preview is asked to move on to G.
        bluesail comes first in the list, so its failure must not cost
        theclamlife its turn."""
        host = self.host
        self.start()
        host.release("bluesail", F)
        host.channel("bluesail", "preview", F)
        status, out = host.sync()
        self.assertEqual(status, 0, out)
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + F)
        host.channel("bluesail", "preview", B)
        host.release("theclamlife", G)
        host.channel("theclamlife", "preview", G)

    def assertBluesailStillOnF(self, status, out):
        host = self.host
        self.assertNotEqual(status, 0, out)
        self.assertNoLine(serving_line("bluesail", "preview", B), out)
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + F)
        self.assertEqual(host.meta("bluesail", "preview")["sha"], F)
        self.assertLine("bluesail: not brought fully up to date", out)
        # The next site still had its turn.
        self.assertLine(serving_line("theclamlife", "preview", G, "now"), out)
        self.assertEqual(host.link("theclamlife", "preview"), "releases/" + G)

    def test_a_link_that_cannot_be_made_is_not_reported_as_served(self):
        self.behind()
        self.host.fail("ln", "/srv/sites/bluesail/")

        status, out = self.host.sync()

        self.assertBluesailStillOnF(status, out)

    def test_a_link_that_cannot_be_renamed_is_not_reported_as_served(self):
        self.behind()
        self.host.fail("mv", "/srv/sites/bluesail/.preview.next")

        status, out = self.host.sync()

        self.assertBluesailStillOnF(status, out)

    def test_a_deploy_json_that_cannot_be_written_keeps_the_old_one(self):
        host = self.host
        self.behind()
        in_the_way = host.meta_path("bluesail", "preview") + ".next"
        os.mkdir(in_the_way)

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertNoLine(serving_line("bluesail", "preview", B), out)
        self.assertEqual(host.meta("bluesail", "preview")["sha"], F)
        self.assertLine(serving_line("theclamlife", "preview", G, "now"), out)

        # With the obstacle gone, the next run puts it right.
        os.rmdir(in_the_way)
        status, out = host.sync()
        self.assertEqual(status, 0, out)
        self.assertLine(serving_line("bluesail", "preview", B, "already"), out)
        self.assertEqual(host.meta("bluesail", "preview")["sha"], B)
        self.assertEqual(host.link("bluesail", "preview"), "releases/" + B)

    def test_a_site_folder_that_cannot_be_made_fails_the_run(self):
        host = self.host
        self.start()
        sites = dict(TWO_SITES)
        sites["blocked"] = {"domain": "blocked.example"}
        host.sites(sites)
        host.channel("blocked", "preview", "none")
        host.channel("blocked", "live", "none")
        with open(os.path.join(host.sites_dir, "blocked"), "w", encoding="utf-8") as handle:
            handle.write("in the way\n")

        status, out = host.sync()

        self.assertNotEqual(status, 0, out)
        self.assertLine("blocked: not brought fully up to date", out)
        self.assertLine(serving_line("bluesail", "preview", B), out)
        self.assertLine(serving_line("theclamlife", "live", A), out)


class SelfCheckTest(HostCase):
    BOTH = ("theclamlife.com", "nyc-blue-sail.com")

    def test_the_probe_passes_only_when_every_site_answers(self):
        host = self.host

        host.answering(*self.BOTH)
        self.assertEqual(host.selfcheck("--probe")[0], 0)

        host.answering("theclamlife.com")
        self.assertEqual(host.selfcheck("--probe")[0], 1)

        host.answering()
        self.assertEqual(host.selfcheck("--probe")[0], 1)

    def test_the_probe_fails_without_the_list_of_sites(self):
        host = self.host
        host.answering(*self.BOTH)
        host.remove_sites_file()

        self.assertEqual(host.selfcheck("--probe")[0], 1)

    def test_the_timer_logs_a_missing_site_and_does_not_act(self):
        host = self.host
        host.answering("theclamlife.com")

        for _ in range(12):
            status, out = host.selfcheck()
            self.assertEqual(status, 0, out)
            self.assertLine("Caddy is up but did not answer for: nyc-blue-sail.com", out)

        self.assertIsNone(host.state("failures"))
        self.assertEqual(host.calls("docker"), [])
        self.assertEqual(host.calls("aws autoscaling"), [])

    def test_the_timer_counts_failures_and_a_recovery_clears_them(self):
        host = self.host
        host.answering()

        status, out = host.selfcheck()
        self.assertEqual(status, 0, out)
        self.assertLine("Caddy did not answer (1 in a row", out)
        self.assertEqual(host.state("failures"), "1")

        host.answering(*self.BOTH)
        status, out = host.selfcheck()
        self.assertEqual((status, out), (0, ""))
        self.assertIsNone(host.state("failures"))

    def test_the_timer_does_nothing_without_the_list_of_sites(self):
        host = self.host
        host.answering()
        host.remove_sites_file()

        status, out = host.selfcheck()

        self.assertEqual(status, 1, out)
        self.assertLine("cannot read any site", out)
        self.assertIsNone(host.state("failures"))
        self.assertEqual(host.calls("docker"), [])

    def test_nothing_is_done_in_the_first_minutes_after_boot(self):
        host = self.host
        host.answering()
        host.uptime(300)

        for _ in range(8):
            status, out = host.selfcheck()
            self.assertEqual(status, 0, out)

        self.assertEqual(host.state("failures"), "8")
        self.assertEqual(host.calls("docker"), [])
        self.assertEqual(host.calls("aws autoscaling"), [])

    def test_a_restart_comes_first_and_a_replacement_only_after_it(self):
        host = self.host
        host.answering()

        for _ in range(4):
            host.selfcheck()
        self.assertEqual(host.calls("docker"), [])

        status, out = host.selfcheck()
        self.assertEqual(status, 0, out)
        self.assertLine("restarting Caddy once", out)
        self.assertEqual(len(host.calls("docker")), 1)
        self.assertIn("compose --project-directory /opt/caddy up --detach --force-recreate", host.calls("docker")[0])
        self.assertEqual(host.calls("aws autoscaling"), [])

        for _ in range(4):
            host.selfcheck()
        self.assertEqual(host.calls("aws autoscaling"), [])

        status, out = host.selfcheck()
        self.assertEqual(status, 0, out)
        self.assertLine("marking this instance unhealthy", out)
        self.assertEqual(
            host.calls("aws autoscaling"),
            ["aws autoscaling set-instance-health --instance-id i-0123456789abcdef0 --health-status Unhealthy"],
        )

        # Said once. More failures change nothing.
        for _ in range(6):
            host.selfcheck()
        self.assertEqual(len(host.calls("docker")), 1)
        self.assertEqual(len(host.calls("aws autoscaling")), 1)

    def test_a_report_that_did_not_get_through_is_made_again(self):
        host = self.host
        host.answering()
        host.fail("set-instance-health", "")
        for _ in range(10):
            host.selfcheck()
        self.assertEqual(len(host.calls("aws autoscaling")), 1)
        self.assertIsNone(host.state("reported"))

        host.stop_failing("set-instance-health")
        host.selfcheck()

        self.assertEqual(len(host.calls("aws autoscaling")), 2)
        self.assertIsNotNone(host.state("reported"))


if __name__ == "__main__":
    unittest.main()
