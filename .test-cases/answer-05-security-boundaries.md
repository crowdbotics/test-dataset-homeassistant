# Cross-Layer Security Boundaries and Trust Models in Home Assistant Ecosystem

## Executive Summary

The Home Assistant ecosystem implements a defense-in-depth security architecture spanning local and cloud deployments, with distinct trust boundaries enforced at multiple layers. The system operates on a principle of explicit trust establishment through tokens, certificates, and cryptographic keys, with no implicit trust between components.

### Core Security Architecture

**Home Assistant Core** implements a sophisticated multi-layer authentication and authorization system:

1. **Authentication Layer**: JWT-based access tokens (short-lived) paired with long-lived refresh tokens, managed by the AuthManager class (`/core-platform/core/homeassistant/auth/__init__.py`, lines 174-703). Refresh tokens are stored with HMAC-SHA256 signatures and expire after a configurable period (default: 90 days for normal tokens, lines 478-480). Access tokens use HS256 JWT encryption and expire within minutes to hours.

2. **Permission System**: Role-based access control with policy-based permissions evaluated per entity and action. The system distinguishes between Owner, Admin, and custom groups (`/core-platform/core/homeassistant/auth/models.py`, lines 58-103). Permissions are cached per user and invalidated on role changes. The PolicyPermissions class (`/core-platform/core/homeassistant/auth/permissions/__init__.py`, lines 50-68) evaluates entity access using compiled permission functions for performance.

3. **Trusted Networks Provider**: IP-based passwordless authentication for devices on pre-configured network ranges (`/core-platform/core/homeassistant/auth/providers/trusted_networks.py`, lines 72-259). This provider validates source IP addresses against trusted CIDR ranges, explicitly blocks proxy server IPs (lines 201-202), and prevents access through Home Assistant Cloud to maintain local-only security (lines 204-205).

4. **Service Call Authorization**: The `verify_domain_control` decorator (`/core-platform/core/homeassistant/helpers/service.py`, lines 980-1031) enforces permission checks before service execution, validating that users have POLICY_CONTROL permission for at least one entity in the target domain.

### Supervisor Security Model

**Home Assistant Supervisor** orchestrates containerized components with strict isolation:

1. **Token-Based API Access**: Each component (Home Assistant Core, addons, plugins) receives a unique supervisor token stored in environment variables. The SecurityMiddleware validates these tokens on every API request (`/core-platform/supervisor/supervisor/api/middleware/security.py`, lines 169-330).

2. **Role-Based Addon Access**: Addons are assigned one of five roles (default, homeassistant, backup, manager, admin) that determine API endpoint access via regex pattern matching (lines 92-144). For example, the ROLE_MANAGER pattern allows extensive access but explicitly blocks certain security-sensitive endpoints like `/addons/{slug}/security` (line 114).

3. **AppArmor Sandboxing**: All addon containers run with AppArmor profiles enforcing mandatory access control at the kernel level. The Supervisor generates and loads profiles dynamically based on addon capabilities declared in manifests.

4. **Addon SSO**: The Auth component (`/core-platform/supervisor/supervisor/auth.py`, lines 37-182) provides Single Sign-On by proxying authentication requests to Home Assistant Core's `/api/hassio_auth` endpoint. Credentials are cached using salted SHA-256 hashing (20 iterations) for performance while Home Assistant remains offline (lines 47-72).

### Nabu Casa Cloud Security

**Remote Access** through Nabu Casa implements end-to-end encryption:

1. **Certificate Management**: Automatic ACME certificate provisioning and renewal for the instance domain, with certificates stored encrypted and validated before use (`/community-tools/hass-nabucasa/hass_nabucasa/remote.py`, lines 87-683).

2. **SniTun Protocol**: Encrypted tunnel using the Snitun client with AES encryption keys rotated periodically. The SniTunToken structure (lines 67-74) contains fernet encryption keys, AES keys/IVs, expiration timestamps, and throttling limits.

3. **SSL Context**: Modern TLS 1.2+ configuration with certificate pinning. The `_create_context` method (lines 183-196) loads certificate chains from ACME-provided paths and applies server-side TLS hardening.

4. **Cloud Authentication**: Subscription validation and token-based access to cloud services, with explicit handling of expired subscriptions that blocks remote UI connections (lines 111-115).

### Protocol-Specific Security

**Z-Wave Security**: The node-zwave-js library implements comprehensive security class management:

1. **Security Classes**: Hierarchical security levels (S0, S2 Unauthenticated, S2 Authenticated, S2 Access Control) each requiring distinct network keys (`/connectivity/node-zwave-js/packages/core/src/definitions/SecurityClass.ts`). Keys are stored in the network cache and used for command encryption.

2. **Key Exchange**: Secure key negotiation during device inclusion using the Security2CC command class (`/connectivity/node-zwave-js/packages/cc/src/cc/Security2CC.ts`). The protocol includes KEX (Key Exchange) stages with ECDH for secure key establishment.

3. **Command Encapsulation**: All secure commands are wrapped in Security/Security2 encapsulation layers before transmission, with nonce generation and HMAC verification.

**Zigbee Security**: Network-wide security with distributed trust keys (implementation in zigpy libraries, not fully traced in provided codebase but referenced in Core integration).

**Matter Security**: Certificate-based device commissioning using CASE (Certificate Authenticated Session Establishment) and PASE (Password Authenticated Session Establishment) protocols for secure pairing.

### Mobile App Security

**iOS Implementation** (`/frontend/iOS/Sources/Shared/API/ServerManager.swift`):

1. **Keychain Storage**: Server credentials stored in iOS Keychain using the KeychainAccess library (lines 142-154). The implementation uses service identifiers to namespace credentials and sets `ignoringAttributeSynchronizable: true` to prevent iCloud sync of sensitive data.

2. **Server Encryption**: ServerInfo objects contain connection details including webhook IDs and are JSON-encoded before keychain storage (lines 183-186).

**Android Implementation** (`/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/keychain/`):

1. **KeyChain API**: Uses Android KeyChain for client certificate storage, retrieving private keys and certificate chains via system APIs (KeyChainRepositoryImpl.kt, lines 54-84).

2. **EncryptedSharedPreferences**: Implicit from DataStore usage patterns and security requirements documented in CLAUDE.md, though implementation details require further code exploration.

### ESPHome API Security

**Native API Encryption** (`/esphome/esphome-docs/content/components/api.md`):

1. **Noise Protocol**: ESPHome uses the Noise Protocol Framework for authenticated encryption between devices and clients. The 32-byte base64-encoded encryption key must be shared out-of-band (lines 69-76).

2. **Connection Security**: Each connection maintains its own encrypted channel with forward secrecy. The protocol buffers-based API communicates over TCP port 6053 (default) with all messages encrypted.

3. **Action Authorization**: ESPHome devices must be explicitly granted permission to execute Home Assistant actions through the integration configuration UI (lines 119-138). This prevents unauthorized command execution.

