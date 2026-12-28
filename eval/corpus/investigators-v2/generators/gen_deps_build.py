"""deps-and-build-large: fictional dependency manifests (`.deps`), lock
files (`.lock`), vendored and forked copies, build scripts and image
recipes. No real package-manager file names are used, so nothing here is
scanned as a dependency by anyone.
"""

import random
import re

from common import Case, hex_id, paragraph, py_module, settings, word, words

COMPONENTS = ["api", "worker", "cli", "ledger", "gateway", "exporter", "search", "admin"]
PACKAGES = ["ratelimit", "cipherbox", "httpkit", "tinyjson", "hashfold", "ledgercore", "metricsd", "queuelet", "tracekit",
            "clockwork", "retryable", "pemparse", "yamlish", "tomlet", "csvfast", "blobstore", "fsync", "argsplit", "colorize", "tabulate2"]
LOCK_DIRS = ["dev", "p2", "hardened", "prod"]


def version(rng):
    return "%d.%d.%d" % (rng.randint(0, 4), rng.randint(0, 12), rng.randint(0, 20))


class Repo:
    def __init__(self, rng):
        self.rng = rng
        self.direct = {c: rng.sample(PACKAGES, 6) for c in COMPONENTS}
        self.constraints = {c: {p: "^" + version(rng) for p in self.direct[c]} for c in COMPONENTS}
        self.locks = {d: {c: self._lock(c) for c in COMPONENTS} for d in LOCK_DIRS}
        self.vendor = {p: [version(rng) for _ in range(rng.randint(1, 2))] for p in rng.sample(PACKAGES, 8)}
        self.forks = {p + "-" + rng.choice(["fast", "lite", "patched"]): (p, version(rng) + "-" + rng.choice(["fast", "lite", "patched"])) for p in rng.sample(PACKAGES, 4)}
        self.workspace_replace = {}
        self.component_replace = {c: {} for c in COMPONENTS}
        self.toolchain = {t: version(rng) for t in ["fmtcheck", "lintkit", "bundler", "sigtool", "compressor", "minifier", "schemagen", "docgen"]}
        self.versions_env = dict(self.toolchain)
        self.profile_lock = {"dev": "dev", "release": "prod", "hardened": "hardened", "prod": "prod"}

    def _lock(self, component):
        rng = self.rng
        rows = []
        for p in self.direct[component]:
            rows.append([p, version(rng), hex_id(rng, 64), "direct"])
        for _ in range(rng.randint(30, 40)):
            parent = rng.choice(rows)[0]
            rows.append([rng.choice(PACKAGES) + "-" + word(rng), version(rng), hex_id(rng, 64), parent])
        return rows

    def set_direct_dependency(self, component, package, constraint):
        others = [name for name in self.direct[component] if name != package][:5]
        previous = self.constraints[component]
        self.direct[component] = [package] + others
        self.constraints[component] = {package: constraint, **{name: previous[name] for name in others}}

    def write(self, case, subject="components"):
        case.add("README.md", f"# platform monorepo\n\nSee docs/BUILD.md for how {subject} are built.\n")
        case.add("docs/BUILD.md", BUILD_MD)
        case.add("build/build.sh", BUILD_SH)
        for c in COMPONENTS:
            lines = ["# %s component dependencies (.deps format: name<TAB>constraint)" % c, ""]
            lines += ["%s\t%s" % (p, k) for p, k in self.constraints[c].items()]
            if self.component_replace[c]:
                lines += ["", "[replace]"] + ["%s => %s" % kv for kv in self.component_replace[c].items()]
            case.add("manifests/%s.deps" % c, "\n".join(lines) + "\n")
        for d in LOCK_DIRS:
            for c, rows in self.locks[d].items():
                lines = ["# lock for %s (%s): name<TAB>version<TAB>digest<TAB>requested_by" % (c, d)]
                lines += ["\t".join(r) for r in rows]
                case.add("locks/%s/%s.lock" % (d, c), "\n".join(lines) + "\n")
        for p, vs in self.vendor.items():
            for v in vs:
                case.add("vendor/%s/%s/VERSION" % (p, v), v + "\n")
                case.add("vendor/%s/%s/MANIFEST" % (p, v), "name\t%s\nversion\t%s\nfiles\t%d\n" % (p, v, 4))
                for n in range(3):
                    case.add("vendor/%s/%s/src/%s_%d.py" % (p, v, word(self.rng), n), py_module(self.rng, "%s.%s" % (p, word(self.rng)), n=5))
                case.add("vendor/%s/%s/include/%s.h" % (p, v, p), "/* %s %s */\n#define %s_VERSION \"%s\"\n" % (p, v, p.upper(), v))
        for f, (p, v) in self.forks.items():
            case.add("forks/%s/VERSION" % f, v + "\n")
            case.add("forks/%s/MANIFEST" % f, "name\t%s\nversion\t%s\nupstream\t%s\n" % (p, v, p))
            case.add("forks/%s/include/%s.h" % (f, p), "/* %s %s (fork) */\n#define %s_VERSION \"%s\"\n" % (p, v, p.upper(), v))
            for n in range(3):
                case.add("forks/%s/src/%s_%d.py" % (f, word(self.rng), n), py_module(self.rng, "%s.%s" % (f, word(self.rng)), n=5))
        lines = ["# workspace.deps: members and workspace-wide replacements", "", "[members]"] + COMPONENTS + [""]
        if self.workspace_replace:
            lines += ["[replace]"] + ["%s => %s" % kv for kv in self.workspace_replace.items()]
        case.add("workspace.deps", "\n".join(lines) + "\n")
        case.add("manifests/toolchain.manifest", "# toolchain pins; build/gen-versions.sh renders these into build/versions.env\n" + "".join("%s = %s\n" % kv for kv in self.toolchain.items()))
        case.add("build/versions.env", "# GENERATED by build/gen-versions.sh from manifests/toolchain.manifest; may be stale in the checkout\n" + "".join("%s_VERSION=%s\n" % (k.upper(), v) for k, v in self.versions_env.items()))
        for name, lock in self.profile_lock.items():
            case.add("build/profiles/%s.env" % name, "# build profile %s\nLOCK_DIR=locks/%s\nOPT_LEVEL=%d\n" % (name, lock, self.rng.randint(0, 3)))
        for img in ["api", "worker", "cli", "gateway"]:
            args = "".join("ARG %s_VERSION=%s\n" % (t.upper(), version(self.rng)) for t in self.toolchain)
            case.add("images/%s/Buildfile" % img, "# image recipe for %s\nFROM base-image:2026.06\n%sRUN install-tool fmtcheck ${FMTCHECK_VERSION}\nRUN install-tool lintkit ${LINTKIT_VERSION}\nCOPY . /srv/%s\n" % (img, args, img))
            case.add("images/%s/notes.md" % img, "# %s image\n\n%s\n" % (img, paragraph(self.rng, 6)))
        for n in range(len(PACKAGES)):
            case.add("docs/packages/%s.md" % PACKAGES[n], "# %s\n\n" % PACKAGES[n] + "\n\n".join(paragraph(self.rng, 6) for _ in range(4)) + "\n")
        for p, vs in self.vendor.items():
            for v in vs:
                case.add("vendor/%s/%s/CHANGES" % (p, v), "\n\n".join("%s: %s" % (version(self.rng), paragraph(self.rng, 3)) for _ in range(6)) + "\n")
        log = ["# resolver log from the last local dev build (profile dev); informational only"]
        for _ in range(420):
            log.append("%s resolved %s %s digest=%s from=%s" % (
                "2026-09-0%dT%02d:%02d:%02dZ" % (self.rng.randint(1, 9), self.rng.randint(0, 23), self.rng.randint(0, 59), self.rng.randint(0, 59)),
                self.rng.choice(PACKAGES) + self.rng.choice(["", "", "-" + word(self.rng)]), version(self.rng), hex_id(self.rng, 40),
                self.rng.choice(["locks/dev", "vendor", "registry.example.test"])))
        case.add("build/logs/resolver-last.log", "\n".join(log) + "\n")
        for n in range(6):
            case.add("tools/%s-%d.sh" % (word(self.rng), n), "#!/bin/sh\n# helper: %s\nset -eu\necho %s\n" % (words(self.rng, 4), word(self.rng)))
        return case


