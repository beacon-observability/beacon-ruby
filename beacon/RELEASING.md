# Beacon Ruby Source Releases

Beacon Ruby versions identify independent source snapshots. The initial version is
`v1.0.0`. Individual `opentelemetry-*` gems retain their upstream identities and
versions. This process publishes to GitHub Releases, not RubyGems. The archived
upstream publishing workflows are reference material and must remain disabled.

The v1.1.0 source release additionally distributes the independently versioned
`beacon-security-0.1.0.gem` as a GitHub asset. Its name and version are distinct
from the Beacon source version; this does not authorize RubyGems publication.
Security CI is Beacon-owned and does not enable archived upstream publishers.

The v1.2.0 source release also distributes `beacon-profiling-0.1.0.gem`.
Build both gems from the committed source archive, include them in the checksums,
and validate profiling installation and the local DataKit receiver path. Release
titles contain only the version tag, such as `v1.2.0`. After publication, submit a
bilingual documentation update to `beacon-docs` through a PR.

The v1.2.1 target updates the profiling gem to `0.1.1` while Security remains
`0.1.0`. Keep component versions distinct from the source snapshot version.

For v1.3.4, verify the v1.3.3 Security 0.4.2 and profiling 0.1.2 gems
against the published checksums and compare their packaged files with the
committed archive. Reuse both unchanged gems and include them in the checksums
and assets. Run the [database monitoring checks](DBM.md#verification) and
record driver and server versions, exported aliases and SQL comments. Keep AWS SDK
stub results separate from live database checks and the trace
Collector check. Record any gaps in live receiver validation.

## Release note layout

- Keep the GitHub Release title to `vX.Y.Z`; do not repeat the project/version
  as an H1 in the body.
- Use `Changes`, `Upgrade`, `Distribution`, and `Validation` H2 sections,
  omitting sections that do not apply. Prefer short bullets and a small table
  for breaking field migrations.
- Keep each paragraph and list item on one physical line. Do not manually
  hard-wrap prose for an 80-column editor: GitHub Release rendering can turn
  those breaks into fragmented lines.
- Keep consumer changes, defaults, rollback versions, component versions, and
  validated scope explicit. Link full commit/digest values, implementation
  history, and detailed validation receipts instead of embedding long blocks.
- Review the rendered GitHub page after editing. Preserve published tags and
  assets when changing release text.

## Prepare and Validate

1. Start from a clean downstream branch containing the reviewed upstream baseline.
   Keep source provenance, licenses, required notices, and Beacon-specific changes
   traceable. Review all changes since the previous Beacon release.
2. Update the English source installation guide and versioned release notes with
   the actual artifact scope, dependency pins, validated environments, limitations,
   and rollback procedure. Source availability is not a complete support claim.
3. Run the repository checks and the selected component tests described in the
   [acceptance record](validation/README.md). Validate the actual receiver path.
4. Commit the release documentation and record its full commit. Build from that
   commit, not from a worktree containing uncommitted files.

## Build Immutable Source Artifacts

Run from the repository root, using a new output directory outside the source tree:

```sh
beacon_release_version=1.3.4
beacon_release_commit=$(git rev-parse HEAD)
beacon_release_dir=../beacon-ruby-release-${beacon_release_version}
mkdir "$beacon_release_dir"
git archive --format=tar --prefix="beacon-ruby-${beacon_release_version}/" "$beacon_release_commit" |
  gzip -n > "$beacon_release_dir/beacon-ruby-${beacon_release_version}-source.tar.gz"
```

For a release changing Security, build its gem from the extracted committed
source and add the tested gem to `SHA256SUMS` and the Release assets. Include the
Security specification commit, schema/fingerprint versions and gem version in
provenance. Run Security tests, its Collector harness and isolated gem acceptance.

Create `SOURCE.txt` in the output directory with the product version, exact source
commit, intended tag, official upstream repository, adopted upstream tag and full
commit, and paths to the dependency lock and acceptance record. Generate checksums
for the archive and provenance file, including both gems:

```sh
(cd "$beacon_release_dir" && sha256sum "beacon-ruby-${beacon_release_version}-source.tar.gz" SOURCE.txt beacon-security-0.4.2.gem beacon-profiling-0.1.2.gem > SHA256SUMS)
(cd "$beacon_release_dir" && sha256sum -c SHA256SUMS)
```

Extract the archive into a clean directory. Compare its files with the release
commit, verify that licenses and the validation lockfile are present, and confirm
that active upstream workflows, local caches, credentials, and build output are
absent. Install the locked smoke-check dependencies and run the Collector check
from the extracted source. Build and inspect the selected component gems from that
archive if those components are part of the acceptance scope. Keep the tested
artifacts unchanged for upload.

## Publish and Verify

Confirm write access to `beacon-observability/beacon-ruby`. Create an annotated
version tag at the validated source commit, and push the downstream branch and that
specific tag. Do not use `git push --tags`: the clone also contains upstream tags.
Never move a published Beacon tag or replace published artifacts under the same
version; use a new release version for fixes.

Create a draft GitHub Release with the English versioned release notes. Upload the
tested source archive, both verified gems, `SOURCE.txt`, and `SHA256SUMS`. Verify the draft's tag,
target commit, asset names, sizes, and digests, then publish the release. No
RubyGems credentials or upstream publishing identity are needed for this source
release process.

After publication, download all release assets from the public release and verify
`SHA256SUMS` again. Run acceptance from the downloaded archive, confirm that
version-pinned documentation is publicly accessible, and submit any affected
bilingual guide updates to [Beacon Docs](https://github.com/beacon-observability/docs).
The release record is authoritative for the published artifact scope.

Publication of a Beacon gem on RubyGems requires a separate package identity, confirmed
RubyGems ownership and publication permission, clean artifact installation,
versioned application configuration, and validation of its declared runtime and
instrumentation support. A source release does not imply that this work is complete.

## v1.3.0 Security migration

The source snapshot distributes Security 0.2.0 (SIEM v1 output) and unchanged
profiling 0.1.1. Reuse the immutable published profiling 0.1.1 gem only after
verifying its packaged files against this source. Build Security from the committed
archive; record schema v2, fingerprint v1, SIEM v1, and the immutable spec revision
in `SOURCE.txt`. Validate both the extracted source and separately installed gem
through the Collector before publication. The product snapshot and component gem
versions remain independent; this process still does not publish to RubyGems.
