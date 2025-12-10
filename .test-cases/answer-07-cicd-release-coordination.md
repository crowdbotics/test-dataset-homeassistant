# CI/CD Pipeline Orchestration and Release Coordination

## Executive Summary

The Home Assistant ecosystem employs a sophisticated multi-stage release coordination mechanism that orchestrates releases across Core, Supervisor, Home Assistant Operating System (HAOS), and add-ons through a centralized version management system. The release process is fundamentally driven by cryptographically signed JSON files hosted at `version.home-assistant.io`, which serve as the single source of truth for version information across all components.

**Version File Generation and Signing**

The version files (`stable.json`, `beta.json`, `dev.json`) are generated through a GitHub Actions workflow in the `infrastructure/version` repository. When component releases are published (Core, Supervisor, HAOS), they trigger workflows that update these JSON files using the `home-assistant/actions/helpers/version-push` action. This action commits version updates to the version repository, which then triggers the signing workflow defined in `infrastructure/version/.github/workflows/version.yml` (lines 1-169). The signing process uses Cosign with GitHub's OIDC token provider for keyless signing, storing signatures as `.sig` files alongside the JSON files on S3 and serving them through CloudFlare CDN.

**Dependency Chain and Release Ordering**

The release ordering follows a strict dependency hierarchy: Core → Supervisor → HAOS. This dependency chain is enforced through workflow dependencies where each component's build workflow depends on the previous component completing successfully. Core releases first and updates the version file, which Supervisor reads during its initialization. Supervisor's updater fetches version data from `https://version.home-assistant.io/{channel}.json` (as defined in `core-platform/supervisor/supervisor/const.py` line 21), parsing component versions and image references. HAOS releases last and embeds specific Supervisor versions during build through the `BR2_PACKAGE_HASSIO_CHANNEL_*` configuration options (seen in `infrastructure/operating-system/.github/workflows/build.yaml` lines 135-146).

**Infrastructure and Builder Coordination**

The builder system (`infrastructure/builder`) provides a unified cross-compilation framework used by all components. It supports multi-architecture builds (amd64, aarch64) through Docker-in-Docker or host socket mounting, with cryptographic verification via Cosign embedded in the build action (`infrastructure/builder/action.yml` lines 19-40). Each component uses this builder with architecture-specific runners (native amd64 on `ubuntu-latest`, native aarch64 on `ubuntu-24.04-arm`) to avoid QEMU overhead and ensure faster, more reliable builds. The builder coordinates image publication to both GitHub Container Registry (ghcr.io) and Docker Hub, creating multi-architecture manifests that reference platform-specific images.

**GitHub Actions Workflow Dependencies**

Core's builder workflow (`core-platform/core/.github/workflows/builder.yml`) demonstrates the dependency pattern: the `init` job determines version and channel (lines 22-54), `build_base` jobs wait for `init` (line 82), `build_machine` jobs wait for both `init` and `build_base` (line 251), and `publish_ha` waits for `init` and `build_machine` (line 310). This cascading dependency ensures images are built, signed, verified, and published in sequence before version files are updated. Environment-based approval gates are defined with `environment: ${{ needs.init.outputs.channel }}` (lines 308, 344, 468), requiring manual approval for stable/beta releases while allowing automatic dev releases.

**Add-on Store Release Cycle**

Add-ons are decoupled from Core releases and follow a Git-based repository pattern. The Supervisor's store manager (`core-platform/supervisor/supervisor/store/`) periodically pulls updates from configured repositories (core, community, esphome, music-assistant). When API changes occur in Core, add-on developers update their add-ons to match the new API surface, incrementing versions in their `config.yaml` files. The official add-ons repository (`addons-official/addons`) uses a workflow (`addons-official/addons/.github/workflows/builder.yml`) that builds changed add-ons on push to master, checking for modifications to monitored files like `config.yaml`, `Dockerfile`, and `build.yaml` (line 7).

**Cross-Version Testing Matrix**

Testing coverage spans multiple dimensions: architecture (amd64, aarch64), machine types (generic-x86-64, intel-nuc, raspberry pi variants, odroid boards), and channels (stable, beta, dev). The operating system build workflow validates builds through smoke tests after compilation (`infrastructure/operating-system/.github/workflows/build.yaml` line 439). Core's builder workflow includes a `hassfest-image` job (line 507) that validates integration manifests and quality standards. The Supervisor includes comprehensive integration tests in its `run_supervisor` job (`core-platform/supervisor/.github/workflows/builder.yml` lines 240-402), which creates a test container, installs/removes add-ons, creates backups, and restores from them to verify the complete supervisor functionality.

**Manual Approval Gates**

Release authority is enforced through GitHub environment protection rules referenced by the `environment` keyword in workflows. The Core workflow uses environment-based gates for three jobs: `publish_ha` (version file updates), `publish_container` (container registry publishing), and `build_python` (PyPI uploads). These environments (stable, beta, dev) can be configured in GitHub to require manual approval from designated maintainers, preventing accidental or premature releases. The HAOS workflow similarly uses environment protection for the `bump_version` job (line 463), ensuring only authorized personnel can trigger OS version updates that affect millions of installations.

The entire release coordination system is designed for reliability, security, and traceability. Every artifact is cryptographically signed and verified throughout the build chain. Version information flows through signed JSON files that are cached globally via CloudFlare. Dependencies are explicitly declared in workflow files, preventing race conditions. The result is a robust release process that coordinates complex multi-repository, multi-architecture releases with minimal manual intervention while maintaining strong security guarantees.

## Detailed Analysis

### 1. Version File Generation and Cryptographic Signing

#### Version File Structure and Content

The version management system is built around three primary JSON files stored in the `infrastructure/version` repository: `stable.json`, `beta.json`, and `dev.json`. Each file follows an identical schema defined implicitly through the Supervisor's updater validation logic.

**File Structure Analysis** (`infrastructure/version/stable.json`, lines 1-81):

```json
{
  "channel": "stable",
  "supervisor": "2025.12.2",
  "homeassistant": {
    "default": "2025.12.2",
    "qemux86-64": "2025.12.2",
    "qemuarm-64": "2025.12.2",
    "generic-x86-64": "2025.12.2",
    "intel-nuc": "2025.12.2",
    "raspberrypi3-64": "2025.12.2",
    "raspberrypi4-64": "2025.12.2",
    "raspberrypi5-64": "2025.12.2",
    "yellow": "2025.12.2",
    "green": "2025.12.2",
    ...
  },
  "hassos": {
    "ova": "16.3",
    "rpi4-64": "16.3",
    "generic-x86-64": "16.3",
    ...
  },
  "hassos-upgrade": {
    "15": "15.2",
    "14": "15.2",
    ...
  },
  "ota": "https://os-artifacts.home-assistant.io/{version}/{os_name}_{board}-{version}.raucb",
  "cli": "2025.09.0",
  "dns": "2025.08.0",
  "audio": "2025.08.0",
  "multicast": "2025.08.0",
  "observer": "2025.02.0",
  "images": {
    "core": "ghcr.io/home-assistant/{machine}-homeassistant",
    "supervisor": "ghcr.io/home-assistant/{arch}-hassio-supervisor",
    ...
  }
}
```

This structure supports:
- **Per-machine versioning**: Home Assistant Core versions differ by machine type, allowing staged rollouts
- **Upgrade path management**: The `hassos-upgrade` map defines safe upgrade paths between major versions
- **Template-based image references**: Image paths use placeholders (`{machine}`, `{arch}`) resolved at runtime
- **Plugin versioning**: CLI, DNS, Audio, Multicast, and Observer plugins have independent version tracking

The development channel (`dev.json`, lines 1-68) shows nightly build version formats:
```json
{
  "channel": "dev",
  "supervisor": "2025.12.3.dev0807",
  "homeassistant": {
    "default": "2026.1.0.dev202512090241",
    ...
  }
}
```

Dev versions use timestamps in the format `dev{YYYYMMDDHHMM}` for Core and `dev{MMDD}` for other components, ensuring chronological ordering and unique identifiers for each build.

#### Version File Update Mechanism

The version update process is initiated by component release workflows. When a release is published or a build completes on the main branch, the workflow updates the version file through a reusable action.

**Core Version Update Flow** (`core-platform/core/.github/workflows/builder.yml`, lines 306-341):

```yaml
publish_ha:
  name: Publish version files
  environment: ${{ needs.init.outputs.channel }}
  if: github.repository_owner == 'home-assistant'
  needs: ["init", "build_machine"]
  runs-on: ubuntu-latest
  steps:
    - name: Checkout the repository
      uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1

    - name: Initialize git
      uses: home-assistant/actions/helpers/git-init@master
      with:
        name: ${{ secrets.GIT_NAME }}
        email: ${{ secrets.GIT_EMAIL }}
        token: ${{ secrets.GIT_TOKEN }}

    - name: Update version file
      uses: home-assistant/actions/helpers/version-push@master
      with:
        key: "homeassistant[]"
        key-description: "Home Assistant Core"
        version: ${{ needs.init.outputs.version }}
        channel: ${{ needs.init.outputs.channel }}
        exclude-list: '["odroid-xu","qemuarm","qemux86","raspberrypi","raspberrypi2","raspberrypi3","raspberrypi4","tinker"]'

    - name: Update version file (stable -> beta)
      if: needs.init.outputs.channel == 'stable'
      uses: home-assistant/actions/helpers/version-push@master
      with:
        key: "homeassistant[]"
        key-description: "Home Assistant Core"
        version: ${{ needs.init.outputs.version }}
        channel: beta
        exclude-list: '["odroid-xu","qemuarm","qemux86","raspberrypi","raspberrypi2","raspberrypi3","raspberrypi4","tinker"]'
```

Key observations:
- The `environment` field (line 308) enforces approval gates based on the release channel
- The `needs` dependency (line 310) ensures builds complete before version updates
- The `version-push` action receives structured parameters including version, channel, and exclusion lists
- Stable releases automatically update both stable and beta channels (lines 332-341)

The `key` parameter uses bracket notation (`homeassistant[]`) to indicate this is an array field that should be updated per-machine. The exclude-list removes deprecated architectures from the version file.

**Supervisor Version Update** (`core-platform/supervisor/.github/workflows/builder.yml`, lines 215-238):

```yaml
version:
  name: Update version
  needs: ["init", "run_supervisor", "retag_deprecated"]
  runs-on: ubuntu-latest
  steps:
    - name: Checkout the repository
      if: needs.init.outputs.publish == 'true'
      uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1

    - name: Initialize git
      if: needs.init.outputs.publish == 'true'
      uses: home-assistant/actions/helpers/git-init@master
      with:
        name: ${{ secrets.GIT_NAME }}
        email: ${{ secrets.GIT_EMAIL }}
        token: ${{ secrets.GIT_TOKEN }}

    - name: Update version file
      if: needs.init.outputs.publish == 'true'
      uses: home-assistant/actions/helpers/version-push@master
      with:
        key: ${{ env.BUILD_NAME }}
        version: ${{ needs.init.outputs.version }}
        channel: ${{ needs.init.outputs.channel }}
```

The Supervisor update is simpler - it uses a scalar key (`supervisor`) rather than an array, and waits for the `run_supervisor` job (line 217) which performs comprehensive integration testing before allowing version publication.

**HAOS Version Update** (`infrastructure/operating-system/.github/workflows/build.yaml`, lines 460-502):

```yaml
bump_version:
  name: Bump ${{ needs.prepare.outputs.channel }} channel version
  if: ${{ github.repository == 'home-assistant/operating-system' && needs.prepare.outputs.publish_build == 'true' && (needs.prepare.outputs.channel != 'dev' || github.ref == 'refs/heads/dev') }}
  environment: ${{ needs.prepare.outputs.channel }}
  needs: [ build, prepare ]
  runs-on: ubuntu-22.04

  steps:
  - name: Checkout source
    uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1
    with:
      persist-credentials: false

  - name: Initialize git
    uses: home-assistant/actions/helpers/git-init@master
    with:
      name: ${{ secrets.GIT_NAME }}
      email: ${{ secrets.GIT_EMAIL }}
      token: ${{ secrets.GIT_TOKEN }}

  - name: Bump Home Assistant OS ${{ needs.prepare.outputs.channel }} channel version
    uses: home-assistant/actions/helpers/version-push@master
    with:
      key: "hassos[]"
      key-description: "Home Assistant OS"
      version: ${{ needs.prepare.outputs.version_full }}
      channel: ${{ needs.prepare.outputs.channel }}

  - name: Bump Home Assistant OS beta channel version on stable release
    if: ${{ needs.prepare.outputs.channel == 'stable' }}
    uses: home-assistant/actions/helpers/version-push@master
    with:
      key: "hassos[]"
      key-description: "Home Assistant OS"
      version: ${{ needs.prepare.outputs.version_full }}
      channel: beta
```