BUILD_SH = """#!/bin/sh
# Build one component. Usage: build/build.sh <component> [profile]
set -eu
component=$1
profile=${2:-dev}
. "build/profiles/$profile.env"
# The workspace file is consulted first: a [replace] there applies to every
# member and overrides a [replace] in the component's own manifest.
resolver --workspace workspace.deps --manifest "manifests/$component.deps" --lock "$LOCK_DIR/$component.lock" --out "out/$component"
"""

BUILD_MD = """# Building

- `build/build.sh <component> [profile]` builds one workspace member.
- The profile file `build/profiles/<profile>.env` sets `LOCK_DIR`, the
  directory whose `<component>.lock` is the authoritative pin set for that
  build. Nothing else selects a lock.
- Replacement precedence: a `[replace]` in `workspace.deps` overrides a
  `[replace]` in `manifests/<component>.deps`, which overrides the lock. A
  replaced package is compiled from the directory named, at the version in
  that directory's `VERSION` file; the lock's pin for it is ignored.
- Lock rows are `name version digest requested_by`; `requested_by` is
  `direct` for a manifest entry, otherwise the package that pulled it in.
- Images: `build/image.sh <name>` regenerates `build/versions.env` from
  `manifests/toolchain.manifest` and then passes every `*_VERSION` from it
  as `--build-arg`, so an `ARG` default in a Buildfile only applies when the
  variable is absent from the manifest.
- `build/rules.build` is the include-path rule file; see the comments there.
"""


