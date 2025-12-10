# Authentication Flow and Token Management Across the Open Home Foundation Ecosystem

## Executive Summary

The Open Home Foundation ecosystem implements a comprehensive, multi-layered authentication and authorization architecture that seamlessly integrates Home Assistant Core, Nabu Casa cloud services, mobile applications (iOS and Android), frontend clients, and ESPHome devices. This document provides a detailed technical analysis of the authentication flows, token management strategies, and permission models that secure the entire ecosystem.

### Core Authentication System

Home Assistant Core's authentication system (`core-platform/core/homeassistant/auth/`) provides a pluggable authentication framework with multiple providers, JWT-based token management, and a sophisticated permission system. The architecture consists of:

1. **Authentication Providers** - Pluggable authentication backends including:
   - `homeassistant` provider: Native username/password authentication with bcrypt hashing (12 rounds)
   - `trusted_networks` provider: Network-based authentication for local access
   - `command_line` provider: External authentication integration
   - Extensible provider system for future authentication methods

2. **Token Management** - Three-tier token system:
   - **Access Tokens**: Short-lived JWT tokens (30-minute default expiration) used for API requests
   - **Refresh Tokens**: Long-lived tokens (90-day expiration) used to generate new access tokens
   - **Token Types**: Normal (user-initiated), System (for OS/Supervisor), Long-Lived Access Token (for integrations)

3. **Multi-Factor Authentication** - Modular MFA system with:
   - TOTP (Time-based One-Time Password) with QR code provisioning
   - Notification-based verification
   - Extensible MFA module framework

4. **Permission System** - Hierarchical authorization model with:
   - Owner permissions (unrestricted access)
   - Group-based permissions with policy inheritance
   - Entity-level granular permissions (read, control, edit)
   - Domain, device, area, and entity-specific access control

### Mobile App Authentication

Both iOS and Android mobile applications implement OAuth 2.0 authorization code flow with native onboarding experiences:

**iOS Implementation** (`frontend/iOS/Sources/App/Onboarding/`):
- Uses `AuthenticationServices` framework for secure credential handling
- Implements step-based onboarding with device registration
- Stores tokens securely in iOS Keychain
- Supports biometric authentication for app access

**Android Implementation** (`frontend/android/`):
- OAuth 2.0 flow with authorization code exchange
- Token refresh mechanism with automatic retry
- Encrypted SharedPreferences for token storage
- Server-specific token management supporting multiple Home Assistant instances
- Biometric authentication with home bypass option

### Nabu Casa Cloud Authentication Bridge

The Nabu Casa cloud service (`community-tools/hass-nabucasa/`) provides secure cloud connectivity using AWS Cognito for user authentication:

1. **Cognito Integration** - AWS Cognito User Pools for user management
2. **Token Refresh** - Automatic token rotation with random jitter (40-60 minutes before expiration)
3. **MFA Support** - Software token MFA challenge handling
4. **Connection Validation** - Ensures single active connection per account
5. **Token Types** - ID tokens, access tokens, and refresh tokens managed separately

### ESPHome Device Authentication

ESPHome devices authenticate to Home Assistant Core using the native API protocol with optional encryption:

1. **Password-Based Authentication** - Simple password authentication for device connections
2. **Noise Protocol Encryption** - Modern cryptographic protocol (Noise_NNpsk0) for secure communication
3. **Dynamic Key Management** - Automatic encryption key generation and storage
4. **Connection Management** - APIClient with automatic reconnection and state management

### Frontend OAuth Implementation

The Home Assistant frontend (`frontend/frontend/src/`) implements a complete OAuth 2.0 flow:

1. **Authorization Flow** - Standard OAuth 2.0 authorization code flow
2. **Token Storage** - Secure token storage with automatic refresh
3. **WebSocket Authentication** - Token-based WebSocket connection authentication
4. **Signed Paths** - Temporary signed URLs for media access without full authentication

### Key Architectural Patterns

1. **JWT-Based Authentication**: All access tokens use JWT with HS256 signing algorithm, including issuer (`iss`), issued-at (`iat`), and expiration (`exp`) claims. Tokens are cached (LRU cache of 16 tokens) for performance optimization.

2. **Refresh Token Rotation**: Automatic token expiration tracking with scheduled refresh tasks that trigger 10-610 seconds before expiration to prevent authorization gaps.

3. **Multi-Client Support**: Single user can have multiple refresh tokens for different clients (web, mobile, integrations), each tracked independently with last-used timestamps and IP addresses.

4. **Context-Based Authorization**: All operations carry a Context object containing user_id for permission checking, ensuring proper attribution of actions and state changes.

5. **Graceful Degradation**: Authentication failures trigger appropriate error responses (ConfigEntryAuthFailed for auth issues, ConfigEntryNotReady for temporary failures) with user notifications and automatic recovery attempts.

---

## Detailed Analysis

### 1. Home Assistant Core Authentication System

#### 1.1 Authentication Manager Architecture

The `AuthManager` class (`core-platform/core/homeassistant/auth/__init__.py`, lines 174-704) serves as the central orchestrator for all authentication operations in Home Assistant Core.

**Core Components:**

```python
class AuthManager:
    def __init__(
        self,
        hass: HomeAssistant,
        store: auth_store.AuthStore,
        providers: _ProviderDict,
        mfa_modules: _MfaModuleDict,
    ) -> None:
```
*Reference: `core-platform/core/homeassistant/auth/__init__.py`, lines 177-183*

The AuthManager manages:
- **AuthStore**: Persistent storage for users, groups, credentials, and tokens
- **Auth Providers**: Dictionary of authentication providers keyed by `(type, id)`
- **MFA Modules**: Multi-factor authentication module registry
- **Login Flow Manager**: Handles authentication flow state machines
- **Token Expiration Scheduler**: Background task for automatic token cleanup

#### 1.2 Authentication Providers

Home Assistant implements a pluggable authentication provider system defined in `core-platform/core/homeassistant/auth/providers/__init__.py`:

**Base Provider Interface:**

```python
class AuthProvider:
    async def async_login_flow(self) -> LoginFlow:
        """Return the login flow handler."""

    async def async_get_or_create_credentials(
        self, flow_result: Mapping[str, str]
    ) -> Credentials:
        """Get or create credentials from login flow result."""

    async def async_user_meta_for_credentials(
        self, credentials: Credentials
    ) -> UserMeta:
        """Return user metadata for credentials."""
```
*Reference: `core-platform/core/homeassistant/auth/providers/__init__.py`*

**Built-in Providers:**

1. **HomeAssistant Provider** (`core-platform/core/homeassistant/auth/providers/homeassistant.py`):
   - Native username/password authentication
   - Uses bcrypt with 12 rounds for password hashing
   - Supports username normalization (case-insensitive, whitespace-trimmed)
   - Legacy mode for backward compatibility with non-normalized usernames
   - Password length limit: 72 bytes (bcrypt limitation)

```python
def validate_login(self, username: str, password: str) -> None:
    """Validate a username and password."""
    username = self.normalize_username(username)
    # Timing-safe comparison across all users
    for user in self.users:
        if self.normalize_username(user["username"]) == username:
            found = user

    if found is None:
        bcrypt.checkpw(b"foo", dummy)  # Timing attack protection
        raise InvalidAuth

    user_hash = base64.b64decode(found["password"])
    if not bcrypt.checkpw(password.encode()[:72], user_hash):
        raise InvalidAuth
```
*Reference: `core-platform/core/homeassistant/auth/providers/homeassistant.py`, lines 160-186*

2. **Trusted Networks Provider** (`core-platform/core/homeassistant/auth/providers/trusted_networks.py`):
   - Allows authentication from specified network ranges
   - Bypasses password requirements for local access
   - Suitable for kiosk mode or trusted local network devices

3. **Command Line Provider** (`core-platform/core/homeassistant/auth/providers/command_line.py`):
   - Delegates authentication to external command
   - Enables integration with external authentication systems (LDAP, Active Directory, etc.)

#### 1.3 JWT Token Implementation

Home Assistant uses a sophisticated JWT implementation with caching for performance optimization.

**JWT Wrapper** (`core-platform/core/homeassistant/auth/jwt_wrapper.py`):

The system implements custom JWT encoding/decoding with LRU caching:

```python
class _PyJWSWithLoadCache(PyJWS):
    @lru_cache(maxsize=JWT_TOKEN_CACHE_SIZE)  # Cache size: 16
    def _load(self, jwt: str | bytes) -> tuple[bytes, bytes, dict, bytes]:
        """Load a JWS."""
        return super()._load(jwt)
```
*Reference: `core-platform/core/homeassistant/auth/jwt_wrapper.py`, lines 29-38*

**Token Creation** (`core-platform/core/homeassistant/auth/__init__.py`):

```python
@callback
def async_create_access_token(
    self, refresh_token: models.RefreshToken, remote_ip: str | None = None
) -> str:
    """Create a new access token."""
    self.async_validate_refresh_token(refresh_token, remote_ip)
    self._store.async_log_refresh_token_usage(refresh_token, remote_ip)

    now = int(time.time())
    expire_seconds = int(refresh_token.access_token_expiration.total_seconds())
    return jwt.encode(
        {
            "iss": refresh_token.id,           # Issuer: refresh token ID
            "iat": now,                        # Issued at
            "exp": now + expire_seconds,       # Expiration
        },
        refresh_token.jwt_key,                 # Signing key (unique per refresh token)
        algorithm="HS256",
    )
```
*Reference: `core-platform/core/homeassistant/auth/__init__.py`, lines 597-615*

**Token Validation** (`core-platform/core/homeassistant/auth/__init__.py`):