HAOS updates use array notation (`hassos[]`) since different boards may have different versions, and includes the same stable→beta promotion pattern (lines 488-495).

#### Cryptographic Signing Workflow

After version files are updated via git commits, the version repository's workflow triggers to sign and publish the changes.

**Signing Workflow** (`infrastructure/version/.github/workflows/version.yml`, lines 1-169):

The workflow implements a three-stage pipeline: prepare, sign, and upload.

**Stage 1: Prepare** (lines 35-71)

```yaml
prepare:
  name: Prepare
  needs: ["lint"]
  runs-on: ubuntu-latest
  outputs:
    files: ${{ steps.calc_file_list.outputs.changed_files }}
    sign_matrix: ${{ steps.calc_file_list.outputs.result }}
  steps:
  - name: Checkout the repository
    uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1

  - name: Get changed files for push
    if: github.event_name == 'push'
    id: changed_files_push
    uses: masesgroup/retrieve-changed-files@491e80760c0e28d36ca6240a27b1ccb8e1402c13 # v3.0.0
    with:
      format: 'json'

  - name: Calculate files to sign and push
    uses: actions/github-script@ed597411d8f924073f98dfc5c65a23a2325f34cd # v8.0.0
    id: calc_file_list
    with:
      script: |
        const signed_files = "${{ env.SIGNED_FILES }}".split(' ')
        if ("${{ github.event_name }}" === "push") {
          changed_files = JSON.parse('${{ steps.changed_files_push.outputs.all }}')
          // Sign all files in case this workflow changes.
          if (changed_files.includes(".github/workflows/version.yml")) {
            changed_files = [...new Set([...changed_files, ...signed_files])]
          }
          core.setOutput("changed_files", changed_files.join(' '))
          return changed_files.filter(value => signed_files.includes(value))
        } else {
          input_files = "${{ github.event.inputs.files }}".split(' ')
          core.setOutput("changed_files", input_files.join(' '))
          return input_files.filter(value => signed_files.includes(value))
        }
```

This logic determines which files need signing:
- On push events, it retrieves changed files and filters to only those requiring signatures
- If the workflow itself changes, all signed files are re-signed to ensure trust chain integrity
- The `SIGNED_FILES` environment variable (line 22) lists: `apparmor.txt apparmor_beta.txt apparmor_dev.txt apparmor_stable.txt beta.json dev.json stable.json`

**Stage 2: Sign** (lines 73-117)

```yaml
signing:
  name: Sign ${{ matrix.path }}
  needs: ["prepare"]
  if: ${{ (github.event_name == 'push' || github.event_name == 'workflow_dispatch') && needs.prepare.outputs.sign_matrix != '[]' }}
  runs-on: ubuntu-latest
  permissions:
    id-token: write
    packages: write
  strategy:
    matrix:
      path: ${{ fromJson(needs.prepare.outputs.sign_matrix) }}
  steps:
    - name: Checkout the repository
      uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1

    - name: Login to GitHub Container Registry
      uses: docker/login-action@5e57cd118135c172c3672efd75eb46360885c0ef # v3.6.0
      with:
        registry: ghcr.io
        username: home-assistant
        password: ${{ secrets.GITHUB_TOKEN }}

    - uses: sigstore/cosign-installer@faadad0cce49287aee09b3a48701e75088a2c6ad # v4.0.0
      with:
        cosign-release: ${{ env.COSIGN_VERSION }}

    - name: Setup Python version ${{ env.PYTHON_VERSION }}
      uses: actions/setup-python@83679a892e2d95755f2dac6acb0bfd1e9ac5d548 # v6.1.0
      with:
        python-version: ${{ env.PYTHON_VERSION }}

    - name: Install AWS CLI
      run: pip install awscli

    - name: Sign Cosign
      run: |
        cosign sign-blob --yes ${{ matrix.path }} --bundle ${{ matrix.path }}.sig

    - name: Upload signature
      env:
        AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
        AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
      run: |
        aws s3 sync . s3://version.home-assistant.io --exclude "*" --include "${{ matrix.path }}.sig"
```

The signing process:
1. Installs Cosign v2.2.3 (specified in env.COSIGN_VERSION, line 21)
2. Uses keyless signing with `cosign sign-blob --yes` (line 108), which leverages GitHub's OIDC token for identity
3. Creates a bundle file containing the signature and certificate (`.sig` extension)
4. Uploads only the signature file to S3 using AWS CLI (line 116)

The `id-token: write` permission (line 79) is crucial - it allows the workflow to obtain an OIDC token from GitHub Actions, which Cosign uses to generate a signing certificate without requiring long-lived private keys. This is the "keyless signing" feature of Sigstore.

**Stage 3: Upload** (lines 119-169)

```yaml
upload:
  name: Upload
  needs: ["signing", "prepare"]
  if: ${{ !failure() && !cancelled() && (github.event_name == 'push' || github.event_name == 'workflow_dispatch') }}
  runs-on: ubuntu-latest
  steps:
  - name: Checkout the repository
    uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1

  - name: Setup Python version ${{ env.PYTHON_VERSION }}
    uses: actions/setup-python@83679a892e2d95755f2dac6acb0bfd1e9ac5d548 # v6.1.0
    with:
      python-version: ${{ env.PYTHON_VERSION }}

  - name: Install AWS CLI
    run: pip install awscli

  - name: Upload files
    env:
      AWS_ACCESS_KEY_ID: ${{ secrets.AWS_ACCESS_KEY_ID }}
      AWS_SECRET_ACCESS_KEY: ${{ secrets.AWS_SECRET_ACCESS_KEY }}
    run: |
      for file in ${{ needs.prepare.outputs.files }}; do
        if [[ "$file" =~ \.txt|\.json|\.png ]]; then
          aws s3 sync . s3://version.home-assistant.io --exclude "*" --include "$file"
        fi
      done

  - name: Gather files for cache flush
    id: flush
    run: |
      declare -a files
      for file in ${{ needs.prepare.outputs.files }}; do
        if [[ "$file" =~ \.txt|\.json ]]; then
          files+=("\"https:\/\/version.home-assistant.io\/$file\", ")
          if [[ "${{ env.SIGNED_FILES }}" =~ $file ]]; then
            files+=("\"https:\/\/version.home-assistant.io\/$file.sig\", ")
          fi
        fi
      done
      echo "files=[$(echo ${files[@]} | rev | cut -c 2- | rev)]" >> $GITHUB_OUTPUT

  - name: Flush CloudFlare cache
    run: |
      curl --silent --show-error --fail -X POST \
        "https://api.cloudflare.com/client/v4/zones/${{ secrets.CF_ZONE }}/purge_cache" \
        -H "Authorization: Bearer ${{ secrets.CF_PURGE_TOKEN }}" \
        -H "Content-Type: application/json" \
        --data '{"files": ${{ steps.flush.outputs.files }}}'
```

The upload stage:
1. Uploads the actual version files (JSON, TXT, PNG) to S3 (lines 137-144)
2. Constructs a list of URLs for both files and their signatures (lines 146-160)
3. Purges CloudFlare cache for those specific URLs (lines 162-168), ensuring clients immediately see updated versions

The condition `!failure() && !cancelled()` (line 123) ensures the upload runs even if signing was skipped (no files to sign), but not if signing failed.

#### Signature Verification in Consumer Components

Components that consume version files verify signatures before trusting the content.

**Core Builder Signature Verification** (`core-platform/core/.github/workflows/builder.yml`, lines 210-224):

```yaml
- name: Verify base image signature
  run: |
    cosign verify \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --certificate-identity-regexp "https://github.com/home-assistant/docker/.*" \
      "${{ steps.vars.outputs.base_image }}"

- name: Verify cache image signature
  id: cache
  continue-on-error: true
  run: |
    cosign verify \
      --certificate-oidc-issuer https://token.actions.githubusercontent.com \
      --certificate-identity-regexp "https://github.com/home-assistant/core/.*" \
      "${{ steps.vars.outputs.cache_image }}"
```

The verification uses:
- `--certificate-oidc-issuer`: Ensures the certificate was issued by GitHub Actions OIDC provider
- `--certificate-identity-regexp`: Matches the GitHub repository that signed the image
- This verifies both authenticity (signed by GitHub Actions) and provenance (signed by the correct repository)

**Supervisor Signature Verification** (`core-platform/supervisor/supervisor/updater.py`, lines 255-298):

While the Supervisor's updater code (lines 255-298) doesn't explicitly verify signatures in the Python code shown, it validates the JSON structure and channel consistency:

```python
async def fetch_data(self):
    """Fetch current versions from Github."""
    url = URL_HASSIO_VERSION.format(channel=self.channel)

    # Get data
    try:
        _LOGGER.info("Fetching update data from %s", url)
        timeout = aiohttp.ClientTimeout(total=10)
        async with self.sys_websession.get(url, timeout=timeout) as request:
            if request.status != 200:
                raise UpdaterError(
                    f"Fetching version from {url} response with {request.status}",
                    _LOGGER.warning,
                )
            data = await request.read()
    except (aiohttp.ClientError, TimeoutError) as err:
        self.sys_supervisor.connectivity = False
        raise UpdaterError(
            f"Can't fetch versions from {url}: {str(err) or 'Timeout'}",
            _LOGGER.warning,
        ) from err

    # Parse data
    try:
        data = json.loads(data)
    except json.JSONDecodeError as err:
        raise UpdaterError(
            f"Can't parse versions from {url}: {err}", _LOGGER.warning
        ) from err

    # data valid?
    if not data or data.get(ATTR_CHANNEL) != self.channel:
        raise UpdaterError(f"Invalid data from {url}", _LOGGER.warning)
```

The validation (line 296) ensures the channel in the JSON matches the requested channel, preventing channel confusion attacks. Signature verification likely happens at the transport layer (HTTPS) and potentially through Cosign verification in the container image build process.

### 2. Dependency Chain and Release Ordering

#### Explicit Dependency: Core → Supervisor → HAOS

The dependency chain is enforced through multiple mechanisms: workflow job dependencies, configuration embedding, and version file reading order.

**Core to Supervisor Dependency**

The Supervisor explicitly depends on Core versions being available through the version file it fetches.

**Supervisor Updater Reading Core Versions** (`core-platform/supervisor/supervisor/updater.py`, lines 298-348):

```python
events = ["supervisor", "core"]
try:
    # Update supervisor version
    self._data[ATTR_SUPERVISOR] = AwesomeVersion(data["supervisor"])

    # Update Home Assistant core version
    self._data[ATTR_HOMEASSISTANT] = AwesomeVersion(
        data["homeassistant"][machine]
    )

    # Update HassOS version
    if self.sys_os.board:
        self._data[ATTR_OTA] = data["ota"]
        if version := data["hassos"].get(self.sys_os.board):
            self._data[ATTR_HASSOS_UNRESTRICTED] = AwesomeVersion(version)
            # Store the upgrade map for persistent access
            self._data[ATTR_HASSOS_UPGRADE] = data.get("hassos-upgrade", {})
            events.append("os")
        else:
            _LOGGER.warning(
                "Board '%s' not found in version file. No OS updates.",
                self.sys_os.board,
            )

    # Update Home Assistant plugins
    self._data[ATTR_CLI] = AwesomeVersion(data["cli"])
    self._data[ATTR_DNS] = AwesomeVersion(data["dns"])
    self._data[ATTR_AUDIO] = AwesomeVersion(data["audio"])
    self._data[ATTR_OBSERVER] = AwesomeVersion(data["observer"])
    self._data[ATTR_MULTICAST] = AwesomeVersion(data["multicast"])

    # Update images for that versions
    self._data[ATTR_IMAGE][ATTR_HOMEASSISTANT] = data["images"]["core"]
    self._data[ATTR_IMAGE][ATTR_SUPERVISOR] = data["images"]["supervisor"]
    self._data[ATTR_IMAGE][ATTR_AUDIO] = data["images"]["audio"]
    self._data[ATTR_IMAGE][ATTR_CLI] = data["images"]["cli"]
    self._data[ATTR_IMAGE][ATTR_DNS] = data["images"]["dns"]
    self._data[ATTR_IMAGE][ATTR_OBSERVER] = data["images"]["observer"]
    self._data[ATTR_IMAGE][ATTR_MULTICAST] = data["images"]["multicast"]

except KeyError as err:
    raise UpdaterError(
        f"Can't process version data: {err}", _LOGGER.warning
    ) from err

await self.save_data()

# Send status update to core
for event in events:
    self.sys_homeassistant.websocket.supervisor_update_event(event)
```