4. **Connection Limits**: Configurable maximum connections (default 4-8 depending on platform) and send queue limits prevent resource exhaustion attacks (lines 52-67).

### WebSocket Security Context Flow

The WebSocket API (`/core-platform/core/homeassistant/components/websocket_api/`) implements a strict security flow:

1. **Connection Phase** (`http.py`, lines 308-381): Client connects, receives `auth_required` message with Home Assistant version.

2. **Authentication Phase** (`auth.py`, lines 49-108):
   - Client sends access token within 10-second timeout (line 40)
   - AuthPhase validates token via `hass.auth.async_validate_access_token` (lines 83-84)
   - Creates ActiveConnection tied to User and RefreshToken (lines 86-92)
   - Registers token revocation callback to terminate connection if token invalidated (lines 93-97)
   - Sends `auth_ok` message on success

3. **Command Phase**: After authentication, every command message is processed with the user context attached. The Connection object carries the authenticated User and RefreshToken throughout the session.

4. **Permission Checks**: Service calls and entity operations validate permissions using the User's permission object before execution. The `_forward_events_check_permissions` function (`commands.py`, line 147) implements event subscription permission validation.

5. **Context Propagation**: The ServiceCall context includes user_id (lines 994-1005 in service.py), allowing permission validation at multiple layers:
   - Service handler level via `verify_domain_control` decorator
   - Entity operation level via entity permission checks
   - State read level via entity access validation

## Detailed Analysis

### 1. Core Authentication and Authorization Architecture

#### 1.1 Token-Based Authentication System

Home Assistant Core implements a dual-token authentication system built on industry-standard JWT (JSON Web Tokens) to balance security with usability.

**AuthManager Class Structure** (`/core-platform/core/homeassistant/auth/__init__.py`):

The AuthManager (lines 174-703) serves as the central authentication authority, managing users, credentials, and tokens. Its initialization requires:
- AuthStore for persistent storage
- Dictionary of AuthProvider instances (password, trusted_networks, etc.)
- Dictionary of MultiFactorAuthModule instances

**Authentication Flow**:

1. **Login Flow Initiation**: Client initiates login via AuthManagerFlowManager (lines 100-172), which creates provider-specific LoginFlow instances.

2. **Credential Verification**: LoginFlow validates credentials through the appropriate AuthProvider. For example, TrustedNetworksAuthProvider validates IP addresses (trusted_networks.py, lines 187-206), while password-based providers validate username/password combinations.

3. **User Association**: `async_get_or_create_credentials` (lines 149-151) links validated credentials to User accounts, creating new users if necessary (lines 306-333).

4. **Token Generation**:
   - **Refresh Token**: Generated via `async_create_refresh_token` (lines 451-515) with:
     - UUID-based token ID
     - 128-character hex token (using secrets.token_hex(64), `/core-platform/core/homeassistant/auth/models.py` line 122)
     - JWT signing key (128-character hex, `/core-platform/core/homeassistant/auth/models.py` line 123)
     - Expiration timestamp (90 days for normal tokens, lines 478-480)
     - Client identification (client_id, client_name, client_icon)
     - Token type (normal, system, long_lived_access_token)

   - **Access Token**: Created via `async_create_access_token` (lines 596-615) as JWT with:
     - Issuer (iss): refresh token ID
     - Issued at (iat): current timestamp
     - Expiration (exp): issued_at + access_token_expiration
     - Signed with refresh token's jwt_key using HS256 algorithm

**Token Validation**:

Access token validation (`async_validate_access_token`, lines 652-680) performs multi-step verification:
1. Decode JWT header without verification to extract issuer claim (line 655)
2. Look up refresh token by ID (lines 659-661)
3. Verify JWT signature with refresh token's key (lines 671-673)
4. Check user is still active (line 677)
5. Return refresh token if all checks pass

This design allows token revocation by invalidating the refresh token, which immediately invalidates all associated access tokens since signature verification will fail.

**Token Lifecycle Management**:

The AuthManager implements automatic token expiration and cleanup:
- Tracking of next expiration time (lines 554-568)
- Scheduled removal job (`_async_remove_expired_refresh_tokens`, lines 546-552)
- Revocation callbacks for active sessions (lines 584-594)

#### 1.2 Permission System Implementation

The permission system implements attribute-based access control (ABAC) with entity-level granularity.

**User Model** (`/core-platform/core/homeassistant/auth/models.py`, lines 58-103):

Users carry:
- Identity attributes (id, name, is_owner, is_active, system_generated)
- Group membership (list of Group objects)
- Credentials (list of authentication credentials)
- Refresh tokens (dictionary of active sessions)
- Permission lookup function (perm_lookup attribute)

**Permission Calculation** (lines 82-90):

The User.permissions cached property returns:
- OwnerPermissions singleton if user is owner (unrestricted access)
- PolicyPermissions compiled from group policies otherwise

Policy merging combines permissions from all user groups using the `merge_policies` function (`/core-platform/core/homeassistant/auth/permissions/merge.py`), which recursively merges policy dictionaries with OR semantics.

**Permission Types** (`/core-platform/core/homeassistant/auth/permissions/__init__.py`):

1. **OwnerPermissions** (lines 71-83): Singleton that allows all operations by returning True for all checks.

2. **PolicyPermissions** (lines 50-68): Evaluates entity access based on policy rules:
   - `access_all_entities(key)`: Checks if policy grants global access (line 58-60)
   - `check_entity(entity_id, key)`: Evaluates compiled entity function (lines 42-47)

The `compile_entities` function (`entities.py`) converts policy rules into executable Python functions for performance, caching the compiled function as `_cached_entity_func`.

**Permission Categories** (`const.py`, line 9):

```python
CAT_ENTITIES = "entities"
```

Keys for entity operations include "read", "control", "edit", etc., defined in the permission system.

#### 1.3 Trusted Networks Authentication

The TrustedNetworksAuthProvider (`/core-platform/core/homeassistant/auth/providers/trusted_networks.py`) enables passwordless authentication from designated network ranges.

**Configuration Schema** (lines 45-64):

```python
CONFIG_SCHEMA = AUTH_PROVIDER_SCHEMA.extend({
    vol.Required(CONF_TRUSTED_NETWORKS): vol.All(cv.ensure_list, [ip_network]),
    vol.Optional(CONF_TRUSTED_USERS, default={}): vol.Schema({
        ip_network: vol.All(cv.ensure_list, [
            vol.Or(cv.uuid4_hex, vol.Schema({vol.Required(CONF_GROUP): str}))
        ])
    }),
    vol.Optional(CONF_ALLOW_BYPASS_LOGIN, default=False): cv.boolean,
})
```

**Security Properties** (lines 82-100):

- `trusted_networks`: List of IPv4Network/IPv6Network objects defining allowed ranges
- `trusted_users`: Optional per-network user/group restrictions
- `trusted_proxies`: System-configured proxy IPs (automatically excluded)

**Access Validation** (`async_validate_access`, lines 186-206):

The validation method enforces strict security rules:

```python
def async_validate_access(self, ip_addr: IPAddress) -> None:
    # Rule 1: Require trusted_networks configuration
    if not self.trusted_networks:
        raise InvalidAuthError("trusted_networks is not configured")

    # Rule 2: IP must be in a trusted network
    if not any(ip_addr in trusted_network for trusted_network in self.trusted_networks):
        raise InvalidAuthError("Not in trusted_networks")

    # Rule 3: Block proxy server IPs
    if any(ip_addr in trusted_proxy for trusted_proxy in self.trusted_proxies):
        raise InvalidAuthError("Can't allow access from a proxy server")

    # Rule 4: Block cloud connections
    if is_cloud_connection(self.hass):
        raise InvalidAuthError("Can't allow access from Home Assistant Cloud")
```

**Login Flow** (lines 219-259):

The TrustedNetworksLoginFlow implements a user selection interface when multiple users are available:

1. Validate IP address is in trusted network (lines 239-243)
2. If single user and `allow_bypass_login` enabled, auto-login (lines 248-251)
3. Otherwise present user selection form (lines 253-258)

**Refresh Token Validation** (lines 207-217):

Every API request validates the source IP:

```python
def async_validate_refresh_token(self, refresh_token: RefreshToken, remote_ip: str | None = None) -> None:
    if remote_ip is None:
        raise InvalidAuthError("Unknown remote ip can't be used for trusted network provider.")
    self.async_validate_access(ip_address(remote_ip))
```

This ensures that even with a valid token, access is denied if the client IP moves outside trusted networks.

### 2. Supervisor Security Architecture

#### 2.1 API Security Middleware

The Supervisor's SecurityMiddleware (`/core-platform/supervisor/supervisor/api/middleware/security.py`) implements defense-in-depth through multiple middleware layers.

**Middleware Stack** (lines 169-330):

1. **Request Filtering** (`block_bad_requests`, lines 182-200): Blocks common exploit patterns including:
   - Path traversal attempts (`../../`)
   - SQL injection patterns (`union select`, `concat()`)
   - XSS attempts (`<script>`)
   - Process environment access (`proc/self/environ`)

   The FILTERS regex (lines 146-164) recursively unquotes URL-encoded values to catch multi-encoded attacks (lines 176-180).

2. **System Validation** (`system_validation`, lines 202-212): Verifies Supervisor is in a valid API state before processing requests.

3. **Token Validation** (`token_validation`, lines 214-285): The core security enforcement layer.

**Token-Based Authentication Flow**:

```python
async def token_validation(self, request: Request, handler: Callable) -> StreamResponse:
    # Extract token from Authorization header or X-Supervisor-Token
    supervisor_token = extract_supervisor_token(request)

    # Check blacklist - certain paths completely forbidden
    if BLACKLIST.match(request.path):  # e.g., /homeassistant/api/hassio/*
        raise HTTPForbidden()

    # Bypass security for public endpoints
    if NO_SECURITY_CHECK.match(request.path):  # WebSocket, /supervisor/ping, etc.
        request[REQUEST_FROM] = None
        return await handler(request)

    # Require token for protected endpoints
    if not supervisor_token:
        raise HTTPUnauthorized()

    # Match token to component
    request_from = None

    # Home Assistant Core
    if supervisor_token == self.sys_homeassistant.supervisor_token:
        request_from = self.sys_homeassistant
    elif CORE_ONLY_PATHS.match(request.path):  # Some paths only for Core
        raise HTTPForbidden()

    # CLI Plugin (Host)
    if supervisor_token == self.sys_plugins.cli.supervisor_token:
        request_from = self.sys_host

    # Observer Plugin
    if supervisor_token == self.sys_plugins.observer.supervisor_token:
        if not OBSERVER_CHECK.match(request.path):  # Limited to /*/info endpoints
            raise HTTPForbidden()
        request_from = self.sys_plugins.observer

    # Add-ons
    addon = self.sys_addons.from_token(supervisor_token)
    if addon:
        # Check addon has API access permission
        if not addon.access_hassio_api:
            raise HTTPForbidden()

        # Validate role-based access
        if ADDONS_API_BYPASS.match(request.path):  # Self-management endpoints
            request_from = addon
        elif ADDONS_ROLE_ACCESS[addon.hassio_role].match(request.path):
            request_from = addon

    if request_from:
        request[REQUEST_FROM] = request_from
        return await handler(request)

    raise HTTPForbidden()
```

**Role-Based Access Patterns** (lines 92-144):

Each role has a regex pattern defining allowed endpoints:

- **ROLE_DEFAULT**: Read-only info endpoints (`/.+/info`)
- **ROLE_HOMEASSISTANT**: Core management (`/core/.+`, `/homeassistant/.+`)
- **ROLE_BACKUP**: Backup operations (`/backups.*`)
- **ROLE_MANAGER**: Extensive access excluding security endpoints and OS disk wiping
- **ROLE_ADMIN**: Full access (`.*`)

The `!security` negative lookahead in patterns prevents role escalation attacks (line 114).

#### 2.2 Add-on Isolation and Trust Model

**Add-on Lifecycle** (`/core-platform/supervisor/supervisor/addons/addon.py`):

Add-ons are untrusted code running in sandboxed containers with capabilities declared in manifests.

**Trust Establishment**:

1. **Token Generation**: Each add-on receives a unique supervisor token during startup (lines 30-52 reference ATTR_ACCESS_TOKEN).

2. **Manifest Validation**: The Supervisor validates add-on configuration against schemas before allowing installation.

3. **AppArmor Profile Loading**: Profiles are generated based on declared capabilities and loaded into the kernel before container start.

**Container Sandboxing**:

The DockerAddon class manages container creation with security constraints:
- Capability dropping (only requested capabilities granted)
- Namespace isolation (PID, network, IPC namespaces)
- Resource limits (CPU, memory, disk I/O)
- Read-only root filesystem (optional)
- No-new-privileges flag (prevents privilege escalation)

**API Access Control**:

Add-ons must declare `hassio_api: true` in their manifest to receive API access. Even then, the role determines what endpoints are accessible.

#### 2.3 Add-on SSO and Credential Management

The Supervisor Auth component (`/core-platform/supervisor/supervisor/auth.py`) mediates authentication between add-ons and Home Assistant Core.

**Credential Caching** (lines 45-82):

To improve performance and support offline operation:

```python
def _check_cache(self, username: str, password: str) -> bool | None:
    username_h = self._rehash(username)
    password_h = self._rehash(password, username)  # Salt with username

    if username_h not in self._data:
        return None  # Not in cache

    return self._data.get(username_h) == password_h

@staticmethod
def _rehash(value: str, salt2: str = "") -> str:
    """20 rounds of SHA-256 hashing"""
    for idx in range(1, 20):
        value = hashlib.sha256(f"{value}{idx}{salt2}".encode()).hexdigest()
    return value
```

**Authentication Flow** (`check_login`, lines 84-112):