```python
@callback
def async_validate_access_token(self, token: str) -> models.RefreshToken | None:
    """Return refresh token if an access token is valid."""
    try:
        unverif_claims = jwt_wrapper.unverified_hs256_token_decode(token)
    except jwt.InvalidTokenError:
        return None

    refresh_token = self.async_get_refresh_token(
        cast(str, unverif_claims.get("iss"))
    )

    if refresh_token is None:
        return None

    try:
        jwt_wrapper.verify_and_decode(
            token, refresh_token.jwt_key,
            leeway=10, issuer=refresh_token.id, algorithms=["HS256"]
        )
    except jwt.InvalidTokenError:
        return None

    if not refresh_token.user.is_active:
        return None

    return refresh_token
```
*Reference: `core-platform/core/homeassistant/auth/__init__.py`, lines 652-680*

**Token Constants** (`core-platform/core/homeassistant/auth/const.py`):

```python
ACCESS_TOKEN_EXPIRATION = timedelta(minutes=30)
MFA_SESSION_EXPIRATION = timedelta(minutes=5)
REFRESH_TOKEN_EXPIRATION = timedelta(days=90).total_seconds()
```
*Reference: `core-platform/core/homeassistant/auth/const.py`, lines 5-7*

#### 1.4 Token Types and Lifecycle

Home Assistant defines three distinct token types in `core-platform/core/homeassistant/auth/models.py`:

```python
TOKEN_TYPE_NORMAL = "normal"                          # User-initiated tokens
TOKEN_TYPE_SYSTEM = "system"                          # System/Supervisor tokens
TOKEN_TYPE_LONG_LIVED_ACCESS_TOKEN = "long_lived_access_token"  # Integration tokens
```
*Reference: `core-platform/core/homeassistant/auth/models.py`, lines 23-25*

**Refresh Token Model:**

```python
@attr.s(slots=True)
class RefreshToken:
    user: User = attr.ib()
    client_id: str | None = attr.ib()
    access_token_expiration: timedelta = attr.ib()
    client_name: str | None = attr.ib(default=None)
    client_icon: str | None = attr.ib(default=None)
    token_type: str = attr.ib(default=TOKEN_TYPE_NORMAL)
    id: str = attr.ib(factory=lambda: uuid.uuid4().hex)
    created_at: datetime = attr.ib(factory=dt_util.utcnow)
    token: str = attr.ib(factory=lambda: secrets.token_hex(64))  # 128 hex chars
    jwt_key: str = attr.ib(factory=lambda: secrets.token_hex(64))  # Signing key
    last_used_at: datetime | None = attr.ib(default=None)
    last_used_ip: str | None = attr.ib(default=None)
    expire_at: float | None = attr.ib(default=None)  # Unix timestamp
    credential: Credentials | None = attr.ib(default=None)
    version: str | None = attr.ib(default=__version__)
```
*Reference: `core-platform/core/homeassistant/auth/models.py`, lines 106-132*

**Token Expiration Management:**

The AuthManager implements automatic token expiration with a scheduled background task:

```python
async def async_setup(self) -> None:
    """Set up the auth manager."""
    hass = self.hass
    hass.async_add_shutdown_job(
        HassJob(
            self._async_cancel_expiration_schedule, job_type=HassJobType.Callback
        )
    )
    self._async_track_next_refresh_token_expiration()

@callback
def _async_remove_expired_refresh_tokens(self, _: datetime | None = None) -> None:
    """Remove expired refresh tokens."""
    now = time.time()
    for token in self._store.async_get_refresh_tokens():
        if (expire_at := token.expire_at) is not None and expire_at <= now:
            self.async_remove_refresh_token(token)
    self._async_track_next_refresh_token_expiration()
```
*Reference: `core-platform/core/homeassistant/auth/__init__.py`, lines 196-204, 546-552*

#### 1.5 Multi-Factor Authentication (MFA)

Home Assistant implements a modular MFA system with pluggable authentication modules.

**TOTP Implementation** (`core-platform/core/homeassistant/auth/mfa_modules/totp.py`):

```python
class TotpAuthModule(MultiFactorAuthModule):
    DEFAULT_TITLE = "Time-based One Time Password"
    MAX_RETRY_TIME = 5

    async def async_setup_user(self, user_id: str, setup_data: Any) -> str:
        """Set up TOTP for user."""
        if self._users is None:
            await self._async_load()

        result = await self.hass.async_add_executor_job(
            self._add_ota_secret, user_id, setup_data.get("secret")
        )
        await self._async_save()
        return result

    def _validate_2fa(self, user_id: str, code: str) -> bool:
        """Validate TOTP code."""
        import pyotp

        if (ota_secret := self._users.get(user_id)) is None:
            # Timing attack protection
            pyotp.TOTP(DUMMY_SECRET).verify(code, valid_window=1)
            return False

        return bool(pyotp.TOTP(ota_secret).verify(code, valid_window=1))
```
*Reference: `core-platform/core/homeassistant/auth/mfa_modules/totp.py`, lines 76-177*

**MFA Flow Integration** (`core-platform/core/homeassistant/auth/__init__.py`):

```python
async def async_finish_flow(
    self,
    flow: FlowHandler[AuthFlowContext, AuthFlowResult, tuple[str, str]],
    result: AuthFlowResult,
) -> AuthFlowResult:
    """Return a user as result of login flow."""
    # ... credential creation ...

    # Check if MFA is enabled for user
    if auth_provider.support_mfa and not credentials.is_new:
        user = await self.auth_manager.async_get_user_by_credentials(credentials)
        if user is not None:
            modules = await self.auth_manager.async_get_enabled_mfa(user)

            if modules:
                flow.credential = credentials
                flow.user = user
                flow.available_mfa_modules = modules
                return await flow.async_step_select_mfa_module()

    result["result"] = credentials
    return result
```
*Reference: `core-platform/core/homeassistant/auth/__init__.py`, lines 125-171*

#### 1.6 User and Group Management

**User Model** (`core-platform/core/homeassistant/auth/models.py`):

```python
@attr.s(slots=False)
class User:
    name: str | None = attr.ib()
    perm_lookup: perm_mdl.PermissionLookup = attr.ib(eq=False, order=False)
    id: str = attr.ib(factory=lambda: uuid.uuid4().hex)
    is_owner: bool = attr.ib(default=False, on_setattr=_handle_permissions_change)
    is_active: bool = attr.ib(default=False, on_setattr=_handle_permissions_change)
    system_generated: bool = attr.ib(default=False)
    local_only: bool = attr.ib(default=False)
    groups: list[Group] = attr.ib(factory=list)
    credentials: list[Credentials] = attr.ib(factory=list)
    refresh_tokens: dict[str, RefreshToken] = attr.ib(factory=dict)

    @cached_property
    def permissions(self) -> perm_mdl.AbstractPermissions:
        """Return permissions object for user."""
        if self.is_owner:
            return perm_mdl.OwnerPermissions
        return perm_mdl.PolicyPermissions(
            perm_mdl.merge_policies([group.policy for group in self.groups]),
            self.perm_lookup,
        )

    @cached_property
    def is_admin(self) -> bool:
        """Return if user is part of the admin group."""
        return self.is_owner or (
            self.is_active and any(gr.id == GROUP_ID_ADMIN for gr in self.groups)
        )
```
*Reference: `core-platform/core/homeassistant/auth/models.py`, lines 58-97*

**Group Model and Default Groups:**

```python
@attr.s(slots=True)
class Group:
    name: str | None = attr.ib()
    policy: perm_mdl.PolicyType = attr.ib()
    id: str = attr.ib(factory=lambda: uuid.uuid4().hex)
    system_generated: bool = attr.ib(default=False)
```
*Reference: `core-platform/core/homeassistant/auth/models.py`, lines 42-49*

Default groups defined in `core-platform/core/homeassistant/auth/const.py`:
- `GROUP_ID_ADMIN = "system-admin"` - Full administrative access
- `GROUP_ID_USER = "system-users"` - Standard user access
- `GROUP_ID_READ_ONLY = "system-read-only"` - Read-only access

*Reference: `core-platform/core/homeassistant/auth/const.py`, lines 9-11*

### 2. Permission and Authorization System

Home Assistant implements a sophisticated hierarchical permission system with entity-level granularity.

#### 2.1 Permission Model Overview

The permission system operates on three core principles:

1. **Owner Bypass**: The owner user has unrestricted access to all resources
2. **Group-Based Policies**: Users inherit permissions from group memberships
3. **Policy Merging**: Multiple group policies merge using union semantics

**Base Permission Classes** (`core-platform/core/homeassistant/auth/permissions/__init__.py`):

```python
class AbstractPermissions:
    """Default permissions class."""

    _cached_entity_func: Callable[[str, str], bool] | None = None

    def access_all_entities(self, key: str) -> bool:
        """Check if we have a certain access to all entities."""
        raise NotImplementedError

    def check_entity(self, entity_id: str, key: str) -> bool:
        """Check if we can access entity."""
        if (entity_func := self._cached_entity_func) is None:
            entity_func = self._cached_entity_func = self._entity_func()
        return entity_func(entity_id, key)

class PolicyPermissions(AbstractPermissions):
    """Handle permissions based on policy."""

    def __init__(self, policy: PolicyType, perm_lookup: PermissionLookup) -> None:
        self._policy = policy
        self._perm_lookup = perm_lookup

    def _entity_func(self) -> Callable[[str, str], bool]:
        """Return a function that can test entity access."""
        return compile_entities(self._policy.get(CAT_ENTITIES), self._perm_lookup)

class _OwnerPermissions(AbstractPermissions):
    """Owner permissions - grants all access."""

    def access_all_entities(self, key: str) -> bool:
        return True

    def _entity_func(self) -> Callable[[str, str], bool]:
        return lambda entity_id, key: True

OwnerPermissions = _OwnerPermissions()
```
*Reference: `core-platform/core/homeassistant/auth/permissions/__init__.py`, lines 29-83*

#### 2.2 Entity Permission Resolution

Entity permissions support hierarchical resolution with the following priority order:

1. **entity_ids**: Specific entity permissions
2. **device_ids**: Device-level permissions
3. **area_ids**: Area-level permissions
4. **domains**: Domain-level permissions
5. **all**: Default permissions

**Permission Compilation** (`core-platform/core/homeassistant/auth/permissions/entities.py`):

```python
def compile_entities(
    policy: CategoryType, perm_lookup: PermissionLookup
) -> Callable[[str, str], bool]:
    """Compile policy into a function that tests policy."""
    subcategories: SubCatLookupType = OrderedDict()
    subcategories[ENTITY_ENTITY_IDS] = _lookup_entity_id
    subcategories[ENTITY_DEVICE_IDS] = _lookup_device
    subcategories[ENTITY_AREAS] = _lookup_area
    subcategories[ENTITY_DOMAINS] = _lookup_domain
    subcategories[SUBCAT_ALL] = lookup_all

    return compile_policy(policy, subcategories, perm_lookup)
```
*Reference: `core-platform/core/homeassistant/auth/permissions/entities.py`, lines 90-101*

**Lookup Functions:**

```python
def _lookup_entity_id(
    perm_lookup: PermissionLookup, entities_dict: SubCategoryDict, entity_id: str
) -> ValueType | None:
    """Look up entity permission by entity id."""
    return entities_dict.get(entity_id)

def _lookup_device(
    perm_lookup: PermissionLookup, devices_dict: SubCategoryDict, entity_id: str
) -> ValueType | None:
    """Look up entity permissions by device."""
    entity_entry = perm_lookup.entity_registry.async_get(entity_id)
    if entity_entry is None or entity_entry.device_id is None:
        return None
    return devices_dict.get(entity_entry.device_id)

def _lookup_area(
    perm_lookup: PermissionLookup, area_dict: SubCategoryDict, entity_id: str
) -> ValueType | None:
    """Look up entity permissions by area."""
    entity_entry = perm_lookup.entity_registry.async_get(entity_id)
    if entity_entry is None or entity_entry.device_id is None:
        return None

    device_entry = perm_lookup.device_registry.async_get(entity_entry.device_id)
    if device_entry is None or device_entry.area_id is None:
        return None

    return area_dict.get(device_entry.area_id)

def _lookup_domain(
    perm_lookup: PermissionLookup, domains_dict: SubCategoryDict, entity_id: str
) -> ValueType | None:
    """Look up entity permissions by domain."""
    return domains_dict.get(entity_id.partition(".")[0])
```
*Reference: `core-platform/core/homeassistant/auth/permissions/entities.py`, lines 47-98*

#### 2.3 Permission Policy Schema

Permissions use a structured policy format:

```json
{
  "entities": {
    "entity_ids": {
      "light.kitchen": {
        "read": true,
        "control": true,
        "edit": false
      },
      "switch.living_room": true
    },
    "device_ids": {
      "device_id_here": {
        "read": true,
        "control": true
      }
    },
    "area_ids": {
      "bedroom": true
    },
    "domains": {
      "switch": true,
      "light": {
        "read": true,
        "control": false
      }
    },
    "all": {
      "read": true
    }
  }
}
```

**Permission Types** (from `addons-official/developers.home-assistant/docs/auth_permissions.md`):
- `read`: View entity state and attributes
- `control`: Execute service calls on entity
- `edit`: Modify entity configuration

*Reference: `addons-official/developers.home-assistant/docs/auth_permissions.md`, lines 44-64*

#### 2.4 Context-Based Authorization

All operations in Home Assistant carry a `Context` object that tracks the user responsible for the action:

**Context Usage in Service Calls:**

```python
await hass.services.async_call(
    "homeassistant", "turn_on",
    {"entity_id": "light.kitchen"},
    context=Context(user_id=user.id),
    blocking=True
)
```
*Reference: `addons-official/developers.home-assistant/docs/auth_permissions.md`, lines 134-141*

**Permission Checking in Service Handlers:**

```python
async def handle_entity_service(call):
    """Handle a service action call."""
    entity_ids = call.data["entity_id"]

    for entity_id in entity_ids:
        if call.context.user_id:
            user = await hass.auth.async_get_user(call.context.user_id)

            if user is None:
                raise UnknownUser(
                    context=call.context,
                    entity_id=entity_id,
                    permission=POLICY_CONTROL,
                )

            if not user.permissions.check_entity(entity_id, POLICY_CONTROL):
                raise Unauthorized(
                    context=call.context,
                    entity_id=entity_id,
                    permission=POLICY_CONTROL,
                )

        # Execute service on entity
```
*Reference: `addons-official/developers.home-assistant/docs/auth_permissions.md`, lines 176-198*

### 3. HTTP and WebSocket Authentication

#### 3.1 HTTP Authentication Middleware

Home Assistant's HTTP component implements Bearer token authentication:

**Authentication Validation** (`core-platform/core/homeassistant/components/http/auth.py`):

```python
@callback
def async_validate_auth_header(request: Request) -> bool:
    """Test authorization header against access token."""
    try:
        auth_type, auth_val = request.headers.get(hdrs.AUTHORIZATION, "").split(" ", 1)
    except ValueError:
        return False

    if auth_type != "Bearer":
        return False

    refresh_token = hass.auth.async_validate_access_token(auth_val)

    if refresh_token is None:
        return False

    if async_user_not_allowed_do_auth(hass, refresh_token.user, request):
        return False

    request[KEY_HASS_USER] = refresh_token.user
    request[KEY_HASS_REFRESH_TOKEN_ID] = refresh_token.id
    return True
```
*Reference: `core-platform/core/homeassistant/components/http/auth.py`, lines 146-172*

**Signed Path Generation** (for temporary media access):

```python
@callback
def async_sign_path(
    hass: HomeAssistant,
    path: str,
    expiration: timedelta,
    *,
    refresh_token_id: str | None = None,
    use_content_user: bool = False,
) -> str:
    """Sign a path for temporary access without auth header."""
    if (secret := hass.data.get(DATA_SIGN_SECRET)) is None:
        secret = hass.data[DATA_SIGN_SECRET] = secrets.token_hex()

    # Determine refresh token to use
    if refresh_token_id is None:
        if use_content_user:
            refresh_token_id = hass.data[STORAGE_KEY]
        elif connection := websocket_api.current_connection.get():
            refresh_token_id = connection.refresh_token_id
        # ... additional fallbacks ...

    now_timestamp = int(time.time())
    expiration_timestamp = now_timestamp + int(expiration.total_seconds())

    json_payload = json_bytes({
        "iss": refresh_token_id,
        "path": url.path,
        "params": params,
        "iat": now_timestamp,
        "exp": expiration_timestamp,
    })

    encoded = api_jws.encode(json_payload, secret, "HS256")
    # Return URL with signature
```
*Reference: `core-platform/core/homeassistant/components/http/auth.py`, lines 44-85*

**Local-Only User Restrictions:**

```python
@callback
def async_user_not_allowed_do_auth(
    hass: HomeAssistant, user: User, request: Request | None = None
) -> str | None:
    """Validate that user is not allowed to do auth things."""
    if not user.is_active:
        return "User is not active"

    if not user.local_only:
        return None

    # Check if request is from cloud connection
    if is_cloud_connection(hass):
        return "User is local only"

    try:
        remote_address = ip_address(request.remote)
    except ValueError:
        return "Invalid remote IP"

    if is_local(remote_address):
        return None

    return "User cannot authenticate remotely"
```
*Reference: `core-platform/core/homeassistant/components/http/auth.py`, lines 89-117*

#### 3.2 WebSocket Authentication

WebSocket connections use a two-phase authentication process:

**Phase 1: Authentication Required** (`core-platform/core/homeassistant/components/websocket_api/auth.py`):

```python
class AuthPhase:
    """Connection that requires client to authenticate first."""

    async def async_handle(self, msg: JsonValueType) -> ActiveConnection:
        """Handle authentication."""
        try:
            valid_msg = AUTH_MESSAGE_SCHEMA(msg)
        except vol.Invalid as err:
            error_msg = f"Auth message incorrectly formatted: {humanize_error(msg, err)}"
            self._logger.warning(error_msg)
            await self._send_bytes_text(auth_invalid_message(error_msg))
            raise Disconnect from err

        if (access_token := valid_msg.get("access_token")) and (
            refresh_token := self._hass.auth.async_validate_access_token(access_token)
        ):
            conn = ActiveConnection(
                self._logger,
                self._hass,
                self._send_message,
                refresh_token.user,
                refresh_token,
            )

            # Register token revocation callback
            conn.subscriptions["auth"] = (
                self._hass.auth.async_register_revoke_token_callback(
                    refresh_token.id, self._cancel_ws
                )
            )

            await self._send_bytes_text(AUTH_OK_MESSAGE)
            self._logger.debug("Auth OK")
            process_success_login(self._request)
            return conn

        await self._send_bytes_text(
            auth_invalid_message("Invalid access token or password")
        )
        await process_wrong_login(self._request)
        raise Disconnect
```
*Reference: `core-platform/core/homeassistant/components/websocket_api/auth.py`, lines 71-107 (class starts at line 49)*

**Authentication Messages:**

```python
TYPE_AUTH_REQUIRED = "auth_required"
TYPE_AUTH = "auth"
TYPE_AUTH_OK = "auth_ok"
TYPE_AUTH_INVALID = "auth_invalid"

AUTH_MESSAGE_SCHEMA = vol.Schema({
    vol.Required("type"): TYPE_AUTH,
    vol.Exclusive("api_password", "auth"): str,  # Legacy
    vol.Exclusive("access_token", "auth"): str,
})

AUTH_OK_MESSAGE = json_bytes({
    "type": TYPE_AUTH_OK,
    "ha_version": __version__
})

AUTH_REQUIRED_MESSAGE = json_bytes({
    "type": TYPE_AUTH_REQUIRED,
    "ha_version": __version__
})
```
*Reference: `core-platform/core/homeassistant/components/websocket_api/auth.py`, lines 25-41*