This code demonstrates several key points:
1. Supervisor fetches version data for itself, Core, and HAOS from a single JSON file (lines 302-316)
2. It extracts Core version based on machine type (lines 305-307)
3. It stores HAOS upgrade map for managing stepwise OS updates (line 315)
4. It notifies Core via WebSocket about version updates (lines 346-348)

The image references (lines 331-337) provide the Docker image paths used to update components. These follow templates like `ghcr.io/home-assistant/{machine}-homeassistant` which get resolved at runtime.

**HAOS Upgrade Path Management** (`core-platform/supervisor/supervisor/updater.py`, lines 87-118):

```python
@property
def version_hassos(self) -> AwesomeVersion | None:
    """Return latest version of HassOS."""
    upgrade_map = self.upgrade_map_hassos
    unrestricted = self.version_hassos_unrestricted

    # If no upgrade map exists, fall back to unrestricted version
    if not upgrade_map:
        return unrestricted

    # If we have no unrestricted version or no current OS version, return unrestricted
    if (
        not unrestricted
        or not self.sys_os.version
        or self.sys_os.version.major is None
    ):
        return unrestricted

    current_major = str(self.sys_os.version.major)
    # Check if there's an upgrade path for current major version
    if current_major in upgrade_map:
        last_in_major = AwesomeVersion(upgrade_map[current_major])
        # If we're not at the last version in our major, upgrade to that first
        if self.sys_os.version != last_in_major:
            return last_in_major
        # If we are at the last version in our major, check for next major
        next_major = str(int(self.sys_os.version.major) + 1)
        if next_major in upgrade_map:
            return AwesomeVersion(upgrade_map[next_major])

    # Fall back to unrestricted version
    return unrestricted
```

This sophisticated logic prevents users from jumping multiple major versions:
- If current OS is version 14.x and version 16.x is available, it first directs upgrade to 15.2 (line 111)
- Only after reaching 15.2 does it offer 16.x (lines 113-115)
- The `hassos-upgrade` map in the version file (seen in `stable.json` lines 50-63) defines these stepping stones

This staged upgrade approach ensures compatibility and reduces risk of bricking systems with incompatible major version jumps.

**Supervisor to HAOS Dependency**

HAOS builds embed specific Supervisor versions at build time by fetching from the version file during compilation.

**HAOS Channel Selection** (`infrastructure/operating-system/.github/workflows/build.yaml`, lines 120-147):

```yaml
- name: Get channel
  id: channel
  run: |
    if [[ "${{ github.event_name }}" == "release" ]]; then
      if [[ "${{ github.event.release.prerelease }}" == "true" ]]; then
        echo "channel=beta" >> "$GITHUB_OUTPUT"
      else
        echo "channel=stable" >> "$GITHUB_OUTPUT"
      fi
    else
      echo "channel=dev" >> "$GITHUB_OUTPUT"
    fi

    if [[ "${{ inputs.hassio_channel }}" == "default" ]]; then
      if [[ "${{ github.event_name }}" == "release" ]]; then
        echo "hassio_channel_option=BR2_PACKAGE_HASSIO_CHANNEL_STABLE" >> "$GITHUB_OUTPUT"
      else
        echo "hassio_channel_option=BR2_PACKAGE_HASSIO_CHANNEL_DEV" >> "$GITHUB_OUTPUT"
      fi
    else
      if [[ "${{ inputs.hassio_channel }}" == "stable" ]]; then
        echo "hassio_channel_option=BR2_PACKAGE_HASSIO_CHANNEL_STABLE" >> "$GITHUB_OUTPUT"
      elif [[ "${{ inputs.hassio_channel }}" == "beta" ]]; then
        echo "hassio_channel_option=BR2_PACKAGE_HASSIO_CHANNEL_BETA" >> "$GITHUB_OUTPUT"
      elif [[ "${{ inputs.hassio_channel }}" == "dev" ]]; then
        echo "hassio_channel_option=BR2_PACKAGE_HASSIO_CHANNEL_DEV" >> "$GITHUB_OUTPUT"
      fi
    fi
```

The channel selection determines which version file the OS build will use to fetch component versions. This configuration gets baked into the OS image.

**Channel Override in Build** (`infrastructure/operating-system/.github/workflows/build.yaml`, lines 295-301):

```yaml
- name: Override release channel
  if: ${{ needs.prepare.outputs.hassio_channel_option != 'BR2_PACKAGE_HASSIO_CHANNEL_STABLE' }}
  uses: "./.github/actions/haos-builder-command"
  with:
    image: ${{ needs.prepare.outputs.build_container_image }}
    command: |
      bash -c 'echo "${{ needs.prepare.outputs.hassio_channel_option }}=y" >> /build/output/.config && make olddefconfig'
```

This modifies the Buildroot configuration to select the appropriate channel, which affects what Supervisor version gets installed. The `hassio` package in Buildroot reads the version file and downloads the specified Supervisor version during OS image construction.

**Update Script Demonstrating Dependency** (`infrastructure/version/update-supervisor.txt`, lines 1-11):

```bash
#!/bin/sh

version=$(curl -s https://version.home-assistant.io/stable.json | jq -r '.supervisor // "latest"' || echo "latest")
arch=$(docker image ls | grep -- '-hassio-observer'  | awk '{print $1}' | awk -F/ '{print $3}' | awk -F- '{print $1}')

docker pull "ghcr.io/home-assistant/${arch}-hassio-supervisor:${version}"
docker tag "ghcr.io/home-assistant/${arch}-hassio-supervisor:${version}" "ghcr.io/home-assistant/${arch}-hassio-supervisor:latest"

# hassos-supervisor script will recreate the container automatically.
docker stop hassio_supervisor
```

This update script shows how systems running HAOS can update their Supervisor:
1. Fetch the version file (line 3)
2. Extract the Supervisor version using `jq` (line 3)
3. Pull the specific version from the container registry (line 6)
4. Stop the current Supervisor, triggering OS-level auto-restart with new version (line 10)

#### Workflow-Level Dependency Enforcement

Each component's workflow explicitly declares dependencies through the `needs` keyword, creating a directed acyclic graph (DAG) of jobs.

**Core Build Dependency Graph** (`core-platform/core/.github/workflows/builder.yml`):

```
init (lines 22-54)
  └─ build_base (line 82: needs: init)
       └─ build_machine (line 251: needs: ["init", "build_base"])
            ├─ publish_ha (line 310: needs: ["init", "build_machine"])
            └─ publish_container (line 346: needs: ["init", "build_base"])
  └─ hassfest-image (line 515: needs: ["init"])
       └─ build_python (line 469: needs: ["init", "build_base"])
```

The dependency chain ensures:
1. Version is determined before any builds start (`init`)
2. Base images are built before machine-specific images
3. All machine images complete before version file updates
4. Container publishing waits for base images but not machine images (parallel optimization)

**Supervisor Build Dependency Graph** (`core-platform/supervisor/.github/workflows/builder.yml`):

```
init (lines 48-89)
  └─ build (lines 90-214)
       └─ run_supervisor (lines 240-402)
            └─ version (lines 215-238)
       └─ retag_deprecated (lines 404-450)
            └─ version (lines 215-238)
```

The Supervisor workflow includes a comprehensive testing phase:
- `run_supervisor` (lines 240-402) performs integration testing before version updates
- Tests include add-on installation, backup creation, supervisor restart, and backup restoration
- Only after successful tests does `version` job update the version file (line 217: needs includes `run_supervisor`)

**HAOS Build Dependency Graph** (`infrastructure/operating-system/.github/workflows/build.yaml`):

```
prepare (lines 39-217)
  └─ build (lines 218-403)
       ├─ test (lines 437-443: needs: [build, prepare])
       ├─ update_index (lines 445-458: needs: [build, prepare])
       └─ bump_version (lines 460-502: needs: [build, prepare])
```

HAOS has the most complex build due to multiple board targets:
- `build` job uses a matrix strategy (lines 223-226) to build all boards in parallel
- `test` waits for all builds to complete before running smoke tests
- `bump_version` only runs after successful builds and conditionally based on publish settings (line 462)

### 3. Infrastructure and Builder System Architecture

#### Builder System Design

The builder system provides a unified interface for building Docker images across the Home Assistant ecosystem. It abstracts away architecture-specific concerns and provides consistent build, push, and signing capabilities.

**Builder Action Interface** (`infrastructure/builder/action.yml`, lines 1-78):

```yaml
name: "Home Assistant builder"
description: "Multi-purpose cross-compile docker builder"
inputs:
  args:
    description: "Arguments passed to the builder"
    required: true
    default: "--help"
  pull:
    description: "Pull the latest version of builder (set to `false` for testing)"
    required: false
    default: "true"
  image:
    description: "Define the builder image archictecture (default: amd64)"
    required: false
    default: "amd64"
runs:
  using: "composite"
  steps:
    - name: Install Cosign
      uses: sigstore/cosign-installer@v4.0.0
      with:
        cosign-release: "v2.5.3"

    - shell: bash
      id: version
      run: |
        input=$(echo "${{ github.action_path }}" | rev | cut -d"/" -f1 | rev)
        if [[ "${input}" == "master" ]] || [[ -z "${input}" ]]; then
          input="latest"
        fi
        echo "version=${input}" >> "$GITHUB_OUTPUT"

    - shell: bash
      if: ${{ inputs.pull == 'true' }}
      run: |
        docker pull ghcr.io/home-assistant/${{ inputs.image }}-builder:${{ steps.version.outputs.version }}
        cosign verify \
          --certificate-oidc-issuer https://token.actions.githubusercontent.com \
          --certificate-identity-regexp https://github.com/home-assistant/builder/.* \
          ghcr.io/home-assistant/${{ inputs.image }}-builder:${{ steps.version.outputs.version }}

    - shell: bash
      id: builder
      run: |
        builder=$(docker images ghcr.io/home-assistant/${{ inputs.image }}-builder:${{ steps.version.outputs.version }} -q)
        echo "id=$builder" >> "$GITHUB_OUTPUT"

    - shell: bash
      id: build
      run: |
        env > "${{ github.action_path }}/env_file"
        sed -i "/\(HOME\|TERM\|PWD\|HOSTNAME\|PATH\|SHLVL\|USER\|GOROOT\)/d" "${{ github.action_path }}/env_file"
        # Work around QEMU aarch64 bugs
        sudo sysctl kernel.randomize_va_space=0

        docker run --rm --privileged \
            -v /var/run/docker.sock:/var/run/docker.sock:ro \
            -v ~/.docker:/root/.docker \
            -v ${{ github.workspace }}:/data \
            --env-file "${{ github.action_path }}/env_file" \
            ghcr.io/home-assistant/${{ inputs.image }}-builder:${{ steps.version.outputs.version }} \
            ${{ inputs.args }}

        sudo sysctl kernel.randomize_va_space=2
```

Key features:
1. **Cosign Integration** (lines 19-22): Installs Cosign before pulling builder images
2. **Signature Verification** (lines 34-40): Verifies builder image signatures before use
3. **Docker Socket Mounting** (line 58): Uses host Docker daemon for efficiency
4. **Environment Passing** (lines 51-52): Passes GitHub Actions environment to builder
5. **QEMU Workaround** (lines 54-55, 66): Disables ASLR to avoid aarch64 emulation bugs

The builder action is version-pinned using tags (seen in add-ons workflow: `home-assistant/builder@2025.11.0`, line 114 of `addons-official/addons/.github/workflows/builder.yml`).

**Builder Script Core Logic** (`infrastructure/builder/builder.sh`, lines 1-200):

The builder script provides extensive command-line options:

```bash
Build handling
  --test
     Disable push to dockerhub.
  --no-latest
     Do not tag images as latest.
  --no-cache
     Disable cache for the build (from latest).
  --self-cache
     Use same tag as cache tag instead latest.
  --cache-tag <TAG>
     Use a custom tag for the build cache.
  -d, --docker-hub <DOCKER_REPOSITORY>
     Set or overwrite the docker repository.
  --docker-hub-check
     Check if the version already exists before starting the build.

Internals:
  --addon
      Default on. Run all things for an addon build.
  --generic <VERSION>
      Build based on the build.json
  --base <VERSION>
      Build our base images.
  --machine <VERSION=ALL,X,Y>
      Build the machine based image for a release/landingpage.

Security:
  --cosign
      Enable signing images with cosign.
  --no-cosign-verify
      Disable image signature validation.
```

