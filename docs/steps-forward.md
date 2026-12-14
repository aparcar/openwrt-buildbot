# Steps forward: OpenWrt build and distribution flow

Status: proposal, 2026-12-14

## Summary

The proposal: build on untrusted, disposable workers; sign on an isolated signer; store everything once in an S3 origin; publish a release atomically by flipping one small pointer; serve it through a CDN plus volunteer mirrors. Each step follows a published standard, so no part depends on OpenWrt-specific tooling.

Goals:

- **Integrity:** a downloaded file is verifiably the one the build produced (sha256sums, signatures, SLSA provenance).
- **Atomicity:** clients never see a half-updated target or package feed.
- **Scale:** workers anywhere, with no inbound ports, no rsync accounts and no shared secrets beyond their own identity.
- **Cost:** upload only what changed (checksum diff) and serve hot files from the CDN edge.
- **Incremental rollout:** every phase runs next to the current rsync flow until it has proven itself.

## Current setup

Today two Buildbot masters push artifacts with rsync. They decide what to transfer by diffing sha256sums, which is the right core idea and is kept. Based on [openwrt/buildbot](https://github.com/openwrt/buildbot) at commit 7320859.

| Area | How it works today | Limitation |
| --- | --- | --- |
| phase1 (targets) | One builder per target/subtarget compiles images, SDK, imagebuilder and kmods | A finished target is pushed straight to the public tree |
| phase2 (packages) | One builder per architecture builds feeds with the SDK, which it fetches from phase1 over rsync | Depends on rsync read access to the download server |
| Workers | buildbot-worker containers connect to the master over PB (ports 9989/9990, optional TLS) with a name and password from config.ini | Shared passwords; locks (`ul_lock`, `dl_lock`) and `tag_only` are configured per worker by hand |
| Signing | Worker tars up sha256sums and indexes, the master signs them (`signall.sh`: usign, GPG, apk), the worker unpacks the result | Keys sit on the master, which also talks to every worker |
| Upload | `sha2rsync.pl` diffs remote vs local sha256sums; rsync with `--delay-updates` uploads, then a second rsync prunes | Atomic per directory only; needs an rsync daemon and a password per worker |
| Sources | `dl/` archives newer than `.config` go to the sources server with `--size-only` | No checksum check on the server side |
| Distribution | Download server plus mirrors that copy it with rsync (outside this repo) | Mirrors may serve a mixed state while a sync runs |

The S3 upload in branch `claude/sharp-cray-49ic4j` already adds a checksum-based S3 copy next to rsync. It is step 1 of the migration below.

## Proposed architecture

Four trust zones: workers (untrusted), master and staging (internal), signer (isolated, holds keys), releases and CDN (public, read-only).

```mermaid
flowchart TB
  git["Git and triggers<br/>openwrt.git commits, tags"] --> master["Buildbot master<br/>schedules phase1/phase2, issues scoped S3 credentials"]
  master -- "job + scoped credentials" --> workers["Workers<br/>fresh container per build, mTLS, dial out only"]
  sources["Sources bucket and CDN<br/>dl/ tarballs, checked by PKG_HASH"] -- "fetch sources" --> workers
  workers -- "upload diff" --> staging["S3 staging<br/>unsigned output per build ID, 7-day expiry"]
  master -- "sign build ID" --> signer["Signer (HSM)<br/>re-hashes staging, signs usign/GPG/apk/SLSA"]
  staging --> publisher["Publisher<br/>copies to immutable prefix, flips current, purges CDN"]
  signer -- "signatures" --> publisher
  publisher -- "flip current" --> releases[("S3 releases (origin)<br/>immutable build prefixes + current pointer")]
  releases -- "origin pull" --> cdn["CDN<br/>multi-CDN, origin shield"]
  releases --> mirrors["Mirrors<br/>sync on change event, Metalink redirector"]
  cdn -- "HTTPS downloads" --> users["Users and devices<br/>opkg/apk, sysupgrade, firmware selector"]
  mirrors --> users
```

Only the publisher makes a build public, by flipping one pointer.

Workers upload diffs into staging. The signer checks and signs them, and the publisher copies the result to an immutable prefix and flips the `current` pointer. CDN and mirrors only ever read from the releases bucket.

## Build flow

Every build writes to a private staging prefix. Nothing becomes public until the signer has checked it and the publisher has flipped the pointer.

1. **Trigger.** A commit or tag on openwrt.git, a forced build, or the phase1 completion event for phase2. The master records commit, branch, target and config seed as the build's inputs.
2. **Fetch inputs.** The worker clones the tree and pulls source tarballs through the sources CDN. Each tarball is verified against its `PKG_HASH`, so the cache is untrusted by design.
3. **Build.** Runs in a fresh container from a pinned image digest, with `SOURCE_DATE_EPOCH` set from the commit time. ccache and `dl/` are the only state kept between builds.
4. **Checksum and record.** `make checksum` writes sha256sums. The worker also writes an SBOM (SPDX or CycloneDX) and a build record: image digest, commit, config, worker ID and start/end times.
5. **Upload to staging.** `s3sync.py` sends changed files to `s3://staging/<build-id>/…`, comparing against the sha256sums of the live release. Unchanged files are copied server-side (S3 CopyObject) and never leave the worker.
6. **Sign.** The signer service is told the build ID. It recomputes the hashes of the staged objects, compares them with sha256sums, then signs: usign, GPG and apk index signatures, plus a SLSA provenance statement over the whole set. Keys never reach the worker or the master.
7. **Verify.** An optional second worker rebuilds the same inputs and compares hashes (reproducibility check). It is required for tagged releases.
8. **Publish.** The publisher copies the staged tree to an immutable, build-ID-named prefix and then replaces one small pointer object (section Artifact storage). It purges only the CDN paths that changed.
9. **Mirror and announce.** It publishes a change event (webhook) with the new manifest. Mirrors and caches pull only the files listed in it.
10. **Clean up.** Staging is removed after 7 days, and old snapshot builds after a set number of generations (section Operations).

phase2 follows the same steps per architecture. It reads its SDK from the published phase1 pointer instead of over rsync, so phase2 always builds against a signed SDK.

## Distributed workers

Workers are treated as untrusted. They can build and upload to staging, nothing more. Their output is checked by the signer, and for releases by a second rebuild. That makes donated or community machines safe to use.

**Identity and transport**

- Each worker gets a client certificate (X.509, RFC 5280) from a small internal CA instead of a shared password. The master accepts PB connections only over TLS 1.3 (RFC 8446) with mutual authentication. The existing `BUILDWORKER_TLS` option is the starting point.
- Workers only dial out, to the master and the S3 endpoint, so they work behind NAT with no inbound ports.
- Revoking a worker means revoking its certificate. No other worker needs a new secret.

**Storage credentials**

- No long-lived S3 keys on workers. For each build the master issues credentials limited to `s3://staging/<build-id>/*`, write-only and valid for a few hours (AWS STS AssumeRole, or presigned URLs on backends without STS).
- Workers never get delete rights on the release bucket. Pruning is done by the publisher.

**Isolation**

- One build per fresh container from an image pinned by OCI digest. The image is built in CI and signed.
- Network during the build is limited to the sources CDN and the git mirror. This also catches packages that download outside `dl/`.
- ccache and `dl/` are worker-local caches, never trusted inputs: `dl/` is re-verified by `PKG_HASH`.

**Scheduling**

| Worker class | Runs | Requirements |
| --- | --- | --- |
| Core (project-owned) | Tagged releases, reproducibility rebuilds | Project hardware or project cloud account |
| Community | Snapshots for main and stable branches | Signed image, certificate, enough disk and cores |
| Burst (cloud, ephemeral) | Backlog peaks, release candidates | Started by autoscaling on queue length, removed after the build |

- Keep the current per-worker properties (`tag_only`, `ul_lock`/`dl_lock`) as worker labels; the scheduler matches builder needs to labels.
- Bandwidth locks matter less with S3: uploads are diffs and go to an object store that handles parallel writes. They can stay as a per-site rate limit.

## Artifact storage and atomic publishing

S3 has no directory rename. Atomicity therefore comes from immutable build prefixes plus one small pointer object that is replaced in a single PUT. That replaces rsync's `--delay-updates`.

**Buckets**

| Bucket | Content | Who writes | Retention |
| --- | --- | --- | --- |
| `staging` | Unsigned build output per build ID | Workers (scoped, short-lived credentials) | 7 days (lifecycle rule) |
| `releases` | Signed, immutable build trees and the pointer objects | Publisher only | Tagged releases forever; snapshots per generation count |
| `sources` | Source tarballs by file name | Workers (put-if-absent) | Forever |
| `logs` | Build logs, faillogs, SBOMs, provenance | Master, signer | 90 days for snapshots, forever for releases |

**Layout and pointer**

```
releases/
  24.10.5/targets/mediatek/filogic/b-8f3c21/   immutable: images, kmods, sha256sums, *.sig
  24.10.5/targets/mediatek/filogic/current      pointer: {"build": "b-8f3c21", "sha256sums": "<sha256>"}
  snapshots/targets/x86/64/b-91a0e7/
  snapshots/targets/x86/64/current
```

- The public URL stays as today (`/releases/24.10.5/targets/mediatek/filogic/sha256sums`). The CDN or a small edge function resolves it through `current` to the build prefix, so clients and opkg/apk see no change.
- Publishing = writing `current`. Rollback = writing the previous build ID back.
- Unchanged files are not uploaded again: the publisher uses server-side CopyObject from the previous build prefix, or the `current` manifest lists the previous prefix for those files.
- The `packages -> ../packages-XX.YY` symlink becomes a pointer of the same kind.

**Object conventions**

- Each object carries its SHA-256 as metadata and, where the backend supports it, as an S3 additional checksum (`x-amz-checksum-sha256`), which the server verifies on upload.
- `Content-Type` set per file type; `Content-Digest` (RFC 9530) returned by the edge for verified downloads.
- Versioning on the `releases` bucket and Object Lock (WORM) for tagged releases, so a leaked publisher key cannot rewrite a release.

## CDN and mirrors

Build-prefixed objects never change, so the CDN may cache them forever. Only pointers and index files need short lifetimes. That split keeps the hit rate high and purges small.

**Cache rules (RFC 9111)**

| Path | Cache-Control | Why |
| --- | --- | --- |
| Files under a build prefix (images, .apk, .ipk, kmods) | `public, max-age=31536000, immutable` (RFC 8246) | Content never changes under that name |
| `current` pointers, `sha256sums`, `Packages*`, `packages.adb`, `index.json`, `profiles.json`, signatures | `public, max-age=60, stale-while-revalidate=300, stale-if-error=86400` (RFC 5861) | Change on every publish; must be fresh but survive origin outages |
| Directory listings | `public, max-age=300` | Generated at the edge from the manifest; nobody depends on them for correctness |
| Source tarballs | `public, max-age=31536000, immutable` | Names include the version; hash checked by `PKG_HASH` |

- Strong `ETag` set to the SHA-256, so `If-None-Match` revalidation is cheap for package managers.
- `Range` requests enabled for images and the SDK (resumable downloads, RFC 9110).
- After a publish, purge only the paths of the pointer and index files that changed (purge by surrogate key/tag per target), never the whole tree.

**Multi-CDN and origin**

- The origin is the S3 bucket behind an origin shield, so a new release hits the bucket once per region, not once per edge.
- Two CDNs behind DNS steering (or one CDN plus the existing download server) remove the single point of failure. Both read the same origin.
- downloads.openwrt.org stays the canonical name; CDN hostnames are never baked into firmware.

**Mirrors**

- Mirrors keep working with rsync from a read-only rsync endpoint, but sync in two passes: data first, then pointers and indexes. Better: they follow the change event and fetch only the files in the published manifest.
- A mirror list with health checks (freshness from each mirror's `current` pointer) feeds a redirector that serves Metalink/HTTP (RFC 6249) `Link: rel=duplicate` headers plus `Digest`/`Content-Digest`. Clients that support it pick the nearest fresh mirror and verify the hash.
- Outdated mirrors are dropped from the redirector automatically, never served to clients.

## Signing and supply chain

Signing moves off the Buildbot master into a separate signer with no inbound path from workers. The target is SLSA Build Level 3 for snapshots. Tagged releases add a reproducibility check on top.

- **Signer.** A small service, reachable only by the master, that reads staged objects from S3 and writes signatures to staging. Keys live in an HSM or hardware token via PKCS#11 (the comment in phase1 about the "nk3 dongle" already points there). Release keys stay offline and sign the release key list only.
- **What gets signed.** Unchanged: usign and GPG signatures over `sha256sums` and `Packages`, apk signatures over `packages.adb`. New: an in-toto attestation with a SLSA v1.0 provenance predicate that names the commit, config seed, builder image digest and every output hash.
- **Verify before signing.** The signer recomputes each staged object's hash and compares it with `sha256sums`. A mismatch stops the build. The worker's own sha256sums is never trusted blindly.
- **SBOM.** One SPDX 2.3 (ISO/IEC 5962) or CycloneDX document per target and per package feed, generated from the build's package metadata, stored next to the images and signed with them.
- **Reproducibility.** Builds already honour `SOURCE_DATE_EPOCH`. A second, independent worker rebuilds tagged releases. Differences block the release and are reported, using the tooling of the Reproducible Builds project (diffoscope).
- **Key rotation and transparency.** Publish key fingerprints and rotations in the git repo and on the website. Optionally record signatures in a public transparency log (Sigstore Rekor), so a misused key becomes visible.
- **Client side.** opkg/apk keep verifying index signatures as today. Advanced users and the firmware selector can additionally check the provenance.

## Operations

Every component exports metrics in OpenMetrics (Prometheus) format and logs in a structured form. Alerts fire on symptoms users would notice: stale releases, failed publishes, mirror lag.

| Signal | Source | Alert when |
| --- | --- | --- |
| Age of `current` per target/arch | Publisher, edge | A snapshot is older than its schedule allows |
| Build success rate and queue length | Buildbot master | A target fails 3 times in a row, or the queue grows for 6 hours |
| Upload volume per build (diff size) | `s3sync.py` summary line | A build uploads everything unexpectedly (broken diff) |
| Signer rejections | Signer | Any hash mismatch between staging and sha256sums |
| CDN hit rate and origin egress | CDN logs | Hit rate drops after a publish (purge too wide) |
| Mirror freshness | Redirector health check | A mirror lags more than 24 hours |
| Reproducibility diff | Rebuild worker | Any difference on a tagged release |

**Failure handling**

- A failed upload or signing step leaves `current` untouched; the next build retries. No manual cleanup.
- A bad publish is rolled back by writing the previous build ID into `current` and purging that pointer.
- When the master is down, workers stop at the next step boundary. Staging data expires on its own.

**Retention**

- Snapshots: keep the last N build prefixes per target (for rollback and bisecting), delete older ones with a lifecycle job run by the publisher.
- Releases: kept forever under Object Lock. A version's end of life moves it to cheaper storage, not out of the bucket.

## Migration plan

The migration runs in five phases. Each phase keeps rsync as the fallback until its gate is met, so any phase can be rolled back by turning the S3 steps off.

```mermaid
flowchart TB
  p0["Phase 0 (available now): S3 copy next to rsync<br/>s3sync.py uploads after rsync, warn-only"]
  p1["Phase 1: Snapshots via CDN<br/>build prefixes, current pointers, cache rules"]
  p2["Phase 2: Trusted pipeline<br/>worker certificates, scoped credentials, HSM signer"]
  p3["Phase 3: Releases on S3<br/>Object Lock, SLSA provenance, SBOMs, reproducible rebuild"]
  p4["Phase 4: Retire rsync<br/>remove rsync uploads; mirrors follow change events"]
  p0 -- "Gate: s3list matches rsynclist, no S3 warnings" --> p1
  p1 -- "Gate: no hash mismatches, CDN hit rate holds" --> p2
  p2 -- "Gate: no shared secrets on workers or master" --> p3
  p3 -- "Gate: a point release published from S3 and verified by a rebuild" --> p4
```

rsync is retired only after S3 has published a full release.

No dates are set yet. Open questions: which S3 backend and CDN provider (cost, sponsorship), and whether mirror operators accept change events or stay on plain rsync.

## Standards referenced

| Standard | Used for |
| --- | --- |
| [RFC 9110](https://www.rfc-editor.org/rfc/rfc9110) HTTP Semantics | Range requests, ETag, conditional requests |
| [RFC 9111](https://www.rfc-editor.org/rfc/rfc9111) HTTP Caching | CDN cache rules |
| [RFC 8246](https://www.rfc-editor.org/rfc/rfc8246) Immutable Cache-Control | Build-prefixed objects |
| [RFC 5861](https://www.rfc-editor.org/rfc/rfc5861) stale-while-revalidate / stale-if-error | Pointers and indexes during origin outages |
| [RFC 9530](https://www.rfc-editor.org/rfc/rfc9530) Digest Fields | `Content-Digest` on downloads |
| [RFC 6249](https://www.rfc-editor.org/rfc/rfc6249) Metalink/HTTP | Mirror redirector |
| [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446) TLS 1.3 | Worker to master, worker to S3 |
| [RFC 5280](https://www.rfc-editor.org/rfc/rfc5280) X.509 PKI | Worker certificates, revocation |
| [Amazon S3 API](https://docs.aws.amazon.com/AmazonS3/latest/API/Welcome.html) (incl. additional checksums, Object Lock, STS) | Object storage; also served by Garage, MinIO, Ceph RGW, R2 |
| [OCI Image Spec](https://github.com/opencontainers/image-spec) | Pinned worker images by digest |
| [SLSA v1.0](https://slsa.dev/spec/v1.0/) | Build provenance, Build L3 target |
| [in-toto Attestation Framework](https://github.com/in-toto/attestation) | Envelope for provenance |
| [SPDX 2.3](https://spdx.github.io/spdx-spec/v2.3/) (ISO/IEC 5962:2021) or [CycloneDX](https://cyclonedx.org/specification/overview/) (ECMA-424) | SBOM per target and feed |
| [SOURCE\_DATE\_EPOCH](https://reproducible-builds.org/specs/source-date-epoch/) | Reproducible timestamps |
| [OASIS PKCS #11](https://docs.oasis-open.org/pkcs11/pkcs11-spec/v3.1/pkcs11-spec-v3.1.html) | HSM / token access for signing keys |
| [OpenMetrics](https://prometheus.io/docs/specs/om/open_metrics_spec/) | Metrics from all components |

The standards are cited from their specifications; this proposal has not been checked against current OpenWrt infrastructure contracts (CDN provider, mirror agreements).
