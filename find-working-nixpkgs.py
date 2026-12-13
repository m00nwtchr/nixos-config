#!/usr/bin/env nix-shell
#! nix-shell -i python3 -p python3 npc nix-output-monitor
"""Find recent channel revisions using targeted Hydra failure histories.

Run from the flake checkout. No lockfile changes. Hydra is a heuristic filter,
not proof that a configuration builds. Only build success verifies a candidate.
"""
import argparse
import gzip
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import sqlite3
import subprocess
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen

SHA = re.compile(r"[0-9a-f]{40}")
FAIL = {1, 2, 6}  # build failed, dependency failed, failed with output
ENV = dict(os.environ, LC_ALL="C", NO_COLOR="1", GIT_PAGER="cat")
INFRA = re.compile(r"could not resolve|temporary failure in name resolution|"
                   r"connection timed out|connection refused|no space left on device|"
                   r"network is unreachable|couldn't resolve host|connection reset by peer|"
                   r"input/output error", re.I)


def note(message):
    print(message, file=sys.stderr, flush=True)


def capture(*cmd):
    return subprocess.check_output(cmd, text=True, env=ENV)


def revision(obj):
    inputs = obj.get("jobsetevalinputs") or {}
    value = inputs.get("nixpkgs", {}) if isinstance(inputs, dict) else {}
    if isinstance(value, dict):
        rev = value.get("revision")
        if isinstance(rev, str) and SHA.fullmatch(rev):
            return rev
    # Flake-based nixpkgs jobsets.
    ref = obj.get("flake") or ""
    if isinstance(ref, str) and "nixpkgs" in ref.lower():
        match = SHA.search(ref)
        if match:
            return match.group()
    return None