### 4. Mobile App Authentication Flows

#### 4.1 Android Mobile App Authentication

The Android app implements a comprehensive OAuth 2.0 flow with token management and refresh logic.

**Authentication Repository** (`frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/authentication/impl/AuthenticationRepositoryImpl.kt`):

```kotlin
class AuthenticationRepositoryImpl @AssistedInject constructor(
    private val authenticationService: AuthenticationService,
    private val serverManager: ServerManager,
    @Assisted private val serverId: Int,
) : AuthenticationRepository {

    override suspend fun registerAuthorizationCode(authorizationCode: String) {
        val server = server()
        val url = server.connection.getUrl()?.toHttpUrlOrNull()

        authenticationService.getToken(
            url.newBuilder().addPathSegments("auth/token").build(),
            AuthenticationService.GRANT_TYPE_CODE,
            authorizationCode,
            AuthenticationService.CLIENT_ID,
        ).let {
            serverManager.updateServer(
                server.copy(
                    session = ServerSessionInfo(
                        accessToken = it.accessToken,
                        refreshToken = it.refreshToken!!,
                        tokenExpiration = System.currentTimeMillis() / 1000 + it.expiresIn,
                        tokenType = it.tokenType,
                        installId = installId(),
                    ),
                ),
            )
        }
    }

    override suspend fun retrieveAccessToken(): String {
        ensureValidSession(false)
        return server().session.accessToken!!
    }

    private suspend fun ensureValidSession(forceRefresh: Boolean = false) {
        val server = server()
        if (server.session.isExpired() || forceRefresh) {
            refreshSessionWithToken(server.session.refreshToken!!)
        }
    }

    private suspend fun refreshSessionWithToken(refreshToken: String) {
        val server = server()
        return authenticationService.refreshToken(
            server.connection.getUrl()?.toHttpUrlOrNull()!!
                .newBuilder().addPathSegments("auth/token").build(),
            AuthenticationService.GRANT_TYPE_REFRESH,
            refreshToken,
            AuthenticationService.CLIENT_ID,
        ).let {
            if (it.isSuccessful) {
                val refreshedToken = it.body() ?: throw AuthorizationException()
                serverManager.updateServer(
                    server.copy(
                        session = ServerSessionInfo(
                            accessToken = refreshedToken.accessToken,
                            refreshToken = refreshToken,
                            tokenExpiration = System.currentTimeMillis() / 1000 + refreshedToken.expiresIn,
                            tokenType = refreshedToken.tokenType,
                            installId = installId(),
                        ),
                    ),
                )
            } else if (it.code() == 400 &&
                it.errorBody()?.string()?.contains("invalid_grant") == true
            ) {
                revokeSession()
            }
            throw AuthorizationException("Failed to refresh token", it.code(), it.errorBody())
        }
    }
}
```
*Reference: `frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/authentication/impl/AuthenticationRepositoryImpl.kt`, lines 20-192*

**OAuth 2.0 Authorization URL Construction:**

```kotlin
override suspend fun buildAuthenticationUrl(baseUrl: String): String {
    return baseUrl.toHttpUrlOrNull()!!
        .newBuilder()
        .addPathSegments("auth/authorize")
        .addEncodedQueryParameter("response_type", "code")
        .addEncodedQueryParameter("client_id", AuthenticationService.CLIENT_ID)
        .build()
        .toString()
}
```
*Reference: `frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/authentication/impl/AuthenticationRepositoryImpl.kt`, lines 135-143*

**Authentication Service Constants:**

```kotlin
companion object {
    const val CLIENT_ID = "https://home-assistant.io/Android"
    const val GRANT_TYPE_CODE = "authorization_code"
    const val GRANT_TYPE_REFRESH = "refresh_token"
    const val REVOKE_ACTION = "revoke"
}
```

**Token Storage:**

Tokens are stored in server-specific sessions managed by `ServerManager`, with support for multiple Home Assistant instances. The `ServerSessionInfo` data class stores:
- `accessToken`: Current access token
- `refreshToken`: Refresh token for obtaining new access tokens
- `tokenExpiration`: Unix timestamp of access token expiration
- `tokenType`: Token type (typically "Bearer")
- `installId`: Unique installation identifier

#### 4.2 iOS Mobile App Authentication

The iOS app uses a similar OAuth 2.0 flow with native iOS components.

**Onboarding Authentication** (`frontend/iOS/Sources/App/Onboarding/`):

```swift
protocol OnboardingAuthLogin {
    func open(authDetails: OnboardingAuthDetails, sender: UIViewController) -> Promise<String>
}

class OnboardingAuthLoginImpl: OnboardingAuthLogin {
    func open(authDetails: OnboardingAuthDetails, sender: UIViewController) -> Promise<String> {
        Current.Log.verbose(authDetails.url)

        let controller = loginViewControllerClass.init(authDetails: authDetails)
        let navigationController = UINavigationController(rootViewController: controller)
        sender.present(navigationController, animated: true, completion: nil)

        return controller.promise.map { url in
            if let code = url.queryItems?["code"] {
                return code
            } else {
                throw OnboardingAuthLoginError.invalidURL
            }
        }.ensureThen {
            Guarantee<Void> { seal in
                navigationController.dismiss(animated: true, completion: {
                    seal(())
                })
            }
        }
    }
}
```
*Reference: `frontend/iOS/Sources/App/Onboarding/API/OnboardingAuthLogin.swift`, lines 6-38*

**Authentication Flow Steps:**

The iOS app implements a multi-step onboarding process:

1. **Config Step**: Server connection and discovery
2. **Register Step**: Create webhook and register device
3. **Device Naming**: Configure device name
4. **Sensors Step**: Configure sensor permissions
5. **Notify Step**: Configure notification permissions
6. **Connectivity**: Network and location services

Files located in:
- `frontend/iOS/Sources/App/Onboarding/API/Steps/OnboardingAuthStepConfig.swift`
- `frontend/iOS/Sources/App/Onboarding/API/Steps/OnboardingAuthStepRegister.swift`
- `frontend/iOS/Sources/App/Onboarding/API/Steps/OnboardingAuthStepDeviceNaming.swift`
- `frontend/iOS/Sources/App/Onboarding/API/Steps/OnboardingAuthStepSensors.swift`
- `frontend/iOS/Sources/App/Onboarding/API/Steps/OnboardingAuthStepNotify.swift`
- `frontend/iOS/Sources/App/Onboarding/API/Steps/OnboardingAuthStepConnectivity.swift`

#### 4.3 Mobile App Integration with Core

Both mobile apps use the Home Assistant mobile_app integration for communication.

**Webhook Registration** (`core-platform/core/homeassistant/components/mobile_app/webhook.py`):

Mobile apps register webhooks for push communication:

```python
async def handle_webhook(
    hass: HomeAssistant, webhook_id: str, request: Request
) -> Response:
    """Handle webhook callback."""
    if webhook_id in hass.data[DOMAIN][DATA_DELETED_IDS]:
        return Response(status=410)

    config_entry: ConfigEntry = hass.data[DOMAIN][DATA_CONFIG_ENTRIES][webhook_id]
    device_name: str = config_entry.data[ATTR_DEVICE_NAME]

    try:
        req_data = await request.json()
    except ValueError:
        _LOGGER.warning("Received invalid JSON from mobile_app device: %s", device_name)
        return empty_okay_response(status=HTTPStatus.BAD_REQUEST)

    # Check for encryption
    if (
        ATTR_WEBHOOK_ENCRYPTED not in req_data
        and config_entry.data[ATTR_SUPPORTS_ENCRYPTION]
    ):
        _LOGGER.warning(
            "Refusing to accept unencrypted webhook from %s", device_name
        )
        return error_response(
            ERR_ENCRYPTION_REQUIRED,
            "Encryption required",
            status=HTTPStatus.BAD_REQUEST,
        )

    # Decrypt if encrypted
    if ATTR_WEBHOOK_ENCRYPTED in req_data:
        try:
            req_data = decrypt_payload(
                config_entry.data[CONF_SECRET], req_data[ATTR_WEBHOOK_ENCRYPTED_DATA]
            )
        except CryptoError:
            _LOGGER.warning("Failed to decrypt webhook from %s", device_name)
            return error_response(
                ERR_INVALID_FORMAT,
                "Invalid encrypted payload",
                status=HTTPStatus.BAD_REQUEST,
            )
```
*Reference: `core-platform/core/homeassistant/components/mobile_app/webhook.py`, lines 181-221*

**Webhook Encryption:**

Mobile apps support encrypted webhook payloads using NaCl (libsodium) SecretBox:

```python
def decrypt_payload(secret: str, encrypted_data: str) -> dict:
    """Decrypt encrypted webhook payload."""
    keylen = SecretBox.KEY_SIZE
    key = secret.encode("utf-8")
    key = key[:keylen]
    key = key.ljust(keylen, b"\0")

    decoded = base64.b64decode(encrypted_data)
    decrypted = SecretBox(key).decrypt(decoded)
    return json.loads(decrypted.decode("utf-8"))
```

### 5. Nabu Casa Cloud Authentication Bridge

Nabu Casa provides cloud connectivity to Home Assistant instances using AWS Cognito for user authentication.

#### 5.1 Cognito Authentication Implementation

**CognitoAuth Class** (`community-tools/hass-nabucasa/hass_nabucasa/auth/cognito.py`):