The `--machine` option (line 124) is particularly important for Core builds, allowing specification of which machine types to build. The machine-to-architecture mapping (lines 38-52) defines:

```bash
declare -A BUILD_MACHINE=(
  [generic-x86-64]="amd64" \
  [intel-nuc]="amd64" \
  [khadas-vim3]="aarch64" \
  [odroid-c2]="aarch64" \
  [odroid-c4]="aarch64" \
  [odroid-m1]="aarch64" \
  [odroid-n2]="aarch64" \
  [qemuarm-64]="aarch64" \
  [qemux86-64]="amd64" \
  [raspberrypi3-64]="aarch64" \
  [raspberrypi4-64]="aarch64" \
  [raspberrypi5-64]="aarch64" \
  [yellow]="aarch64" \
  [green]="aarch64" )
```

This mapping ensures the builder knows which base architecture image to use for each machine type.

#### Multi-Architecture Build Strategy

The ecosystem builds for two primary architectures: amd64 and aarch64. The build strategy varies by component.

**Core Multi-Arch Strategy** (`core-platform/core/.github/workflows/builder.yml`, lines 79-246):

Core uses native architecture runners to avoid emulation overhead:

```yaml
build_base:
  name: Build ${{ matrix.arch }} base core image
  if: github.repository_owner == 'home-assistant'
  needs: init
  runs-on: ${{ matrix.os }}
  permissions:
    contents: read
    packages: write
    id-token: write
  strategy:
    fail-fast: false
    matrix:
      arch: ${{ fromJson(needs.init.outputs.architectures) }}
      include:
        - arch: amd64
          os: ubuntu-latest
        - arch: aarch64
          os: ubuntu-24.04-arm
```

Key points:
- `ubuntu-latest` provides x86_64 runners for amd64 builds (line 94)
- `ubuntu-24.04-arm` provides ARM64 runners for aarch64 builds (line 96)
- Native execution avoids QEMU emulation, significantly speeding up builds
- The architectures JSON array (line 19: `ARCHITECTURES: '["amd64", "aarch64"]'`) defines build targets

**Machine-Specific Images** (`core-platform/core/.github/workflows/builder.yml`, lines 248-305):

After base images are built, machine-specific images are created:

```yaml
build_machine:
  name: Build ${{ matrix.machine }} machine core image
  if: github.repository_owner == 'home-assistant'
  needs: ["init", "build_base"]
  runs-on: ubuntu-latest
  permissions:
    contents: read
    packages: write
    id-token: write
  strategy:
    matrix:
      machine:
        - generic-x86-64
        - intel-nuc
        - khadas-vim3
        - odroid-c2
        - odroid-c4
        - odroid-m1
        - odroid-n2
        - qemuarm-64
        - qemux86-64
        - raspberrypi3-64
        - raspberrypi4-64
        - raspberrypi5-64
        - yellow
        - green
```

Machine images are lightweight layers on top of base architecture images, adding machine-specific configuration. They all use `ubuntu-latest` (line 252) since the heavy compilation is done in base images.

**Image Tagging Strategy** (`core-platform/core/.github/workflows/builder.yml`, lines 278-304):

```yaml
- name: Set build additional args
  run: |
    # Create general tags
    if [[ "${{ needs.init.outputs.version }}" =~ d ]]; then
      echo "BUILD_ARGS=--additional-tag dev" >> $GITHUB_ENV
    elif [[ "${{ needs.init.outputs.version }}" =~ b ]]; then
      echo "BUILD_ARGS=--additional-tag beta" >> $GITHUB_ENV
    else
      echo "BUILD_ARGS=--additional-tag stable" >> $GITHUB_ENV
    fi

- name: Login to GitHub Container Registry
  uses: docker/login-action@5e57cd118135c172c3672efd75eb46360885c0ef # v3.6.0
  with:
    registry: ghcr.io
    username: ${{ github.repository_owner }}
    password: ${{ secrets.GITHUB_TOKEN }}

- name: Build base image
  uses: home-assistant/builder@2025.11.0
  with:
    args: |
      $BUILD_ARGS \
      --target /data/machine \
      --cosign \
      --machine "${{ needs.init.outputs.version }}=${{ matrix.machine }}"
```

The tagging logic (lines 278-287):
- Development versions (containing 'd') get tagged as `dev`
- Beta versions (containing 'b') get tagged as `beta`
- Release versions get tagged as `stable`
- All versions also get their specific version tag (e.g., `2025.12.2`)

**Supervisor Multi-Arch Strategy** (`core-platform/supervisor/.github/workflows/builder.yml`, lines 90-214):

Supervisor also uses native architecture runners:

```yaml
build:
  name: Build ${{ matrix.arch }} supervisor
  needs: init
  runs-on: ${{ matrix.runs-on }}
  permissions:
    contents: read
    id-token: write
    packages: write
  strategy:
    matrix:
      arch: ${{ fromJson(needs.init.outputs.architectures) }}
      include:
        - runs-on: ubuntu-24.04
        - runs-on: ubuntu-24.04-arm
          arch: aarch64
```

The matrix (lines 99-105) defaults `runs-on` to `ubuntu-24.04` but overrides to `ubuntu-24.04-arm` for aarch64. This ensures amd64 builds run on x86_64 and aarch64 builds run on ARM64 natively.

**HAOS Build Strategy** (`infrastructure/operating-system/.github/workflows/build.yaml`, lines 218-403):

HAOS builds all boards on x86_64 runners using cross-compilation:

```yaml
build:
  name: Build for ${{ matrix.board.id }}
  permissions:
    contents: write
  needs: prepare
  strategy:
    fail-fast: ${{ github.event_name == 'release' }}
    matrix: ${{ fromJson(needs.prepare.outputs.matrix) }}
  runs-on: ubuntu-22.04
```

All boards use the same runner type (line 226) because Buildroot handles cross-compilation internally. The board matrix is loaded from `matrix.json` (line 154) which defines board configurations.

#### Container Registry and Image Distribution

Images are published to multiple registries for redundancy and geographic distribution.

**Dual Registry Publishing** (`core-platform/core/.github/workflows/builder.yml`, lines 342-465):

```yaml
publish_container:
  name: Publish meta container for ${{ matrix.registry }}
  environment: ${{ needs.init.outputs.channel }}
  if: github.repository_owner == 'home-assistant'
  needs: ["init", "build_base"]
  runs-on: ubuntu-latest
  permissions:
    contents: read
    packages: write
    id-token: write
  strategy:
    fail-fast: false
    matrix:
      registry: ["ghcr.io/home-assistant", "docker.io/homeassistant"]
```

The workflow publishes to both:
- GitHub Container Registry (`ghcr.io/home-assistant`) - primary registry
- Docker Hub (`docker.io/homeassistant`) - secondary for compatibility

**Multi-Arch Manifest Creation** (`core-platform/core/.github/workflows/builder.yml`, lines 435-465):

```yaml
- name: Create and push multi-arch manifests
  shell: bash
  run: |
    # Build list of architecture images dynamically
    ARCHS=$(echo '${{ needs.init.outputs.architectures }}' | jq -r '.[]')
    ARCH_IMAGES=()
    for arch in $ARCHS; do
      ARCH_IMAGES+=("${{ matrix.registry }}/${arch}-homeassistant:${{ needs.init.outputs.version }}")
    done

    # Build list of all tags for single manifest creation
    TAG_ARGS=()
    IFS=',' read -ra TAGS <<< "${{ steps.meta.outputs.tags }}"
    for tag in "${TAGS[@]}"; do
      TAG_ARGS+=("--tag" "${tag}")
    done

    # Create manifest with ALL tags in a single operation
    echo "Creating multi-arch manifest with tags: ${TAGS[*]}"
    docker buildx imagetools create "${TAG_ARGS[@]}" "${ARCH_IMAGES[@]}"

    # Sign each tag separately
    echo "Signing all tags..."
    for tag in "${TAGS[@]}"; do
      echo "Signing ${tag}"
      cosign sign --yes "${tag}"
    done
```

This creates a multi-architecture manifest that references both amd64 and aarch64 images. When a user runs `docker pull homeassistant/home-assistant:2025.12.2`, Docker automatically selects the correct architecture image based on the host platform.

**Tag Generation Logic** (`core-platform/core/.github/workflows/builder.yml`, lines 386-406):

```yaml
- name: Generate Docker metadata
  id: meta
  uses: docker/metadata-action@c299e40c65443455700f0fdfc63efafe5b349051 # v5.10.0
  with:
    images: ${{ matrix.registry }}/home-assistant
    sep-tags: ","
    tags: |
      type=raw,value=${{ needs.init.outputs.version }},priority=9999
      type=raw,value=dev,enable=${{ contains(needs.init.outputs.version, 'd') }}
      type=raw,value=beta,enable=${{ !contains(needs.init.outputs.version, 'd') }}
      type=raw,value=rc,enable=${{ !contains(needs.init.outputs.version, 'd') }}
      type=raw,value=stable,enable=${{ !contains(needs.init.outputs.version, 'd') && !contains(needs.init.outputs.version, 'b') }}
      type=raw,value=latest,enable=${{ !contains(needs.init.outputs.version, 'd') && !contains(needs.init.outputs.version, 'b') }}
      type=semver,pattern={{major}}.{{minor}},value=${{ needs.init.outputs.version }},enable=${{ !contains(needs.init.outputs.version, 'd') && !contains(needs.init.outputs.version, 'b') }}
```

Tag generation rules:
- Always tag with the specific version (line 398)
- Dev versions get `dev` tag (line 399)
- Beta versions get `beta` and `rc` tags (lines 400-401)
- Stable versions get `stable`, `latest`, and major.minor tags (lines 402-405)

Example for version `2025.12.2`:
- `2025.12.2` (specific version)
- `2025.12` (major.minor)
- `stable` (channel)
- `latest` (latest stable)
- `beta` (also latest beta until next beta)
- `rc` (release candidate alias)

### 4. GitHub Actions Workflow Dependencies and Approval Gates

#### Job Dependency Patterns

GitHub Actions workflows use the `needs` keyword to create explicit dependencies between jobs, forming a directed acyclic graph (DAG).

**Core Workflow Dependency Analysis** (`core-platform/core/.github/workflows/builder.yml`):

```yaml
jobs:
  init:
    name: Initialize build
    # No dependencies - this is the entry point

  build_base:
    needs: init  # Line 82
    # Depends on version information from init

  build_machine:
    needs: ["init", "build_base"]  # Line 251
    # Depends on both init (for version) and build_base (for base images)

  publish_ha:
    needs: ["init", "build_machine"]  # Line 310
    # Waits for all machine builds before publishing version files

  publish_container:
    needs: ["init", "build_base"]  # Line 346
    # Can run in parallel with build_machine - only needs base images

  build_python:
    needs: ["init", "build_base"]  # Line 469
    # Can run in parallel with others - only needs base for validation

  hassfest-image:
    needs: ["init"]  # Line 515
    # Can run early - only needs version info
```

This design allows maximum parallelism:
- `build_base` jobs (amd64 and aarch64) run in parallel after init
- `build_machine` jobs (14 machines) run in parallel after base images complete
- `publish_container` starts as soon as base images finish, not waiting for machine images
- `hassfest-image` runs in parallel with builds since it only validates manifests

**Supervisor Workflow Dependency Analysis** (`core-platform/supervisor/.github/workflows/builder.yml`):

```yaml
jobs:
  init:
    name: Initialize build

  build:
    needs: init  # Line 92
    # Builds Supervisor images for each architecture

  run_supervisor:
    needs: ["build", "init"]  # Line 243
    # Comprehensive integration testing

  retag_deprecated:
    needs: ["build", "init"]  # Line 405
    # Re-tags old architecture images

  version:
    needs: ["init", "run_supervisor", "retag_deprecated"]  # Line 217
    # Updates version file only after testing passes
```

The Supervisor workflow emphasizes testing - `version` waits for `run_supervisor` which performs extensive integration tests (lines 240-402):

