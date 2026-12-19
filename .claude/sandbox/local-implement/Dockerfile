# local-implement sandbox image. Built by `local-implement --build`, which copies this directory into a
# temporary build context and adds stage/bin (fresh copies of repo-gate, mutation-probe, vet-diff, java-select and the
# redos-scan sibling vet-diff resolves) and stage/rules (rules/*.md). Nothing in stage/ lives in the repo.
FROM debian:stable-slim@sha256:a64d9dbf633e2a2503afac76be521dc25d9b5765150b30d31a3914d4ae969cab

ARG NODE_VERSION=22.19.0
ARG PNPM_VERSION=10.15.1
ARG CLAUDE_VERSION=2.1.330
ARG TERRAFORM_VERSION=1.9.0
ARG TEMURIN_TAG=jdk-21.0.8%2B9
ARG TEMURIN_VERSION=21.0.8_9
# A second JDK for Gradle's Java toolchains: 22 repos set `languageVersion = 25`, and the sandbox stages that run the
# build are offline, so toolchain auto-provisioning can never fetch it. JDK 21 stays JAVA_HOME (the Gradle daemon JVM);
# this one is only found by Gradle's toolchain auto-detection (see the install comment below).
ARG TEMURIN25_TAG=jdk-25.0.5.1%2B2
ARG TEMURIN25_VERSION=25.0.5.1_2
# Pinned digests of what the pinned versions download (L5). Node: SHASUMS256.txt of v22.19.0. Terraform: the
# terraform_1.9.0_SHA256SUMS file. npm: `npm view <pkg>@<version> dist.integrity`. A version bump changes all of
# them; the build fails on a mismatch instead of installing an unverified binary. (The JDK digest comes from the
# release's own .sha256.txt below.) claude-code's platform sub-package is resolved by npm at the exact version
# the pinned package.json names; only the two top-level tarballs can be pinned without a lockfile.
ARG NODE_SHA256_ARM64=0b2d9f564b6594222a62c82e1df2efe119dd4a4aff29644f4dd325bf360b6bcc
ARG NODE_SHA256_X64=c0649af18e6a24f6fe5535a3e86b341dd49a8e71117c8b68bde973ef834f16f2
ARG TERRAFORM_SHA256_ARM64=f5c0a49b482c008a6afd2248c08ca919e599c1154a850ff94809f4a85c86eb3b
ARG TERRAFORM_SHA256_AMD64=ab1358e73a81096bbe04201ef403a32e0765c5f6e360692d170d32d0889a4871
# yq (mikefarah): some repos' tests (t2) skip or fail without it, so a gate there is unverifiable. The digests are the SHA-256 column of the release's own
# `checksums` file (and were recomputed from the downloaded binaries).
ARG YQ_VERSION=v4.54.3
ARG YQ_SHA256_ARM64=89f69310b61b68d1245065a1241d1fc843f7a36cd6103ffd77ad987613bd1b67
ARG YQ_SHA256_AMD64=129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973
ARG PNPM_INTEGRITY=sha512-NOU4wym1VTAUyo6PRTWZf5YYCh0PYUM5NXRJk1NQ2STiL4YUaCGRJk7DPRRirCFWGv+X9rsYBlNRwWLH6PbeZw==
ARG CLAUDE_INTEGRITY=sha512-KQMl6kixLMGHRCDUhkUPebuBhw13MpxlH3+17QzHQx40FNVd1z3uFKUSqQXB5zF9vLQGcpoC/8wWe5R35lsWvQ==

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git ripgrep unzip xz-utils tini python3 jq procps \
 && rm -rf /var/lib/apt/lists/*

# Temurin 21 (JAVA_HOME, /opt/java), Temurin 25 (/usr/lib/jvm/temurin-25), Node, Terraform: pinned versions, one
# architecture switch. JDK 25 sits in /usr/lib/jvm because Gradle's Linux toolchain auto-detection scans the
# subdirectories of /usr/lib/jvm in every Gradle invocation (no env var, property or per-stage setting needed, so
# stages A, B, D and G all find it alike). It is not on PATH and not JAVA_HOME.
RUN set -eux; \
    deb_arch="$(dpkg --print-architecture)"; \
    case "$deb_arch" in \
      arm64) node_arch=arm64; jdk_arch=aarch64; tf_arch=arm64; node_sha="$NODE_SHA256_ARM64"; tf_sha="$TERRAFORM_SHA256_ARM64"; yq_sha="$YQ_SHA256_ARM64" ;; \
      amd64) node_arch=x64;   jdk_arch=x64;     tf_arch=amd64; node_sha="$NODE_SHA256_X64";   tf_sha="$TERRAFORM_SHA256_AMD64"; yq_sha="$YQ_SHA256_AMD64" ;; \
      *) echo "unsupported architecture: $deb_arch" >&2; exit 1 ;; \
    esac; \
    jdk_file="OpenJDK21U-jdk_${jdk_arch}_linux_hotspot_${TEMURIN_VERSION}.tar.gz"; \
    jdk_url="https://github.com/adoptium/temurin21-binaries/releases/download/${TEMURIN_TAG}/${jdk_file}"; \
    curl -fsSLo "/tmp/${jdk_file}" "$jdk_url"; \
    curl -fsSL "${jdk_url}.sha256.txt" | awk '{print $1 "  /tmp/'"${jdk_file}"'"}' | sha256sum -c -; \
    mkdir -p /opt/java; tar -xzf "/tmp/${jdk_file}" -C /opt/java --strip-components=1; rm -f "/tmp/${jdk_file}"; \
    jdk25_file="OpenJDK25U-jdk_${jdk_arch}_linux_hotspot_${TEMURIN25_VERSION}.tar.gz"; \
    jdk25_url="https://github.com/adoptium/temurin25-binaries/releases/download/${TEMURIN25_TAG}/${jdk25_file}"; \
    curl -fsSLo "/tmp/${jdk25_file}" "$jdk25_url"; \
    curl -fsSL "${jdk25_url}.sha256.txt" | awk '{print $1 "  /tmp/'"${jdk25_file}"'"}' | sha256sum -c -; \
    mkdir -p /usr/lib/jvm/temurin-25; tar -xzf "/tmp/${jdk25_file}" -C /usr/lib/jvm/temurin-25 --strip-components=1; rm -f "/tmp/${jdk25_file}"; \
    test -x /usr/lib/jvm/temurin-25/bin/javac; \
    curl -fsSLo /tmp/node.tar.xz "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${node_arch}.tar.xz"; \
    echo "${node_sha}  /tmp/node.tar.xz" | sha256sum -c -; \
    tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1; rm -f /tmp/node.tar.xz; \
    curl -fsSLo /tmp/tf.zip "https://releases.hashicorp.com/terraform/${TERRAFORM_VERSION}/terraform_${TERRAFORM_VERSION}_linux_${tf_arch}.zip"; \
    echo "${tf_sha}  /tmp/tf.zip" | sha256sum -c -; \
    unzip -q /tmp/tf.zip -d /usr/local/bin; rm -f /tmp/tf.zip; \
    curl -fsSLo /tmp/yq "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_${tf_arch}"; \
    echo "${yq_sha}  /tmp/yq" | sha256sum -c -; \
    install -m 0755 /tmp/yq /usr/local/bin/yq; rm -f /tmp/yq

# pnpm and claude-code: fetch the exact tarballs, compare their sha512 integrity with the pinned value, install from
# the verified files.
RUN set -eux; \
    mkdir /tmp/npmpkg; cd /tmp/npmpkg; \
    npm pack "pnpm@${PNPM_VERSION}" "@anthropic-ai/claude-code@${CLAUDE_VERSION}" >/dev/null; \
    integrity() { node -e 'const c=require("crypto"),f=require("fs");process.stdout.write("sha512-"+c.createHash("sha512").update(f.readFileSync(process.argv[1])).digest("base64"))' "$1"; }; \
    test "$(integrity "pnpm-${PNPM_VERSION}.tgz")" = "${PNPM_INTEGRITY}"; \
    test "$(integrity "anthropic-ai-claude-code-${CLAUDE_VERSION}.tgz")" = "${CLAUDE_INTEGRITY}"; \
    npm install -g "./pnpm-${PNPM_VERSION}.tgz" "./anthropic-ai-claude-code-${CLAUDE_VERSION}.tgz"; \
    cd /; rm -rf /tmp/npmpkg; npm cache clean --force

# impl runs the model; gate runs the gates. Mount points exist so a --read-only root can mount volumes on them.
# /home/impl is 1777 because the tmpfs mounted over it inherits its mode and both users use it as HOME.
# /work, /cache and /in are 1777 for the same reason (M5): a fresh named volume takes the mode and owner of its mount
# point in the image, and under --cap-drop ALL neither stage user can chown or chmod it afterwards, so a 0755
# root-owned mount point left impl (1000) and gate (1001) unable to write. 1777 over a shared group: it needs no
# group membership or umask (files a user creates are 0644 under the default umask, so a setgid 2775 directory would
# not let the other user write them either), and the sticky bit stops one stage user deleting or renaming the
# other's top-level entries. What is nested below is owned by whoever created it, so the code that fills a volume
# (L1b) must create the tree as the user that will write it. `--probe p0` creates a file in /work and /cache as
# each stage user. L1b adds /base (the baseline snapshot), /scratch (a per-stage scratch volume: the baseline-gate copy,
# the stage D diff copy, patches in) and /cachesrc (the shared cache, read-only, while a stage's own copy is made), with
# the same mode for the same reason.
RUN useradd -m -u 1000 impl && useradd -m -u 1001 gate \
 && mkdir -p /work /cache /in /base /scratch /cachesrc /run/li /opt/claude/bin /opt/claude/rules /opt/claude/gradle \
 && chmod 1777 /work /cache /in /base /scratch /cachesrc /home/impl

COPY mproxy.py pproxy.py /opt/claude/
COPY prefetch.gradle /opt/claude/gradle/prefetch.gradle
COPY stage/bin/ /opt/claude/bin/
COPY stage/rules/ /opt/claude/rules/
# The offline stub goes in after stage/bin so it always wins (and `--build` refuses a stage/bin/ca-token).
COPY --chmod=0755 ca-token /opt/claude/bin/ca-token
COPY --chmod=0755 start.sh /usr/local/bin/start.sh
RUN chmod -R a+rX /opt/claude && chmod 0755 /opt/claude/bin/*

ENV JAVA_HOME=/opt/java \
    PATH=/opt/java/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    LANG=C.UTF-8 \
    REPO_GATE_CA_TOKEN=/opt/claude/bin/ca-token
ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/start.sh"]