```python
class CognitoAuth:
    """Handle cloud auth."""

    def __init__(self, cloud: Cloud[_ClientT]) -> None:
        """Configure the auth api."""
        self.cloud = cloud
        self._refresh_task: asyncio.Task | None = None
        self._session: boto3.Session | None = None
        self._request_lock = asyncio.Lock()

        cloud.iot.register_on_connect(self.on_connect)
        cloud.iot.register_on_disconnect(self.on_disconnect)

    async def async_login(
        self,
        email: str,
        password: str,
        *,
        check_connection: bool = False,
    ) -> None:
        """Log user in and fetch certificate."""
        try:
            async with self._request_lock:
                assert not self.cloud.is_logged_in, "Cannot login if already logged in."

                cognito: pycognito.Cognito = await self.cloud.run_executor(
                    partial(self._create_cognito_client, username=email),
                )

                async with async_timeout.timeout(30):
                    await self.cloud.run_executor(
                        partial(cognito.authenticate, password=password),
                    )

                if check_connection:
                    await self.cloud.ensure_not_connected(
                        access_token=cognito.access_token
                    )

                task = await self.cloud.update_token(
                    cognito.id_token,
                    cognito.access_token,
                    cognito.refresh_token,
                )

            if task:
                await task

        except MFAChallengeException as err:
            raise MFARequired(err.get_tokens()) from err

        except ForceChangePasswordException as err:
            raise PasswordChangeRequired from err
```
*Reference: `community-tools/hass-nabucasa/hass_nabucasa/auth/cognito.py`, lines 93-249*

#### 5.2 Token Refresh Mechanism

Nabu Casa implements automatic token refresh with intelligent timing:

```python
async def _async_handle_token_refresh(self) -> None:
    """Handle Cloud access token refresh."""

    def _sleep_time() -> int:
        """Generate token refresh sleep time."""
        if expiration_time := expiration_from_token(self.cloud.access_token):
            seconds_left = expiration_time - int(utcnow().timestamp())
            # Refresh 10-610 seconds before expiration
            if (suggestion := seconds_left - random.randint(10, 610)) > 1:
                return suggestion

        # If no valid token, refresh in 40-60 minutes
        return random.randint(2400, 3600)

    while True:
        try:
            sleep_time = _sleep_time()
            _LOGGER.debug(
                "Sleeping for %s before refreshing token",
                seconds_as_dhms(sleep_time),
            )
            await asyncio.sleep(sleep_time)
            await self.async_renew_access_token()
        except CloudError as err:
            _LOGGER.error("Can't refresh cloud token: %s", err)
        except asyncio.CancelledError:
            break

async def on_connect(self) -> None:
    """When the instance is connected."""
    self._refresh_task = asyncio.create_task(self._async_handle_token_refresh())

async def on_disconnect(self) -> None:
    """When the instance is disconnected."""
    if self._refresh_task is not None:
        self._refresh_task.cancel()
```
*Reference: `community-tools/hass-nabucasa/hass_nabucasa/auth/cognito.py`, lines 106-143*

#### 5.3 MFA Support in Nabu Casa

Nabu Casa supports TOTP-based MFA through Cognito:

```python
async def async_login_verify_totp(
    self,
    email: str,
    code: str,
    mfa_tokens: dict[str, Any],
    *,
    check_connection: bool = False,
) -> None:
    """Log user in and fetch certificate if MFA is required."""
    try:
        async with self._request_lock:
            assert not self.cloud.is_logged_in, (
                "Cannot verify TOTP if already logged in."
            )

            cognito: pycognito.Cognito = await self.cloud.run_executor(
                partial(self._create_cognito_client, username=email),
            )

            async with async_timeout.timeout(30):
                await self.cloud.run_executor(
                    partial(
                        cognito.respond_to_software_token_mfa_challenge,
                        code=code,
                        mfa_tokens=mfa_tokens,
                    ),
                )

            if check_connection:
                await self.cloud.ensure_not_connected(
                    access_token=cognito.access_token
                )

            task = await self.cloud.update_token(
                cognito.id_token,
                cognito.access_token,
                cognito.refresh_token,
            )

        if task:
            await task

    except (ClientError, EndpointConnectionError) as err:
        raise _map_aws_exception(err) from err
```
*Reference: `community-tools/hass-nabucasa/hass_nabucasa/auth/cognito.py`, lines 251-297*

#### 5.4 AWS Exception Mapping

Nabu Casa maps AWS Cognito exceptions to cloud-specific exceptions:

```python
AWS_EXCEPTIONS: dict[str, type[CloudError]] = {
    "CodeMismatchException": InvalidTotpCode,
    "UserNotFoundException": UserNotFound,
    "UserNotConfirmedException": UserNotConfirmed,
    "UsernameExistsException": UserExists,
    "NotAuthorizedException": Unauthenticated,
    "PasswordResetRequiredException": PasswordChangeRequired,
    "EndpointConnectionError": CloudConnectionError,
}

def _map_aws_exception(err: ClientError | BotoCoreError) -> CloudError:
    """Map AWS exception to our exceptions."""
    if isinstance(err, BotoCoreError):
        return AWS_EXCEPTIONS.get(err.__class__.__name__, UnknownError)(
            err.kwargs.get("error", str(err))
        )
    return AWS_EXCEPTIONS.get(err.response["Error"]["Code"], UnknownError)(
        err.response["Error"]["Message"]
    )
```
*Reference: `community-tools/hass-nabucasa/hass_nabucasa/auth/cognito.py`, lines 82-383*

### 6. ESPHome Device Authentication

ESPHome devices authenticate to Home Assistant using the native API protocol with optional encryption.

#### 6.1 ESPHome Connection Setup

**APIClient Configuration** (`core-platform/core/homeassistant/components/esphome/__init__.py`):

```python
async def async_setup_entry(hass: HomeAssistant, entry: ESPHomeConfigEntry) -> bool:
    """Set up the esphome component."""
    host: str = entry.data[CONF_HOST]
    port: int = entry.data[CONF_PORT]
    password: str | None = entry.data[CONF_PASSWORD]
    noise_psk: str | None = entry.data.get(CONF_NOISE_PSK)

    zeroconf_instance = await zeroconf.async_get_instance(hass)

    cli = APIClient(
        host,
        port,
        password,
        client_info=CLIENT_INFO,
        zeroconf_instance=zeroconf_instance,
        noise_psk=noise_psk,
        timezone=hass.config.time_zone,
    )

    domain_data = DomainData.get(hass)
    entry_data = RuntimeEntryData(
        client=cli,
        entry_id=entry.entry_id,
        title=entry.title,
        store=domain_data.get_or_create_store(hass, entry),
        original_options=dict(entry.options),
    )
    entry.runtime_data = entry_data

    manager = ESPHomeManager(
        hass, entry, host, password, cli, zeroconf_instance, domain_data
    )
    await manager.async_start()

    return True
```
*Reference: `core-platform/core/homeassistant/components/esphome/__init__.py`, lines 46-80*

#### 6.2 Noise Protocol Encryption

ESPHome supports the Noise Protocol Framework for encrypted communication:

**Dynamic Encryption Key Management:**

```python
async def _async_clear_dynamic_encryption_key(
    hass: HomeAssistant, entry: ESPHomeConfigEntry
) -> None:
    """Clear the dynamic encryption key on the device and from storage."""
    if entry.unique_id is None or entry.data.get(CONF_NOISE_PSK) is None:
        return

    # Only clear if key was dynamically generated (stored in our storage)
    storage = await async_get_encryption_key_storage(hass)
    if await storage.async_get_key(entry.unique_id) is None:
        return

    host: str = entry.data[CONF_HOST]
    port: int = entry.data[CONF_PORT]
    password: str | None = entry.data[CONF_PASSWORD]
    noise_psk: str | None = entry.data.get(CONF_NOISE_PSK)

    zeroconf_instance = await zeroconf.async_get_instance(hass)

    cli = APIClient(
        host,
        port,
        password,
        client_info=CLIENT_INFO,
        zeroconf_instance=zeroconf_instance,
        noise_psk=noise_psk,
        timezone=hass.config.time_zone,
    )

    try:
        await cli.connect()
        # Clear encryption key by passing empty key
        if not await cli.noise_encryption_set_key(b""):
            _LOGGER.debug(
                "Could not clear dynamic encryption key for ESPHome device %s: Device rejected key removal",
                entry.unique_id,
            )
            return
    except APIConnectionError as exc:
        _LOGGER.debug(
            "Could not connect to ESPHome device %s to clear dynamic encryption key: %s",
            entry.unique_id,
            exc,
        )
        return
    finally:
        await cli.disconnect()

    await storage.async_remove_key(entry.unique_id)
```
*Reference: `core-platform/core/homeassistant/components/esphome/__init__.py`, lines 105-154*

**Key Features:**
- **Noise_NNpsk0 Protocol**: Modern cryptographic protocol with pre-shared key
- **Dynamic Key Generation**: Keys automatically generated and stored securely
- **Key Rotation**: Support for clearing and regenerating encryption keys
- **Backward Compatibility**: Encryption optional, falling back to password-only auth

### 7. Frontend Authentication Implementation

#### 7.1 Frontend OAuth Flow

The Home Assistant frontend implements OAuth 2.0 with authorization code flow.

**Authentication Data Layer** (`frontend/frontend/src/data/auth.ts`):

```typescript
export interface AuthProvider {
  name: string;
  id: string;
  type: string;
  users?: Record<string, string>;
}

export interface AuthUrlSearchParams {
  client_id?: string;
  redirect_uri?: string;
  state?: string;
}

export const fetchAuthProviders = () =>
  fetch("/auth/providers", {
    credentials: "same-origin",
  });

export const createLoginFlow = (
  client_id: string | undefined,
  redirect_uri: string | undefined,
  handler: (string | null)[]
) =>
  fetch("/auth/login_flow", {
    method: "POST",
    credentials: "same-origin",
    body: JSON.stringify({
      client_id,
      handler,
      redirect_uri,
    }),
  });

export const submitLoginFlow = (flow_id: string, data: Record<string, any>) =>
  fetch(`/auth/login_flow/${flow_id}`, {
    method: "POST",
    credentials: "same-origin",
    body: JSON.stringify(data),
  });

export const redirectWithAuthCode = (
  url: string,
  authCode: string,
  oauth2State: string | undefined,
  storeToken: boolean
) => {
  // OAuth 2: 3.1.2 - retain query component of redirect URI
  if (!url.includes("?")) {
    url += "?";
  } else if (!url.endsWith("&")) {
    url += "&";
  }

  url += `code=${encodeURIComponent(authCode)}`;

  if (oauth2State) {
    url += `&state=${encodeURIComponent(oauth2State)}`;
  }
  if (storeToken) {
    url += `&storeToken=true`;
  }

  document.location.assign(url);
};
```
*Reference: `frontend/frontend/src/data/auth.ts`, lines 5-104*