class Hydra:
    def __init__(self, base, db, ttl, system, timeout=30, attempts=2):
        self.base = base.rstrip("/")
        self.db = db
        self.ttl = ttl
        self.system = system
        self.last = 0.0
        self.timeout = timeout
        self.attempts = attempts

    def get(self, path):
        # Serial requests, with a pause to avoid hammering public Hydra.
        time.sleep(max(0, 1.0 - (time.monotonic() - self.last)))
        note(f"Hydra GET {path}")
        req = Request(self.base + path, headers={
            "Accept": "application/json", "Accept-Encoding": "gzip",
            "User-Agent": "nixpkgs-hydra-prefilter/1.0"})
        for attempt in range(1, self.attempts + 1):
            try:
                with urlopen(req, timeout=self.timeout) as r:
                    note(f"Hydra response {r.status}; reading body")
                    body = r.read()
                    if r.headers.get("Content-Encoding") == "gzip":
                        body = gzip.decompress(body)
                return json.loads(body)
            except (OSError, http.client.HTTPException, EOFError) as exc:
                if isinstance(exc, HTTPError) and exc.code not in {408, 429, 500, 502, 503, 504}:
                    raise
                if attempt == self.attempts:
                    raise RuntimeError(f"Hydra request {path} failed after {attempt} attempt(s): {exc}") from exc
                delay = min(60, 10 * 2**(attempt - 1))
                if isinstance(exc, HTTPError):
                    retry_after = exc.headers.get("Retry-After", "")
                    if retry_after.isdigit():
                        delay = max(delay, int(retry_after))
                note(f"Hydra request failed: {exc}; retrying in {delay}s")
                time.sleep(delay)
            finally:
                self.last = time.monotonic()

    def history(self, jobset, wanted, pages, cache_only=False):
        prefix = "/jobset/" + "/".join(quote(s, safe="") for s in jobset.split("/")) + "/evals"
        # Earlier versions saved these immutable mappings but never consulted
        # them before downloading the evaluation index again. The legacy cache
        # was populated by nixpkgs/unstable; do not assume other jobsets match.
        result = {}
        if jobset == "nixpkgs/unstable":
            for eid, rev in self.db.execute(
                "SELECT id, rev FROM evals WHERE hydra=?", (self.base,)
            ):
                if rev in wanted:
                    result[rev] = max(eid, result.get(rev, 0))
        note(f"Cached Hydra evaluation mappings: {len(result)}/{len(wanted)}")
        if wanted <= result.keys() or cache_only:
            if cache_only and not result:
                raise RuntimeError("No cached evaluation mappings match the requested revisions; run without --cached-evals-only when Hydra responds")
            if cache_only and wanted - result.keys():
                note(f"No mapping for {len(wanted - result.keys())} candidate(s); they will be skipped in cache-only mode")
            return result
        for page in range(1, pages + 1):
            try:
                data = self.cached(f"{prefix}?page={page}")
            except (OSError, RuntimeError) as exc:
                if not result:
                    raise
                note(f"Hydra evaluation listing unavailable: {exc}; using known mappings only")
                break
            entries = data.get("evals", []) if isinstance(data, dict) else data
            if not isinstance(entries, list):
                raise ValueError("Unexpected Hydra evaluation listing")
            for item in entries:
                eid = int(item["id"])
                rev = revision(item)
                if rev is None:
                    # Cache immutable revision metadata, not build statuses.
                    cached = self.db.execute("SELECT rev FROM evals WHERE hydra=? AND id=?", (self.base, eid)).fetchone()
                    rev = cached[0] if cached else revision(self.get(f"/eval/{eid}"))
                if rev:
                    self.db.execute("INSERT OR REPLACE INTO evals VALUES (?,?,?)", (self.base, eid, rev))
                    if rev in wanted:
                        result[rev] = max(eid, result.get(rev, 0))
            self.db.commit()
            if wanted <= result.keys() or not entries or (isinstance(data, dict) and not data.get("next")):
                break
        return result

    def cached(self, path):
        key = (self.base, path)
        row = self.db.execute("SELECT checked, payload FROM targeted_http WHERE hydra=? AND path=?", key).fetchone()
        if row and time.time() - row[0] < self.ttl:
            return json.loads(row[1])
        data = self.get(path)
        self.db.execute("INSERT OR REPLACE INTO targeted_http VALUES (?,?,?,?)", (*key, time.time(), json.dumps(data)))
        self.db.commit()
        return data

    def job_history(self, project, jobset, job, count):
        q = urlencode(dict(project=project, jobset=jobset, job=job,
                           system=self.system, nr=count))
        rows = self.cached("/api/latestbuilds?" + q)
        if not isinstance(rows, list):
            raise ValueError("Unexpected latestbuilds response")
        result = {}
        for row in rows:
            b = self.cached(f"/build/{int(row['id'])}")
            if (b.get("job") != job or b.get("system") != self.system
                    or b.get("project") != project or b.get("jobset") != jobset):
                continue
            code = int(b["buildstatus"]) if b.get("finished") and b.get("buildstatus") is not None else None
            for eid in b.get("jobsetevals", []):
                result.setdefault(int(eid), []).append((code, int(b["id"])))
        return result

    def jobs_for_drv(self, drv, project, jobset):
        query = urlencode(dict(query=os.path.basename(drv).split("-", 1)[0], limit=50))
        data = self.cached("/search?" + query)
        return sorted({b["job"] for b in data.get("buildsdrv", [])
                       if b.get("drvpath") == drv and b.get("project") == project
                       and b.get("jobset") == jobset and b.get("system") == self.system
                       and isinstance(b.get("job"), str)})


ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
DRV = r"(/nix/store/[0-9a-z]{32}-[^\s'‘’\"]+\.drv)"


def failed_drvs(log):
    # Ignore cascading 'dependency failed' lines. Only learn actual builder failures.
    log = ANSI.sub("", log)
    found = set(re.findall(r"builder for ['‘]" + DRV + r"['’] failed", log))
    lines = log.splitlines()
    for i, line in enumerate(lines[:-1]):
        m = re.search(r"Cannot build ['‘]" + DRV + r"['’]", line)
        if m and re.search(r"Reason:.*builder failed", lines[i+1], re.I):
            found.add(m.group(1))
    return sorted(found)


def nix_args(args, ref):
    return [f".#checks.{args.system}.nixos-{args.host}", "--no-write-lock-file",
            "--override-input", args.input, ref, "--no-link"]