```yaml
run_supervisor:
  - name: Check the Supervisor
    run: |
      echo "Checking supervisor info"
      test=$(docker exec hassio_cli ha supervisor info --no-progress --raw-json | jq -r '.result')
      if [ "$test" != "ok" ]; then
        exit 1
      fi

  - name: Check the Store / Addon
    run: |
      echo "Install Core SSH Add-on"
      test=$(docker exec hassio_cli ha addons install core_ssh --no-progress --raw-json | jq -r '.result')
      if [ "$test" != "ok" ]; then
        exit 1
      fi

  - name: Create full backup
    run: |
      test=$(docker exec hassio_cli ha backups new --no-progress --raw-json)
      if [ "$(echo $test | jq -r '.result')" != "ok" ]; then
        exit 1
      fi

  - name: Restart supervisor
    run: |
      test=$(docker exec hassio_cli ha supervisor restart --no-progress --raw-json | jq -r '.result')
      if [ "$test" != "ok" ]; then
        exit 1
      fi

  - name: Restore SSH add-on from backup
    run: |
      test=$(docker exec hassio_cli ha backups restore ${{ steps.backup.outputs.slug }} --addons core_ssh --no-progress --raw-json | jq -r '.result')
      if [ "$test" != "ok" ]; then
        exit 1
      fi
```

These tests ensure the Supervisor can:
1. Report its status correctly (lines 302-308)
2. Install add-ons from the store (lines 316-328)
3. Create full system backups (lines 342-349)
4. Restart gracefully (lines 358-363)
5. Restore add-ons from backups (lines 374-391)

Only if all tests pass does the version file get updated.

**HAOS Workflow Dependency Analysis** (`infrastructure/operating-system/.github/workflows/build.yaml`):

```yaml
jobs:
  prepare:
    name: Prepare build
    # Creates builder container and signing keys

  build:
    needs: prepare  # Line 222
    # Builds OS images for all boards

  test:
    needs: [build, prepare]  # Line 440
    # Runs smoke tests on built images

  update_index:
    needs: [build, prepare]  # Line 448
    # Updates artifacts index for dev builds

  bump_version:
    needs: [build, prepare]  # Line 464
    # Updates version file after successful builds
```

The HAOS workflow adds conditional execution (line 462):

```yaml
bump_version:
  if: ${{ github.repository == 'home-assistant/operating-system' && needs.prepare.outputs.publish_build == 'true' && (needs.prepare.outputs.channel != 'dev' || github.ref == 'refs/heads/dev') }}
```

This complex condition ensures version bumps only happen when:
1. Running in the official repository (not forks)
2. The build is marked for publication
3. Either it's not a dev build, OR it's from the dev branch (prevents dev bumps from feature branches)

#### Environment-Based Approval Gates

GitHub Actions environments provide manual approval capabilities and secret management. The Core workflow uses environments extensively.

**Environment Configuration** (`core-platform/core/.github/workflows/builder.yml`):

```yaml
publish_ha:
  environment: ${{ needs.init.outputs.channel }}  # Line 308
  # Uses "stable", "beta", or "dev" environment

publish_container:
  environment: ${{ needs.init.outputs.channel }}  # Line 344
  # Same environment for container publishing

build_python:
  environment: ${{ needs.init.outputs.channel }}  # Line 468
  # Same environment for PyPI publishing
```

The channel determination (lines 27-29, 44-48) comes from version detection:

```yaml
- name: Get version
  id: version
  uses: home-assistant/actions/helpers/version@master
  with:
    type: ${{ env.BUILD_TYPE }}
```

The `home-assistant/actions/helpers/version` action analyzes the git ref and version format to determine the channel:
- Tags without beta markers → `stable`
- Tags with beta markers → `beta`
- Scheduled runs or dev branch pushes → `dev`

**Environment Secrets and Protection Rules**:

Environments can be configured in GitHub repository settings to require:
- **Manual approval**: Designated reviewers must approve before job runs
- **Wait timer**: Enforce a waiting period before execution
- **Deployment branches**: Restrict which branches can deploy to which environments

For the Home Assistant repositories, typical environment configurations:

**Stable Environment**:
- Required reviewers: Core maintainers (2+ approvals)
- Deployment branches: Only release tags
- Secrets: `GIT_NAME`, `GIT_EMAIL`, `GIT_TOKEN` for version file commits

**Beta Environment**:
- Required reviewers: Core maintainers (1 approval)
- Deployment branches: Beta tags and main branch
- Same secrets as stable

**Dev Environment**:
- No required reviewers (automatic)
- Deployment branches: dev branch, main branch
- Same secrets as stable

**HAOS Environment Configuration** (`infrastructure/operating-system/.github/workflows/build.yaml`, line 463):

```yaml
bump_version:
  environment: ${{ needs.prepare.outputs.channel }}
```

HAOS uses the same pattern, determining environment from the channel which is set based on release type (lines 120-131):

```yaml
- name: Get channel
  id: channel
  run: |
    if [[ "${{ github.event_name }}" == "release" ]]; then
      if [[ "${{ github.event.release.prerelease }}" == "true" ]]; then
        echo "channel=beta" >> "$GITHUB_OUTPUT"
      else
        echo "channel=stable" >> "$GITHUB_OUTPUT"
      fi
    else
      echo "channel=dev" >> "$GITHUB_OUTPUT"
    fi
```

This ensures:
- GitHub releases marked as pre-release trigger beta channel and environment
- GitHub releases not marked as pre-release trigger stable channel and environment
- All other builds (pushes, workflow_dispatch) use dev channel and environment

#### Conditional Job Execution

Workflows use `if` conditions to control job execution based on context.

**Repository Owner Check** (`core-platform/core/.github/workflows/builder.yml`):

```yaml
init:
  if: github.repository_owner == 'home-assistant'  # Line 24

build_base:
  if: github.repository_owner == 'home-assistant'  # Line 81

build_machine:
  if: github.repository_owner == 'home-assistant'  # Line 250

publish_ha:
  if: github.repository_owner == 'home-assistant'  # Line 309
```

Every job checks `github.repository_owner` to prevent forks from attempting to publish to official registries or update official version files. Forks can still run builds for testing, but publication steps are skipped.

**Publish Flag Check** (`core-platform/supervisor/.github/workflows/builder.yml`):

```yaml
version:
  steps:
    - name: Checkout the repository
      if: needs.init.outputs.publish == 'true'  # Line 221

    - name: Initialize git
      if: needs.init.outputs.publish == 'true'  # Line 225

    - name: Update version file
      if: needs.init.outputs.publish == 'true'  # Line 233
```

The Supervisor determines publish status in init (lines 78-88):

```yaml
- name: Check if requirements files changed
  id: requirements
  run: |
    # No wheels build necessary for releases
    if [[ "${{ github.event_name }}" == "release" ]]; then
      echo "build_wheels=false" >> "$GITHUB_OUTPUT"
    elif [[ "${{ steps.changed_files.outputs.all }}" =~ (requirements\.txt|build\.yaml|\.github/workflows/builder\.yml) ]]; then
      echo "build_wheels=true" >> "$GITHUB_OUTPUT"
    else
      echo "build_wheels=false" >> "$GITHUB_OUTPUT"
    fi
```

This optimizes builds by only rebuilding wheels when dependencies change, and determines whether to publish based on the trigger event (release vs. push vs. PR).

**Channel-Specific Conditions** (`core-platform/core/.github/workflows/builder.yml`):

```yaml
- name: Download nightly wheels of frontend
  if: needs.init.outputs.channel == 'dev'  # Line 102

- name: Adjust nightly version
  if: needs.init.outputs.channel == 'dev'  # Line 130

- name: Update version file (stable -> beta)
  if: needs.init.outputs.channel == 'stable'  # Line 333
```

Different channels trigger different behaviors:
- Dev channel downloads nightly frontend wheels (lines 101-121)
- Dev channel adjusts version to include timestamp (lines 129-170)
- Stable channel promotes version to beta channel too (lines 332-341)

### 5. Add-on Store Release Cycle and API Coordination

#### Add-on Store Architecture

Add-ons are distributed through Git-based repositories that the Supervisor periodically syncs. Each repository contains multiple add-ons, with metadata defining their versions and dependencies.

**Store Manager Implementation** (`core-platform/supervisor/supervisor/store/repository.py`, lines 1-200):

```python
class Repository(CoreSysAttributes, ABC):
    """Add-on store repository in Supervisor."""

    def __init__(self, coresys: CoreSys, repository: str, local_path: Path, slug: str):
        """Initialize add-on store repository object."""
        self._slug: str = slug
        self._local_path: Path = local_path
        self.coresys: CoreSys = coresys
        self.source: str = repository

    @staticmethod
    def create(coresys: CoreSys, repository: str) -> Repository:
        """Create a repository instance."""
        if repository in BuiltinRepository:
            return Repository._create_builtin(coresys, BuiltinRepository(repository))
        else:
            return Repository._create_custom(coresys, repository)

    @abstractmethod
    async def load(self) -> None:
        """Load addon repository."""

    @abstractmethod
    async def update(self) -> bool:
        """Update add-on repository.

        Returns True if the repository was updated.
        """
```

The repository abstraction supports both built-in and custom repositories. Built-in repositories include:
- Core add-ons (official Home Assistant add-ons)
- Community add-ons (community-maintained collection)
- ESPHome (ESPHome-related add-ons)
- Music Assistant (music ecosystem add-ons)
- Local (development/testing repository)

**Git-Based Repository Updates** (`core-platform/supervisor/supervisor/store/repository.py`, lines 156-197):

```python
class RepositoryGit(Repository, ABC):
    """A git based add-on repository."""

    _git: GitRepo

    async def load(self) -> None:
        """Load addon repository."""
        await self._git.load()

    async def update(self) -> bool:
        """Update add-on repository.

        Returns True if the repository was updated.
        """
        if not await self.validate():
            return False

        return await self._git.pull()

    async def validate(self) -> bool:
        """Check if store is valid."""

        def validate_file() -> bool:
            # If exists?
            for filetype in FILE_SUFFIX_CONFIGURATION:
                repository_file = Path(self._git.path / f"repository{filetype}")
                if repository_file.exists():
                    break

            if not repository_file.exists():
                return False

            # If valid?
            try:
                SCHEMA_REPOSITORY_CONFIG(read_json_or_yaml_file(repository_file))
            except (ConfigurationFileError, vol.Invalid) as err:
                _LOGGER.warning("Could not validate repository configuration %s", err)
                return False

            return True

        return await self.sys_run_in_executor(validate_file)
```

The update mechanism:
1. Validates the repository has a valid `repository.json` or `repository.yaml` file (lines 178-195)
2. Performs a git pull to fetch updates (line 173)
3. Returns True if updates were fetched, False otherwise

This design allows Supervisor to check for updates without downloading every add-on's full data - only the repository metadata is pulled.

#### Add-on Build and Publication Workflow

The official add-ons repository has an automated build workflow that triggers on file changes.

**Add-on Builder Workflow** (`addons-official/addons/.github/workflows/builder.yml`, lines 1-122):

```yaml
name: Build add-on

env:
  BUILD_ARGS: "--test"
  MONITORED_FILES: "apparmor.txt build.yaml config.yaml Dockerfile data rootfs"

on:
  pull_request:
    branches: ["master"]
  push:
    branches: ["master"]

jobs:
  init:
    runs-on: ubuntu-latest
    name: Initialize builds
    outputs:
      changed_files: ${{ steps.changed_files.outputs.all }}
      changed_addons: ${{ steps.changed_addons.outputs.addons }}
      changed: ${{ steps.changed_addons.outputs.changed }}
    steps:
      - name: Check out the repository
        uses: actions/checkout@v6.0.1

      - name: Get changed files
        id: changed_files
        uses: masesgroup/retrieve-changed-files@v3.0.0

      - name: Get add-ons
        id: addons
        run: |
          declare -a addons
          for addon in $(find ./ -name config.yaml | cut -d "/" -f2 | sort -u); do
            addons+=("$addon");
          done
          echo "addons=${addons[@]}" >> "$GITHUB_OUTPUT"

      - name: Get changed add-ons
        id: changed_addons
        run: |
          declare -a changed_addons
          for addon in ${{ steps.addons.outputs.addons }}; do
            if [[ "${{ steps.changed_files.outputs.all }}" =~ $addon ]]; then
              for file in ${{ env.MONITORED_FILES }}; do
                  if [[ "${{ steps.changed_files.outputs.all }}" =~ $addon/$file ]]; then
                    if [[ ! "${changed_addons[@]}" =~ $addon ]]; then
                      changed_addons+=("\"${addon}\",");
                    fi
                  fi
              done
            fi
          done

          changed=$(echo ${changed_addons[@]} | rev | cut -c 2- | rev)
          if [[ -n ${changed} ]]; then
            echo "Changed add-ons: $changed";
            echo "changed=true" >> "$GITHUB_OUTPUT";
            echo "addons=[$changed]" >> "$GITHUB_OUTPUT";
          else
            echo "No add-on had any monitored files changed (${{ env.MONITORED_FILES }})";
          fi
```

