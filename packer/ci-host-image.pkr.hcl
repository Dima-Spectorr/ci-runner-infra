# Golden CI host image.
#
# This image is the wall-time saving. A host booting from it already has the
# runner agent, the container runtime and the language toolchains, so a job
# starts working within seconds of being assigned instead of after the boot +
# install sequence every job in this fleet used to repeat.
#
# The DEPENDENCY cache is deliberately not part of that list. One image serves
# every pool while cache content is per-repository, and anything baked here
# freezes at build time — so the cache arrives at boot from the pool's own
# snapshot instead (modules/ci-runner-host-pool, `cache_snapshot_bucket`). The
# `warm_cache_script` below is the narrow exception: content worth baking
# because it is too large to hydrate per boot, browsers being the case that
# earned it.
#
# ONE IMAGE, EVERY POOL. There is no per-repository image and no build flag
# that makes the image "the Print-Server image" or "the Apigee image". Anything
# a host needs to know about which repository it serves arrives as instance
# metadata at boot (see modules/ci-runner-host-pool/main.tf). Baking a repo,
# project, region or customer into this image would turn one artifact into N
# artifacts that drift apart — the exact failure that the vendored Terraform
# module produced across this fleet.
#
# Built by Cloud Build, never on a laptop.

packer {
  required_plugins {
    googlecompute = {
      source  = "github.com/hashicorp/googlecompute"
      version = ">= 1.1.0"
    }
  }
}

variable "project_id" {
  type        = string
  description = "Project the image is built in and stored in."
}

variable "zone" {
  type        = string
  description = "Build zone."
}

variable "subnetwork" {
  type        = string
  description = "Subnetwork for the build VM."
}

variable "network" {
  type        = string
  description = "Network for the build VM. Empty = infer from the subnetwork."
  default     = ""
}

variable "network_tags" {
  type        = list(string)
  description = <<-EOT
    Network tags the build VM carries. These MUST include the tag the project's
    IAP-SSH firewall rule targets — the build VM has no external IP (org policy
    compute.vmExternalIpAccess=DENY across this fleet), so Packer reaches it
    only through the IAP tunnel, and an untagged VM is simply unreachable.
  EOT
  default     = []
}

variable "image_storage_locations" {
  type        = list(string)
  description = <<-EOT
    Where the produced image is STORED. Empty lets GCE choose, and its choice is
    a multi-region ("eu") that `constraints/gcp.resourceLocations` rejects in
    these projects — the build then runs to completion and fails only at image
    creation, wasting the whole run. Pass the build region.
  EOT
  default     = []
}

variable "image_family" {
  type    = string
  default = "ci-runner-host"
}

variable "image_version" {
  type        = string
  description = "Version suffix, e.g. v3-0-0. Images are immutable; pools pin one."
}

variable "runner_version" {
  type        = string
  description = "GitHub Actions runner agent version to bake, without the leading v."
  # GitHub hard-blocks deprecated agents: a stale one registers, prints
  # "Listening for Jobs", then dies with "Forbidden Runner version ... is
  # deprecated and cannot receive messages" — so the pool looks healthy while
  # every slot is offline. Bump this and rebuild the image; --disableupdate
  # means the host never self-heals.
  default     = "2.339.1"
}

variable "source_image_family" {
  type    = string
  default = "ubuntu-2404-lts-amd64"
}