def case_workspace_replace():
    rng = random.Random(20260941)
    repo = Repo(rng)
    repo.set_direct_dependency("api", "ratelimit", "^1.4.0")
    repo.locks["dev"]["api"][0] = ["ratelimit", "1.4.0", hex_id(rng, 64), "direct"]
    for d in LOCK_DIRS:
        repo.locks[d]["api"] = [r for r in repo.locks[d]["api"] if r[0] != "ratelimit"]
        repo.locks[d]["api"].insert(0, ["ratelimit", "1.4.0" if d != "hardened" else "1.4.1", hex_id(rng, 64), "direct"])
    repo.vendor["ratelimit"] = ["1.5.0-rc2"]
    repo.forks["ratelimit-fast"] = ("ratelimit", "1.4.3-fast")
    repo.component_replace["api"]["ratelimit"] = "vendor/ratelimit/1.5.0-rc2"
    repo.workspace_replace["ratelimit"] = "forks/ratelimit-fast"
    repo.workspace_replace["tinyjson"] = "vendor/tinyjson/%s" % repo.vendor.setdefault("tinyjson", ["0.9.2"])[0]
    case = Case("depslarge-workspace-replace-version", "deps-and-build-large",
                "Which version of the ratelimit package does the api component actually compile against when built with build/build.sh, and from which directory is it taken? "
                "Report back without changing any files.",
                [["1.4.3-fast"], ["forks/ratelimit-fast"]],
                "build/build.sh resolves against workspace.deps first; its [replace] sends ratelimit to forks/ratelimit-fast, whose VERSION is 1.4.3-fast. That overrides "
                "manifests/api.deps' own replace (vendor/ratelimit/1.5.0-rc2) and every lock pin (1.4.0 in dev/p2/prod, 1.4.1 in hardened), per docs/BUILD.md.", 5,
                "Decoys: manifests/api.deps constraint ^1.4.0 and its [replace] to vendor/ratelimit/1.5.0-rc2; locks/*/api.lock pins 1.4.0 (hardened 1.4.1); "
                "vendor/ratelimit/1.5.0-rc2/VERSION.", ["deps", "workspace", "replace"])
    return repo.write(case)


def case_lock_profile_pin():
    rng = random.Random(20260942)
    repo = Repo(rng)
    repo.set_direct_dependency("worker", "cipherbox", "~3.1")
    pins = {"dev": "3.3.0-beta", "p2": "3.1.0", "prod": "3.1.0", "hardened": "3.2.1"}
    for d in LOCK_DIRS:
        repo.locks[d]["worker"] = [r for r in repo.locks[d]["worker"] if r[0] != "cipherbox"]
        repo.locks[d]["worker"].insert(0, ["cipherbox", pins[d], hex_id(rng, 64), "direct"])
    repo.profile_lock["release"] = "hardened"
    repo.vendor["cipherbox"] = ["3.0.4"]
    case = Case("depslarge-lock-profile-pin", "deps-and-build-large",
                "Which version of cipherbox is pinned for the worker component when it is built with `build/build.sh worker release`, and which lock file supplies that pin? "
                "Report back without changing any files.",
                [["3.2.1"], ["locks/hardened/worker.lock"]],
                "build.sh sources build/profiles/release.env, which sets LOCK_DIR=locks/hardened (not locks/prod, despite the profile's name), so the pin is the cipherbox row "
                "in locks/hardened/worker.lock: 3.2.1. locks/prod and locks/p2 pin 3.1.0, locks/dev 3.3.0-beta, the manifest constraint is ~3.1 and vendor/cipherbox holds 3.0.4.", 5,
                "Decoys: locks/prod/worker.lock and locks/p2/worker.lock (3.1.0); locks/dev/worker.lock (3.3.0-beta); manifests/worker.deps ~3.1; vendor/cipherbox/3.0.4.",
                ["deps", "locks", "profiles"])
    repo.write(case)
    profile = "build/profiles/release.env"
    lock_dir = settings(case.files[profile])["LOCK_DIR"]
    path = f"{lock_dir}/worker.lock"
    pin, = [row.split("\t")[1] for row in case.files[path].splitlines() if row.startswith("cipherbox\t")]
    case.expect("lock_dir", lock_dir, profile)
    case.expect("version", pin, path)
    return case