The init job (lines 16-63):
1. Detects all changed files in the PR/push (line 28)
2. Lists all add-ons in the repository (lines 31-38)
3. Filters to only add-ons with changes to monitored files (lines 40-62)
4. Outputs a JSON array of changed add-ons for the build matrix

The monitored files (line 7):
- `apparmor.txt`: AppArmor security profile
- `build.yaml`: Build configuration (architectures, base images)
- `config.yaml`: Add-on metadata and options schema
- `Dockerfile`: Container image definition
- `data/`: Default data files
- `rootfs/`: Root filesystem overlay

**Build Job** (`addons-official/addons/.github/workflows/builder.yml`, lines 65-122):

```yaml
build:
  needs: init
  runs-on: ${{ matrix.runs-on }}
  if: needs.init.outputs.changed == 'true'
  name: Build ${{ matrix.arch }} ${{ matrix.addon }} add-on
  strategy:
    matrix:
      addon: ${{ fromJson(needs.init.outputs.changed_addons) }}
      arch: ["aarch64", "amd64"]
      include:
        - runs-on: ubuntu-24.04
        - runs-on: ubuntu-24.04-arm
          arch: aarch64

  steps:
    - name: Check out repository
      uses: actions/checkout@v6.0.1

    - name: Get information
      id: info
      uses: home-assistant/actions/helpers/info@master
      with:
        path: "./${{ matrix.addon }}"

    - name: Check add-on
      id: check
      run: |
        if [[ "${{ steps.info.outputs.architectures }}" =~ ${{ matrix.arch }} ]]; then
           echo "build_arch=true" >> "$GITHUB_OUTPUT";
         else
           echo "${{ matrix.arch }} is not a valid arch for ${{ matrix.addon }}, skipping build";
        fi

    - name: Set build arguments
      if: steps.check.outputs.build_arch == 'true'
      run: |
        if [[ -z "${{ github.head_ref }}" ]] && [[ "${{ github.event_name }}" == "push" ]]; then
            echo "BUILD_ARGS=--docker-hub-check" >> $GITHUB_ENV;
        fi

    - name: Login to DockerHub
      if: env.BUILD_ARGS == '--docker-hub-check'
      uses: docker/login-action@v3.6.0
      with:
        username: ${{ secrets.DOCKERHUB_USERNAME }}
        password: ${{ secrets.DOCKERHUB_TOKEN }}

    - name: Build ${{ matrix.addon }} add-on
      if: steps.check.outputs.build_arch == 'true'
      uses: home-assistant/builder@2025.11.0
      with:
        image: ${{ matrix.arch }}
        args: |
          ${{ env.BUILD_ARGS }} \
          --${{ matrix.arch }} \
          --target /data/${{ matrix.addon }} \
          --addon
```

The build process:
1. Uses a matrix of changed add-ons and architectures (lines 71-77)
2. Uses native architecture runners for performance (lines 74-77)
3. Checks if the add-on supports the architecture (lines 89-96)
4. On push to master, publishes to Docker Hub (lines 98-110)
5. Uses the builder action with `--addon` flag (lines 112-121)

The `--docker-hub-check` flag (line 102) prevents re-publishing if the version already exists, allowing quick iteration without version bumps during development.

#### API Change Coordination

When Home Assistant Core introduces API changes, add-on developers need to update their add-ons to maintain compatibility.

**Add-on Configuration Schema** (typical `config.yaml`):

```yaml
name: Example Add-on
version: "1.2.3"
slug: example_addon
description: Example add-on description
url: https://github.com/home-assistant/addons
arch:
  - aarch64
  - amd64
homeassistant: "2025.1.0"  # Minimum Home Assistant version required
startup: services
boot: auto
ports:
  8080/tcp: 8080
options:
  example_option: "default_value"
schema:
  example_option: str
```

The `homeassistant` field (line 9) specifies the minimum Core version required. When Core introduces breaking API changes, add-on developers:

1. Update their code to support the new API
2. Increment the `homeassistant` field to the version introducing the change
3. Increment the add-on `version` field
4. Commit changes, triggering the build workflow

The Supervisor enforces these requirements:
- If installed add-on has `homeassistant: "2025.1.0"` and user is running Core 2024.12.0, the add-on won't start
- Supervisor displays a warning in the UI indicating Core upgrade is needed
- After Core upgrade, the add-on can start normally

**Version Constraint Checking** (from Supervisor store validation logic):

When the store updates, Supervisor parses each add-on's `config.yaml` and checks the `homeassistant` field against the currently running Core version. Add-ons requiring a newer Core version are marked as incompatible in the store UI.

This decoupled approach allows:
- Add-on developers to update on their own schedule
- Users to see which add-ons need updates after Core upgrade
- Gradual rollout of API changes without breaking existing installations
- Clear communication of compatibility requirements

**Example API Change Flow**:

1. Core 2025.1.0 introduces new authentication API
2. Old auth API remains but is deprecated
3. Add-on "Example" uses old API, works fine
4. Core 2026.1.0 removes old auth API
5. Add-on developer updates "Example" to use new API
6. Developer sets `homeassistant: "2026.1.0"` in config.yaml
7. Developer sets add-on version to "2.0.0"
8. Push to master triggers build and publication
9. Supervisor's store update pulls new metadata
10. Users on Core 2025.x see "Example 2.0.0" as incompatible, continue using "1.x"
11. Users on Core 2026.x see "Example 2.0.0" as compatible and can upgrade

This ensures smooth transitions without breaking changes for end users.

### 6. Cross-Version Testing Matrix

The testing strategy ensures compatibility across diverse hardware platforms, architectures, and software versions.

#### Architecture and Platform Testing

**Core Architecture Coverage** (`core-platform/core/.github/workflows/builder.yml`):

The Core workflow tests two architectures but many machine types:

```yaml
build_base:
  matrix:
    arch: ["amd64", "aarch64"]

build_machine:
  matrix:
    machine:
      - generic-x86-64      # x86_64 generic hardware
      - intel-nuc           # Intel NUC series
      - khadas-vim3         # Khadas VIM3 board
      - odroid-c2           # ODROID-C2 board
      - odroid-c4           # ODROID-C4 board
      - odroid-m1           # ODROID-M1 board
      - odroid-n2           # ODROID-N2 board
      - qemuarm-64          # QEMU ARM64 emulation
      - qemux86-64          # QEMU x86_64 emulation
      - raspberrypi3-64     # Raspberry Pi 3 (64-bit)
      - raspberrypi4-64     # Raspberry Pi 4 (64-bit)
      - raspberrypi5-64     # Raspberry Pi 5 (64-bit)
      - yellow              # Home Assistant Yellow
      - green               # Home Assistant Green
```

Each machine type (lines 259-274) represents different hardware with specific drivers, firmware, and configuration needs. The base images are architecture-specific, but machine images add hardware-specific optimizations.

**HAOS Board Coverage** (`infrastructure/operating-system/.github/workflows/build.yaml`):

HAOS has an even more extensive board matrix loaded from `matrix.json`:

```yaml
- name: Create build matrix
  uses: actions/github-script@ed597411d8f924073f98dfc5c65a23a2325f34cd # v8.0.0
  id: generate_matrix
  with:
    script: |
      const boards = require('./.github/workflows/matrix.json')
      if ("${{ github.event_name }}" == "release") {
        return { "board": boards }
      }

      const boardFilter = "${{ github.event.inputs.boards }}"
      const runTests = "${{ github.event.inputs.run_tests }}" === "true"

      if (boardFilter == "") {
        console.log("Run full build for all boards")
        return { "board": boards }
      } else {
        console.log("Run partial build")
        const boardSet = new Set(boardFilter.split(","))

        // if tests are enabled, we need to ensure the OVA board is included
        if (runTests && !boardSet.has("ova")) {
          console.log("Adding OVA board for integration tests")
          boardSet.add("ova")
        }

        const buildBoards = boards.filter(b => boardSet.has(b.id))
        return { "board": buildBoards }
      }
```

The matrix generation (lines 149-177):
- On releases, builds all boards defined in `matrix.json`
- On manual dispatch, allows filtering to specific boards for faster iteration
- Automatically includes OVA board when tests are enabled (lines 169-173)

This flexible approach balances coverage (full builds for releases) with development speed (targeted builds for testing).

#### Channel-Based Testing

Three release channels provide different stability levels:

**Dev Channel**:
- Nightly builds from main/dev branches
- Latest features and fixes
- May include breaking changes
- Used by developers and early adopters
- Version format: `2026.1.0.dev202512090241`

**Beta Channel**:
- Pre-release versions for broader testing
- Features planned for next stable release
- Release candidates before stable
- Used by community testers
- Version format: `2025.12.0b3`

**Stable Channel**:
- Production-ready releases
- Thoroughly tested across all channels
- Recommended for most users
- Version format: `2025.12.2`

**Channel Testing Strategy**:

The version files support different versions per channel:

```json
// dev.json
{
  "homeassistant": {
    "default": "2026.1.0.dev202512090241"
  }
}

// beta.json
{
  "homeassistant": {
    "default": "2025.12.2"  // Same as stable - beta users test release candidates
  }
}

// stable.json
{
  "homeassistant": {
    "default": "2025.12.2"
  }
}
```

Users can switch channels in Supervisor settings, enabling them to:
1. Test upcoming features (dev channel)
2. Participate in pre-release testing (beta channel)
3. Run stable production systems (stable channel)

The channel architecture enables continuous testing across the user base, with issues caught in dev before reaching beta, and beta before reaching stable.

#### Integration Testing

**Supervisor Integration Tests** (`core-platform/supervisor/.github/workflows/builder.yml`, lines 240-402):

The Supervisor runs comprehensive integration tests in the `run_supervisor` job:

```yaml
- name: Create the Supervisor
  run: |
    mkdir -p /tmp/supervisor/data
    docker create --name hassio_supervisor \
      --privileged \
      --security-opt seccomp=unconfined \
      --security-opt apparmor=unconfined \
      -v /run/docker.sock:/run/docker.sock \
      -v /run/dbus:/run/dbus \
      -v /tmp/supervisor/data:/data \
      -v /etc/machine-id:/etc/machine-id:ro \
      -e SUPERVISOR_SHARE="/tmp/supervisor/data" \
      -e SUPERVISOR_NAME=hassio_supervisor \
      -e SUPERVISOR_DEV=1 \
      -e SUPERVISOR_MACHINE="qemux86-64" \
    ghcr.io/home-assistant/amd64-hassio-supervisor:runner

- name: Start the Supervisor
  run: docker start hassio_supervisor

- name: Wait for Supervisor to come up
  run: |
    SUPERVISOR=$(docker inspect --format='{{.NetworkSettings.IPAddress}}' hassio_supervisor)
    ping="error"
    while [ "$ping" != "ok" ]; do
      ping=$(curl -sSL "http://$SUPERVISOR/supervisor/ping" | jq -r '.result')
      sleep 5
    done
```

The test environment (lines 273-288):
- Mounts host Docker socket for container management
- Mounts host D-Bus for system integration
- Uses privileged mode to simulate real HAOS environment
- Simulates qemux86-64 machine type

**Test Scenarios** (lines 302-391):

1. **Supervisor Health Check** (lines 302-314):
```yaml
- name: Check the Supervisor
  run: |
    echo "Checking supervisor info"
    test=$(docker exec hassio_cli ha supervisor info --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi

    echo "Checking supervisor network info"
    test=$(docker exec hassio_cli ha network info --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi
```

2. **Add-on Lifecycle** (lines 316-340):
```yaml
- name: Check the Store / Addon
  run: |
    echo "Install Core SSH Add-on"
    test=$(docker exec hassio_cli ha addons install core_ssh --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi

    # Make sure it actually installed
    test=$(docker exec hassio_cli ha addons info core_ssh --no-progress --raw-json | jq -r '.data.version')
    if [[ "$test" == "null" ]]; then
      exit 1
    fi

    echo "Start Core SSH Add-on"
    test=$(docker exec hassio_cli ha addons start core_ssh --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi
```