#### 7.2 Autocomplete Configuration

The frontend provides proper autocomplete hints for authentication forms:

```typescript
export const autocompleteLoginFields = (schema: HaFormSchema[]) =>
  schema.map((field) => {
    if (field.type !== "string") return field;
    switch (field.name) {
      case "username":
        return { ...field, autocomplete: "username", autofocus: true };
      case "password":
        return { ...field, autocomplete: "current-password" };
      case "code":
        return { ...field, autocomplete: "one-time-code", autofocus: true };
      default:
        return field;
    }
  });
```
*Reference: `frontend/frontend/src/data/auth.ts`, lines 28-41*

#### 7.3 WebSocket Authentication in Frontend

Frontend establishes WebSocket connections with token-based authentication:

**Connection Sequence:**
1. Open WebSocket connection to `/api/websocket`
2. Receive `auth_required` message
3. Send `auth` message with access token
4. Receive `auth_ok` message on success
5. Begin normal WebSocket communication

**Example Authentication Message:**

```json
{
  "type": "auth",
  "access_token": "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9..."
}
```

#### 7.4 Signed Path API

The frontend can request signed URLs for media access:

```typescript
export const getSignedPath = (
  hass: HomeAssistant,
  path: string
): Promise<SignedPath> => hass.callWS({ type: "auth/sign_path", path });
```
*Reference: `frontend/frontend/src/data/auth.ts`, lines 43-46*

This allows temporary access to media files without including authentication headers in requests, useful for:
- Camera streams
- Media player artwork
- Recording playback
- File downloads

---

## Authentication Flow Diagrams

### OAuth 2.0 Authorization Code Flow (Mobile Apps)

```mermaid
sequenceDiagram
    participant App as Mobile App
    participant Browser as System Browser
    participant HA as Home Assistant
    participant Auth as Auth Manager

    App->>Browser: Open authorization URL
    Note over Browser: /auth/authorize?client_id=...&redirect_uri=...

    Browser->>HA: Request authorization page
    HA->>Browser: Serve login form

    Browser->>HA: Submit credentials
    HA->>Auth: Validate credentials
    Auth->>HA: Return credentials object

    HA->>Browser: Redirect with authorization code
    Note over Browser: redirect_uri?code=AUTHCODE&state=STATE

    Browser->>App: Intercept redirect (deep link)

    App->>HA: Exchange code for tokens
    Note over App,HA: POST /auth/token<br/>grant_type=authorization_code<br/>code=AUTHCODE

    HA->>Auth: Create refresh token
    Auth->>HA: Return tokens

    HA->>App: Return access + refresh tokens
    Note over App: {<br/>  "access_token": "eyJ...",<br/>  "refresh_token": "abc...",<br/>  "expires_in": 1800,<br/>  "token_type": "Bearer"<br/>}

    App->>App: Store tokens securely
```

### WebSocket Authentication Sequence

```mermaid
sequenceDiagram
    participant Client as Frontend Client
    participant WS as WebSocket Handler
    participant Auth as Auth Manager
    participant Store as Auth Store

    Client->>WS: Open WebSocket connection
    WS->>Client: Send auth_required message
    Note over Client: {"type": "auth_required", "ha_version": "..."}

    Client->>WS: Send auth message with token
    Note over Client: {"type": "auth", "access_token": "eyJ..."}

    WS->>Auth: Validate access token
    Auth->>Auth: Decode JWT (cached)
    Auth->>Auth: Verify signature
    Auth->>Store: Get refresh token by ID
    Store->>Auth: Return refresh token

    Auth->>Auth: Check user is_active
    Auth->>WS: Return refresh token

    WS->>Auth: Register revoke callback
    Auth->>WS: Return callback handle

    WS->>Client: Send auth_ok message
    Note over Client: {"type": "auth_ok", "ha_version": "..."}

    WS->>Store: Log token usage

    Note over Client,WS: Connection now authenticated<br/>Normal WebSocket commands allowed
```

### Token Refresh Flow

```mermaid
sequenceDiagram
    participant Client as Client (App/Frontend)
    participant API as API Endpoint
    participant Auth as Auth Manager
    participant Store as Auth Store
    participant Sched as Scheduler

    Note over Sched: Token expiration scheduled task runs
    Sched->>Store: Get all refresh tokens
    Store->>Sched: Return tokens
    Sched->>Sched: Check for expired tokens
    Sched->>Auth: Remove expired tokens

    Note over Client: Access token expires

    Client->>API: Request with expired token
    API->>Auth: Validate access token
    Auth->>API: Return None (invalid)
    API->>Client: 401 Unauthorized

    Client->>Client: Detect token expiration
    Client->>API: POST /auth/token with refresh token
    Note over Client: grant_type=refresh_token<br/>refresh_token=abc123...

    API->>Auth: Validate refresh token
    Auth->>Store: Get refresh token
    Store->>Auth: Return token object

    Auth->>Auth: Check token not expired
    Auth->>Auth: Check user is_active
    Auth->>Auth: Validate provider (if applicable)

    Auth->>Auth: Create new access token
    Note over Auth: JWT with:<br/>iss: refresh_token.id<br/>iat: now<br/>exp: now + 1800

    Auth->>Store: Log token usage
    Store->>Store: Update last_used_at, last_used_ip

    Auth->>API: Return new access token
    API->>Client: Return token response
    Note over Client: {<br/>  "access_token": "eyJ...",<br/>  "expires_in": 1800,<br/>  "token_type": "Bearer"<br/>}

    Client->>Client: Store new access token
    Client->>API: Retry request with new token
    API->>Client: 200 OK
```

### Multi-Factor Authentication Flow

```mermaid
sequenceDiagram
    participant User as User
    participant Client as Client
    participant Auth as Auth Manager
    participant Provider as Auth Provider
    participant MFA as MFA Module (TOTP)
    participant Store as Auth Store

    User->>Client: Enter username/password
    Client->>Auth: Start login flow
    Auth->>Provider: Create login flow

    Client->>Provider: Submit credentials
    Provider->>Provider: Validate username/password
    Provider->>Auth: Return credentials

    Auth->>Store: Get user by credentials
    Store->>Auth: Return user

    Auth->>Auth: Check if MFA enabled
    Auth->>MFA: Get enabled MFA modules for user
    MFA->>Store: Load MFA data
    Store->>MFA: Return user MFA config
    MFA->>Auth: Return ["totp"]

    Auth->>Client: Return MFA challenge
    Note over Client: Flow requires MFA<br/>Available modules: ["totp"]

    Client->>User: Display TOTP input
    User->>Client: Enter TOTP code

    Client->>Auth: Submit MFA response
    Auth->>MFA: Validate TOTP code

    MFA->>MFA: Get user's TOTP secret
    MFA->>MFA: Verify code with pyotp
    Note over MFA: Allows ±1 time window

    alt Valid TOTP
        MFA->>Auth: Code valid
        Auth->>Auth: Create refresh token
        Auth->>Store: Save refresh token
        Auth->>Client: Return authorization code
        Client->>User: Authentication successful
    else Invalid TOTP
        MFA->>Auth: Code invalid
        Auth->>Client: Return error
        Client->>User: Display error, retry
    end
```

### Permission Check Flow

```mermaid
sequenceDiagram
    participant Service as Service Handler
    participant Context as Context Object
    participant Auth as Auth Manager
    participant User as User Object
    participant Perms as Permissions
    participant Registry as Entity Registry

    Service->>Service: Receive service call
    Service->>Context: Extract user_id

    alt User ID present
        Service->>Auth: Get user by ID
        Auth->>Service: Return user object

        Service->>User: Check is_admin

        alt User is owner
            User->>User: Return OwnerPermissions
            Note over User: Owner bypasses all checks
            Service->>Service: Execute service
        else User is not owner
            User->>User: Get permissions from groups
            User->>Perms: Merge group policies

            Service->>Perms: Check entity permission
            Note over Service: check_entity(entity_id, POLICY_CONTROL)

            Perms->>Perms: Compile permission function (cached)

            Perms->>Perms: Check entity_ids policy
            alt Found in entity_ids
                Perms->>Service: Return permission result
            else Not in entity_ids
                Perms->>Registry: Get entity entry
                Registry->>Perms: Return entity

                Perms->>Perms: Check device_ids policy
                alt Found via device
                    Perms->>Service: Return permission result
                else Not via device
                    Perms->>Registry: Get device entry
                    Registry->>Perms: Return device with area

                    Perms->>Perms: Check area_ids policy
                    alt Found via area
                        Perms->>Service: Return permission result
                    else Not via area
                        Perms->>Perms: Check domains policy
                        Perms->>Perms: Extract domain from entity_id
                        alt Found via domain
                            Perms->>Service: Return permission result
                        else Use default policy
                            Perms->>Perms: Check "all" policy
                            Perms->>Service: Return permission result
                        end
                    end
                end
            end

            alt Permission granted
                Service->>Service: Execute service
            else Permission denied
                Service->>Service: Raise Unauthorized exception
                Service->>Service: Log unauthorized attempt
            end
        end
    else No user ID (system call)
        Service->>Service: Execute service (no check)
    end
```

### Nabu Casa Authentication Bridge