variable "tool_cache_node_version" {
  type        = string
  description = <<-EOT
    The EXACT node runtime pre-baked into the shared Actions tool cache, or ""
    to bake none.

    This is not `node_major`, and the two are unrelated. `node_major` is the
    system node on PATH, there so that a marketplace action's
    `#!/usr/bin/env node` shim resolves at all. This one is the BUILD toolchain
    a repository selects with actions/setup-node, and it has to be an exact
    `X.Y.Z` because that is what setup-node looks up.

    WHY THE IMAGE BAKES IT AT ALL

    `actions/setup-node` resolves its runtime out of the tool cache the runner
    points it at, and until this existed that cache was the runner's default:
    `<work>/_tool`, inside the slot's own `_work` directory. That location is
    wrong twice over. It is per-slot, so four slots on one host each hold their
    own copy; and it is inside the tree the slot reset empties between jobs, so
    the copy does not survive to the next job. The download is therefore repaid
    per slot per job and amortised nowhere.

    Measured on a consumer repository's 11-job run, 2026-09-19 (see #962):
    215s of 637s of job wall time — 34% — was `Set up Node.js`, of which ~21s
    per job was `Acquiring 24.21.0 - x64 from https://github.com/...` pulling a
    ~60MB tarball. A `main-health` job whose real work is a 10s type-check spent
    36s on setup.

    WHY IT IS PINNED AND WHAT HAPPENS WHEN THE PIN IS WRONG

    setup-node looks for `<cache>/node/<version>/x64` plus a sibling
    `<version>/x64.complete` marker and falls back to downloading when either is
    absent (actions/toolkit, `tool-cache`'s `find()`). That fallback is SILENT —
    it is exactly the behaviour this variable exists to remove — so a baked
    version that disagrees with what repositories pin would leave the image
    bigger, the fleet no faster, and every measurement looking as it does today.

    Three things make the disagreement loud instead:

      * this build. The bake below extracts the archive and runs
        `bin/node --version`, and a value that is not `v<this>` fails the image
        build rather than shipping.
      * the host boot. `provision_tool_cache` in host-startup.sh logs what it
        seeded, per slot, and logs a refusal when the image baked nothing.
      * the slot reset. `slot-reset.sh` reports any version a JOB wrote into the
        slot's tool cache that this image did not bake — which, because the
        seeded cache is the only other thing in there, is precisely the set of
        cache misses. That is the signal that says "the pin drifted" without
        anybody having to read a workflow file.

    Consuming repositories pin the same value in their workflows with a
    `runtime-pin` comment tying it to `services/*/Dockerfile`; this default
    tracks it. A pool whose repositories pin something else keeps today's
    behaviour — a download, and a reset line naming the version it wanted.
  EOT
  # 24.21.0 because that is what the fleet's consumers pin today: six jobs in
  # one consumer's ci.yml carry `# runtime-pin: must match services/*/Dockerfile`.
  # Moving this means moving tool_cache_node_sha256 in the same commit.
  default     = "24.21.0"
}

variable "tool_cache_node_sha256" {
  type        = string
  description = <<-EOT
    SHA-256 of `node-v<tool_cache_node_version>-linux-x64.tar.gz` as published in
    that release's `SHASUMS256.txt`.

    Pinned in the repository rather than fetched alongside the tarball, and the
    difference is the whole point: verifying a download against a sums file
    served from the same host at the same moment authenticates nothing a
    compromised mirror could not also have written. A digest in the repository
    was reviewed by a human in a pull request, which is the only moment this
    artefact is actually vouched for.

    Required whenever `tool_cache_node_version` is non-empty — the bake refuses
    to run with one set and the other blank, because a version bumped without
    its digest would otherwise verify a new tarball against an old hash and fail
    in a way that reads like a network problem.
  EOT
  default     = "6e1db87ef58b8819e5d5402eff1536491b18edd8eb7bee5ef7897876e88dc5ff"
}

variable "tool_cache_pnpm_version" {
  type        = string
  description = <<-EOT
    The EXACT pnpm pre-installed into every slot's corepack home, or "" to bake
    none. Repositories pin it in package.json's `packageManager` field
    (`pnpm@X.Y.Z`); corepack resolves that pin to
    `$COREPACK_HOME/v1/pnpm/<X.Y.Z>/.corepack` and goes to the network only when
    that file is absent.

    WHY THE IMAGE BAKES IT. Every slot's tool cache, COREPACK_HOME included, is
    replaced from the image at every job boundary (seed-tool-cache.sh), so a pnpm
    a job downloaded never reaches the next job: each job fetched
    `pnpm-<version>.tgz` from registry.npmjs.org again through the fleet's one
    egress path. Measured on IntegrateIT pr-check, 2026-12-20 07:38Z and
    2026-12-21 07:13Z: 6 jobs on 6 different hosts, slots 1-4, logged
    `corepack could not fetch pnpm@9.15.0` at the same minute and 5 of them
    failed in setup after three 90 s attempts, while the estate egress firewall
    was congested (#1911). Baked, activating the pin is a local file read.

    A repository pinning a different version keeps today's behaviour: corepack
    downloads it into the same slot-writable home, for that one job.
  EOT
  # 9.15.0 because that is what IntegrateIT's package.json pins today.
  # Moving this means moving tool_cache_pnpm_sha512 in the same commit.
  default     = "9.15.0"
}

variable "tool_cache_pnpm_sha512" {
  type        = string
  description = <<-EOT
    SHA-512, as 128 hex characters, of `pnpm-<tool_cache_pnpm_version>.tgz` as
    published on the npm registry (its `dist.integrity`, base64-decoded). This is
    the value corepack records as `sha512.<hex>` in the install's `.corepack`
    file, and the bake refuses an install whose recorded hash differs. Pinned
    here for the reason tool_cache_node_sha256 is: a digest reviewed in a pull
    request is the only moment the artefact is vouched for. corepack also checks
    the registry signature at install time.
  EOT
  default     = "76e2379760a4328ec4415815bcd6628dee727af3779aaa4c914e3944156c4299921a89f976381ee107d41f12cfa4b66681ca9c718f0668fa0831ed4c6d8ba56c"
}

variable "node_major" {
  type        = string
  description = <<-EOT
    Major version of the SYSTEM node installed on PATH. This is not a build
    toolchain — repositories still pin their own via actions/setup-node. It
    exists because a large share of marketplace actions install a shell shim
    with `#!/usr/bin/env node` (pnpm/action-setup's `pnpm`,
    hashicorp/setup-terraform's `terraform` wrapper) and then invoke it from a
    `run:` step. The runner's own bundled node is deliberately NOT on PATH, so
    on a host without a system node every one of those shims dies with
    "/usr/bin/env: 'node': No such file or directory" and exit 127.

    A repository wanting a DIFFERENT major does not need this changed and does
    not need to ask: setup-node puts its own toolchain ahead of this one on
    PATH. So the only thing this value owes the fleet is to stay inside its
    support window — and nothing was watching that until
    support-windows-self.yml, which reads this very line weekly and on any pull
    request touching packer/.

    Why 24 and not 25 or 26: 24 became LTS on 2025-10-28 and is in active
    support until 2026-10-20. 25 is a Current line, not an LTS one, and its
    support already ended. 26 becomes LTS on 2026-10-28 — the next move for
    this value, not today's.
  EOT
  # Was "22" until 2026-08-16. Active support for 22 ended 2025-10-21, ten
  # months before anyone noticed, which is the whole argument for the scan.
  default     = "24"
}

variable "vuln_fail_on" {
  type        = string
  description = <<-EOT
    Severity floor at which a FIXABLE vulnerability in the finished image stops
    the build: critical | high | medium | low.

    "critical" is the default, and it is deliberately not "high". This gate is
    new and the image carries a full Ubuntu userspace plus docker, node and
    PowerShell — a floor set below the level anyone would actually act on makes
    the build red on the first run, and a build that is red for reasons nobody
    intends to fix is a build somebody removes the gate from. Lower it once the
    steady-state finding count is known, which is a thing the reports this build
    now publishes will tell you.
  EOT
  default     = "critical"
}

# Pinned scanners. The VERSION and the CHECKSUM move together, always: bumping
# one without the other either fails the build with a checksum mismatch (the
# good case) or, if both are left stale, silently keeps scanning with a tool
# whose vulnerability matching logic is a year old.
#
# The checksums are the published ones from each release's `*_checksums.txt`,
# for the linux_amd64 tarball. They are not a nicety here: the scanner runs as
# root inside the image build with network access, so an unverified download is
# a supply-chain hole inside the thing that exists to close supply-chain holes.
variable "syft_version" {
  type    = string
  default = "1.51.0"
}

variable "syft_sha256" {
  type    = string
  default = "2a2e837a2c8d59ec9af5472ee22d3b04ee463c4e44476ecf993fd1e5ab6ebc7f"
}

variable "grype_version" {
  type    = string
  default = "0.117.0"
}

variable "grype_sha256" {
  type    = string
  default = "38525dab1e06f162ebaa02f94d82d1f807076b011a44180cf2777edf1a7b9c26"
}

variable "warm_cache_script" {
  type        = string
  description = <<-EOT
    OPTIONAL path to a repo-supplied script that pre-populates dependency
    caches (module downloads, base images, package archives). It runs inside
    the build VM as root and must be idempotent and network-only — it may
    download, it must not embed credentials or customer data.

    Warm a FILESYSTEM cache, not a docker image cache: each slot runs its own
    rootless daemon with its own data root under the slot user's home, so
    images pulled here into the build VM's root-owned /var/lib/docker are
    invisible to every one of them. Pre-pulling would cost build minutes and
    disk for nothing.

    A container image therefore has to be baked as a FILE, which is the one
    form every slot can read: `docker save` it into /opt/ci-images/ and
    host-startup.sh's load_baked_images() loads it into each slot's daemon at
    boot. That directory is root-owned and read-only to slots, deliberately —
    it is not part of /opt/ci-cache, which reaches every slot as a writable
    per-slot copy, because its contents are executed rather than read. `warm-cache/playwright.sh` is that pattern, for pools that run
    browser tests.

    Empty = build a toolchain-only image.
  EOT
  default     = ""
}

source "googlecompute" "host" {
  project_id          = var.project_id
  zone                = var.zone
  network             = var.network != "" ? var.network : null
  subnetwork          = var.subnetwork
  tags                = var.network_tags
  source_image_family = var.source_image_family

  # OS Login is enforced by org policy (compute.requireOsLogin), which makes
  # metadata SSH keys inert — a metadata-key build would hang until it timed
  # out. With this, Packer authenticates as the builder's own service account
  # and the provisioners' `sudo` needs that identity to hold osAdminLogin.
  use_os_login = true

  # Required by the plugin even under OS Login, which then replaces it with the
  # POSIX account name of the builder's service account.
  ssh_username = "packer"

  machine_type        = "n2-standard-8"
  disk_size           = 200
  disk_type           = "pd-balanced"

  # No external IP, ever. `compute.vmExternalIpAccess` is DENY org-wide here, so
  # a build VM that asks for one is rejected at create time — the build fails
  # before a single provisioner runs. Egress still works: these VPCs peer to the
  # landing-zone VPC and leave through the central firewall, which is how the
  # runner hosts themselves reach GitHub without a Cloud NAT.
  omit_external_ip = true

  # Consequences of the line above: connect to the internal address, and get to
  # it through the IAP tunnel, because the builder is not inside the VPC.
  use_internal_ip = true
  use_iap         = true

  image_name        = "${var.image_family}-${var.image_version}"
  image_family      = var.image_family
  image_storage_locations = var.image_storage_locations
  image_description = "Warm CI host: runner agent + container runtime + toolchains. Repo-agnostic; identity and the dependency cache both arrive at boot, via instance metadata and the pool's snapshot."

  image_labels = {
    component = "ci-runner-host-pool"
    managed   = "packer"
  }
}

build {
  name    = "ci-host"
  sources = ["source.googlecompute.host"]

  # 1. Base packages the host scripts assume exist.
  #
  #    python3-pip and python3-venv are here for the same reason node and
  #    PowerShell are below: a GitHub-hosted image has them, so workflows install
  #    their python tooling with a bare `python3 -m pip install --user …` (CI
  #    security scanners in particular — semgrep, checkov). Ubuntu ships python3
  #    WITHOUT the pip module, so on a host that only has the interpreter that
  #    line fails with "No module named pip" and the whole job stops.
  #
  #    python3-yaml is explicit for the opposite reason: it is ALREADY present,
  #    but only because cloud-init depends on it. The merge-queue gate the
  #    consuming repositories run (`scripts/ci/check-merge-queue-single-step.sh`)
  #    needs it and deliberately installs nothing, so naming it here is what
  #    stops a base-image change from turning a required check red fleet-wide.
  #
  #    postgresql-client is here for the same reason: a consuming repository's
  #    test suite shells out to `psql` (its own migration-apply script) rather
  #    than talking to Postgres over a driver, and that suite deliberately
  #    FAILS rather than skips when the binary is absent — a GitHub-hosted
  #    image carries it, this base Ubuntu image does not.
  provisioner "shell" {
    inline = [
      "set -eux",
      "export DEBIAN_FRONTEND=noninteractive",
      "apt-get update -qq",
      "apt-get install -y -qq curl jq git openssl ca-certificates gnupg unzip rsync python3-pip python3-venv python3-yaml postgresql-client",
      # PEP 668: Ubuntu 24.04 marks its system python EXTERNALLY-MANAGED, so
      # even with pip installed, `python3 -m pip install …` aborts with "This
      # environment is externally managed" — a DIFFERENT failure from the
      # missing-module one above, and the one DataRetrival's lint job hit on the
      # v3-8-0 image. A GitHub-hosted image does not carry that marker, and the
      # workflows in this fleet are written against that behaviour.
      #
      # A host is a disposable CI worker rebuilt from this image, not a machine
      # whose system python has to survive a job, so the risk PEP 668 protects
      # against does not apply here. Configured rather than deleting the marker
      # so the reason stays visible on the box.
      "printf '[global]\\nbreak-system-packages = true\\n' > /etc/pip.conf",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 2. Container runtime. Jobs run in containers, which is what replaces
  #    "destroy the VM" as the isolation boundary now that hosts are reused.
  provisioner "shell" {
    inline = [
      "set -eux",
      "install -m 0755 -d /etc/apt/keyrings",
      "curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg",
      "chmod a+r /etc/apt/keyrings/docker.gpg",
      "echo \"deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release && echo $VERSION_CODENAME) stable\" > /etc/apt/sources.list.d/docker.list",
      "apt-get update -qq",
      "apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin",
      # Rootless prerequisites. Each slot runs its OWN daemon as its own user
      # (see host-startup.sh): newuidmap/newgidmap from uidmap give it a user
      # namespace, slirp4netns gives it networking, fuse-overlayfs gives it a
      # usable storage driver without root.
      "apt-get install -y -qq uidmap slirp4netns fuse-overlayfs dbus-user-session docker-ce-rootless-extras",
      # Ubuntu 24.04 restricts unprivileged user namespaces by AppArmor profile;
      # with the restriction on, rootlesskit dies at start with "Operation not
      # permitted" and every slot's daemon is down. Unprivileged low ports are
      # allowed because service containers routinely publish 80/443 in CI.
      "printf 'kernel.apparmor_restrict_unprivileged_userns=0\\nnet.ipv4.ip_unprivileged_port_start=0\\n' > /etc/sysctl.d/99-ci-rootless.conf",
      # The SHARED daemon is disabled here and masked at boot. A job that can
      # reach /var/run/docker.sock owns every other slot on the host — the
      # exposure per-slot daemons exist to remove (#10). The CLI, buildx and
      # compose plugins stay: they talk to whatever DOCKER_HOST points at.
      "systemctl disable docker.service docker.socket || true",
      # Shared warm cache: readable and writable through the `ci` group, which
      # every slot user joins at boot. Slot HOMES are not shared — that sharing
      # is what raced pnpm's store between concurrent slots.
      "groupadd -f ci",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 3. System node.
  #
  #    GitHub-hosted images ship node on PATH, so marketplace actions assume it
  #    and install `#!/usr/bin/env node` shims that a `run:` step then calls.
  #    The runner agent bundles its own node under externals/, but that copy is
  #    intentionally not on PATH — actions run against it via the agent, shims
  #    do not. Without this layer:
  #      pnpm/action-setup      -> "exec: node: not found",           exit 127
  #      hashicorp/setup-terraform (terraform_wrapper: true)
  #                             -> "/usr/bin/env: 'node': No such file", 127
  #    Observed 2026-08-13 on DataRetrival (typecheck, lint) and
  #    Telnet-Emulation (terraform fmt) the first time those repos ran on warm
  #    hosts. This is a HOST BASELINE, not a toolchain choice: repositories
  #    still select their build node with actions/setup-node, which prepends
  #    its own to PATH.
  provisioner "shell" {
    inline = [
      "set -eux",
      "curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg",
      "chmod a+r /etc/apt/keyrings/nodesource.gpg",
      "echo \"deb [arch=amd64 signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${var.node_major}.x nodistro main\" > /etc/apt/sources.list.d/nodesource.list",
      "apt-get update -qq",
      "apt-get install -y -qq nodejs",
      # corepack is what makes `pnpm`/`yarn` resolvable when a repo does not run
      # a setup action at all; harmless when it does.
      "corepack enable || true",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 4. PowerShell.
  #
  #    Also part of the GitHub-hosted baseline, and equally assumed: a workflow
  #    may declare `shell: pwsh`, and a test suite may drive a .ps1 script
  #    directly. Apigee-Portal's `Unit tests (packages)` failed 2026-08-13 with
  #    "No PowerShell interpreter found (tried pwsh, powershell.exe,
  #    powershell)" — and by design it does NOT skip when the interpreter is
  #    missing, because the script under test guards an auto-approved
  #    production apply.
  provisioner "shell" {
    inline = [
      "set -eux",
      "curl -fsSL https://packages.microsoft.com/keys/microsoft.asc | gpg --dearmor -o /etc/apt/keyrings/microsoft.gpg",
      "chmod a+r /etc/apt/keyrings/microsoft.gpg",
      "echo \"deb [arch=amd64 signed-by=/etc/apt/keyrings/microsoft.gpg] https://packages.microsoft.com/ubuntu/$(. /etc/os-release && echo $VERSION_ID)/prod $(. /etc/os-release && echo $VERSION_CODENAME) main\" > /etc/apt/sources.list.d/microsoft-prod.list",
      "apt-get update -qq",
      "apt-get install -y -qq powershell",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 4b. The GitHub CLI.
  #
  #    Every merge-lane, reaper and guard job needs `gh`, and until now each one
  #    downloaded it at job time through scripts/ci/ensure-gh.sh. On 2026-11-05
  #    about 170 jobs started at once on freshly booted hosts, and dropped
  #    connections failed some of them before any check ran (#1683). Baking it
  #    in turns that script into a no-op on its first line (#441). The install
  #    runs the SAME script, so the version and the sha256 pin have one owner.
  #    It goes to /usr/local/bin once, at build time, so slots never write a
  #    shared path.
  provisioner "file" {
    source      = "../scripts/ci/ensure-gh.sh"
    destination = "/tmp/ensure-gh.sh"
  }

  provisioner "shell" {
    inline = [
      "set -eux",
      "RUNNER_TEMP=/tmp/ensure-gh bash /tmp/ensure-gh.sh",
      "install -m 0755 /tmp/ensure-gh/bin/gh /usr/local/bin/gh",
      "rm -rf /tmp/ensure-gh /tmp/ensure-gh.sh",
      "/usr/local/bin/gh --version",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 5. The runner account and the agent itself.
  #
  #    Baked UNCONFIGURED: the tarball is extracted here, and each host copies
  #    it once per slot and runs config.sh at boot with a short-lived token. No
  #    credential, token or repository name is ever in the image.
  provisioner "shell" {
    inline = [
      "set -eux",
      "useradd -m -s /bin/bash runner || true",
      "usermod -aG docker runner",
      "mkdir -p /opt/actions-runner",
      "cd /opt/actions-runner",
      "curl -fsSL -o runner.tar.gz \"https://github.com/actions/runner/releases/download/v${var.runner_version}/actions-runner-linux-x64-${var.runner_version}.tar.gz\"",
      "tar xzf runner.tar.gz && rm runner.tar.gz",
      "./bin/installdependencies.sh",
      "chown -R runner:runner /opt/actions-runner",
      "mkdir -p /opt/ci/slots && chown -R runner:runner /opt/ci",
      # /opt/ci-cache is the READ-ONLY master cache, root-owned and writable by
      # nobody. It is never a slot's working cache: each slot gets its own copy
      # under /var/lib/ci-cache/<idx> at boot, because a tree several slot users
      # can write is a channel by which one job hands another job code to run —
      # `npx` executes out of the npm cache, Maven skips checksums for an
      # artifact already in the local repository, pip does not re-hash a cached
      # wheel. See host-startup.sh's "the dependency cache" section.
      "mkdir -p /opt/ci-cache && chown -R root:root /opt/ci-cache",
      "chmod 0755 /opt/ci-cache",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 5b. The shared Actions tool cache.
  #
  #     ONE archive, root-owned and read-only, at /opt/ci-tool-cache. Each slot
  #     extracts its own copy at boot into /var/lib/ci-cache/<idx>/tools and the
  #     agent is pointed there, so `actions/setup-node` finds the runtime
  #     locally instead of pulling ~60MB from github.com on every job.
  #
  #     AN ARCHIVE AND NOT AN EXTRACTED TREE, which is the one design decision
  #     here worth writing down. The extracted tree would let the boot use the
  #     same `cp -a` the dependency cache uses, and it cannot, for two reasons
  #     that both point the same way:
  #
  #       * a node install is full of relative symlinks (`bin/npx` ->
  #         `../lib/node_modules/npm/bin/npx-cli.js`, `bin/corepack`), and the
  #         seal in 6b below refuses any tree under /opt/ci-cache holding a link
  #         at all. That refusal is correct for a tree a consumer's warm script
  #         wrote and would have to be weakened to admit this one.
  #       * root would then be walking that tree with `chown -R`/`chmod -R` on
  #         every boot. host-startup.sh's rule is that root never operates on a
  #         path inside a namespace an untrusted uid controls, and a FILE whose
  #         digest is recorded here needs none of that walking: the boot verifies
  #         one checksum and lets the SLOT USER extract it into the slot's own
  #         directory.
  #
  #     That is the same shape as /opt/ci-images: a baked archive plus a
  #     SHA256SUMS taken at the only moment the content is known good, consumed
  #     per slot at boot. NOT under /opt/ci-cache, for the same reason
  #     /opt/ci-images is not — what is written here is extracted and then
  #     EXECUTED by every slot on the host, so a job able to write it would be
  #     running its own `node` in every other slot.
  #
  #     Placed before the warm-cache layer so a consumer-supplied script cannot
  #     see, precede or interfere with it, and after the runner so a failure here
  #     does not invalidate the expensive layers above.
  provisioner "shell" {
    # `pipefail`: the checksum is verified through a pipe into `sha256sum -c`,
    # and without it a `printf` that failed would leave the verification passing.
    # See check-packer-inline-shell.sh for why the default shebang is dash.
    inline_shebang = "/bin/bash -e"
    inline = [
      "set -euxo pipefail",
      "D=/opt/ci-tool-cache",
      "V='${var.tool_cache_node_version}'",
      "S='${var.tool_cache_node_sha256}'",
      "install -d -o root -g root -m 0755 \"$D\"",
      # An EMPTY manifest and not an absent one. host-startup.sh reads this file
      # to learn what the image baked, and "the file is missing" and "the image
      # deliberately baked nothing" are different states that deserve different
      # log lines on a host.
      "if [ -z \"$V\" ]; then : >\"$D/MANIFEST\"; chmod 0444 \"$D/MANIFEST\"; echo 'tool cache: no runtime pinned — this image bakes none'; exit 0; fi",
      "[ -n \"$S\" ] || { echo 'tool_cache_node_version is set but tool_cache_node_sha256 is empty — a version moved without its digest' >&2; exit 1; }",
      # X.Y.Z, checked here rather than trusted. setup-node looks the version up
      # as an exact directory name, so a major-only value like "24" would bake a
      # tree nothing ever finds — a silent no-op, which is the failure this whole
      # layer exists to remove.
      "case \"$V\" in ''|*[!0-9.]*|*..*|.*|*.) echo \"tool_cache_node_version must be X.Y.Z, got '$V'\" >&2; exit 1 ;; esac",
      "A=\"node-v$V-linux-x64.tar.gz\"",
      "curl -fsSL --retry 3 --retry-all-errors -o \"/tmp/$A\" \"https://nodejs.org/dist/v$V/$A\"",
      "printf '%s  %s\n' \"$S\" \"/tmp/$A\" | sha256sum -c -",
      # THE ASSERTION THIS LAYER RESTS ON, and it is checked here because this is
      # the only place it can fail usefully. On a host a wrong version is not an
      # error: setup-node simply does not find what it asked for and downloads
      # it, so the symptom is "CI did not get faster" — the most believable wrong
      # explanation there is.
      "rm -rf /tmp/tool-cache-probe && mkdir -p /tmp/tool-cache-probe",
      "tar -xzf \"/tmp/$A\" -C /tmp/tool-cache-probe --strip-components=1",
      "got=$(/tmp/tool-cache-probe/bin/node --version)",
      "[ \"$got\" = \"v$V\" ] || { echo \"the archive for v$V reports $got — the pin and the artefact disagree\" >&2; exit 1; }",
      "rm -rf /tmp/tool-cache-probe",
      "mv \"/tmp/$A\" \"$D/$A\"",
      # Recorded relative to the directory, so a host verifies it with a plain
      # `cd $D && sha256sum -c SHA256SUMS` and never has to reconstruct a path.
      "printf '%s  %s\n' \"$S\" \"$A\" >\"$D/SHA256SUMS\"",
      # tool, version, arch, archive — the four things a host needs to build the
      # `<cache>/node/<version>/x64` layout setup-node looks for, and the record
      # the slot reset compares a job's downloads against.
      "printf 'node\t%s\tx64\t%s\n' \"$V\" \"$A\" >\"$D/MANIFEST\"",
      "chown -Rh root:root \"$D\"",
      # 0444 on the files and 0755 on the directory: every slot user reads all
      # three, none of them may write any. Not `chmod -R`, because the directory
      # and the files want different modes and -R would give the files the
      # directory's.
      "chmod 0755 \"$D\"",
      "chmod 0444 \"$D/$A\" \"$D/SHA256SUMS\" \"$D/MANIFEST\"",
      "echo \"tool cache: baked node v$V ($(du -h \"$D/$A\" | cut -f1))\"",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 5c. The pinned pnpm, baked into the same tool cache as a corepack install.
  #
  #     corepack keeps an install at `$COREPACK_HOME/v1/pnpm/<version>/` with a
  #     `.corepack` file naming its bin and hash, and an exact pin that finds
  #     that file never touches the network. So this layer installs the pin once
  #     here, archives `pnpm/<version>`, and appends ONE row to the tool cache's
  #     MANIFEST: `corepack  v1  pnpm  <archive>`. The seeder treats it like any
  #     other row — verified against SHA256SUMS, extracted with
  #     --strip-components=1 into `<tools>/corepack/v1/pnpm/`, re-seeded at every
  #     job boundary — which lands it at `<tools>/corepack/v1/pnpm/<version>/`,
  #     the path corepack reads when COREPACK_HOME is `<tools>/corepack`, and
  #     tool_cache_env() in host-startup.sh sets exactly that. No second seeder,
  #     no second digest list, no second re-seed rule.
  #
  #     After 5b, which writes MANIFEST and SHA256SUMS from scratch; this layer
  #     only appends to them.
  provisioner "shell" {
    inline_shebang = "/bin/bash -e"
    inline = [
      "set -euxo pipefail",
      "D=/opt/ci-tool-cache",
      "P='${var.tool_cache_pnpm_version}'",
      "H='${var.tool_cache_pnpm_sha512}'",
      "if [ -z \"$P\" ]; then echo 'tool cache: no pnpm pinned — this image bakes none'; exit 0; fi",
      "[ -n \"$H\" ] || { echo 'tool_cache_pnpm_version is set but tool_cache_pnpm_sha512 is empty — a version moved without its digest' >&2; exit 1; }",
      # X.Y.Z for the reason the node pin is: corepack looks the version up as a
      # directory name, so anything else bakes a tree no pin ever finds.
      "case \"$P\" in ''|*[!0-9.]*|*..*|.*|*.) echo \"tool_cache_pnpm_version must be X.Y.Z, got '$P'\" >&2; exit 1 ;; esac",
      "case \"$H\" in *[!0-9a-f]*) echo 'tool_cache_pnpm_sha512 must be lowercase hex' >&2; exit 1 ;; esac",
      "[ \"$(printf '%s' \"$H\" | wc -c)\" -eq 128 ] || { echo 'tool_cache_pnpm_sha512 must be 128 hex characters' >&2; exit 1 ;}",
      "T=$(mktemp -d)",
      # The image build is the one place this download is allowed to happen. It
      # is retried, and bounded, because it is a network fetch on a build VM.
      "ok=0; for i in 1 2 3; do if COREPACK_HOME=\"$T/home\" COREPACK_ENABLE_DOWNLOAD_PROMPT=0 timeout 120 corepack install -g \"pnpm@$P\"; then ok=1; break; fi; sleep $((i * 10)); done",
      "[ \"$ok\" = 1 ] || { echo \"corepack could not install pnpm@$P at bake time\" >&2; exit 1; }",
      # THE PIN, checked against what corepack itself recorded: the hash it
      # computed over the tarball it actually extracted.
      "got=$(node -e 'process.stdout.write(String(JSON.parse(require(\"fs\").readFileSync(process.argv[1], \"utf8\")).hash))' \"$T/home/v1/pnpm/$P/.corepack\")",
      "[ \"$got\" = \"sha512.$H\" ] || { echo \"pnpm@$P installed with hash $got, the pin says sha512.$H\" >&2; exit 1; }",
      # AND THAT IT RUNS WITH THE NETWORK OFF, which is the property the whole
      # layer is for; a tree that still needs a fetch would fail here, not in CI.
      "v=$(cd \"$T\" && COREPACK_HOME=\"$T/home\" COREPACK_ENABLE_NETWORK=0 corepack \"pnpm@$P\" --version)",
      "[ \"$v\" = \"$P\" ] || { echo \"offline pnpm@$P reports '$v'\" >&2; exit 1; }",
      # The seeder refuses a staged tree holding a setuid file or an absolute
      # symlink, and that refusal drops the WHOLE slot cache, node included. So
      # the same content is refused here, where it fails one image build instead.
      "bad=$(find \"$T/home/v1/pnpm/$P\" \\( -type l -o -perm /6000 \\) -printf '%y %M %p\\n' -quit)",
      "[ -z \"$bad\" ] || { echo \"pnpm@$P holds a link or a setuid entry: $bad\" >&2; exit 1; }",
      "A=\"corepack-pnpm-$P.tar.gz\"",
      # Top-level directory `pnpm`, so the seeder's --strip-components=1 into
      # `<tools>/corepack/v1/pnpm` yields `<tools>/corepack/v1/pnpm/<version>`.
      "tar -C \"$T/home/v1\" --owner=0 --group=0 --numeric-owner -czf \"$D/$A\" \"pnpm/$P\"",
      "rm -rf \"$T\"",
      # 5b leaves MANIFEST 0444; root ignores that, and the modes are put back below.
      "printf '%s  %s\n' \"$(sha256sum \"$D/$A\" | cut -d' ' -f1)\" \"$A\" >>\"$D/SHA256SUMS\"",
      "printf 'corepack\tv1\tpnpm\t%s\n' \"$A\" >>\"$D/MANIFEST\"",
      "chown -Rh root:root \"$D\"",
      "chmod 0755 \"$D\"",
      "chmod 0444 \"$D/$A\" \"$D/SHA256SUMS\" \"$D/MANIFEST\"",
      "echo \"tool cache: baked pnpm $P for corepack ($(du -h \"$D/$A\" | cut -f1))\"",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 6. Repo-supplied cache warming. Optional, and deliberately the LAST layer:
  #    everything above is identical for every consumer, so a change here does
  #    not invalidate the expensive layers.
  provisioner "shell" {
    # An empty list runs nothing, which is how "toolchain-only image" is
    # expressed without a second build definition.
    # Never an empty list: Packer validates this block at PREPARE time and
    # rejects "no scripts" outright, so "warm nothing" is a script that does
    # nothing rather than an absent one.
    scripts         = [var.warm_cache_script != "" ? var.warm_cache_script : "warm-cache/none.sh"]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 6b. Seal the master cache AFTER warming.
  #
  #     A consumer's warm script is arbitrary repo-supplied code running as root,
  #     so what it leaves behind is not assumed: the tree is re-owned to root and
  #     stripped of every write bit here, which is the state host-startup.sh
  #     expects to find and copies from. Root ignores the missing write bit, so a
  #     later warming layer still works; a slot user has read and traverse only.
  #
  #     The scan below is a real gate, and it is written the long way on purpose.
  #     The obvious one-liner — `! find ... | grep -q .` — CANNOT fail a build:
  #     `set -e` is defined to ignore the status of any command whose value is
  #     inverted with `!`, and without `pipefail` a find that errors passes too.
  #     So it would read as a guard, log as a guard, and ship the image anyway.
  #     Capturing the output and testing it is what makes the build actually stop.
  #
  #     What it looks for is everything the two lines after it would PROPAGATE:
  #     `chmod -R go+rX` widens permissions, so a hardlink to a file outside the
  #     tree gets that file made world-readable in place; `cp -a` on the host
  #     preserves xattrs, so a file capability would be handed to every slot. See
  #     host-startup.sh's cache_master_is_hostile(), which repeats this at boot
  #     because an image is not the only way content reaches this tree.
  provisioner "shell" {
    # `execute_command` below says `bash`, and that is NOT what interprets this
    # script. Packer uploads an inline block to a file and `execute_command`
    # runs it as a COMMAND, so the kernel honours the file's shebang — and the
    # shebang Packer writes is `inline_shebang`, whose default is `/bin/sh -e`.
    # On Ubuntu that is dash, and dash has no `pipefail`:
    #
    #   /tmp/script_3436.sh: 2: set: Illegal option -o pipefail
    #
    # Every other provisioner in this file gets away with the default because
    # each one says `set -eux`, which dash accepts. This block is the first to
    # need `pipefail` — and it needs it for a stated reason, that without it a
    # `find` which errors still passes the guard — so the interpreter has to be
    # the one that has it. Naming it here rather than globally keeps the change
    # to the block that requires it.
    inline_shebang = "/bin/bash -e"
    inline = [
      "set -euxo pipefail",
      # `-printf '%y %M %p'`, matching host-startup.sh: six predicates share the
      # message below, so a bare path leaves the reader to guess which one fired.
      # `d drwxrwsr-x /opt/ci-cache` says setgid directory and nothing else does.
      # The tree is written by CACHE_PREPARE, which is consumer-supplied, so an
      # entry's NAME is untrusted text. One `tr` before it reaches the build log
      # for the same reason host-startup.sh has safe_for_log(): a filename may
      # hold a newline, and a refusal that splits into two lines can be shaped
      # to read like any other line this build emits.
      "clean() { printf '%.300s' \"$(printf '%s' \"$1\" | tr '\\n\\t' '  ' | tr -d '\\000-\\037')\"; }",
      "bad=$(find /opt/ci-cache \\( -type l -o -type b -o -type c -o -type p -o -type s -o -perm /6000 \\) -printf '%y %M %p\\n' -quit)",
      "[ -z \"$bad\" ] || { echo \"warm cache holds a link, node or setuid entry: $(clean \"$bad\")\" >&2; exit 1; }",
      # Hardlinks are COUNTED, not forbidden, and host-startup.sh carries the
      # long form of why: `-links +1` cannot tell a pnpm-style internal store or
      # a `cp -al` warm script from a link reaching outside the tree, and only
      # the second one is a danger. An inode whose in-tree name count equals its
      # link count has every name in here, so `chmod -R go+rX` below reaches all
      # of them and widens nothing that is not already ours.
      "ino=$(find /opt/ci-cache -type f -links +1 -printf '%n %i\\n' | awk '{ n[$2] = $1; c[$2]++ } END { for (i in c) if (c[i] < n[i]) { print i; exit } }')",
      "[ -z \"$ino\" ] || { echo \"warm cache holds a hardlink to a file outside the tree: $(clean \"$(find /opt/ci-cache -inum \"$ino\" -printf '%y %M %p\\n' -quit)\")\" >&2; exit 1; }",
      # No pipe into head: under pipefail, head closing the pipe early can SIGPIPE
      # getcap and abort the build over a cache that was perfectly fine.
      "command -v getcap >/dev/null || { echo 'getcap missing: cannot scan the warm cache for file capabilities' >&2; exit 1; }",
      "bad=$(getcap -r /opt/ci-cache 2>/dev/null)",
      "[ -z \"$bad\" ] || { echo \"warm cache holds a file capability: $bad\" >&2; exit 1; }",
      "chown -Rh root:root /opt/ci-cache",
      # go-w, not a-w. The tree is root-owned, so the OWNER write bit protects
      # nothing (root ignores it) — but the host copies this tree per slot with
      # `cp -a`, which preserves mode, so stripping it would bake a cache no slot
      # can write into. go+rX gives back traversal and read without making a data
      # file executable (X is directory-or-already-executable).
      "chmod -R go-w,go+rX /opt/ci-cache",

      # Baked image archives live in /opt/ci-images, NOT under /opt/ci-cache,
      # and the separation is the control rather than a tidiness choice.
      #
      # Every archive there is `docker load`ed into every slot's daemon at
      # boot, so it is EXECUTED, not read — while /opt/ci-cache is untrusted
      # build input by design (README: "a warm cache is untrusted build
      # input"), reaches every slot as a per-slot WRITABLE copy, and is the
      # tree a snapshot hydrates into. Making the archives root-owned INSIDE
      # that tree is not enough: a copy carries them into a directory the slot
      # owns, and write+execute on a non-sticky parent lets a job rename the
      # whole directory away and put its own — with a matching SHA256SUMS — in
      # its place, supplying both halves of the check. Ownership of an entry
      # never protects it from the permissions of the directory holding it.
      #
      # So the archives sit in their own root-owned tree that is never copied
      # per slot. Nothing at runtime writes here; they are produced at bake
      # time, by the warm script, as root.
      "if [ -d /opt/ci-images ]; then chown -R root:root /opt/ci-images && chmod 0755 /opt/ci-images && find /opt/ci-images -type f -exec chmod 0644 {} + ; fi",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 7. Assert the host baseline, as the runner user and with the runner's PATH.
  #
  #    A missing baseline tool does not fail an image build — it fails every job
  #    on every host that boots the image, hours later, as an opaque exit 127.
  #    That is exactly how the node gap reached five repositories at once. Each
  #    entry below is a binary some marketplace action or workflow step invokes
  #    from a `run:` shell, so losing one is a fleet outage; catch it here.
  provisioner "shell" {
    inline = [
      "set -eux",
      "for b in node npm pwsh python3 git jq curl unzip rsync openssl docker psql gh; do sudo -u runner -i command -v $b >/dev/null || { echo \"MISSING from runner PATH: $b\"; exit 1; }; done",
      "sudo -u runner -i node --version",
      # pip is a MODULE, not a binary on PATH — `command -v pip3` can succeed on
      # a host where `python3 -m pip` (what workflows actually write) does not.
      "sudo -u runner -i python3 -m pip --version",
      # PyYAML arrives with cloud-init even when nothing names it, so a host can
      # pass every other assertion here and still fail the merge-queue gate in
      # fourteen repositories. Imported, not apt-queried: what matters is that
      # the interpreter a job runs can load it.
      "sudo -u runner -i python3 -c 'import yaml'",
      # `pip --version` succeeds on an EXTERNALLY-MANAGED host — only an INSTALL
      # path proves the PEP 668 block is lifted. Asserted by driving pip down
      # that path and rejecting only the PEP 668 refusal: --no-index means the
      # package is never resolved, so this needs no PyPI egress and installs
      # nothing into the image. Any other failure (including "no matching
      # distribution", which is the expected outcome) is fine.
      "sudo -u runner -i python3 -m pip install --user --dry-run --no-index ci-host-pep668-probe 2>&1 | tee /tmp/pep668 || true",
      "if grep -qi 'externally managed' /tmp/pep668; then echo 'PEP 668 still blocks pip install'; exit 1; fi; rm -f /tmp/pep668",
      # The shim shape that actually broke: resolved through env, as a script's
      # interpreter is, not as a login-shell builtin.
      "printf '#!/usr/bin/env node\\nconsole.log(\"shim ok\")\\n' > /tmp/shim && chmod +x /tmp/shim && sudo -u runner /tmp/shim && rm -f /tmp/shim",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 7b. Prove a rootless daemon actually STARTS on this image.
  #
  #     Presence of dockerd-rootless.sh proves nothing: the failure mode here is
  #     that the binary is installed and the daemon still dies at start because a
  #     kernel knob (AppArmor's unprivileged-userns restriction), a setuid helper
  #     (newuidmap) or a subuid range is missing. That failure surfaces hours
  #     later as every slot on every host having no container runtime at all —
  #     i.e. a fleet outage, delivered by an image build that reported success.
  #     So start one here, as an unprivileged user, and ask it a question.
  provisioner "shell" {
    inline = [
      "set -eux",
      "for b in /usr/bin/dockerd-rootless.sh /usr/bin/newuidmap /usr/bin/newgidmap /usr/bin/slirp4netns /usr/bin/fuse-overlayfs; do [ -x $b ] || { echo \"MISSING: $b\"; exit 1; }; done",
      # The sysctl file is written for the hosts; apply it here too, otherwise
      # this probe tests a kernel configured differently from the one it ships.
      "sysctl --system >/dev/null",
      "useradd -m ci-rootless-probe || true",
      "grep -q '^ci-rootless-probe:' /etc/subuid || echo 'ci-rootless-probe:900000:65536' >> /etc/subuid",
      "grep -q '^ci-rootless-probe:' /etc/subgid || echo 'ci-rootless-probe:900000:65536' >> /etc/subgid",
      "install -d -o ci-rootless-probe -g ci-rootless-probe -m 0700 /run/ci-rootless-probe",
      "setsid sudo -u ci-rootless-probe env HOME=/home/ci-rootless-probe XDG_RUNTIME_DIR=/run/ci-rootless-probe PATH=/usr/bin:/usr/sbin:/bin:/sbin /usr/bin/dockerd-rootless.sh > /tmp/rootless.log 2>&1 < /dev/null &",
      "ok=0; for i in $(seq 1 30); do if sudo -u ci-rootless-probe env DOCKER_HOST=unix:///run/ci-rootless-probe/docker.sock docker info >/dev/null 2>&1; then ok=1; break; fi; sleep 2; done",
      "if [ \"$ok\" != 1 ]; then echo 'rootless dockerd did not come up on this image:'; cat /tmp/rootless.log; exit 1; fi",
      "pkill -u ci-rootless-probe || true; sleep 2; userdel -r ci-rootless-probe || true; rm -rf /run/ci-rootless-probe /tmp/rootless.log",
      "sed -i '/^ci-rootless-probe:/d' /etc/subuid /etc/subgid",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 8. Leave no build identity behind. The build VM's SSH user, logs and
  #    machine-id must not be part of an artifact that N hosts boot from.
  provisioner "shell" {
    inline = [
      "set -eux",
      "apt-get clean",
      # Every home, not /home/packer: under OS Login the build user is named
      # after the builder's service account, so a hardcoded name would leave the
      # build identity's authorized_keys inside an image N hosts boot from.
      "rm -rf /var/lib/apt/lists/* /home/*/.ssh /root/.ssh /var/log/*.log",
      "truncate -s 0 /etc/machine-id",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # ── 9-14: what is actually IN this image, and whether it may ship ───────────
  #
  # Everything above installs; nothing above records. The fleet has been booting
  # an image whose contents were describable only by re-reading this file — and
  # this file lists what was ASKED for, not what apt resolved, which is a
  # different set the moment a transitive dependency moves. `node_major` sat at
  # 22 for ten months past its support window and nothing noticed, which is the
  # same shape one level up: an unstated version nobody was in a position to
  # check.
  #
  # So: an SBOM of the finished filesystem, a scan of that SBOM, and a gate that
  # refuses to produce the image when the scan finds something fixable at or
  # above the floor. The gate runs BEFORE the image is created, deliberately —
  # a blocking finding means no image exists at all, rather than an image that
  # exists and is documented as unusable, which is an image somebody pins.
  #
  # THE ORDER MATTERS AND IS NOT THE OBVIOUS ONE. The artifacts are downloaded
  # to the build workspace (12) BEFORE the failing check (14): a build that
  # aborts is exactly the build whose report someone needs to read, and a
  # provisioner that fails ends the run with everything still on a VM that is
  # then destroyed.
  #
  # This runs AFTER the cleanup above, so the SBOM describes the filesystem that
  # ships rather than one with build leftovers in it. Steps 9-12 are themselves
  # leftovers by that standard, and 13 removes them.

  # 9. Pinned scanners, checksum-verified. See the syft_/grype_ variables.
  #
  #    In /tmp, which the scan excludes, and NOT in /usr/local/bin. They never
  #    ship (step 13 deletes them), but from /usr/local/bin the scan catalogued
  #    its own tools: syft and grype were the only two carriers of the brotli
  #    finding whose expired exception blocked every build (#1688). Only these
  #    two binaries live there, and step 13 fails the build if either is still
  #    on the disk.
  provisioner "shell" {
    inline_shebang = "/bin/bash -e"
    inline = [
      "set -euxo pipefail",
      "cd /tmp",
      "curl -fsSL -o syft.tgz \"https://github.com/anchore/syft/releases/download/v${var.syft_version}/syft_${var.syft_version}_linux_amd64.tar.gz\"",
      "echo '${var.syft_sha256}  syft.tgz' | sha256sum -c -",
      "curl -fsSL -o grype.tgz \"https://github.com/anchore/grype/releases/download/v${var.grype_version}/grype_${var.grype_version}_linux_amd64.tar.gz\"",
      "echo '${var.grype_sha256}  grype.tgz' | sha256sum -c -",
      "tar xzf syft.tgz syft && tar xzf grype.tgz grype",
      "install -d -m 0755 /tmp/ci-scanners",
      "install -m 0755 syft grype /tmp/ci-scanners/",
      "rm -f syft grype syft.tgz grype.tgz",
      "/tmp/ci-scanners/syft version && /tmp/ci-scanners/grype version",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 10. The verdict script and its exception list, uploaded from this repo so the
  #     decision is reviewed in version control rather than typed into an inline
  #     block. Uploaded to /tmp as the SSH user; step 11 reads them as root.
  provisioner "file" {
    source      = "../scripts/ci/image-vuln-verdict.sh"
    destination = "/tmp/image-vuln-verdict.sh"
  }

  provisioner "file" {
    source      = "../docs/image-vuln-ignores.txt"
    destination = "/tmp/image-vuln-ignores.txt"
  }

  # The off-distro population this image is known to carry (#196). Uploaded
  # explicitly rather than left to the script's default, which resolves against a
  # repository root that does not exist on the build VM.
  provisioner "file" {
    source      = "../docs/image-vuln-offdistro.txt"
    destination = "/tmp/image-vuln-offdistro.txt"
  }

  # 11. SBOM, scan, verdict — recorded, not enforced. The enforcement is step 14,
  #     after the artifacts are safely off the VM and the scanners are gone.
  provisioner "shell" {
    inline_shebang = "/bin/bash -e"
    inline = [
      "set -euxo pipefail",
      "D=/tmp/ci-image-scan",
      "mkdir -p $D",
      "export PATH=/tmp/ci-scanners:$PATH",

      # The installed revision behind the pyjwt line in image-vuln-offdistro.txt:
      # Ubuntu fixed CVE-2026-102268 in 2.7.0-1ubuntu0.3, which grype cannot see
      # from the python metadata. This line in the build log is the evidence.
      "dpkg-query -W python3-jwt || echo 'python3-jwt is not installed'",

      # WHAT IS EXCLUDED, AND WHY IT IS NOT A LOOPHOLE.
      #
      # /proc, /sys, /dev and /run are kernel surfaces, not image content, and
      # cataloguing them wastes minutes for nothing.
      #
      # /opt/ci-cache and /opt/ci-images are excluded on a real judgement: they
      # are per-repository dependency content supplied by a consumer's warm
      # script, they are re-hydrated at boot from the pool's own snapshot (so
      # what is baked here is not what a host runs with), and nothing this build
      # can do would fix a finding in them. Cataloguing them would bury the host
      # baseline — the thing this gate exists to hold — under thousands of
      # entries the image owner cannot act on, which is precisely how a scan
      # becomes noise. The cache has its own controls: the seal in 6b, and
      # cache_master_is_hostile() at boot.
      #
      # /tmp is excluded because this scan is running out of it: its scratch tree
      # and the two scanner binaries, all deleted by step 13.
      "syft scan dir:/ -o spdx-json=$D/sbom.spdx.json -o syft-json=$D/sbom.syft.json --exclude './proc/**' --exclude './sys/**' --exclude './dev/**' --exclude './run/**' --exclude './tmp/**' --exclude './var/lib/docker/**' --exclude './opt/ci-cache/**' --exclude './opt/ci-images/**'",

      # The DB cache lands under /tmp, not under root's home, so step 12 removing
      # /tmp is enough to keep a 200MB vulnerability database out of the image.
      "export GRYPE_DB_CACHE_DIR=$D/db",

      # Fetch the database as its own retried step, before the scan.
      #
      # grype.anchore.io returned a bare EOF on 2 of the first 3 real image
      # builds (e50aab29, 44af5f30). Left to grype's implicit auto-update that
      # is a WARN followed, two seconds later, by `failed to load vulnerability
      # db: database does not exist` — a fatal error 25 minutes into a build,
      # for a network blip. Retrying here is not weakening the gate: a build
      # that cannot reach the feed still fails, it just no longer fails on the
      # first packet loss.
      "for attempt in 1 2 3 4 5; do if grype db update; then break; fi; if [ \"$attempt\" = 5 ]; then echo 'grype db update failed 5 times: the feed is unreachable, not flaky' >&2; exit 1; fi; sleep $((attempt * 15)); done",
      # Proof it is actually on disk. `db update` exits 0 when it decides no
      # update is needed, which on a cold cache whose listing fetch failed is
      # indistinguishable from success until the scan says otherwise.
      "grype db status",

      # The scan uses the database the retried step above proved is there,
      # rather than reaching for the network a second time.
      "export GRYPE_DB_AUTO_UPDATE=false",
      # No --fail-on here on purpose: grype decides what it FOUND, the verdict
      # script decides what BLOCKS. Keeping those apart is what makes the
      # blocking rule testable off a fixture (28 of them, run in CI) instead of
      # only observable during a forty-minute image build.
      "grype sbom:$D/sbom.syft.json -o json --file $D/grype.json",

      "rc=0",
      "bash /tmp/image-vuln-verdict.sh --report $D/grype.json --fail-on ${var.vuln_fail_on} --ignores /tmp/image-vuln-ignores.txt --offdistro-baseline /tmp/image-vuln-offdistro.txt > $D/verdict.txt 2>&1 || rc=$?",
      "echo $rc > $D/verdict.rc",
      "cat $D/verdict.txt",
      "rm -rf $D/db",

      # The SBOM ships INSIDE the image as well as out to the build. A running
      # host that turns out to be affected by something disclosed next month is
      # then answerable on the box — `image_version` alone tells an operator
      # which build it was, not what is in it, and the build workspace is gone.
      "install -d -m 0755 /opt/ci-image-sbom",
      "install -m 0644 $D/sbom.spdx.json /opt/ci-image-sbom/sbom.spdx.json",
      "install -m 0644 $D/verdict.txt /opt/ci-image-sbom/verdict.txt",
      # Step 14 reads this one. It has to survive step 13 deleting /tmp, and a
      # missing file there is treated as a failure rather than as a pass.
      "install -m 0644 $D/verdict.rc /opt/ci-image-sbom/verdict.rc",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 12. Retrieve the artifacts BEFORE anything can fail. `../image-scan/` is
  #     relative to packer's working directory (packer/), so this lands in the
  #     Cloud Build workspace root, where the publish step picks it up.
  provisioner "file" {
    direction   = "download"
    source      = "/tmp/ci-image-scan/"
    destination = "../image-scan/"
  }

  # 13. Un-ship the scanners, and prove it. They were installed after the cleanup, so
  #     without this the image carries syft, grype and the scan's scratch tree —
  #     two root-owned binaries that nothing at runtime needs and that would
  #     themselves age out of support unnoticed.
  provisioner "shell" {
    inline = [
      "set -eux",
      "rm -rf /tmp/ci-scanners",
      "rm -rf /tmp/ci-image-scan /tmp/image-vuln-verdict.sh /tmp/image-vuln-ignores.txt /tmp/image-vuln-offdistro.txt",
      # The scan does not see these two, so nothing else would notice one left
      # behind. Any syft or grype file on the root disk means no image.
      "left=$(find / -xdev -type f '(' -name syft -o -name grype ')')",
      "if [ -n \"$left\" ]; then echo \"a scanner is still in the image: $left\" >&2; exit 1; fi",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }

  # 14. Now fail, if the verdict said to.
  #
  #     A separate provisioner from the scan itself so that the two things it
  #     depends on — the artifacts being downloaded, the scanners being removed —
  #     have already happened. Reading a recorded exit code rather than re-running
  #     the decision keeps there being exactly one verdict per build.
  provisioner "shell" {
    inline = [
      "set -eux",
      # /opt/ci-image-sbom/verdict.txt, not the deleted scratch copy: 13 removed
      # /tmp, and the verdict is worth printing again next to the failure rather
      # than making somebody scroll a forty-minute log.
      "rc=$(cat /opt/ci-image-sbom/verdict.rc 2>/dev/null || echo 9)",
      "if [ \"$rc\" != 0 ]; then echo '=== image vulnerability verdict: BLOCKING ==='; cat /opt/ci-image-sbom/verdict.txt; echo \"No image will be created. Fix the finding, or add a dated line to docs/image-vuln-ignores.txt. A VULN3 line is an off-distro finding this image has not carried before: review it, then add the pair to docs/image-vuln-offdistro.txt.\"; exit 1; fi",
      "echo 'image vulnerability verdict: clear'",
    ]
    execute_command = "sudo -E bash -c '{{ .Vars }} {{ .Path }}'"
  }
}