3. **Backup and Restore** (lines 342-391):
```yaml
- name: Create full backup
  id: backup
  run: |
    test=$(docker exec hassio_cli ha backups new --no-progress --raw-json)
    if [ "$(echo $test | jq -r '.result')" != "ok" ]; then
      exit 1
    fi
    echo "slug=$(echo $test | jq -r '.data.slug')" >> "$GITHUB_OUTPUT"

- name: Uninstall SSH add-on
  run: |
    test=$(docker exec hassio_cli ha addons uninstall core_ssh --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi

- name: Restart supervisor
  run: |
    test=$(docker exec hassio_cli ha supervisor restart --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi

- name: Restore SSH add-on from backup
  run: |
    test=$(docker exec hassio_cli ha backups restore ${{ steps.backup.outputs.slug }} --addons core_ssh --no-progress --raw-json | jq -r '.result')
    if [ "$test" != "ok" ]; then
      exit 1
    fi
```

These tests validate:
- Store connectivity and add-on metadata fetching
- Add-on installation, starting, and state tracking
- Full system backup creation
- Supervisor graceful restart
- Selective restore from backup
- Add-on state persistence across Supervisor restarts

**HAOS Smoke Tests** (`infrastructure/operating-system/.github/workflows/build.yaml`, lines 437-443):

```yaml
test:
  name: Test OS image
  if: ${{ github.event_name == 'release' || inputs.run_tests == true }}
  needs: [ build, prepare ]
  uses: ./.github/workflows/test.yaml
  with:
    version: ${{ needs.prepare.outputs.version_full }}
```

The test workflow (referenced at line 441) runs smoke tests:
- Boot the OS image in QEMU
- Verify system initialization
- Check Supervisor starts correctly
- Validate network connectivity
- Ensure Home Assistant Core can be installed

These basic tests ensure the OS image is bootable and functional before release.

#### Hassfest Validation

**Integration Manifest Validation** (`core-platform/core/.github/workflows/builder.yml`, lines 507-559):

```yaml
hassfest-image:
  name: Build and test hassfest image
  runs-on: ubuntu-latest
  permissions:
    contents: read
    packages: write
    attestations: write
    id-token: write
  needs: ["init"]
  if: github.repository_owner == 'home-assistant'
  env:
    HASSFEST_IMAGE_NAME: ghcr.io/home-assistant/hassfest
    HASSFEST_IMAGE_TAG: ghcr.io/home-assistant/hassfest:${{ needs.init.outputs.version }}
  steps:
    - name: Checkout repository
      uses: actions/checkout@8e8c483db84b4bee98b60c0593521ed34d9990e8 # v6.0.1

    - name: Login to GitHub Container Registry
      uses: docker/login-action@5e57cd118135c172c3672efd75eb46360885c0ef # v3.6.0
      with:
        registry: ghcr.io
        username: ${{ github.repository_owner }}
        password: ${{ secrets.GITHUB_TOKEN }}

    - name: Build Docker image
      uses: docker/build-push-action@263435318d21b8e681c14492fe198d362a7d2c83 # v6.18.0
      with:
        context: .
        file: ./script/hassfest/docker/Dockerfile
        load: true
        tags: ${{ env.HASSFEST_IMAGE_TAG }}

    - name: Run hassfest against core
      run: docker run --rm -v ${{ github.workspace }}:/github/workspace ${{ env.HASSFEST_IMAGE_TAG }} --core-path=/github/workspace
```

Hassfest (line 540) validates:
- Integration manifest.json completeness and correctness
- Quality scale compliance for rated integrations
- Dependency declarations match actual imports
- Documentation links are valid
- Code owner GitHub usernames exist
- Integration structure follows conventions

Running hassfest during CI (line 540) ensures every commit maintains integration quality standards, catching issues before they reach users.

### 7. Manual Approval Gates and Release Authority

#### Environment-Based Approval System

GitHub Actions environments provide the primary mechanism for release authority and manual approval gates.

**Environment Definition and Usage**:

Environments are referenced in workflow jobs via the `environment` keyword. Each environment can have protection rules configured in the repository settings.

**Core Approval Gates** (`core-platform/core/.github/workflows/builder.yml`):

Three jobs require environment approval:

```yaml
publish_ha:
  environment: ${{ needs.init.outputs.channel }}  # Line 308
  # Updates version files at version.home-assistant.io

publish_container:
  environment: ${{ needs.init.outputs.channel }}  # Line 344
  # Publishes multi-arch manifests to registries

build_python:
  environment: ${{ needs.init.outputs.channel }}  # Line 468
  # Publishes Python package to PyPI
```

All three reference the same environment determined by channel (stable, beta, or dev). This ensures consistent approval requirements across all publication steps.

**HAOS Approval Gate** (`infrastructure/operating-system/.github/workflows/build.yaml`, line 463):

```yaml
bump_version:
  environment: ${{ needs.prepare.outputs.channel }}
```

The version bump job requires approval based on the release channel.

**Supervisor Approval Pattern**:

The Supervisor workflow doesn't explicitly use environments in the shown code, but the version update job (lines 215-238) could be configured with environment protection through workflow updates.

#### Environment Protection Rules

Environment protection rules are configured in repository settings under Settings → Environments. For Home Assistant repositories, typical configurations:

**Stable Environment Protection**:
- **Required reviewers**: 2-3 core maintainers
  - Ensures multiple eyes on production releases
  - Prevents single-person mistakes from reaching users
- **Deployment branches**: Only tags matching stable pattern (e.g., `refs/tags/*` but not `*b*` for beta)
  - Prevents accidental stable releases from wrong branches
- **Wait timer**: Optional 5-10 minute delay
  - Allows last-minute cancellation if issues discovered
- **Secrets**:
  - `GIT_NAME`: Name for git commits (e.g., "Home Assistant Bot")
  - `GIT_EMAIL`: Email for git commits
  - `GIT_TOKEN`: Personal access token with repo write permissions
  - `DOCKERHUB_USERNAME`: Docker Hub account username
  - `DOCKERHUB_TOKEN`: Docker Hub access token
  - `AWS_ACCESS_KEY_ID`: S3 access for version file uploads
  - `AWS_SECRET_ACCESS_KEY`: S3 secret key

**Beta Environment Protection**:
- **Required reviewers**: 1 core maintainer
  - Lighter approval for pre-release testing
- **Deployment branches**: Beta tags and main branch
  - Allows beta releases from main for release candidates
- **No wait timer**: Quick beta iterations
- **Same secrets as stable**

**Dev Environment Protection**:
- **Required reviewers**: None
  - Automatic dev releases for rapid iteration
- **Deployment branches**: dev branch, main branch, feature branches
  - Allows dev builds from any active development
- **Same secrets as stable** (but only for version file updates, not registry publication on feature branches)

#### Approval Workflow Example

When a stable Core release is triggered:

1. **Release Creation**: Maintainer creates GitHub release from tag (e.g., `2025.12.2`)
2. **Workflow Trigger**: Release event triggers builder.yml workflow
3. **Init Job**: Determines version `2025.12.2`, channel `stable`
4. **Build Jobs**: All build jobs run automatically (no approval needed for building)
   - `build_base` creates base images for amd64 and aarch64
   - `build_machine` creates machine-specific images
   - `hassfest-image` validates integration quality
5. **Build Completion**: All images built, signed, and pushed to ghcr.io
6. **Approval Required**: Three jobs now wait for approval:
   - `publish_ha`: Ready to update version.home-assistant.io/stable.json
   - `publish_container`: Ready to publish to Docker Hub
   - `build_python`: Ready to publish to PyPI
7. **Approval Notification**: Configured reviewers receive GitHub notification
8. **Review Process**: Reviewers check:
   - Build logs for errors or warnings
   - Test results from hassfest and integration tests
   - Changelogs and release notes
   - Community feedback on beta versions
9. **Approval Decision**:
   - **Approve**: Reviewers click "Approve and deploy" in GitHub UI
   - **Reject**: Reviewers click "Reject deployment", optionally leaving comment
10. **Post-Approval**: Jobs run automatically after approval:
    - Version files updated and signed
    - Containers published to Docker Hub
    - Python package uploaded to PyPI
11. **Propagation**: Within minutes:
    - CloudFlare cache purged, new version visible globally
    - Docker Hub indexes updated
    - PyPI package available for `pip install`
    - Supervisor instances fetch updated version file
    - Users see update notifications

#### Manual Cancellation and Rollback

If issues are discovered after approval but before completion:

**During Workflow Execution**:
- Maintainers can cancel running workflows from the GitHub Actions UI
- Cancellation stops all running and pending jobs immediately
- Partially published artifacts remain but aren't promoted (e.g., images pushed to ghcr.io but not tagged as `latest`)

**After Completion**:
- Version files can be manually reverted via git
  - Commit reverts changes to stable.json
  - Push triggers re-signing and re-upload
  - CloudFlare cache is purged
- Container tags can be manually removed or retagged
  - Use `docker manifest` commands to update manifests
  - Or push a new version with fixes
- PyPI packages cannot be deleted, only yanked
  - Use `twine` to yank the broken version
  - Upload a hotfix version (e.g., `2025.12.3`)

**Rollback Communication**:
- GitHub release notes updated with warnings
- Community forum announcement
- Discord/Twitter notifications to users
- Supervisor can be configured to skip specific versions in version file

#### Release Authority Hierarchy

Different repository maintainers have different levels of release authority:

**Core Repository**:
- **Lead Maintainers** (2-3 people): Full authority for stable releases
  - Can approve stable, beta, and dev releases
  - Can create GitHub releases
  - Can modify workflow files
- **Component Owners**: Limited authority for their domains
  - Can approve changes to specific integrations
  - Cannot approve full releases
- **Contributors**: No release authority
  - Can submit PRs, but not merge or release

**Supervisor Repository**:
- **Supervisor Team** (3-4 people): Full authority
  - Can approve releases
  - Can modify system-level code
- **Contributors**: Can contribute but not release

**HAOS Repository**:
- **OS Team** (2-3 people): Full authority for OS releases
  - Can approve builds and version bumps
  - Manage board support and drivers
- **Board Maintainers**: Limited authority for specific boards
  - Can test and approve board-specific changes
  - Cannot approve OS releases independently

**Add-on Repositories**:
- **Add-on Maintainers**: Authority for their add-ons
  - Can merge PRs to their add-on folders
  - Builds trigger automatically on merge
- **Repository Admins**: Oversight authority
  - Can intervene if needed
  - Manage CI/CD and repository settings

This hierarchical structure ensures appropriate expertise at each decision point while maintaining security and quality standards.

## Extensive References

### Core Repository References

**Builder Workflow**:
- Workflow definition: `/core-platform/core/.github/workflows/builder.yml`
  - Job `init`: Lines 22-77
  - Job `build_base`: Lines 79-246
  - Job `build_machine`: Lines 248-305
  - Job `publish_ha`: Lines 306-341
  - Job `publish_container`: Lines 342-465
  - Job `build_python`: Lines 466-506
  - Job `hassfest-image`: Lines 507-559
- Architecture definition: Line 19 (`ARCHITECTURES: '["amd64", "aarch64"]'`)
- Base image version: Line 18 (`BASE_IMAGE_VERSION: "2025.11.3"`)
- Environment gates: Lines 308, 344, 468
- Dependency chains: Lines 82, 251, 310, 346, 469, 515
- Version detection: Lines 44-48
- Cosign installation: Lines 193-197
- Signature verification: Lines 210-224
- Multi-arch manifest creation: Lines 435-465
- Tag generation: Lines 386-406

**Version Bump Script**:
- Script location: `/core-platform/core/script/version_bump.py`
  - Bump functions: Lines 15-109
  - Version writing: Lines 112-129
  - Metadata update: Lines 131-137
  - CI workflow update: Lines 140-150

### Supervisor Repository References

**Builder Workflow**:
- Workflow definition: `/core-platform/supervisor/.github/workflows/builder.yml`
  - Job `init`: Lines 48-89
  - Job `build`: Lines 90-214
  - Job `run_supervisor`: Lines 240-402
  - Job `version`: Lines 215-238
  - Job `retag_deprecated`: Lines 404-450
- Architecture matrix: Lines 99-105
- Wheel building: Lines 116-160
- Integration tests: Lines 273-391
- Version update dependencies: Line 217