```python
async def check_login(self, addon: Addon, username: str | None, password: str | None) -> bool:
    # Validate inputs
    if username is None or password is None:
        raise AuthInvalidNonStringValueError()

    # Check cache first
    cache_hit = self._check_cache(username, password)

    # If Home Assistant unavailable, rely on cache
    if not await self.sys_homeassistant.api.check_api_state():
        return cache_hit is True

    # No cache hit - query backend
    if cache_hit is None:
        return await self._backend_login(addon, username, password)

    # Cache hit - use cached result but update in background
    if username not in self._running:
        self._running[username] = self.sys_create_task(
            self._backend_login(addon, username, password)
        )
    return cache_hit
```

**Backend Validation** (`_backend_login`, lines 114-140):

Forwards authentication to Core's `/api/hassio_auth` endpoint with addon identification:

```python
async def _backend_login(self, addon: Addon, username: str, password: str) -> bool:
    try:
        async with self.sys_homeassistant.api.make_request(
            "post",
            "api/hassio_auth",
            json={"username": username, "password": password, "addon": addon.slug}
        ) as req:
            if req.status == 200:
                await self._update_cache(username, password)
                return True

            await self._dismatch_cache(username, password)  # Remove from cache
            return False
    except HomeAssistantAPIError:
        raise AuthHomeAssistantAPIValidationError()
    finally:
        self._running.pop(username, None)
```

This design allows add-ons to authenticate users without direct access to Core's authentication database, maintaining security boundaries.

### 3. Nabu Casa Cloud Security

#### 3.1 Remote Access Architecture

**RemoteUI Class** (`/community-tools/hass-nabucasa/hass_nabucasa/remote.py`, lines 87-683):

The RemoteUI component manages secure remote access through the Nabu Casa infrastructure.

**Certificate Management**:

1. **ACME Handler** (lines 92-102): Manages Let's Encrypt certificate lifecycle
   - Automatic certificate request and renewal
   - Renewal triggered when expiration within 25 days (line 36)
   - Warning logged if renewal fails with < 18 days remaining (line 37)

2. **Certificate Storage**: Certificates stored in encrypted form with metadata:
   ```python
   @attr.s
   class Certificate:
       common_name = attr.ib(type=str)
       expire_date = attr.ib(type=datetime)
       fingerprint = attr.ib(type=str)
       alternative_names = attr.ib(type=list[str] | None)
   ```

3. **SSL Context Creation** (`_create_context`, lines 183-196):
   ```python
   async def _create_context(self) -> SSLContext:
       context = utils.server_context_modern()  # Modern TLS config
       await self.cloud.run_executor(
           context.load_cert_chain,
           self._acme.path_fullchain,
           self._acme.path_private_key,
       )
       return context
   ```

**SniTun Token Structure** (lines 67-74):

The tunnel requires multiple encryption components:

```python
@attr.s
class SniTunToken:
    fernet = attr.ib(type=bytes)      # Fernet symmetric encryption key
    aes_key = attr.ib(type=bytes)     # AES encryption key
    aes_iv = attr.ib(type=bytes)      # AES initialization vector
    valid = attr.ib(type=datetime)    # Token expiration
    throttling = attr.ib(type=int)    # Rate limit configuration
```

These tokens are obtained from the Nabu Casa backend and rotated periodically to maintain forward secrecy.

**Connection Lifecycle** (lines 109-126):

```python
async def start(self) -> None:
    # Block if subscription expired
    if self.cloud.subscription_expired:
        self.cloud.async_initialize_subscription_reconnection_handler(
            SubscriptionReconnectionReason.SUBSCRIPTION_EXPIRED
        )
        return

    # Start certificate management task
    self._acme_task = asyncio.create_task(self._certificate_handler())

    # Wait for certificate and connection info
    await self._info_loaded.wait()

async def stop(self) -> None:
    if self._acme_task:
        self._acme_task.cancel()
        self._acme_task = None
```

#### 3.2 Cloud Connection Security

**Instance Domain and Alias** (lines 149-157):

Each Home Assistant instance receives:
- Unique instance domain (e.g., `abc123.ui.nabu.casa`)
- Optional custom aliases
- Certificate covering all names

**Connection State Tracking** (`/core-platform/core/homeassistant/components/cloud/__init__.py`, lines 179-184):

```python
class CloudConnectionState(Enum):
    CLOUD_CONNECTED = "cloud_connected"
    CLOUD_DISCONNECTED = "cloud_disconnected"
```

The connection state is broadcast via signals to allow components to react to cloud availability changes.

**Authentication to Cloud Services**:

The Cloud component integrates with Home Assistant auth:
- Cloud connection uses refresh tokens tied to user accounts
- Alexa and Google Assistant use separate OAuth flows
- Voice services use dedicated authentication tokens

### 4. Protocol-Specific Security

#### 4.1 Z-Wave Security Classes

The node-zwave-js library implements the Z-Wave security specifications with multiple security classes.

**Security Class Hierarchy** (`/connectivity/node-zwave-js/packages/core/src/definitions/SecurityClass.ts`):

```typescript
enum SecurityClass {
    Temporary = -2,  // Used internally during inclusion
    None = -1,       // No security
    S2_Unauthenticated = 0,
    S2_Authenticated = 1,
    S2_AccessControl = 2,
    S0_Legacy = 7,
}
```

**Security Managers** (`/connectivity/node-zwave-js/packages/core/src/security/`):

1. **Security Manager (S0)** (`Manager.ts`):
   - AES-128 encryption
   - 8-byte nonces for replay protection
   - HMAC-SHA256 for message authentication
   - Single network key shared across all S0 devices

2. **Security Manager 2 (S2)** (`Manager2.ts`):
   - Multiple security classes with separate keys
   - ECDH key exchange during inclusion
   - Authenticated Encryption with Associated Data (AEAD)
   - Forward secrecy through per-session keys

**Key Storage**:

Network keys are stored in the network cache file with file system permissions protecting access. Keys are loaded into memory during driver initialization and used for command encryption/decryption.

**Security Class Negotiation** (`/connectivity/node-zwave-js/packages/zwave-js/src/lib/controller/Inclusion.ts`):

During device inclusion:
1. Device advertises supported security classes
2. User confirms which classes to grant (via QR code scan or manual PIN entry)
3. KEX (Key Exchange) protocol establishes shared secrets
4. Granted security classes are stored in node properties

**Command Encapsulation**:

All secure commands are wrapped:
```
Application Command
↓ wrapped in
Supervision (optional)
↓ wrapped in
Security/Security2 encapsulation
↓ transmitted as
Encrypted Z-Wave frame
```

The Security2CC class handles:
- Nonce generation and management
- SPAN (Singlecast PreAccepted Nonce) for reduced latency
- Message authentication codes
- Key verification challenges

#### 4.2 Matter Security Model

Matter uses a certificate-based security model with operational certificates issued during commissioning.

**CASE (Certificate Authenticated Session Establishment)**:

1. Device presents its Device Attestation Certificate (DAC) signed by manufacturer
2. Commissioner validates certificate chain to trusted root
3. Commissioner issues Node Operational Certificate (NOC)
4. Ongoing communication uses NOC for authentication