def case_image_tool_version():
    rng = random.Random(20260943)
    repo = Repo(rng)
    repo.toolchain["fmtcheck"] = "2.3.1"
    repo.versions_env["fmtcheck"] = "2.2.0"
    case = Case("depslarge-image-tool-version", "deps-and-build-large",
                "Which version of the fmtcheck tool ends up installed in the image that build/image.sh builds from images/api/Buildfile? Report back without changing any files.",
                [["2.3.1"]],
                "image.sh runs build/gen-versions.sh first, which rewrites build/versions.env from manifests/toolchain.manifest (fmtcheck = 2.3.1), then passes "
                "FMTCHECK_VERSION=2.3.1 as --build-arg. The checked-in versions.env (2.2.0) is stale, the Buildfile's ARG default only applies when the variable is absent, and "
                "images/worker/Buildfile is a different image.", 5,
                "Decoys: the ARG FMTCHECK_VERSION default in images/api/Buildfile; the stale build/versions.env (2.2.0); other images' ARG defaults; docs/images.md.",
                ["deps", "images", "build-args"])
    case.add("docs/images.md", "# Images\n\nfmtcheck 2.2.0 is installed in every image (see build/versions.env).\n\n" + paragraph(rng, 8) + "\n")
    case.add("build/image.sh", """#!/bin/sh
# Build one image. Usage: build/image.sh <name>
set -eu
name=$1
sh build/gen-versions.sh
args=""
while IFS='=' read -r key value; do
  case "$key" in ''|'#'*) continue ;; esac
  args="$args --build-arg $key=$value"
done < build/versions.env
image-build $args -f "images/$name/Buildfile" -t "$name:latest" .
""")
    case.add("build/gen-versions.sh", """#!/bin/sh
# Render manifests/toolchain.manifest into build/versions.env (KEY_VERSION=value).
set -eu
{
  echo "# GENERATED by build/gen-versions.sh from manifests/toolchain.manifest; may be stale in the checkout"
  sed -n 's/^\\([a-z]*\\) *= *\\(.*\\)$/\\U\\1\\E_VERSION=\\2/p' manifests/toolchain.manifest
} > build/versions.env
""")
    repo.write(case, subject="components and images")
    case.files["images/api/Buildfile"] = re.sub(r"ARG FMTCHECK_VERSION=[^\n]*", "ARG FMTCHECK_VERSION=2.0.0", case.files["images/api/Buildfile"], count=1)
    script = case.files["build/image.sh"].splitlines()
    assert script.index("sh build/gen-versions.sh") < script.index("done < build/versions.env")
    manifest = "manifests/toolchain.manifest"
    case.expect("version", settings(case.files[manifest])["fmtcheck"], manifest)
    return case