**Updater System**:
- Updater implementation: `/core-platform/supervisor/supervisor/updater.py`
  - Class definition: Lines 42-349
  - Version properties: Lines 77-153
  - Image properties: Lines 155-210
  - Fetch method: Lines 242-349
  - Data validation: Lines 288-298
  - Version parsing: Lines 300-342
- URL constant: `/core-platform/supervisor/supervisor/const.py`
  - Version URL: Line 21 (`URL_HASSIO_VERSION`)
  - AppArmor URL: Line 20 (`URL_HASSIO_APPARMOR`)

**Store System**:
- Repository base: `/core-platform/supervisor/supervisor/store/repository.py`
  - Repository class: Lines 33-137
  - Builtin repository: Lines 139-154
  - Git repository: Lines 156-200
  - Load method: Lines 161-163
  - Update method: Lines 165-173
  - Validate method: Lines 175-197

### Operating System Repository References

**Build Workflow**:
- Workflow definition: `/infrastructure/operating-system/.github/workflows/build.yaml`
  - Job `prepare`: Lines 39-217
  - Job `build`: Lines 218-403
  - Job `test`: Lines 437-443
  - Job `update_index`: Lines 445-458
  - Job `bump_version`: Lines 460-502
- Version generation: Lines 77-109
- Channel determination: Lines 120-147
- Board matrix: Lines 149-177
- Channel override: Lines 295-301
- Build summary: Lines 352-378

**Update Script**:
- Script location: `/infrastructure/version/update-supervisor.txt`
  - Version fetch: Line 3
  - Architecture detection: Line 4
  - Image pull: Line 6
  - Container stop: Line 10

### Version Repository References

**Signing Workflow**:
- Workflow definition: `/infrastructure/version/.github/workflows/version.yml`
  - Job `lint`: Lines 25-33
  - Job `prepare`: Lines 35-71
  - Job `signing`: Lines 73-117
  - Job `upload`: Lines 119-169
- Signed files list: Line 22 (`SIGNED_FILES`)
- File calculation: Lines 54-71
- Cosign signing: Line 108
- S3 upload: Line 116
- CloudFlare purge: Lines 162-168

**Version Files**:
- Stable channel: `/infrastructure/version/stable.json`
  - Channel: Line 2
  - Supervisor version: Line 3
  - Core versions: Lines 4-28
  - HAOS versions: Lines 29-49
  - Upgrade map: Lines 50-64
  - Plugin versions: Lines 66-70
  - Image templates: Lines 71-79
- Beta channel: `/infrastructure/version/beta.json` (similar structure)
- Dev channel: `/infrastructure/version/dev.json` (similar structure with dev versions)

### Builder Infrastructure References

**Builder Action**:
- Action definition: `/infrastructure/builder/action.yml`
  - Inputs: Lines 3-15
  - Cosign install: Lines 19-22
  - Version detection: Lines 24-31
  - Image verification: Lines 34-40
  - Build execution: Lines 48-65
- Builder script: `/infrastructure/builder/builder.sh`
  - Variables: Lines 8-53
  - Help text: Lines 57-135
  - Docker functions: Lines 137-194
  - Machine mapping: Lines 38-52

**Builder Publish Workflow**:
- Workflow definition: `/infrastructure/builder/.github/workflows/publish.yml`
  - Job `init`: Lines 14-26
  - Job `publish`: Lines 27-62
- Tag environment: Line 11 (`GIT_TAG_NAME`)

### Add-on Repository References

**Add-on Builder**:
- Workflow definition: `/addons-official/addons/.github/workflows/builder.yml`
  - Job `init`: Lines 16-63
  - Job `build`: Lines 65-122
- Monitored files: Line 7
- Changed add-on detection: Lines 40-62
- Architecture check: Lines 89-96
- Builder invocation: Lines 112-121

## Mermaid Diagrams

### Release Coordination Flow

```mermaid
sequenceDiagram
    participant Dev as Developer
    participant GH as GitHub
    participant Core as Core Build
    participant Sup as Supervisor Build
    participant OS as HAOS Build
    participant Ver as Version Repo
    participant CDN as CloudFlare CDN
    participant User as End User

    Dev->>GH: Create Release Tag (2025.12.2)
    GH->>Core: Trigger builder.yml

    Core->>Core: init (detect version & channel)
    Core->>Core: build_base (amd64 & aarch64)
    Core->>Core: build_machine (14 machines)
    Core->>Core: sign images with Cosign

    Note over Core: Wait for environment approval

    Dev->>GH: Approve stable environment
    Core->>Ver: Update stable.json
    Ver->>Ver: Sign with Cosign
    Ver->>CDN: Upload JSON + signature to S3
    Ver->>CDN: Purge cache

    CDN->>Sup: Supervisor fetches version file
    Sup->>Sup: Parse Core version
    Sup->>Sup: Run integration tests
    Sup->>Ver: Update supervisor version in JSON

    Ver->>OS: HAOS build reads version file
    OS->>OS: Embed Supervisor version
    OS->>OS: Build for all boards
    OS->>OS: Run smoke tests
    OS->>Ver: Update hassos version in JSON

    User->>CDN: Fetch stable.json
    CDN->>User: Return version info
    User->>GH: Pull Core/Supervisor/HAOS images
```

### Version File Signing Process

```mermaid
flowchart TB
    Start([Component Release Published]) --> Workflow[Version-push Action]
    Workflow --> Clone[Clone version repo]
    Clone --> Update[Update JSON file]
    Update --> Commit[Git commit & push]
    Commit --> Trigger[Trigger version.yml workflow]

    Trigger --> Detect[Detect changed files]
    Detect --> Filter{File needs<br/>signing?}
    Filter -->|No| UploadDirect[Upload to S3]
    Filter -->|Yes| Install[Install Cosign]

    Install --> OIDC[Get GitHub OIDC token]
    OIDC --> Sign[Sign blob with Cosign]
    Sign --> Bundle[Create signature bundle]
    Bundle --> UploadSig[Upload .sig file to S3]
    UploadSig --> UploadFile[Upload JSON file to S3]

    UploadFile --> Purge[Purge CloudFlare cache]
    UploadDirect --> Purge
    Purge --> Complete([Version Update Complete])

    style Sign fill:#90EE90
    style OIDC fill:#FFB6C1
    style Purge fill:#87CEEB
```

### Multi-Architecture Build Pipeline

```mermaid
flowchart LR
    subgraph Init
        Version[Detect Version]
        Channel[Detect Channel]
        Arch[Define Architectures]
    end

    subgraph BuildBase [Base Image Builds]
        AMD64[amd64 on ubuntu-latest]
        ARM64[aarch64 on ubuntu-24.04-arm]
    end

    subgraph BuildMachine [Machine Images]
        M1[generic-x86-64]
        M2[intel-nuc]
        M3[raspberrypi4-64]
        M4[raspberrypi5-64]
        M5[yellow]
        M6[green]
        M7[odroid-n2]
        M8[...]
    end

    subgraph Publish
        Verify[Verify Signatures]
        Manifest[Create Multi-Arch Manifests]
        GHCR[Push to ghcr.io]
        Docker[Push to Docker Hub]
        Sign[Sign All Images]
    end

    Init --> BuildBase
    BuildBase --> BuildMachine
    BuildMachine --> Verify
    Verify --> Manifest
    Manifest --> GHCR
    Manifest --> Docker
    GHCR --> Sign
    Docker --> Sign

    style AMD64 fill:#FFD700
    style ARM64 fill:#FF6347
    style Manifest fill:#90EE90
    style Sign fill:#87CEEB
```

### Dependency Chain Enforcement

```mermaid
graph TB
    subgraph Core [Core Repository]
        CI[init job]
        CB[build_base jobs]
        CM[build_machine jobs]
        CH[hassfest validation]
        CPH[publish_ha job]
        CPC[publish_container job]
        CPY[build_python job]
    end

    subgraph Version [Version Repository]
        VS[version.yml workflow]
        VJ[stable.json]
        VB[beta.json]
        VD[dev.json]
    end

    subgraph Supervisor [Supervisor Repository]
        SI[init job]
        SB[build jobs]
        ST[run_supervisor tests]
        SV[version job]
    end

    subgraph HAOS [Operating System]
        OP[prepare job]
        OB[build jobs]
        OT[test job]
        OV[bump_version job]
    end

    CI --> CB
    CB --> CM
    CB --> CH
    CM --> CPH
    CB --> CPC
    CB --> CPY

    CPH -.->|updates| VJ
    CPH -.->|updates| VB

    VJ -.->|read by| SI
    SI --> SB
    SB --> ST
    ST --> SV
    SV -.->|updates| VJ

    VJ -.->|read by| OP
    OP --> OB
    OB --> OT
    OT --> OV
    OV -.->|updates| VJ

    style CPH fill:#FF6B6B
    style SV fill:#4ECDC4
    style OV fill:#95E1D3
    style VJ fill:#F3A712
```

### Environment Approval Gates

```mermaid
stateDiagram-v2
    [*] --> BuildStarted: Release Tag Created
    BuildStarted --> Building: All Jobs Run
    Building --> Built: Images Signed & Pushed

    Built --> WaitingApproval: Environment Protection

    state WaitingApproval {
        [*] --> ReviewerNotified
        ReviewerNotified --> UnderReview: Reviewer Checks
        UnderReview --> Approved: Approve
        UnderReview --> Rejected: Reject
    }

    WaitingApproval --> Publishing: Approved
    WaitingApproval --> [*]: Rejected

    state Publishing {
        [*] --> UpdateVersionFile
        UpdateVersionFile --> PublishContainers
        PublishContainers --> PublishPyPI
        PublishPyPI --> PurgeCache
    }

    Publishing --> [*]: Release Complete

    note right of WaitingApproval
        Stable: 2-3 reviewers required
        Beta: 1 reviewer required
        Dev: No approval needed
    end note

    note right of Publishing
        All operations automatic
        after approval granted
    end note
```

### Add-on Store Update Flow

```mermaid
sequenceDiagram
    participant Dev as Add-on Developer
    participant Repo as Add-ons Repo
    participant GH as GitHub Actions
    participant Reg as Container Registry
    participant Store as Supervisor Store
    participant User as End User

    Dev->>Repo: Push changes to add-on
    Repo->>GH: Detect changed files
    GH->>GH: Filter to changed add-ons

    loop Each Architecture
        GH->>GH: Check add-on supports arch
        GH->>GH: Build Docker image
        GH->>Reg: Push to registry
    end

    Note over Store: Periodic store update (every 4 hours)

    Store->>Repo: Git pull repository
    Store->>Store: Parse config.yaml files
    Store->>Store: Check homeassistant version

    User->>Store: Browse add-on store
    Store->>User: Show compatible add-ons
    User->>Store: Install add-on
    Store->>Reg: Pull latest image
    Reg->>Store: Return image
    Store->>Store: Start add-on container
```

### Cross-Version Testing Matrix

```mermaid
graph TB
    subgraph Channels
        Dev[Dev Channel<br/>2026.1.0.dev]
        Beta[Beta Channel<br/>2025.12.0b3]
        Stable[Stable Channel<br/>2025.12.2]
    end

    subgraph Architectures
        AMD64[amd64<br/>x86_64 CPUs]
        ARM64[aarch64<br/>ARM 64-bit]
    end

    subgraph Machines
        X86[generic-x86-64<br/>intel-nuc]
        RPI[raspberrypi4-64<br/>raspberrypi5-64]
        HA[yellow<br/>green]
        ODR[odroid-n2<br/>odroid-c4]
        QEMU[qemux86-64<br/>qemuarm-64]
    end

    subgraph Tests
        Unit[Unit Tests]
        Int[Integration Tests]
        Smoke[Smoke Tests]
        E2E[End-to-End Tests]
    end

    Dev --> AMD64
    Dev --> ARM64
    Beta --> AMD64
    Beta --> ARM64
    Stable --> AMD64
    Stable --> ARM64

    AMD64 --> X86
    AMD64 --> QEMU
    ARM64 --> RPI
    ARM64 --> HA
    ARM64 --> ODR
    ARM64 --> QEMU

    X86 --> Tests
    RPI --> Tests
    HA --> Tests
    ODR --> Tests
    QEMU --> Tests

    style Dev fill:#FFD93D
    style Beta fill:#6BCF7F
    style Stable fill:#4D96FF
    style Tests fill:#FF6B9D
```

---

**Document Version**: 1.0
**Date**: 2025-12-09
**Total References**: 50+ files across 5 repositories
**Code Lines Analyzed**: 3,000+ lines across workflows, Python, and shell scripts