```mermaid
sequenceDiagram
    participant User as User
    participant App as Client App
    participant Cloud as Nabu Casa Cloud
    participant Cognito as AWS Cognito
    participant HA as Home Assistant

    User->>App: Enter Nabu Casa credentials
    App->>Cloud: Login request
    Cloud->>Cognito: Authenticate user

    alt MFA enabled
        Cognito->>Cloud: MFA challenge required
        Cloud->>App: Return MFA challenge
        App->>User: Request TOTP code
        User->>App: Enter TOTP code
        App->>Cloud: Submit TOTP
        Cloud->>Cognito: Verify TOTP
    end

    Cognito->>Cloud: Return tokens
    Note over Cognito: {<br/>  id_token,<br/>  access_token,<br/>  refresh_token<br/>}

    Cloud->>Cloud: Store tokens
    Cloud->>Cloud: Start refresh task

    Cloud->>App: Authentication successful

    loop Token Refresh (every 40-60 min)
        Cloud->>Cloud: Calculate sleep time
        Note over Cloud: Refresh 10-610 seconds before expiration
        Cloud->>Cloud: Sleep
        Cloud->>Cognito: Refresh access token
        Cognito->>Cloud: Return new tokens
        Cloud->>Cloud: Update stored tokens
    end

    Note over App,HA: Cloud connection established

    App->>Cloud: API request
    Cloud->>Cloud: Validate access token
    Cloud->>HA: Forward request with HA token
    HA->>Cloud: Response
    Cloud->>App: Forward response
```

### ESPHome Device Authentication

```mermaid
sequenceDiagram
    participant ESP as ESPHome Device
    participant API as Native API
    participant HA as Home Assistant
    participant Manager as ESPHome Manager
    participant Store as Config Entry

    Note over ESP,HA: Initial Connection

    ESP->>API: Connect to HA:6053
    API->>Manager: Connection request

    alt Encryption enabled (Noise PSK)
        Manager->>API: Start Noise handshake
        Note over ESP,API: Noise_NNpsk0 handshake
        ESP->>API: Noise handshake
        API->>ESP: Encrypted channel established
    end

    alt Password authentication
        API->>ESP: Request authentication
        ESP->>API: Send password
        API->>Manager: Validate password
        Manager->>Store: Check stored password
        Store->>Manager: Password matches
        Manager->>API: Authentication successful
    end

    API->>ESP: Connection established

    ESP->>API: Send device info
    API->>Manager: Process device info
    Manager->>Store: Update device details

    Note over ESP,HA: Normal operation

    ESP->>API: Send state updates
    API->>HA: Update entity states

    HA->>API: Send commands
    API->>ESP: Forward commands
    ESP->>API: Command acknowledgment

    Note over ESP,HA: Connection lost

    ESP->>ESP: Detect connection loss
    ESP->>ESP: Start reconnection backoff
    ESP->>API: Attempt reconnection
    API->>Manager: Reconnection request
    Manager->>API: Re-authenticate
    API->>ESP: Connection restored
```

---

## Security Considerations

### 1. Token Security

**Access Token Properties:**
- Short-lived (30 minutes default)
- JWT-signed with HS256 algorithm
- Unique signing key per refresh token
- Includes issuer, issued-at, and expiration claims
- Cached for performance (LRU cache of 16 tokens)
- Validated with 10-second clock skew tolerance

**Refresh Token Properties:**
- Long-lived (90 days for normal tokens, no expiration for system tokens)
- Cryptographically random (128 hex characters = 512 bits)
- Tracked with last-used timestamp and IP address
- Automatic expiration cleanup via scheduled task
- Revocation callbacks for immediate invalidation
- Per-client isolation (each app/integration gets unique token)

### 2. Password Security

**Hashing:**
- bcrypt with 12 rounds (adjustable cost factor)
- Per-password random salt (built into bcrypt)
- Maximum password length: 72 bytes (bcrypt limitation)
- Base64 encoding for storage

**Timing Attack Protection:**
- Constant-time comparison across all users
- Dummy hash check when user not found
- Same execution path for valid/invalid users

**Reference:** `core-platform/core/homeassistant/auth/providers/homeassistant.py`, lines 160-197

### 3. Multi-Factor Authentication

**TOTP Security:**
- 6-digit codes with 30-second window
- QR code provisioning for easy setup
- Time window tolerance: ±1 period (90 seconds total)
- Dummy validation when user not found (timing attack protection)
- Secret storage in encrypted auth store

**MFA Session:**
- 5-minute session expiration for MFA challenges
- One-time use of MFA session tokens
- Separate from normal access token expiration

**Reference:** `core-platform/core/homeassistant/auth/mfa_modules/totp.py`, lines 76-178

### 4. Network Security

**Local-Only Users:**
- Restriction to local network access
- IP address validation
- Cloud connection detection
- Prevents remote access for sensitive accounts

**Trusted Networks:**
- Network-based authentication
- CIDR notation support
- Suitable for kiosk mode or trusted environments

**Reference:** `core-platform/core/homeassistant/components/http/auth.py`, lines 89-117

### 5. ESPHome Encryption

**Noise Protocol:**
- Modern cryptographic protocol (Noise_NNpsk0)
- Pre-shared key authentication
- Perfect forward secrecy
- Protects against passive eavesdropping
- Optional but recommended for production

**Key Management:**
- Dynamic key generation
- Secure storage in Home Assistant
- Key rotation support
- Automatic key cleanup on device removal

**Reference:** `core-platform/core/homeassistant/components/esphome/__init__.py`, lines 105-154

### 6. Mobile App Security

**Android:**
- OAuth 2.0 authorization code flow (prevents token leakage)
- Encrypted SharedPreferences for token storage
- Server-specific token isolation
- Biometric authentication support
- Install ID tracking for device identification

**iOS:**
- System Keychain for secure token storage
- AuthenticationServices framework integration
- Face ID / Touch ID support
- Deep linking for OAuth redirect

### 7. Webhook Security

**Mobile App Webhooks:**
- NaCl (libsodium) encryption for payload
- SecretBox symmetric encryption
- Mandatory encryption for sensitive operations
- Webhook ID validation
- Device tracking and authorization

**Reference:** `core-platform/core/homeassistant/components/mobile_app/webhook.py`, lines 181-221

---

## Configuration Examples

### 1. Authentication Provider Configuration

**homeassistant Provider (configuration.yaml):**

```yaml
homeassistant:
  auth_providers:
    - type: homeassistant
```

**Trusted Networks Provider:**

```yaml
homeassistant:
  auth_providers:
    - type: homeassistant
    - type: trusted_networks
      trusted_networks:
        - 192.168.1.0/24
        - fd00::/8
      allow_bypass_login: true
```

**Command Line Provider:**

```yaml
homeassistant:
  auth_providers:
    - type: homeassistant
    - type: command_line
      command: /usr/local/bin/custom_auth
      args: ["--username", "username", "--password", "password"]
      meta: true
```

### 2. User and Group Management

**Creating Users Programmatically:**

```python
# Create a regular user
user = await hass.auth.async_create_user(
    name="John Doe",
    group_ids=[GROUP_ID_USER]
)

# Create a system user (for integrations)
system_user = await hass.auth.async_create_system_user(
    name="My Integration",
    group_ids=[GROUP_ID_READ_ONLY],
    local_only=False
)

# Create an admin user
admin_user = await hass.auth.async_create_user(
    name="Admin User",
    group_ids=[GROUP_ID_ADMIN]
)
```

### 3. Permission Policy Configuration

**Example Permission Policy:**

```json
{
  "entities": {
    "entity_ids": {
      "light.living_room": {
        "read": true,
        "control": true,
        "edit": false
      },
      "switch.bedroom": true
    },
    "device_ids": {
      "device_abc123": {
        "read": true,
        "control": true
      }
    },
    "area_ids": {
      "kitchen": true,
      "bathroom": {
        "read": true,
        "control": false
      }
    },
    "domains": {
      "light": true,
      "switch": {
        "read": true,
        "control": true
      },
      "climate": {
        "read": true,
        "control": false
      }
    },
    "all": {
      "read": true
    }
  }
}
```

### 4. Long-Lived Access Token Creation

**Via UI:**
1. Navigate to Profile → Security
2. Scroll to "Long-Lived Access Tokens"
3. Click "Create Token"
4. Provide token name
5. Copy token (only shown once)

**Programmatically:**

```python
# Create a long-lived access token for an integration
refresh_token = await hass.auth.async_create_refresh_token(
    user=user,
    client_name="My Custom Integration",
    token_type=TOKEN_TYPE_LONG_LIVED_ACCESS_TOKEN,
    access_token_expiration=timedelta(days=365)
)

# Generate access token from refresh token
access_token = hass.auth.async_create_access_token(refresh_token)
```

### 5. ESPHome Device Configuration

**With Password Only:**

```yaml
# ESPHome device configuration
api:
  password: "secure_password_here"
```

**With Encryption (Noise PSK):**

```yaml
# ESPHome device configuration
api:
  encryption:
    key: "base64_encoded_32_byte_key_here"
```

**Home Assistant automatically generates and stores encryption keys during device onboarding.**

---

## Performance Optimizations

### 1. JWT Token Caching

The authentication system implements LRU caching for JWT operations:

**Token Decoding Cache:**
- Cache size: 16 tokens
- Caches both token parsing and payload decoding
- Significantly reduces CPU usage for repeated token validation
- Thread-safe implementation

```python
@lru_cache(maxsize=JWT_TOKEN_CACHE_SIZE)  # 16 tokens
def _load(self, jwt: str | bytes) -> tuple[bytes, bytes, dict, bytes]:
    """Load a JWS."""
    return super()._load(jwt)

@lru_cache(maxsize=JWT_TOKEN_CACHE_SIZE)  # 16 tokens
def _decode_payload(json_payload: str) -> dict[str, Any]:
    """Decode the payload from a JWS dictionary."""
    try:
        payload = json_loads(json_payload)
    except ValueError as err:
        raise DecodeError(f"Invalid payload string: {err}") from err
    return payload
```
*Reference: `core-platform/core/homeassistant/auth/jwt_wrapper.py`, lines 32-53*