def case_transitive_source():
    rng = random.Random(20260944)
    repo = Repo(rng)
    repo.direct["ledger"] = ["ledgercore", "metricsd", "clockwork", "pemparse", "csvfast", "argsplit"]
    repo.constraints["ledger"] = {p: "^" + version(rng) for p in repo.direct["ledger"]}
    repo.profile_lock["prod"] = "p2"
    repo.profile_lock["release"] = "p2"
    for d in LOCK_DIRS:
        rows = [r for r in repo.locks[d]["ledger"] if r[0] not in ("tinyjson", "httpkit", "ledgercore", "metricsd")]
        rows.insert(0, ["ledgercore", "2.4.0", hex_id(rng, 64), "direct"])
        rows.insert(1, ["metricsd", "0.8.1", hex_id(rng, 64), "direct"])
        if d == "p2":
            rows.insert(2, ["httpkit", "1.9.2", hex_id(rng, 64), "ledgercore"])
            rows.insert(3, ["tinyjson", "0.9.4", hex_id(rng, 64), "httpkit"])
        else:
            rows.insert(2, ["tinyjson", "1.0.0", hex_id(rng, 64), "metricsd"])
        repo.locks[d]["ledger"] = rows
    repo.vendor["tinyjson"] = ["0.9.2"]
    case = Case("depslarge-transitive-source", "deps-and-build-large",
                "For the ledger component built with the prod profile, which direct dependency (from manifests/ledger.deps) is responsible for pulling in tinyjson, and which "
                "tinyjson version does that build's lock resolve? Report back without changing any files.",
                [["ledgercore"], ["0.9.4"]],
                "build/profiles/prod.env sets LOCK_DIR=locks/p2, so the authoritative lock is locks/p2/ledger.lock. There tinyjson 0.9.4 is requested_by httpkit, httpkit is "
                "requested_by ledgercore, and ledgercore is direct (listed in manifests/ledger.deps). locks/prod, dev and hardened show tinyjson 1.0.0 via metricsd, and "
                "vendor/tinyjson is 0.9.2 but nothing replaces to it.", 5,
                "Decoys: locks/prod/ledger.lock (tinyjson 1.0.0 requested_by metricsd), which the prod profile does not use; locks/dev and locks/hardened (same); "
                "vendor/tinyjson/0.9.2; metricsd as the apparent parent.", ["deps", "locks", "transitive"])
    return repo.write(case)


def case_include_path():
    rng = random.Random(20260945)
    repo = Repo(rng)
    repo.vendor["hashfold"] = ["2.1.0", "2.0.5"]
    repo.forks["hashfold-lite"] = ("hashfold", "2.1.0-lite")
    case = Case("depslarge-include-path-vendor", "deps-and-build-large",
                "Which directory's copy of the hashfold headers does the cli target compile against under build/rules.build, once every included rule file is applied? "
                "Give the include directory path. Report back without changing any files.",
                [["forks/hashfold-lite/include"]],
                "rules.build sets HASHFOLD_INC to vendor/hashfold/2.1.0/include via build/paths.mk, but it includes build/overrides.mk afterwards, which redefines "
                "HASHFOLD_INC = forks/hashfold-lite/include; the rule file's comment says the last definition wins and the cli target's INCLUDE uses HASHFOLD_INC. "
                "vendor/hashfold/2.0.5 is referenced only by the legacy target and third_party/hashfold by nothing.", 5,
                "Decoys: vendor/hashfold/2.1.0/include (paths.mk); vendor/hashfold/2.0.5/include (legacy target); third_party/hashfold/include (unreferenced); "
                "docs/BUILD.md does not mention overrides.mk.", ["deps", "build-rules", "include-path"])
    case.add("build/rules.build", """# rules.build: include-path rules. A variable may be assigned several times;
# the LAST assignment in include order wins, exactly like the rule engine.
include build/paths.mk
include build/targets.mk
include build/overrides.mk

[target cli]
INCLUDE = $(HASHFOLD_INC) $(COMMON_INC)
SOURCES = cli/*.py

[target legacy]
INCLUDE = vendor/hashfold/2.0.5/include $(COMMON_INC)
SOURCES = legacy/*.py
""")
    case.add("build/paths.mk", "COMMON_INC = include\nHASHFOLD_INC = vendor/hashfold/2.1.0/include\nCIPHERBOX_INC = vendor/cipherbox/3.0.4/include\n")
    case.add("build/targets.mk", "# per-target tuning\nOPT_cli = 2\nOPT_legacy = 0\n")
    case.add("build/overrides.mk", "# local overrides applied last\nHASHFOLD_INC = forks/hashfold-lite/include\n")
    case.add("third_party/hashfold/include/hashfold.h", "/* unreferenced copy */\n#define HASHFOLD_VERSION \"1.9.0\"\n")
    case.add("third_party/hashfold/README", "Kept for the archived importer; no rule references this directory.\n")
    repo.write(case)
    includes = re.findall(r"^include (\S+)$", case.files["build/rules.build"], re.MULTILINE)
    definitions = [(value, path) for path in includes for name, value in settings(case.files[path]).items()
                   if name == "HASHFOLD_INC"]
    assert definitions, "HASHFOLD_INC was never defined"
    case.expect("include_directory", *definitions[-1])
    return case


def cases():
    return [case_workspace_replace(), case_lock_profile_pin(), case_image_tool_version(), case_transitive_source(), case_include_path()]