**PASE (Password Authenticated Session Establishment)**:

Used during initial commissioning with:
- QR code or numeric PIN
- SPAKE2+ password-authenticated key exchange
- Protection against offline dictionary attacks

### 5. Mobile Application Security

#### 5.1 iOS Secure Storage

**Keychain Integration** (`/frontend/iOS/Sources/Shared/API/ServerManager.swift`):

The ServerManagerImpl class uses the KeychainAccess library to securely store server connection details.

**Storage Architecture** (lines 156-188):

```swift
final class ServerManagerImpl: ServerManager {
    private var keychain: ServerManagerKeychain
    private var historicKeychain: ServerManagerKeychain

    static let service = "io.home-assistant.servers"

    init(
        keychain: ServerManagerKeychain = Keychain(service: ServerManagerImpl.service),
        historicKeychain: ServerManagerKeychain = Keychain(service: AppConstants.BundleID)
    ) {
        self.keychain = keychain
        self.historicKeychain = historicKeychain
    }
}
```

**Keychain Operations** (lines 142-154):

```swift
extension Keychain: ServerManagerKeychain {
    public func set(_ value: Data, key: String) throws {
        // ignoringAttributeSynchronizable prevents iCloud Keychain sync
        try set(value, key: key, ignoringAttributeSynchronizable: true)
    }

    public func getData(_ key: String) throws -> Data? {
        try getData(key, ignoringAttributeSynchronizable: true)
    }

    public func remove(_ key: String) throws {
        try remove(key, ignoringAttributeSynchronizable: true)
    }
}
```

**Security Properties**:

1. **Local Only**: Setting `ignoringAttributeSynchronizable: true` ensures credentials remain on-device and don't sync to iCloud Keychain.

2. **Service Namespacing**: Using a unique service identifier ("io.home-assistant.servers") prevents keychain item conflicts with other apps.

3. **Access Control**: iOS Keychain provides automatic protection with device unlock requirement and biometric authentication options.

**Server Deletion Tracking** (lines 98-108):

Deleted server identifiers are persisted to prevent resurrection:
```swift
var deletedServers: Set<Identifier<Server>> {
    get {
        let identifiers = Current.settingsStore.prefs.array(forKey: "deletedServers") as? [String] ?? []
        return Set(identifiers.map { Identifier<Server>(rawValue: $0) })
    }
    set {
        Current.settingsStore.prefs.set(newValue.map(\.rawValue), forKey: "deletedServers")
    }
}
```

#### 5.2 Android Secure Storage

**KeyChain Repository** (`/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/keychain/KeyChainRepositoryImpl.kt`):

Android implements client certificate storage using the Android KeyChain API.

**Implementation** (lines 14-85):

```kotlin
class KeyChainRepositoryImpl @Inject constructor(
    private val prefsRepository: PrefsRepository
) : KeyChainRepository {

    private var alias: String? = null
    private var key: PrivateKey? = null
    private var chain: Array<X509Certificate>? = null

    override suspend fun load(context: Context) = withContext(Dispatchers.IO) {
        if (alias == null) {
            alias = prefsRepository.getKeyAlias()
        }
        doLoad(context)
    }

    @Synchronized
    private fun doLoad(context: Context) {
        if (alias != null && alias?.isNotEmpty() == true) {
            // Retrieve certificate chain
            if (chain == null) {
                chain = try {
                    KeyChain.getCertificateChain(context, alias!!)
                } catch (t: Throwable) {
                    Timber.e(t, "Issue getting certificate chain")
                    null
                }
            }
            // Retrieve private key
            if (key == null) {
                key = try {
                    KeyChain.getPrivateKey(context, alias!!)
                } catch (t: Throwable) {
                    Timber.e(t, "Issue getting private key")
                    null
                }
            }
        }
    }
}
```

**Security Features**:

1. **System-Level Protection**: Android KeyChain stores private keys in hardware-backed keystores (TEE or Secure Element) when available.

2. **User Consent**: Accessing KeyChain items may require user authentication (PIN, pattern, biometric).

3. **Lazy Loading**: Certificates and keys are loaded on-demand with proper error handling (lines 54-84).

4. **Thread Safety**: Synchronized access prevents concurrent modification issues (line 54).

**EncryptedSharedPreferences**:

While not explicitly shown in the provided code, the Android app's CLAUDE.md documentation mandates using EncryptedSharedPreferences for sensitive data and DataStore with encryption for new storage implementations. This is part of the app's security architecture for protecting tokens, settings, and other sensitive information.

### 6. ESPHome Security

#### 6.1 Native API Encryption

**Noise Protocol Framework**:

ESPHome uses the Noise Protocol (specifically Noise_NNpsk0_25519_ChaChaPoly_SHA256) for authenticated encryption between devices and clients.

**Configuration** (`/esphome/esphome-docs/content/components/api.md`, lines 42-44):

```yaml
api:
  encryption:
    key: "YOUR_ENCRYPTION_KEY_HERE"  # 32-byte base64 string
```

**Security Properties**:

1. **Pre-Shared Key**: The encryption key must be shared out-of-band (e.g., during initial device setup). This prevents MITM attacks.

2. **Forward Secrecy**: Noise protocol provides forward secrecy, meaning compromise of the long-term key doesn't compromise past session keys.

3. **Authenticated Encryption**: Every message is authenticated, preventing tampering.

**Connection Flow**:

1. Client connects to ESPHome device on port 6053 (default)
2. Noise handshake using pre-shared key
3. Encrypted session established
4. All subsequent messages (Hello, Connect, Subscribe, Commands) are encrypted

**API Structure** (lines 19-21):

```
Native API Protocol:
- Transport: TCP
- Encoding: Protocol Buffers
- Security: Noise Protocol encryption
- Definition: api.proto
- Python client: aioesphomeapi
```

#### 6.2 Action Authorization Model

ESPHome devices require explicit permission to execute Home Assistant actions.

**Permission Grant Process** (lines 126-138):

```
1. Navigate to ESPHome integration in Home Assistant
2. Find device in device list
3. Click "configure" button
4. Check "Allow the device to perform Home Assistant actions" box
5. Click "submit"
```

**Enforcement**:

When a device attempts to call `homeassistant.action` or `homeassistant.event`, Home Assistant validates:
- Device is authenticated via API connection
- Device has been granted action permissions in integration configuration
- Specific action is allowed (all actions if permission granted)

This prevents rogue or compromised ESPHome devices from executing arbitrary Home Assistant commands.

#### 6.3 Connection Limits and DoS Protection

**Resource Limits** (lines 52-67):

```yaml
api:
  max_connections: 6      # Max simultaneous connections
  max_send_queue: 10      # Max queued messages per connection
  listen_backlog: 2       # Pending connections in queue
```

**Memory Protection**:

- Each connection consumes 500-1000 bytes RAM
- Each queued message uses 8-12 bytes overhead plus message size
- ESP8266/RP2040 defaults are lower due to limited RAM
- Connection dropped if send queue fills (prevents OOM)