def build_candidate(args, ref):
    command = ["nix", "build", *nix_args(args, ref)]
    if args.max_builds is not None:
        plan = subprocess.run([*command, "--dry-run", "--log-format", "raw"], text=True, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, env=ENV)
        if plan.returncode:
            note(plan.stdout)
            if INFRA.search(plan.stdout):
                raise RuntimeError("Infrastructure error in dry-run")
            return False, ""
        count = len(set(re.findall(r"^\s+(/nix/store/[^\s]+\.drv)\s*$", plan.stdout, re.M)))
        if count > args.max_builds:
            note(f"Skip: {count} derivations to build (budget {args.max_builds})")
            return False, ""
    # Feed Nix's structured log to nom while retaining the original errors
    # for Hydra learning. nom inherits the terminal; do not capture its UI.
    errors = []
    infra = False
    nom_env = dict(os.environ, LC_ALL="C")
    with subprocess.Popen(["nom", "--json"], stdin=subprocess.PIPE,
                          stdout=sys.stderr, stderr=sys.stderr,
                          env=nom_env) as monitor:
        try:
            with subprocess.Popen(
                [*command, "--log-format", "internal-json", "-v", "-L"],
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                env=ENV,
            ) as proc:
                for raw in proc.stdout:
                    if monitor.stdin is not None:
                        try:
                            monitor.stdin.write(raw)
                            monitor.stdin.flush()
                        except BrokenPipeError:
                            note("nom exited early; displaying raw build logs")
                            try:
                                monitor.stdin.close()
                            except BrokenPipeError:
                                pass
                            monitor.stdin = None
                    line = raw.decode("utf-8", errors="replace")
                    message = line
                    if line.startswith("@nix "):
                        try:
                            event = json.loads(line[5:])
                            message = event.get("msg", "")
                            if not isinstance(message, str):
                                message = ""
                        except (ValueError, AttributeError):
                            pass
                    if monitor.stdin is None and message:
                        note(message.rstrip())
                    clean = ANSI.sub("", message)
                    infra |= bool(INFRA.search(clean))
                    for part in clean.splitlines(keepends=True):
                        if re.search(r"Cannot build|Reason:|builder for", part):
                            errors.append(part.rstrip("\n") + "\n")
                rc = proc.wait()
        finally:
            if monitor.stdin is not None:
                try:
                    monitor.stdin.close()
                except BrokenPipeError:
                    pass
        monitor.wait()
    # The Nix exit code, not nom's exit code, determines build success.
    if rc and infra:
        raise RuntimeError("Possible infrastructure failure: refusing to classify revision as broken")
    return rc == 0, "".join(errors)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--host", default="tide")
    p.add_argument("--system", default="x86_64-linux")
    p.add_argument("--input", default="nixpkgs")
    p.add_argument("--channel", default="nixpkgs-unstable")
    p.add_argument("--jobset", default="nixpkgs/unstable")
    p.add_argument("--hydra", default="https://hydra.nixos.org")
    p.add_argument("--count", type=int, default=20)
    p.add_argument("--pages", type=int, default=15)
    p.add_argument("--history", type=int, default=10, help="recent finished builds per tracked job")
    p.add_argument("--cache", type=Path, default=Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache"))) / "nixpkgs-hydra" / "state.sqlite")
    p.add_argument("--timeout", type=int, default=30)
    p.add_argument("--attempts", type=int, default=2)
    p.add_argument("--ttl", type=int, default=3600)
    p.add_argument("--job", action="append", default=[], help="track exact Hydra job name (repeatable)")
    p.add_argument("--forget-job", action="append", default=[])
    p.add_argument("--learn-drv", action="append", default=[], help="learn job from exact failed derivation path")
    p.add_argument("--learn-log", type=Path, action="append", default=[], help="learn failed jobs from a prior build log")
    p.add_argument("--skip-fetch", action="store_true")
    p.add_argument("--cached-evals-only", action="store_true",
                   help="reuse known revision/evaluation mappings; never request evaluation listings")
    p.add_argument("--check-only", action="store_true", help="no Nix evaluation or build")
    p.add_argument("--require-hydra", action="store_true", help="require success for all tracked jobs")
    p.add_argument("--max-builds", type=int)
    args = p.parse_args()
    if min(args.timeout,args.attempts,args.count,args.pages,args.history) < 1 or args.ttl < 0 or (args.max_builds is not None and args.max_builds < 0):
        p.error("Invalid count, timeout, TTL or build budget")
    if len(args.jobset.split("/")) != 2:
        p.error("--jobset must be project/jobset")
    project, jobset = args.jobset.split("/")
    args.cache.parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(args.cache)
    db.executescript("""
      CREATE TABLE IF NOT EXISTS evals (hydra TEXT, id INTEGER, rev TEXT, PRIMARY KEY(hydra,id));
      CREATE TABLE IF NOT EXISTS targeted_http (hydra TEXT, path TEXT, checked REAL, payload TEXT, PRIMARY KEY(hydra,path));
      CREATE TABLE IF NOT EXISTS targeted_jobs (scope TEXT, job TEXT, PRIMARY KEY(scope,job));
    """)
    scope = json.dumps([str(Path.cwd().resolve()),args.host,args.system,args.input,args.hydra,args.jobset])
    hydra = Hydra(args.hydra, db, args.ttl, args.system, args.timeout, args.attempts)
    jobs = {r[0] for r in db.execute("SELECT job FROM targeted_jobs WHERE scope=?", (scope,))}
    jobs.difference_update(args.forget_job)
    jobs.update(args.job)
    histories = {}

    def save():
        with db:
            db.execute("DELETE FROM targeted_jobs WHERE scope=?", (scope,))
            db.executemany("INSERT INTO targeted_jobs VALUES (?,?)", [(scope,j) for j in sorted(jobs)])

    def learn(drvs):
        for drv in sorted(set(drvs)):
            if not re.fullmatch(DRV, drv):
                note(f"Ignoring invalid derivation path: {drv}")
                continue
            try:
                matches = hydra.jobs_for_drv(drv, project, jobset)
            except (OSError,ValueError,RuntimeError,KeyError) as exc:
                note(f"Cannot learn {drv}: {exc}")
                continue
            if len(matches) == 1:
                jobs.add(matches[0])
                note(f"Learned {matches[0]} from {drv}")
            elif matches:
                note(f"Ambiguous aliases for {drv}: {', '.join(matches)}; use --job to select")
            else:
                note(f"No exact upstream match for {drv}")
        save()

    drvs = list(args.learn_drv)
    for path in args.learn_log:
        drvs.extend(failed_drvs(path.read_text(errors="replace")))
    learn(drvs)
    save()
    if (args.check_only or args.require_hydra or args.cached_evals_only) and not jobs:
        p.error("No tracked jobs; seed with --job JOB or --learn-log FILE")
    if not args.skip_fetch:
        subprocess.run(["npc", "fetch"], env=ENV, check=True, stdout=sys.stderr)
    history = capture("npc", "log", args.channel, f"-n{args.count}")
    revisions = list(dict.fromkeys(re.findall(r"^([0-9a-f]{40})\s", history, re.M)))
    if not revisions:
        raise ValueError("npc returned no channel revisions")
    evaluations = hydra.history(args.jobset, set(revisions), args.pages, args.cached_evals_only) if jobs else {}

    def screen(rev):
        eid = evaluations.get(rev)
        passed, failed, unknown = [], [], []
        for job in sorted(jobs):
            if job not in histories:
                histories[job] = hydra.job_history(project, jobset, job, args.history)
            matches = histories[job].get(eid, [])
            if any(code == 0 for code,_ in matches):
                passed.append(job)
            elif matches and all(code in FAIL for code,_ in matches):
                failed.append((job,matches[0][1]))
            else:
                unknown.append(job)
        return eid, passed, failed, unknown

    for rev in revisions:
        note(f"\n=== {rev} ===")
        if args.cached_evals_only and rev not in evaluations:
            note("Skipping: no cached Hydra evaluation mapping")
            continue
        eid, ok, bad, unknown = screen(rev)
        note(f"Hydra evaluation {eid}: {len(ok)} passed, {len(bad)} failed, {len(unknown)} unknown")
        for job,bid in bad:
            note(f"  FAIL {job}: {hydra.base}/build/{bid}")
        if bad or (args.require_hydra and (eid is None or unknown)):
            note("Skipping candidate based on tracked job history")
            continue
        ref = f"github:NixOS/nixpkgs/{rev}"
        if args.check_only:
            note("Hydra candidate only; not verified by Nix")
            print(rev)
            return 0
        success, log = build_candidate(args, ref)
        if success:
            note(f"Verified working reference: {ref}")
            print(rev)
            return 0
        previous_jobs = set(jobs)
        learn(failed_drvs(log))
        if jobs and not previous_jobs:
            evaluations.update(hydra.history(args.jobset, set(revisions), args.pages, args.cached_evals_only))
        note("Candidate failed; trying older revision")
    note("No acceptable revision found")
    return 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError, KeyError) as exc:
        note(f"Aborted: {exc}")
        sys.exit(2)