### 2. Permission Function Compilation

Permission checking compiles policies into cached functions:

**Compilation Process:**
1. Parse permission policy structure
2. Generate optimized lookup function
3. Cache function in User object
4. Reuse cached function for subsequent checks

**Benefits:**
- Avoids repeated policy parsing
- O(1) lookup for most common cases
- Minimal memory overhead
- Invalidates cache only on permission changes

```python
class AbstractPermissions:
    _cached_entity_func: Callable[[str, str], bool] | None = None

    def check_entity(self, entity_id: str, key: str) -> bool:
        """Check if we can access entity."""
        if (entity_func := self._cached_entity_func) is None:
            entity_func = self._cached_entity_func = self._entity_func()
        return entity_func(entity_id, key)
```
*Reference: `core-platform/core/homeassistant/auth/permissions/__init__.py`, lines 42-47*

### 3. Token Storage Optimization

**In-Memory Token Index:**
- Maps token IDs to user IDs
- Eliminates user iteration for token lookup
- Updated atomically with token operations

```python
self._token_id_to_user_id: dict[str, str] = {}
```
*Reference: `core-platform/core/homeassistant/auth/auth_store.py`, line 65*

### 4. Scheduled Token Cleanup

**Efficient Expiration Tracking:**
- Single scheduled task for all token expirations
- Reschedules after each cleanup
- Calculates next expiration dynamically
- Avoids polling or per-token timers

```python
@callback
def _async_track_next_refresh_token_expiration(self) -> None:
    """Initialise all token expiration scheduled tasks."""
    next_expiration = time.time() + REFRESH_TOKEN_EXPIRATION
    for token in self._store.async_get_refresh_tokens():
        if (
            expire_at := token.expire_at
        ) is not None and expire_at < next_expiration:
            next_expiration = expire_at

    self._expire_callback = async_track_point_in_utc_time(
        self.hass,
        self._remove_expired_job,
        dt_util.utc_from_timestamp(next_expiration),
    )
```
*Reference: `core-platform/core/homeassistant/auth/__init__.py`, lines 555-568*

---

## Troubleshooting Guide

### Common Authentication Issues

**1. "Invalid access token" in WebSocket:**
- **Cause**: Token expired or invalid
- **Solution**: Refresh access token using refresh token
- **Code**: Check `core-platform/core/homeassistant/components/websocket_api/auth.py`, lines 83-107

**2. "User is not active":**
- **Cause**: User account disabled
- **Solution**: Reactivate user via UI or API
- **Code**: Check `core-platform/core/homeassistant/components/http/auth.py`, lines 93-94

**3. "User is local only" when accessing remotely:**
- **Cause**: User restricted to local network access
- **Solution**: Either access from local network or remove local_only restriction
- **Code**: Check `core-platform/core/homeassistant/components/http/auth.py`, lines 96-117

**4. Mobile app losing connection:**
- **Cause**: Refresh token expired or revoked
- **Solution**: Re-authenticate through app onboarding
- **Platform-specific**:
  - Android: `frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/authentication/impl/AuthenticationRepositoryImpl.kt`, lines 163-192
  - iOS: `frontend/iOS/Sources/App/Onboarding/`

**5. ESPHome device connection failures:**
- **Cause**: Password mismatch or encryption key issues
- **Solution**: Verify password or regenerate encryption key
- **Code**: Check `core-platform/core/homeassistant/components/esphome/__init__.py`, lines 46-80

**6. MFA code not accepted:**
- **Cause**: Time synchronization issues or invalid code
- **Solution**: Verify system time is accurate (NTP sync)
- **Code**: Check `core-platform/core/homeassistant/auth/mfa_modules/totp.py`, lines 167-177

**7. Permission denied errors:**
- **Cause**: User lacks required permissions
- **Solution**: Add user to appropriate group or grant specific entity permissions
- **Code**: Check `core-platform/core/homeassistant/auth/permissions/`, especially `entities.py`

### Debug Logging

Enable authentication debug logging in `configuration.yaml`:

```yaml
logger:
  default: info
  logs:
    homeassistant.auth: debug
    homeassistant.components.http.auth: debug
    homeassistant.components.websocket_api.auth: debug
    homeassistant.components.mobile_app: debug
    homeassistant.components.esphome: debug
```

---

## References

### Core Authentication System
- **Auth Manager**: `core-platform/core/homeassistant/auth/__init__.py`, lines 174-704
- **Auth Models**: `core-platform/core/homeassistant/auth/models.py`, lines 1-156
- **Auth Store**: `core-platform/core/homeassistant/auth/auth_store.py`, lines 1-150+
- **JWT Wrapper**: `core-platform/core/homeassistant/auth/jwt_wrapper.py`, lines 1-117
- **Auth Constants**: `core-platform/core/homeassistant/auth/const.py`, lines 1-12

### Authentication Providers
- **Base Provider**: `core-platform/core/homeassistant/auth/providers/__init__.py`
- **HomeAssistant Provider**: `core-platform/core/homeassistant/auth/providers/homeassistant.py`, lines 1-200+
- **Trusted Networks**: `core-platform/core/homeassistant/auth/providers/trusted_networks.py`
- **Command Line**: `core-platform/core/homeassistant/auth/providers/command_line.py`

### Multi-Factor Authentication
- **MFA Base**: `core-platform/core/homeassistant/auth/mfa_modules/__init__.py`
- **TOTP Module**: `core-platform/core/homeassistant/auth/mfa_modules/totp.py`, lines 1-240
- **Notify Module**: `core-platform/core/homeassistant/auth/mfa_modules/notify.py`

### Permissions System
- **Permission Base**: `core-platform/core/homeassistant/auth/permissions/__init__.py`, lines 1-84
- **Entity Permissions**: `core-platform/core/homeassistant/auth/permissions/entities.py`, lines 1-102
- **Permission Models**: `core-platform/core/homeassistant/auth/permissions/models.py`, lines 1-19
- **System Policies**: `core-platform/core/homeassistant/auth/permissions/system_policies.py`
- **Policy Merging**: `core-platform/core/homeassistant/auth/permissions/merge.py`

### HTTP and WebSocket Authentication
- **HTTP Auth**: `core-platform/core/homeassistant/components/http/auth.py`, lines 1-200+
- **WebSocket Auth**: `core-platform/core/homeassistant/components/websocket_api/auth.py`, lines 1-108
- **WebSocket Connection**: `core-platform/core/homeassistant/components/websocket_api/connection.py`

### Mobile App Integration
- **Android Auth Repository**: `frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/authentication/impl/AuthenticationRepositoryImpl.kt`, lines 1-200
- **Android Auth Service**: `frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/authentication/impl/AuthenticationService.kt`
- **iOS Onboarding**: `frontend/iOS/Sources/App/Onboarding/API/OnboardingAuth.swift`
- **iOS Auth Login**: `frontend/iOS/Sources/App/Onboarding/API/OnboardingAuthLogin.swift`, lines 1-38
- **Mobile App Webhook**: `core-platform/core/homeassistant/components/mobile_app/webhook.py`, lines 1-221+

### Nabu Casa Cloud
- **Cognito Auth**: `community-tools/hass-nabucasa/hass_nabucasa/auth/cognito.py`, lines 1-406
- **Cloud Base**: `community-tools/hass-nabucasa/hass_nabucasa/__init__.py`
- **Auth Exceptions**: `community-tools/hass-nabucasa/hass_nabucasa/auth/__init__.py`, lines 1-31

### ESPHome Integration
- **ESPHome Init**: `core-platform/core/homeassistant/components/esphome/__init__.py`, lines 1-155
- **ESPHome Manager**: `core-platform/core/homeassistant/components/esphome/manager.py`
- **Encryption Storage**: `core-platform/core/homeassistant/components/esphome/encryption_key_storage.py`

### Frontend Authentication
- **Auth Data Layer**: `frontend/frontend/src/data/auth.ts`, lines 1-162
- **Auth Mixin**: `frontend/frontend/src/state/auth-mixin.ts`
- **Authorize Entrypoint**: `frontend/frontend/src/entrypoints/authorize.ts`

### Documentation
- **Auth Index**: `addons-official/developers.home-assistant/docs/auth_index.md`, lines 1-52
- **Auth Providers**: `addons-official/developers.home-assistant/docs/auth_auth_provider.md`, lines 1-51
- **Permissions**: `addons-official/developers.home-assistant/docs/auth_permissions.md`, lines 1-278
- **User Documentation**: `infrastructure/home-assistant.io/source/_docs/authentication.markdown`
- **Integration Documentation**: `infrastructure/home-assistant.io/source/_integrations/auth.markdown`

---

## Conclusion

The Open Home Foundation ecosystem implements a comprehensive, layered authentication and authorization architecture that balances security, usability, and performance. The system provides:

1. **Pluggable Authentication**: Multiple authentication providers with extensibility
2. **Modern Cryptography**: JWT tokens with HS256 signing, bcrypt password hashing, Noise protocol encryption
3. **Multi-Factor Authentication**: TOTP and notification-based MFA with extensible module system
4. **Granular Permissions**: Hierarchical entity-level access control with group-based policies
5. **Mobile Integration**: Native OAuth 2.0 flows for iOS and Android with secure token storage
6. **Cloud Connectivity**: AWS Cognito-backed authentication bridge with automatic token refresh
7. **Device Authentication**: ESPHome native API with optional encryption
8. **Performance Optimization**: Token caching, compiled permission functions, efficient token lifecycle management

The architecture demonstrates enterprise-grade security patterns while maintaining the flexibility needed for a diverse ecosystem spanning web, mobile, cloud, and IoT devices.