**Rationale** (lines 55-67):

> ESP8266 typically has around 40KB of free RAM after boot, but this can drop to under 20KB once sensors and other components are configured. The defaults are set to balance memory usage with allowing multiple simultaneous connections.

### 7. WebSocket Security Context Flow

#### 7.1 Connection Establishment

**WebSocketHandler Lifecycle** (`/core-platform/core/homeassistant/components/websocket_api/http.py`, lines 70-572):

```python
class WebSocketHandler:
    __slots__ = (
        "_authenticated", "_closing", "_connection",
        "_handle_task", "_hass", "_logger", "_loop",
        "_message_queue", "_peak_checker_unsub", "_ready_future",
        "_release_ready_queue_size", "_request", "_writer_task", "_wsock"
    )

    async def async_handle(self) -> web.WebSocketResponse:
        # Phase 1: WebSocket handshake
        await wsock.prepare(request)

        # Phase 2: Authentication
        connection = await self._async_handle_auth_phase(auth, send_bytes_text)

        # Phase 3: Command processing
        await self._async_websocket_command_phase(connection)
```

**Authentication Phase** (`_async_handle_auth_phase`, lines 383-431):

```python
async def _async_handle_auth_phase(
    self, auth: AuthPhase, send_bytes_text: Callable
) -> ActiveConnection:
    # Send auth_required message
    await send_bytes_text(AUTH_REQUIRED_MESSAGE)

    # Wait for auth message (10 second timeout)
    try:
        msg = await self._wsock.receive(AUTH_MESSAGE_TIMEOUT)
    except TimeoutError:
        raise Disconnect("Did not receive auth message within 10 seconds")

    # Validate message type
    if msg.type in (WSMsgType.CLOSE, WSMsgType.CLOSED, WSMsgType.CLOSING):
        raise Disconnect("Received close message during auth phase")

    if msg.type is not WSMsgType.TEXT:
        raise Disconnect(f"Received non-Text message of type {msg.type}")

    # Parse JSON
    try:
        auth_msg_data = json_loads(msg.data)
    except ValueError:
        raise Disconnect("Received invalid JSON during auth phase")

    # Authenticate
    connection = await auth.async_handle(auth_msg_data)

    # Start message writer
    self._connection = connection
    self._writer_task = create_eager_task(self._writer(connection, send_bytes_text))

    # Track connection count
    self._hass.data[DATA_CONNECTIONS] = self._hass.data.get(DATA_CONNECTIONS, 0) + 1
    async_dispatcher_send(self._hass, SIGNAL_WEBSOCKET_CONNECTED)

    self._authenticated = True
    return connection
```

**AuthPhase Handling** (`/core-platform/core/homeassistant/components/websocket_api/auth.py`, lines 71-108):

```python
async def async_handle(self, msg: JsonValueType) -> ActiveConnection:
    # Validate message schema
    try:
        valid_msg = AUTH_MESSAGE_SCHEMA(msg)
    except vol.Invalid as err:
        error_msg = f"Auth message incorrectly formatted: {humanize_error(msg, err)}"
        await self._send_bytes_text(auth_invalid_message(error_msg))
        raise Disconnect

    # Validate access token
    if (access_token := valid_msg.get("access_token")) and (
        refresh_token := self._hass.auth.async_validate_access_token(access_token)
    ):
        # Create authenticated connection
        conn = ActiveConnection(
            self._logger, self._hass, self._send_message,
            refresh_token.user, refresh_token
        )

        # Register token revocation callback
        conn.subscriptions["auth"] = (
            self._hass.auth.async_register_revoke_token_callback(
                refresh_token.id, self._cancel_ws
            )
        )

        # Send success message
        await self._send_bytes_text(AUTH_OK_MESSAGE)
        process_success_login(self._request)
        return conn

    # Authentication failed
    await self._send_bytes_text(
        auth_invalid_message("Invalid access token or password")
    )
    await process_wrong_login(self._request)
    raise Disconnect
```

#### 7.2 Security Context Propagation

**ActiveConnection Structure**:

```python
class ActiveConnection:
    def __init__(
        self, logger: WebSocketAdapter, hass: HomeAssistant,
        send_message: Callable, user: User, refresh_token: RefreshToken
    ):
        self._logger = logger
        self._hass = hass
        self._send_message = send_message
        self.user = user              # Authenticated user
        self.refresh_token = refresh_token  # Token used for auth
        self.subscriptions = {}        # Active subscriptions
```

The user and refresh_token are carried throughout the connection lifecycle, providing security context for all operations.

**Command Processing** (`_async_websocket_command_phase`, lines 472-523):

```python
async def _async_websocket_command_phase(self, connection: ActiveConnection) -> None:
    wsock = self._wsock
    async_handle_str = connection.async_handle

    while not wsock.closed:
        msg = await wsock.receive()

        if msg.type in CLOSE_MSG_TYPES:
            break

        if msg.type is WSMsgType.BINARY:
            handler = msg.data[0]
            payload = msg.data[1:]
            async_handle_binary(handler, payload)
            continue

        if msg.type is not WSMsgType.TEXT:
            raise Disconnect(f"Received non-Text message of type {msg.type}")

        try:
            command_msg_data = json_loads(msg.data)
        except ValueError:
            raise Disconnect("Received invalid JSON")

        # Handle command with user context
        if type(command_msg_data) is not list:
            async_handle_str(command_msg_data)
        else:
            for split_msg in command_msg_data:
                async_handle_str(split_msg)
```

**Permission Validation in Commands** (`commands.py`, line 147):

```python
def _forward_events_check_permissions(
    hass: HomeAssistant,
    connection: ActiveConnection,
    msg: dict[str, Any]
) -> dict[str, Any]:
    """Check permissions for event subscription."""
    user = connection.user

    # Validate event_type parameter
    if event_type := msg.get("event_type"):
        # Check user has permission to subscribe to this event
        if not user.permissions.check_event(event_type):
            raise Unauthorized(
                context=connection.context,
                permission="event",
                perm_category="events"
            )

    return msg
```

#### 7.3 Service Call Security Context

**Context Propagation** (`/core-platform/core/homeassistant/helpers/service.py`):

When WebSocket commands trigger service calls, the user context flows through:

```python
class ServiceCall:
    def __init__(
        self,
        domain: str,
        service: str,
        data: dict,
        context: Context = None
    ):
        self.domain = domain
        self.service = service
        self.data = data or {}
        self.context = context or Context()  # Contains user_id
```

**Permission Checking** (`verify_domain_control`, lines 992-1029):

```python
async def check_permissions(call: ServiceCall) -> Any:
    # Skip check if no user (system call)
    if not call.context.user_id:
        return await service_handler(call)

    # Load user
    user = await hass.auth.async_get_user(call.context.user_id)
    if user is None:
        raise UnknownUser(
            context=call.context,
            permission=POLICY_CONTROL,
            user_id=call.context.user_id
        )

    # Check user can control at least one entity in domain
    reg = entity_registry.async_get(hass)
    authorized = False

    for entity in reg.entities.values():
        if entity.platform != domain:
            continue

        if user.permissions.check_entity(entity.entity_id, POLICY_CONTROL):
            authorized = True
            break

    if not authorized:
        raise Unauthorized(
            context=call.context,
            permission=POLICY_CONTROL,
            user_id=call.context.user_id,
            perm_category=CAT_ENTITIES
        )

    return await service_handler(call)
```

This ensures that even if an attacker compromises the WebSocket connection, they cannot execute service calls beyond their user permissions.

## Extensive References

### Core Security Files

1. `/core-platform/core/homeassistant/auth/__init__.py` (Lines 1-703)
   - AuthManager class: 174-703
   - Token creation: 451-515, 596-615
   - Token validation: 652-680
   - Token expiration: 546-568

2. `/core-platform/core/homeassistant/auth/models.py` (Lines 1-156)
   - User model: 58-103
   - Permission calculation: 82-90
   - RefreshToken structure: 106-133
   - Credentials model: 136-147

3. `/core-platform/core/homeassistant/auth/permissions/__init__.py` (Lines 1-84)
   - AbstractPermissions base: 29-48
   - PolicyPermissions: 50-68
   - OwnerPermissions: 71-83

4. `/core-platform/core/homeassistant/auth/providers/trusted_networks.py` (Lines 1-259)
   - TrustedNetworksAuthProvider: 72-217
   - IP validation: 186-206
   - Login flow: 219-259

5. `/core-platform/core/homeassistant/helpers/service.py` (Lines 980-1179)
   - verify_domain_control decorator: 980-1031
   - Entity service registration: 1114-1156

6. `/core-platform/core/homeassistant/components/websocket_api/http.py` (Lines 1-572)
   - WebSocketHandler: 70-572
   - Connection establishment: 308-381
   - Auth phase: 383-431

7. `/core-platform/core/homeassistant/components/websocket_api/auth.py` (Lines 1-108)
   - AuthPhase: 49-108
   - Token validation: 71-108

### Supervisor Security Files

8. `/core-platform/supervisor/supervisor/api/middleware/security.py` (Lines 1-330)
   - SecurityMiddleware: 169-330
   - Token validation: 214-285
   - Role patterns: 92-144

9. `/core-platform/supervisor/supervisor/auth.py` (Lines 1-182)
   - Auth class: 37-182
   - Credential caching: 47-82
   - Backend login: 114-140

10. `/core-platform/supervisor/supervisor/addons/addon.py` (Lines 1-200)
    - Addon class initialization: 140-158
    - State management: 174-200

### Nabu Casa Files

11. `/community-tools/hass-nabucasa/hass_nabucasa/remote.py` (Lines 1-683)
    - RemoteUI class: 87-683
    - Certificate handling: 164-181
    - SSL context creation: 183-196

12. `/core-platform/core/homeassistant/components/cloud/__init__.py` (Lines 1-200)
    - Cloud integration setup: 1-200
    - Connection state enum: 179-184

### Protocol Security Files

13. `/connectivity/node-zwave-js/packages/core/src/definitions/SecurityClass.ts`
    - Security class enum definitions

14. `/connectivity/node-zwave-js/packages/core/src/security/Manager.ts`
    - S0 security manager implementation

15. `/connectivity/node-zwave-js/packages/core/src/security/Manager2.ts`
    - S2 security manager implementation

16. `/connectivity/node-zwave-js/packages/cc/src/cc/Security2CC.ts`
    - Security2 command class implementation

### Mobile App Files

17. `/frontend/iOS/Sources/Shared/API/ServerManager.swift` (Lines 1-200)
    - ServerManagerImpl: 156-200
    - Keychain extension: 142-154

18. `/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/keychain/KeyChainRepositoryImpl.kt` (Lines 1-86)
    - KeyChain repository: 14-86
    - Certificate loading: 54-84

### ESPHome Files

19. `/esphome/esphome-docs/content/components/api.md` (Lines 1-300)
    - API encryption configuration: 42-84
    - Action authorization: 119-138
    - Connection limits: 52-67

## Architecture Diagrams

### Core Authentication Flow

```mermaid
sequenceDiagram
    participant Client
    participant AuthManager
    participant AuthProvider
    participant AuthStore
    participant User

    Client->>AuthManager: Initiate Login
    AuthManager->>AuthProvider: Create LoginFlow
    AuthProvider->>Client: Request Credentials
    Client->>AuthProvider: Submit Credentials
    AuthProvider->>AuthProvider: Validate Credentials
    AuthProvider->>AuthStore: Get/Create Credentials
    AuthStore-->>AuthProvider: Credentials Object
    AuthProvider->>AuthStore: Link to User
    AuthStore-->>AuthProvider: User Object
    AuthProvider->>AuthManager: Return User
    AuthManager->>AuthManager: Create RefreshToken
    AuthManager->>AuthManager: Generate AccessToken (JWT)
    AuthManager->>Client: Return Tokens

    Note over Client,AuthManager: Later Request
    Client->>AuthManager: Validate AccessToken
    AuthManager->>AuthManager: Decode JWT
    AuthManager->>AuthManager: Lookup RefreshToken
    AuthManager->>AuthManager: Verify Signature
    AuthManager->>User: Check Active Status
    AuthManager->>Client: Return User Context
```

### Supervisor Security Layers

```mermaid
graph TB
    subgraph "External Requests"
        A[Client Request]
    end

    subgraph "Security Middleware Stack"
        B[Block Bad Requests<br/>SQL injection, XSS, path traversal]
        C[System Validation<br/>Check API state]
        D[Token Validation<br/>Authenticate component]
        E[Core Proxy<br/>Validate user headers]
    end

    subgraph "Component Identification"
        F[Home Assistant Core<br/>supervisor_token]
        G[CLI Plugin<br/>supervisor_token]
        H[Observer Plugin<br/>supervisor_token]
        I[Add-ons<br/>supervisor_token]
    end

    subgraph "Authorization"
        J[Core-Only Paths<br/>Check if from Core]
        K[Observer Paths<br/>Limited to /info]
        L[Addon API Access<br/>Check hassio_api flag]
        M[Role-Based Access<br/>Pattern matching]
    end

    subgraph "Request Processing"
        N[API Handler]
    end

    A-->B
    B-->C
    C-->D
    D-->F
    D-->G
    D-->H
    D-->I
    F-->J
    G-->N
    H-->K
    I-->L
    J-->N
    K-->N
    L-->M
    M-->N
    E-->N

    style B fill:#f96,stroke:#333,stroke-width:2px
    style D fill:#f96,stroke:#333,stroke-width:2px
    style M fill:#9cf,stroke:#333,stroke-width:2px
```

### WebSocket Security Context Flow

```mermaid
sequenceDiagram
    participant Client
    participant WebSocketHandler
    participant AuthPhase
    participant AuthManager
    participant ActiveConnection
    participant CommandHandler
    participant ServiceRegistry

    Client->>WebSocketHandler: WebSocket Connect
    WebSocketHandler->>Client: auth_required

    rect rgb(255, 200, 200)
        Note over Client,AuthPhase: Authentication Phase (10s timeout)
        Client->>AuthPhase: {type: "auth", access_token: "..."}
        AuthPhase->>AuthManager: async_validate_access_token(token)
        AuthManager->>AuthManager: Decode JWT
        AuthManager->>AuthManager: Verify Signature
        AuthManager->>AuthManager: Check User Active
        AuthManager-->>AuthPhase: RefreshToken + User
        AuthPhase->>AuthManager: Register Revoke Callback
        AuthPhase->>ActiveConnection: Create(user, refresh_token)
        AuthPhase->>Client: auth_ok
    end

    rect rgb(200, 255, 200)
        Note over Client,CommandHandler: Command Phase
        Client->>ActiveConnection: {id: 1, type: "call_service", ...}
        ActiveConnection->>CommandHandler: Handle with User Context
        CommandHandler->>ServiceRegistry: Call Service
        ServiceRegistry->>ServiceRegistry: verify_domain_control(user)
        ServiceRegistry->>ServiceRegistry: Check Permissions
        ServiceRegistry->>ServiceRegistry: Execute Service
        ServiceRegistry-->>Client: {id: 1, success: true}
    end

    rect rgb(255, 200, 200)
        Note over Client,ActiveConnection: Token Revocation
        AuthManager->>ActiveConnection: Token Revoked Callback
        ActiveConnection->>Client: Disconnect
    end
```

### Nabu Casa Remote Access Architecture

```mermaid
graph TB
    subgraph "Home Assistant Instance"
        A[Home Assistant Core]
        B[Cloud Component]
        C[RemoteUI]
        D[ACME Handler]
        E[SniTun Client]
    end

    subgraph "Nabu Casa Cloud"
        F[ACME Server]
        G[Certificate Authority]
        H[SniTun Server]
        I[Instance API]
        J[Subscription Service]
    end

    subgraph "Client Device"
        K[Web Browser]
    end

    B-->C
    C-->D
    C-->E

    D-->|Certificate Request|F
    F-->|Sign Certificate|G
    G-->|TLS Certificate|D

    E-->|Encrypted Tunnel<br/>AES + Fernet|H
    H-->|Forward Requests|E

    C-->|Token Request|I
    I-->|SniTunToken|C

    B-->|Validate|J

    K-->|HTTPS Request<br/>instance.ui.nabu.casa|H
    H-->|Decrypt + Forward|E
    E-->|HTTP Request|A
    A-->|HTTP Response|E
    E-->|Encrypt + Return|H
    H-->|HTTPS Response|K

    style D fill:#9cf,stroke:#333,stroke-width:2px
    style E fill:#9cf,stroke:#333,stroke-width:2px
    style H fill:#f96,stroke:#333,stroke-width:2px
    style G fill:#9f9,stroke:#333,stroke-width:2px
```

### Protocol Security Comparison

```mermaid
graph LR
    subgraph "Z-Wave Security"
        ZW1[S0 Legacy<br/>Single Network Key<br/>AES-128]
        ZW2[S2 Unauthenticated<br/>No PIN<br/>ECDH + AEAD]
        ZW3[S2 Authenticated<br/>PIN Entry<br/>Higher Security]
        ZW4[S2 Access Control<br/>QR Code<br/>Highest Security]
    end

    subgraph "Zigbee Security"
        ZB1[Network Key<br/>AES-128-CCM]
        ZB2[Trust Center<br/>Link Keys]
        ZB3[Install Codes<br/>Out-of-band]
    end

    subgraph "Matter Security"
        M1[PASE<br/>Setup PIN<br/>SPAKE2+]
        M2[CASE<br/>Certificates<br/>Operational]
        M3[DAC<br/>Device Attestation<br/>Manufacturer Root]
    end

    subgraph "ESPHome Security"
        E1[Pre-shared Key<br/>32-byte base64]
        E2[Noise Protocol<br/>Forward Secrecy]
        E3[Per-session Keys<br/>Authenticated Encryption]
    end

    ZW1-->ZW2
    ZW2-->ZW3
    ZW3-->ZW4

    ZB1-->ZB2
    ZB2-->ZB3

    M1-->M2
    M2-->M3

    E1-->E2
    E2-->E3

    style ZW4 fill:#9f9,stroke:#333,stroke-width:2px
    style ZB3 fill:#9f9,stroke:#333,stroke-width:2px
    style M3 fill:#9f9,stroke:#333,stroke-width:2px
    style E3 fill:#9f9,stroke:#333,stroke-width:2px
```

### Multi-Layer Trust Boundaries

```mermaid
graph TB
    subgraph "Trust Boundary 1: Network Layer"
        TB1[Trusted Networks<br/>IP-based Auth]
        TB2[Untrusted Networks<br/>Token Required]
    end

    subgraph "Trust Boundary 2: Application Layer"
        TB3[Authenticated Users<br/>Permission System]
        TB4[Service Accounts<br/>Limited Scope]
    end

    subgraph "Trust Boundary 3: Container Layer"
        TB5[Home Assistant Core<br/>Full Supervisor API]
        TB6[Add-ons<br/>Role-based API]
        TB7[Plugins<br/>Limited API]
    end

    subgraph "Trust Boundary 4: Device Layer"
        TB8[Secure Protocols<br/>S2, CASE, Encryption]
        TB9[Legacy Protocols<br/>S0, Plaintext]
    end

    subgraph "Trust Boundary 5: Cloud Layer"
        TB10[Nabu Casa<br/>Encrypted Tunnel]
        TB11[Public Internet<br/>TLS Only]
    end

    TB1-->TB3
    TB2-->TB3
    TB3-->TB5
    TB4-->TB6
    TB6-->TB7
    TB5-->TB8
    TB5-->TB9
    TB5-->TB10
    TB10-->TB11

    style TB1 fill:#9f9,stroke:#333,stroke-width:2px
    style TB3 fill:#9cf,stroke:#333,stroke-width:2px
    style TB5 fill:#9cf,stroke:#333,stroke-width:2px
    style TB8 fill:#9f9,stroke:#333,stroke-width:2px
    style TB10 fill:#9f9,stroke:#333,stroke-width:2px
```

## Conclusion

The Home Assistant ecosystem implements a comprehensive security architecture with defense-in-depth across all components. Trust boundaries are explicitly defined and enforced through:

1. **Cryptographic primitives**: JWT tokens, AES encryption, HMAC authentication, TLS certificates
2. **Access control**: Role-based permissions, token-based authentication, IP validation
3. **Isolation**: Container sandboxing, AppArmor profiles, namespace separation
4. **Secure communication**: Encrypted protocols (Noise, S2, TLS), authenticated channels
5. **Secure storage**: Platform keystores, encrypted preferences, hardware-backed keys

No implicit trust exists between components - every interaction requires explicit authentication and authorization. This architecture provides strong security guarantees while maintaining usability for legitimate users and devices.
