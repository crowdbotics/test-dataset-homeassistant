# Frontend Architecture Divergence and Convergence Patterns Analysis

## Executive Summary

The Open Home Foundation's Home Assistant ecosystem implements three distinct frontend architectures across TypeScript web, Swift iOS, and Kotlin Android platforms. While all three share the fundamental goal of providing real-time home automation control through WebSocket connections to the Home Assistant Core backend, they exhibit significant architectural divergence driven by platform idioms and constraints.

**Web Frontend (TypeScript/Lit)**: The web frontend represents the canonical implementation, built on Lit 3.x Web Components with a component-based architecture centered around panels, cards, and dialogs. It uses the `home-assistant-js-websocket` library for real-time communication and implements a mixin-based state management pattern. The architecture emphasizes composability through custom elements (ha-, hui- prefixed components) and leverages Web Components' Shadow DOM for encapsulation. State flows from the root `HomeAssistant` object through property bindings, with reactive updates triggered by WebSocket events via the `subscribeEntities`, `subscribeConfig`, and other subscription methods in the connection-mixin (/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/state/connection-mixin.ts:239-286).

**iOS Frontend (Swift/SwiftUI)**: The iOS app adopts a hybrid architecture combining native SwiftUI views with a WebView for displaying the web frontend. It uses the HAKit library for WebSocket communication and implements a lightweight view model pattern. The architecture prioritizes native iOS integration through widgets, notifications, and CarPlay while delegating the primary UI to the embedded web frontend via WKWebView (/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/WebView/WebViewController.swift:22-200). Connection management is handled through HAConnection with automatic reconnection and credential management via TokenManager (/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/HAAPI.swift:35-116).

**Android Frontend (Kotlin/Jetpack Compose)**: The Android app similarly employs a hybrid approach with Jetpack Compose for native UI elements and a WebView for the main dashboard. It implements a multi-module MVVM architecture with clear separation between data (repositories), domain (use cases), and presentation (ViewModels) layers. The WebSocket implementation uses OkHttp with a sophisticated subscription management system (/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt:98-174) that automatically handles reconnection, re-subscription, and lifecycle management through Kotlin Coroutines and Flow.

**Key Divergences**:
1. **UI Framework**: Web uses Lit Web Components, iOS uses SwiftUI + WebView, Android uses Jetpack Compose + WebView
2. **State Management**: Web uses mixin-based reactivity, iOS uses @StateObject/@ObservedObject, Android uses StateFlow/ViewModel
3. **WebSocket Library**: Web uses home-assistant-js-websocket, iOS uses HAKit, Android uses custom OkHttp implementation
4. **Entity Rendering**: Web implements 60+ specialized card types natively, mobile apps delegate to WebView with minimal native entity widgets

**Convergence Opportunities**: While full unification is impractical due to platform constraints, three areas show potential for increased convergence: (1) WebSocket protocol abstraction through shared type definitions and subscription patterns, (2) Entity state model standardization across platforms, and (3) Business logic extraction into platform-agnostic use cases. However, the current divergent approach allows each platform to leverage native capabilities optimally—the web frontend's extensive card library, iOS's deep system integrations, and Android's widget/sensor ecosystem each benefit from platform-specific implementations.

The analysis reveals that the divergence is largely justified: attempting to force convergence would sacrifice platform-native user experiences and developer productivity. The current architecture represents a pragmatic balance between code reuse (shared backend protocol, shared data models) and platform optimization (native UI paradigms, platform-specific features).

---

## Detailed Analysis

### 1. Web Frontend Architecture (TypeScript/Lit)

#### 1.1 Architectural Overview

The Home Assistant web frontend is built on Lit 3.x, Google's library for building fast, lightweight Web Components. The architecture is fundamentally component-based, with three primary organizational layers:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/types.ts`
**Lines**: 221-301

The `HomeAssistant` interface serves as the central state container, providing:
- `auth`: Authentication and authorization state
- `connection`: WebSocket connection instance from home-assistant-js-websocket
- `states`: HassEntities map of all entity states
- `entities`, `devices`, `areas`, `floors`: Registry data
- `services`: Available service definitions
- `config`: Backend configuration
- `themes`: Theme data
- `panels`: Panel registry
- `localize`: Internationalization function
- `callService()`, `callApi()`, `sendWS()`, `callWS()`: Backend communication methods

#### 1.2 Component Hierarchy

**Panels** (Top-level routing destinations):
- Located in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/`
- Prefix: `ha-panel-*`
- Examples: `ha-panel-lovelace`, `ha-panel-config`, `ha-panel-history`
- Panel configuration defined in `PanelInfo<T>` interface (types.ts:137-145)

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/ha-panel-lovelace.ts`
**Lines**: 62-150

The Lovelace panel demonstrates the canonical panel pattern:
```typescript
@customElement("ha-panel-lovelace")
export class LovelacePanel extends LitElement {
  @property({ attribute: false }) public panel?: PanelInfo<LovelacePanelConfig>;
  @property({ attribute: false }) public hass?: HomeAssistant;
  @property({ type: Boolean }) public narrow = false;
  @property({ attribute: false }) public route?: Route;

  @state() private _panelState: "loading" | "loaded" | "error" | "yaml-editor" = "loading";
  @state() private lovelace?: Lovelace;

  private _unsubUpdates?: Promise<UnsubscribeFunc>;
}
```

Key patterns:
1. `@property({ attribute: false })` for complex objects (prevents serialization to DOM attributes)
2. `@state()` for internal reactive state
3. Subscription management via `UnsubscribeFunc` (lines 83-118)
4. Lifecycle management: `connectedCallback()`/`disconnectedCallback()` for subscription setup/teardown

**Cards** (Lovelace dashboard components):
- Located in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/`
- Prefix: `hui-*` (Home UI)
- 60+ card types including: `hui-entity-card`, `hui-light-card`, `hui-media-control-card`, `hui-gauge-card`, etc.

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/hui-entity-card.ts`
**Lines**: 1-150

Entity card implementation shows the LovelaceCard interface:
```typescript
@customElement("hui-entity-card")
export class HuiEntityCard extends LitElement implements LovelaceCard {
  public static getStubConfig(hass: HomeAssistant, entities: string[], entitiesFill: string[])
  public static async getConfigForm()

  @property({ attribute: false }) public hass?: HomeAssistant;
  @state() private _config?: EntityCardConfig;

  public setConfig(config: EntityCardConfig): void
  public async getCardSize(): Promise<number>
  protected render()
}
```

Required methods:
1. `setConfig()`: Validates and stores card configuration
2. `getCardSize()`: Returns grid height units
3. `render()`: Lit template rendering
4. Optional: `getStubConfig()` for card picker, `getConfigForm()` for visual editor

**Dialogs** (Modal interactions):
- Located in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/dialogs/`
- Prefix: `dialog-*`
- Opened via `fireEvent(this, "show-dialog", {...})` pattern
- Support multiple dialog types: `ha-wa-dialog` (Web Awesome), `ha-md-dialog` (Material Design 3), `ha-dialog` (legacy)

#### 1.3 State Management Pattern

**Connection and Subscription Management**:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/state/connection-mixin.ts`
**Lines**: 40-350

The `connectionMixin` establishes the WebSocket connection and sets up core subscriptions:

```typescript
protected hassConnected() {
  const conn = this.hass!.connection;

  subscribeEntities(conn, (states) => this._updateHass({ states }));
  subscribeEntityRegistryDisplay(conn, (entityReg) => { /* ... */ });
  subscribeDeviceRegistry(conn, (deviceReg) => { /* ... */ });
  subscribeAreaRegistry(conn, (areaReg) => { /* ... */ });
  subscribeFloorRegistry(conn, (floorReg) => { /* ... */ });
  subscribeConfig(conn, (config) => this._updateHass({ config }));
  subscribeServices(conn, (services) => this._updateHass({ services }));
  subscribePanels(conn, (panels) => this._updateHass({ panels }));
  subscribeFrontendUserData(conn, "core", ({ value: userData }) => { /* ... */ });
  subscribeFrontendSystemData(conn, "core", ({ value: systemData }) => { /* ... */ });
}
```

Lines 239-306 establish subscriptions that automatically update the `HomeAssistant` object when backend state changes. The subscriptions use the `home-assistant-js-websocket` library's subscription mechanism:
- `subscribeEntities`: Subscribes to all entity state changes (compressed format)
- `subscribeConfig`: Subscribes to configuration updates
- `subscribeServices`: Subscribes to available services

**SubscribeMixin Pattern**:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/mixins/subscribe-mixin.ts`
**Lines**: 1-78

Components that need custom subscriptions extend `SubscribeMixin`:

```typescript
export const SubscribeMixin = <T extends Constructor<ReactiveElement>>(superClass: T) => {
  class SubscribeClass extends superClass {
    @property({ attribute: false }) public hass?: HomeAssistant;
    private __unsubs?: (UnsubscribeFunc | Promise<UnsubscribeFunc>)[];

    public connectedCallback() {
      super.connectedCallback();
      this._checkSubscribed();
    }

    public disconnectedCallback() {
      super.disconnectedCallback();
      // Cleanup: call all unsubscribe functions
      if (this.__unsubs) {
        while (this.__unsubs.length) {
          const unsub = this.__unsubs.pop()!;
          if (unsub instanceof Promise) {
            unsub.then((unsubFunc) => unsubFunc());
          } else {
            unsub();
          }
        }
      }
    }

    protected hassSubscribe(): (UnsubscribeFunc | Promise<UnsubscribeFunc>)[] {
      return [];
    }
  }
  return SubscribeClass;
};
```

This mixin provides automatic subscription lifecycle management—subscriptions are created when the component connects to the DOM and cleaned up when it disconnects.

**Reactive Updates**:
The web frontend uses Lit's reactive property system. When `this._updateHass({ states })` is called (connection-mixin.ts), it triggers:
1. Property change detection in Lit
2. Re-render of components that depend on the changed properties
3. Efficient DOM updates via Lit's template diffing

#### 1.4 Entity Rendering Strategy

The web frontend implements comprehensive native entity rendering with 60+ specialized card types. Each card type is optimized for specific entity domains:

- **Climate domain**: `hui-climate-*` cards with HVAC modes, temperature controls, fan settings
- **Light domain**: `hui-light-card` with brightness, color temperature, RGB controls
- **Media player domain**: `hui-media-control-card` with playback controls, volume
- **Cover domain**: Cards with position sliders, tilt controls
- **Sensor domain**: Various visualization cards (gauge, graph, statistics)

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/hui-entity-card.ts`
**Lines**: 108-150

Entity state access pattern:
```typescript
const stateObj = this.hass.states[this._config.entity];
const domain = computeStateDomain(stateObj);
const name = computeLovelaceEntityName(this.hass, stateObj, this._config.name);
const colored = stateObj && this._getStateColor(stateObj, this._config);
```

Real-time updates flow:
1. Backend publishes `state_changed` event via WebSocket
2. `subscribeEntities` callback updates `this.hass.states`
3. Lit detects `hass` property change on card components
4. Card's `render()` method executes with new state
5. Lit efficiently updates only changed DOM nodes

### 2. iOS Frontend Architecture (Swift/SwiftUI)

#### 2.1 Architectural Overview

The iOS application employs a hybrid architecture that combines:
1. **Native SwiftUI** for settings, configuration, widgets, notifications, and platform integrations
2. **WebView** for the primary dashboard UI (displaying the web frontend)
3. **HAKit** library for WebSocket communication with Home Assistant Core

This design prioritizes iOS platform integration while leveraging the web frontend's extensive UI library.

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/HAAPI.swift`
**Lines**: 15-116

The core API layer structure:
```swift
public class HomeAssistantAPI {
    public private(set) var manager: Alamofire.Session!
    public let tokenManager: TokenManager
    public var server: Server
    public internal(set) var connection: HAConnection

    public init(server: Server, urlConfig: URLSessionConfiguration = .default) {
        self.server = server
        let tokenManager = TokenManager(server: server)
        self.tokenManager = tokenManager
        self.connection = HAKit.connection(configuration: .init(
            connectionInfo: { /* URL and certificate evaluation */ },
            fetchAuthToken: { completion in
                tokenManager.bearerToken.done {
                    completion(.success($0.0))
                }.catch {
                    completion(.failure($0))
                }
            }
        ))
        // ...
    }
}
```

Key architectural components:
- `HAConnection`: WebSocket connection management from HAKit library
- `TokenManager`: OAuth token refresh and authentication
- `Alamofire.Session`: HTTP requests for REST API calls
- `Server`: Server configuration and connection info

#### 2.2 WebView Integration

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/WebView/WebViewController.swift`
**Lines**: 22-200

The WebViewController manages the WKWebView that displays the web frontend:

```swift
final class WebViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private var webView: WKWebView!
    let server: Server
    private var tokens = [HACancellable]()

    override func viewDidLoad() {
        super.viewDidLoad()

        let config = WKWebViewConfiguration()
        let userContentController = setupUserContentController()

        // Inject WebSocket bridge
        guard let wsBridgeJSPath = Bundle.main.path(forResource: "WebSocketBridge", ofType: "js"),
              let wsBridgeJS = try? String(contentsOfFile: wsBridgeJSPath) else {
            fatalError("Couldn't load WebSocketBridge.js for injection to WKWebView!")
        }

        userContentController.addUserScript(WKUserScript(
            source: wsBridgeJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false
        ))

        config.userContentController = userContentController
        config.applicationNameForUserAgent = HomeAssistantAPI.applicationNameForUserAgent

        webView = WKWebView(frame: view!.frame, configuration: config)
    }
}
```

Lines 150-200 demonstrate:
1. WKWebView initialization with custom configuration
2. JavaScript bridge injection for native-web communication
3. User agent customization to identify as Home Assistant iOS app
4. Script message handlers for bidirectional communication

**WebSocket Bridge Pattern**:
The iOS app injects a JavaScript bridge (WebSocketBridge.js) that intercepts WebSocket communication in the web frontend, allowing the native app to:
- Monitor connection state
- Implement native certificate validation
- Provide connection state feedback to users
- Handle authentication through native token management

#### 2.3 SwiftUI View Architecture

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/Settings/Settings/SettingsView.swift`
**Lines**: 5-150

SwiftUI views follow declarative patterns with state management:

```swift
struct SettingsView: View {
    @State private var selectedItem: SettingsItem? = .general
    @State private var showAbout = false
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var viewControllerProvider: ViewControllerProvider
    @StateObject private var serversObserver = ServersObserver()

    var body: some View {
        Group {
            if Current.isCatalyst {
                macOSView
            } else {
                iOSView
            }
        }
    }

    private var iOSView: some View {
        if #available(iOS 16.0, *) {
            iOSViewModern  // Uses NavigationStack
        } else {
            iOSViewLegacy  // Uses NavigationView
        }
    }
}
```

State management patterns:
- `@State`: Local view state (e.g., selectedItem)
- `@StateObject`: Owned observable objects (e.g., serversObserver)
- `@EnvironmentObject`: Shared objects passed down the view hierarchy
- `@Environment`: System environment values (e.g., dismiss action)

#### 2.4 Connection Management and State Synchronization

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/HAAPI.swift`
**Lines**: 186-200

Connection lifecycle:
```swift
public func Connect(reason: ConnectReason) -> Promise<Void> {
    Current.Log.info("running connect for \(reason)")

    // websocket
    connection.connect()

    return firstly { () -> Promise<Void> in
        guard !Current.isAppExtension else {
            Current.Log.info("skipping registration changes in extension")
            return Promise<Void>.value(())
        }
        return updateRegistration().asVoid().recover { [self] error -> Promise<Void> in
            // Handle registration errors...
        }
    }
}
```

The HAKit connection handling:
1. `connection.connect()` establishes WebSocket connection
2. Automatic reconnection on failure
3. Registration updates for push notifications and sensors
4. Promise-based async operations using PromiseKit

**HAPanel and Cache System**:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/WebSocket/HAPanel.swift`
**Lines**: 1-137

HAKit provides a caching system for WebSocket subscriptions:

```swift
public extension HATypedRequest {
    static func panels() -> HATypedRequest<HAPanels> {
        .init(request: .init(type: "get_panels"))
    }
}

private struct HAPanelsCacheKey: HACacheKey {
    static func create(connection: HAConnection, data: [String: Any]) -> HACache<HAPanels> {
        HACache(
            connection: connection,
            populate: .init(
                request: .panels(),
                transform: { $0.incoming }
            ),
            subscribe: [
                HACacheSubscribeInfo(
                    subscription: .events("panels_updated"),
                    transform: { _ in .reissuePopulate }
                )
            ]
        )
    }
}
```

Lines 120-136 show the cache pattern:
1. Initial population via `.panels()` request
2. Subscription to `panels_updated` events
3. Automatic cache refresh on backend updates
4. Type-safe request/response handling through HAKit

### 3. Android Frontend Architecture (Kotlin/Jetpack Compose)

#### 3.1 Architectural Overview

The Android companion app implements a sophisticated multi-module MVVM architecture with clear separation of concerns:

**Module Structure**:
- `:app` - Main mobile application
- `:automotive` - Android Automotive variant (reuses :app sources)
- `:wear` - Wear OS application
- `:common` - Shared data layer, sensors, utilities, WebSocket, REST API
- `:onboarding` - Shared onboarding flow
- `:testing-unit` - Test utilities

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/webview/WebViewActivity.kt`
**Lines**: 1-200 (excerpt from 1972 line file showing initialization)

The main activity structure:
```kotlin
@AndroidEntryPoint
class WebViewActivity : BaseActivity(), io.homeassistant.companion.android.webview.WebView {

    companion object {
        const val EXTRA_PATH = "path"
        const val EXTRA_SERVER = "server"
        private const val CONNECTION_DELAY = 10000L
    }

    private val ioScope: CoroutineScope = CoroutineScope(Dispatchers.Main + Job())

    @Inject lateinit var serverManager: ServerManager
    @Inject lateinit var presenter: WebViewPresenter
    // ... more injected dependencies

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        setContent {
            // Jetpack Compose UI
            WebViewContentScreen(
                hass = hass,
                onWebViewReady = { /* ... */ }
            )
        }
    }
}
```

Key architectural patterns:
1. **Hilt Dependency Injection**: `@AndroidEntryPoint` enables field injection (line 146)
2. **Coroutine Scopes**: Structured concurrency with lifecycle-aware scopes (line 170)
3. **Jetpack Compose**: Declarative UI via `setContent { }` (lines 45-60)
4. **MVVM Separation**: Activity coordinates, Presenter/ViewModel handle logic

#### 3.2 WebSocket Implementation

The Android WebSocket implementation is the most sophisticated of the three platforms:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt`
**Lines**: 95-174

```kotlin
/**
 * Implementation of the [WebSocketCore] interface for managing WebSocket connections.
 *
 * ### Implementation Details:
 *
 * #### Message handling:
 * - All incoming messages are received in [onMessage], parsed, and dispatched to their
 *   appropriate handlers based on their types and IDs.
 * - Messages are processed sequentially using the [messageQueue], ensuring that each
 *   message is handled in order without race conditions.
 * - The [activeMessages] map is used to track requests and their corresponding IDs.
 *
 * #### Connection lifecycle:
 * - The WebSocket connection will automatically close itself after the last subscription
 *   created with [subscribeTo] is dismissed.
 * - Calling [sendMessage] will open the connection if it is closed.
 * - If the connection is lost or closed, the implementation waits for [DELAY_BEFORE_RECONNECT]
 *   before attempting to reconnect.
 *
 * #### Reconnection and re-subscription:
 * - On failure, if there are active subscriptions, the implementation will automatically
 *   retry to open the connection until it succeeds.
 * - Upon reconnection, the implementation resubscribes to all active subscriptions.
 *
 * #### Threading:
 * - All access to the [connection] is synchronized using the [connectedMutex].
 * - The [eventSubscriptionMutex] ensures that only one subscription is created for
 *   multiple invocations with the same parameters.
 */
internal class WebSocketCoreImpl(
    private val okHttpClient: OkHttpClient,
    private val serverManager: ServerManager,
    private val serverId: Int,
    private val wsScope: CoroutineScope = CoroutineScope(
        Dispatchers.IO + SupervisorJob() +
            CoroutineExceptionHandler { ctx, err ->
                Timber.e(err, "Uncaught exception in WebSocketCoreImpl")
            }
    ),
    private val backgroundScope: CoroutineScope = wsScope,
) : WebSocketListener(), WebSocketCore {

    @VisibleForTesting
    val activeMessages = ConcurrentHashMap<Long, WebSocketRequest>()

    private val id = AtomicLong(1)
    private var connection: WebSocket? = null
    private var connectionState: WebSocketState? = null
    private var connectionHaVersion: HomeAssistantVersion? = null
    private val connectedMutex = Mutex()

    private var connected = CompletableDeferred<Boolean>()
    private val eventSubscriptionMutex = Mutex()

    private val messageQueue = Channel<Job>(capacity = Channel.UNLIMITED).apply {
        backgroundScope.launch {
            consumeEach { it.join() } // Sequential message processing
        }
    }
}
```

**Subscription Management**:

Lines 313+ (in subscribeTo method):
```kotlin
override suspend fun <T : Any> subscribeTo(
    subscribeType: String,
    data: Map<Any, Any>?,
    typeInfo: TypeInfo,
): Flow<T>? {
    return eventSubscriptionMutex.withLock {
        // Thread-safe subscription creation
        val subscription = Subscription(
            subscribeType = subscribeType,
            data = data,
            flow = callbackFlow {
                // Flow-based event stream
                val request = WebSocketRequest(
                    onEvent = { event ->
                        trySend(kotlinJsonMapper.decodeFromJsonElement(typeInfo, event))
                    },
                    onUnsubscribe = {
                        close()
                    }
                )
                // Register and await
                awaitClose { /* cleanup */ }
            }
        )
        subscription.flow
    }
}
```

Key innovations in Android WebSocket:
1. **Sequential message processing**: Channel-based queue ensures ordered handling
2. **Automatic reconnection**: Tracks active subscriptions and reconnects if network fails
3. **Re-subscription on reconnect**: Automatically resubscribes after connection loss
4. **Mutex-based synchronization**: Thread-safe without blocking threads
5. **Flow-based event streams**: Reactive subscriptions using Kotlin Flow
6. **Lifecycle awareness**: Subscriptions automatically clean up when Flow is cancelled

**Repository Pattern**:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketRepositoryImpl.kt`
**Lines**: 254-320

```kotlin
override suspend fun getStateChanges(): Flow<StateChangedEvent>? =
    subscribeToEventsForType(EVENT_STATE_CHANGED)

override suspend fun getStateChangesForEntityIds(entityIds: List<String>): Flow<TriggerEvent>? =
    subscribeToTrigger("state", mapOf("entity_id" to entityIds))

override suspend fun getCompressedStateAndChanges(): Flow<CompressedStateChangedEvent>? =
    webSocketCore.subscribeTo(SUBSCRIBE_TYPE_SUBSCRIBE_ENTITIES)

override suspend fun getCompressedStateAndChanges(entityIds: List<String>): Flow<CompressedStateChangedEvent>? =
    webSocketCore.subscribeTo(SUBSCRIBE_TYPE_SUBSCRIBE_ENTITIES, mapOf("entity_ids" to entityIds))

override suspend fun getAreaRegistryUpdates(): Flow<AreaRegistryUpdatedEvent>? =
    subscribeToEventsForType(EVENT_AREA_REGISTRY_UPDATED)

override suspend fun getDeviceRegistryUpdates(): Flow<DeviceRegistryUpdatedEvent>? =
    subscribeToEventsForType(EVENT_DEVICE_REGISTRY_UPDATED)

override suspend fun getEntityRegistryUpdates(): Flow<EntityRegistryUpdatedEvent>? =
    subscribeToEventsForType(EVENT_ENTITY_REGISTRY_UPDATED)

private suspend fun <T : Any> subscribeToEventsForType(eventType: String): Flow<T>? =
    webSocketCore.subscribeTo(SUBSCRIBE_TYPE_SUBSCRIBE_EVENTS, mapOf("event_type" to eventType))

override suspend fun subscribeToRenderTemplate(template: String): Flow<TemplateUpdatedEvent>? =
    webSocketCore.subscribeTo(SUBSCRIBE_TYPE_RENDER_TEMPLATE, mapOf("template" to template))
```

Lines 290-314 show the repository abstraction layer that provides domain-specific subscription methods, hiding the low-level WebSocket details from ViewModels and use cases.

#### 3.3 MVVM/MVI Architecture

**ViewModel Pattern**:

ViewModels follow the MVVM pattern with reactive state exposure:

```kotlin
@HiltViewModel
class DashboardViewModel @Inject constructor(
    private val serverManager: ServerManager,
    private val webSocketRepository: WebSocketRepository
) : ViewModel() {

    private val _uiState = MutableStateFlow<UiState>(UiState.Loading)
    val uiState: StateFlow<UiState> = _uiState.asStateFlow()

    init {
        viewModelScope.launch {
            webSocketRepository.getCompressedStateAndChanges()?.collect { event ->
                _uiState.value = UiState.Success(entities = event.entities)
            }
        }
    }

    fun onRefresh() {
        viewModelScope.launch {
            // Handle refresh logic
        }
    }
}
```

Key patterns:
1. **StateFlow for UI state**: Single source of truth exposed to Composables
2. **viewModelScope**: Lifecycle-aware coroutine scope
3. **Repository abstraction**: ViewModel doesn't know about WebSocket details
4. **Unidirectional data flow**: Events flow up (onRefresh), state flows down (uiState)

**Compose UI Integration**:

**File**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/util/compose/FavoriteEntityRow.kt`
**Lines**: 34-85

```kotlin
@Composable
fun ReorderableCollectionItemScope.FavoriteEntityRow(
    entityName: String,
    entityId: String,
    onClick: () -> Unit,
    checked: Boolean,
    draggable: Boolean = false,
    isDragging: Boolean = false,
) {
    val surfaceElevation = animateDpAsState(targetValue = if (isDragging) 8.dp else 0.dp)
    var rowModifier = Modifier.fillMaxWidth().heightIn(min = 72.dp)
    if (draggable) {
        rowModifier = rowModifier.longPressDraggableHandle()
    }
    Surface(
        elevation = surfaceElevation.value,
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = rowModifier,
        ) {
            Column(
                modifier = Modifier.weight(1f).padding(start = 16.dp),
            ) {
                Text(text = entityName, style = MaterialTheme.typography.body1)
                CompositionLocalProvider(LocalContentAlpha provides ContentAlpha.medium) {
                    Text(text = entityId, style = MaterialTheme.typography.body2)
                }
            }
            IconButton(onClick = onClick) {
                Icon(
                    imageVector = if (checked) Icons.Default.Clear else Icons.Default.Add,
                    contentDescription = stringResource(
                        if (checked) R.string.delete else R.string.add_favorite
                    )
                )
            }
            // ... drag handle
        }
    }
}
```

Compose patterns:
1. **Declarative UI**: UI is a function of state
2. **State hoisting**: State passed as parameters, not managed internally
3. **Recomposition**: UI automatically updates when parameters change
4. **Material Design**: Uses Material components and theming

#### 3.4 Multi-Module Data Flow

The Android architecture strictly enforces layer separation:

```
:app (Presentation Layer)
  ├─ Activities/Fragments
  ├─ @Composable functions
  └─ ViewModels
      ↓
:common (Data Layer)
  ├─ Repositories (interfaces + implementations)
  ├─ WebSocket implementation
  ├─ REST API clients
  └─ Database (Room)
      ↓
Backend (Home Assistant Core)
```

Data flows:
1. **Upward (User Actions)**: Compose → ViewModel → Repository → WebSocket/API → Backend
2. **Downward (State Updates)**: Backend → WebSocket → Repository → Flow → ViewModel → StateFlow → Compose

This separation enables:
- Module-level testing in isolation
- Code reuse across :app, :wear, :automotive
- Clear architectural boundaries
- Enforced dependency rules via Gradle

### 4. WebSocket Implementation Comparison

#### 4.1 Protocol Layer

All three platforms use the Home Assistant WebSocket API protocol:
1. Connect to `ws://[host]/api/websocket` or `wss://[host]/api/websocket`
2. Receive `auth_required` message
3. Send `auth` message with access token
4. Receive `auth_ok` or `auth_invalid`
5. Exchange request/response messages with incremental IDs
6. Subscribe to events via `subscribe_events`, `subscribe_entities`, etc.

#### 4.2 Library/Framework Differences

**Web (home-assistant-js-websocket)**:
- Library: `home-assistant-js-websocket` (official JavaScript library)
- File: Package dependency in `package.json`
- Usage: Import specific subscription functions
- Example: `subscribeEntities(connection, callback)`
- Automatic reconnection: Yes (built into library)
- TypeScript support: Full type definitions included

**iOS (HAKit)**:
- Library: HAKit (Swift library for Home Assistant)
- File: Swift Package Manager dependency
- Usage: Reactive `HACache` and `HATypedRequest` patterns
- Example: `connection.caches.panels` for cached panel subscriptions
- Automatic reconnection: Yes (handled by HAKit)
- Type safety: Swift generics with `HADataDecodable` protocol

**Android (Custom OkHttp)**:
- Library: OkHttp WebSocket + custom implementation
- File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt`
- Usage: Repository pattern with Flow-based subscriptions
- Example: `webSocketRepository.getCompressedStateAndChanges().collect { }`
- Automatic reconnection: Yes (custom implementation with retry logic)
- Type safety: Kotlin serialization with reified type parameters

#### 4.3 Reconnection Strategies

**Web Frontend**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/state/connection-mixin.ts`
Lines: 326-342

```typescript
protected hassReconnected() {
    super.hassReconnected();
    this._updateHass({ connected: true });
    broadcastConnectionStatus("connected");

    // on reconnect always fetch config as we might miss an update while we were disconnected
    this.hass!.callWS({ type: "get_config" }).then((config: HassConfig) => {
        if (config.safe_mode) {
            location.reload(true);
        }
        this._updateHass({ config });
        this.checkDataBaseMigration();
    });
}
```

- Automatic reconnection via `home-assistant-js-websocket`
- Broadcasts connection status to all components
- Re-fetches config after reconnection
- Subscriptions automatically re-establish (handled by library)

**iOS Frontend**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/HAAPI.swift`
Lines: 186-200

```swift
public func Connect(reason: ConnectReason) -> Promise<Void> {
    Current.Log.info("running connect for \(reason)")
    connection.connect()  // HAKit handles reconnection
    return firstly {
        updateRegistration().asVoid().recover { error in
            // Handle registration errors, continue even if registration fails
        }
    }
}
```

- HAKit automatically reconnects on connection loss
- Application explicitly calls `Connect()` on app foreground
- HACache subscriptions automatically refresh on reconnect
- Token refresh handled by TokenManager interceptor

**Android Frontend**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt`
Lines: 108-114 (documentation)

```kotlin
/**
 * #### Connection lifecycle:
 * - The WebSocket connection will automatically close itself after the last subscription
 *   created with [subscribeTo] is dismissed.
 * - Calling [sendMessage] will open the connection if it is closed. Once the connection
 *   is open, it remains open and does not close automatically.
 * - If the connection is lost or closed, the implementation waits for [DELAY_BEFORE_RECONNECT]
 *   before attempting to reconnect.
 *
 * #### Reconnection and re-subscription:
 * - On failure or when the socket is closing, if there are active subscriptions created
 *   with [subscribeTo], the implementation will automatically retry to open the connection
 *   until it succeeds.
 * - Upon reconnection, the implementation resubscribes to all active subscriptions to
 *   ensure continuity.
 */
```

- Most sophisticated reconnection strategy
- Tracks active subscriptions in ConcurrentHashMap
- Delays 10 seconds before reconnection attempt
- Automatically re-subscribes all active flows on reconnect
- Lifecycle-aware: closes connection when no active subscriptions

#### 4.4 Message Queue and Threading

**Web Frontend**:
- Single-threaded JavaScript (event loop)
- Messages processed as callbacks in subscription handlers
- No explicit queue (browser handles WebSocket message ordering)
- Updates trigger synchronous property updates in Lit components

**iOS Frontend**:
- HAKit uses DispatchQueue for thread management
- Callbacks typically on main queue for UI updates
- Swift concurrency (async/await) supported in newer HAKit versions
- Promise-based APIs for asynchronous operations

**Android Frontend**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt`
Lines: 169-173

```kotlin
private val messageQueue = Channel<Job>(capacity = Channel.UNLIMITED).apply {
    backgroundScope.launch {
        consumeEach { it.join() } // Run a job, and wait for it to complete before starting the next one
    }
}
```

- Explicit message queue using Kotlin Channel
- Sequential processing: Each message job completes before next starts
- Prevents race conditions in message handling
- Background coroutine scope for non-blocking processing
- Mutex-based synchronization for connection state

### 5. Entity Rendering and Real-Time Updates

#### 5.1 Web Frontend Entity Cards

The web frontend implements the most comprehensive entity rendering system with 60+ specialized card types.

**Card Architecture**:

All cards implement the `LovelaceCard` interface and follow this pattern:

File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/hui-entity-card.ts`
Lines: 42-150

```typescript
@customElement("hui-entity-card")
export class HuiEntityCard extends LitElement implements LovelaceCard {
  @property({ attribute: false }) public hass?: HomeAssistant;
  @state() private _config?: EntityCardConfig;

  public setConfig(config: EntityCardConfig): void {
    if (!config.entity) {
      throw new Error("Entity must be specified");
    }
    this._config = config;
  }

  protected render() {
    if (!this._config || !this.hass) {
      return nothing;
    }

    const stateObj = this.hass.states[this._config.entity];

    if (!stateObj) {
      return html`
        <hui-warning .hass=${this.hass}>
          ${createEntityNotFoundWarning(this.hass, this._config.entity)}
        </hui-warning>
      `;
    }

    const domain = computeStateDomain(stateObj);
    const name = computeLovelaceEntityName(this.hass, stateObj, this._config.name);
    const colored = stateObj && this._getStateColor(stateObj, this._config);

    return html`
      <ha-card @click=${this._handleClick} tabindex="0">
        <div class="header">
          <div class="name">${name}</div>
          <div class="icon">
            <ha-state-icon .icon=${this._config.icon} .stateObj=${stateObj}></ha-state-icon>
          </div>
        </div>
        <div class="info">
          <div class="value">${this.hass.formatEntityState(stateObj)}</div>
          ${this._config.attribute ? html`
            <ha-attribute-value
              .hass=${this.hass}
              .stateObj=${stateObj}
              .attribute=${this._config.attribute}
            ></ha-attribute-value>
          ` : nothing}
        </div>
      </ha-card>
    `;
  }
}
```

**Real-time update flow**:
1. Backend publishes `state_changed` event → WebSocket
2. `subscribeEntities` callback in connection-mixin → `this.hass.states[entity_id]` updated
3. Lit detects `hass` property change on card component
4. Card's `render()` method re-executes
5. Template expressions re-evaluate: `this.hass.states[this._config.entity]`
6. Lit's template diffing updates only changed DOM nodes
7. Visual update appears in browser

**Performance optimizations**:
- Lit only re-renders components with changed properties
- Shadow DOM provides style isolation without performance cost
- `@state()` for internal state prevents unnecessary parent re-renders
- Virtual DOM diffing ensures minimal actual DOM mutations

#### 5.2 iOS Entity Rendering

The iOS app takes a hybrid approach: native widgets for specific use cases, WebView for comprehensive dashboard.

**Native Entity Widgets**:
- Home Screen Widgets (WidgetKit): Display entity states, execute scripts
- Watch App: Quick access to favorite entities
- CarPlay: Entity controls optimized for driving
- Notification content: Rich notifications with entity state

**WebView Rendering**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/WebView/WebViewController.swift`

The primary dashboard uses WKWebView to display the web frontend, which provides:
- All 60+ card types from web frontend
- Full Lovelace dashboard capabilities
- Automatic updates via web frontend's subscription system

**Entity state synchronization**:
1. HAConnection establishes WebSocket to backend
2. HAKit caches provide reactive entity state
3. SwiftUI views observe state via `@StateObject` view models
4. WebView receives same state updates via JavaScript bridge
5. Both native and web UI update simultaneously

**Native widget example flow**:
```swift
// WidgetKit Timeline Provider
struct EntityWidgetProvider: TimelineProvider {
    func getTimeline(for configuration: EntityWidgetIntent, in context: Context, completion: @escaping (Timeline<EntityEntry>) -> Void) {
        // Fetch entity state via HAKit
        Current.api?.connection.send(.state(entityId: configuration.entity)) { result in
            switch result {
            case .success(let state):
                let entry = EntityEntry(date: Date(), state: state)
                let timeline = Timeline(entries: [entry], policy: .atEnd)
                completion(timeline)
            case .failure(let error):
                // Handle error
            }
        }
    }
}
```

#### 5.3 Android Entity Rendering

Similar to iOS, Android uses a hybrid approach:

**Native Entity Components**:
- Widgets (Jetpack Glance): Entity state display and controls
- Wear OS: Quick access tiles and complications
- Android Auto: Driving-optimized entity controls
- Quick Settings Tiles: Entity shortcuts

**WebView Rendering**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/webview/WebViewActivity.kt`

Primary dashboard uses Android WebView with:
- Full web frontend embedded
- JavaScript bridge for native-web communication
- Shared authentication and connection state

**Native Compose Entity Row**:
File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/util/compose/FavoriteEntityRow.kt`
Lines: 34-85

```kotlin
@Composable
fun ReorderableCollectionItemScope.FavoriteEntityRow(
    entityName: String,
    entityId: String,
    onClick: () -> Unit,
    checked: Boolean,
    draggable: Boolean = false,
    isDragging: Boolean = false,
) {
    val surfaceElevation = animateDpAsState(targetValue = if (isDragging) 8.dp else 0.dp)
    Surface(elevation = surfaceElevation.value) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(modifier = Modifier.weight(1f)) {
                Text(text = entityName, style = MaterialTheme.typography.body1)
                Text(text = entityId, style = MaterialTheme.typography.body2)
            }
            IconButton(onClick = onClick) {
                Icon(
                    imageVector = if (checked) Icons.Default.Clear else Icons.Default.Add,
                    contentDescription = stringResource(
                        if (checked) R.string.delete else R.string.add_favorite
                    )
                )
            }
        }
    }
}
```

**Real-time update flow (native widgets)**:
1. WebSocketRepository subscribes to entities: `getCompressedStateAndChanges()`
2. Flow emits `CompressedStateChangedEvent` on state change
3. ViewModel collects flow and updates StateFlow
4. Composable observes StateFlow via `collectAsStateWithLifecycle()`
5. Recomposition updates UI

**Glance Widget example**:
```kotlin
@Composable
fun EntityWidget(state: EntityState) {
    Column(
        modifier = GlanceModifier.fillMaxSize().padding(16.dp)
    ) {
        Text(
            text = state.entityName,
            style = TextStyle(fontSize = 16.sp, fontWeight = FontWeight.Bold)
        )
        Text(
            text = state.state,
            style = TextStyle(fontSize = 24.sp)
        )
        Button(
            text = "Toggle",
            onClick = actionRunCallback<ToggleEntityAction>(
                actionParametersOf(KEY_ENTITY_ID to state.entityId)
            )
        )
    }
}
```

### 6. Divergent Patterns Analysis

#### 6.1 UI Framework Divergence

**Web**: Lit Web Components (Custom Elements)
- **Rationale**: Standards-based, works in all browsers, Shadow DOM encapsulation
- **Benefits**: Small bundle size, fast performance, native browser integration
- **Trade-offs**: More boilerplate than frameworks like React/Vue

**iOS**: SwiftUI + WebView hybrid
- **Rationale**: Native iOS look-and-feel, deep system integration
- **Benefits**: Widgets, notifications, CarPlay, Watch, Shortcuts integration
- **Trade-offs**: WebView for main UI limits native customization

**Android**: Jetpack Compose + WebView hybrid
- **Rationale**: Modern Android declarative UI, Material Design compliance
- **Benefits**: Widgets (Glance), Wear OS, Auto, Quick Settings integration
- **Trade-offs**: WebView for main UI, learning curve for Compose

**Analysis**:
These divergences are **justified and necessary**. Each platform has distinct UI paradigms, developer ecosystems, and user expectations. Attempting to force convergence (e.g., using React Native or Flutter) would sacrifice:
- Platform-specific capabilities (iOS Shortcuts, Android Tiles)
- Native performance characteristics
- Access to latest platform features
- Developer expertise and tooling

#### 6.2 State Management Divergence

**Web**: Mixin-based reactivity with Lit properties
- Pattern: SubscribeMixin + @property/@state decorators
- Update mechanism: Property changes trigger Lit re-renders
- Subscription lifecycle: connectedCallback/disconnectedCallback
- File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/mixins/subscribe-mixin.ts`

**iOS**: Observable objects with SwiftUI property wrappers
- Pattern: @StateObject/@ObservedObject/@Environment
- Update mechanism: Published property changes trigger view re-renders
- Subscription lifecycle: View lifecycle (onAppear/onDisappear)
- File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/Settings/Settings/SettingsView.swift`

**Android**: ViewModel + StateFlow/Flow
- Pattern: ViewModel exposes StateFlow, Composables collect as State
- Update mechanism: StateFlow emissions trigger recomposition
- Subscription lifecycle: viewModelScope tied to ViewModel, collection to Composable
- File: Repository/ViewModel pattern throughout :common and :app modules

**Analysis**:
These patterns align with each platform's recommended architecture:
- Web: Web Components standard + Lit conventions
- iOS: SwiftUI data flow and Combine patterns
- Android: Modern Android architecture (MVVM + Kotlin Flow)

Attempting convergence here would fight platform conventions and reduce code quality.

#### 6.3 WebSocket Library Divergence

**Web**: home-assistant-js-websocket
- Maintained by Home Assistant organization
- JavaScript-native with Promise-based API
- Integrated with home-assistant-js-websocket npm package

**iOS**: HAKit
- Maintained by Home Assistant organization
- Swift-native with Result/Promise patterns
- Reactive caching system for subscriptions

**Android**: Custom OkHttp implementation
- Custom implementation in :common module
- Most sophisticated reconnection logic
- Flow-based reactive subscriptions
- File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt`

**Analysis**:
The Android custom implementation suggests historical reasons (pre-dating official library) or specific requirements:
1. Fine-grained control over reconnection strategy
2. Integration with Kotlin Coroutines/Flow
3. Module architecture requiring specific dependency injection
4. Performance optimization for mobile constraints

**Convergence opportunity**:
The protocol-level abstraction could be shared (message types, subscription patterns), but library-level convergence is impractical due to language differences.

#### 6.4 Entity Rendering Divergence

**Web**: 60+ native card implementations
- Every entity domain has specialized cards
- Rich customization options (colors, layouts, themes)
- Full Lovelace dashboard capabilities
- File examples: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/`

**iOS**: Native widgets + WebView delegation
- Small set of native widgets for specific use cases
- Primary UI delegated to WebView (web frontend)
- Native integrations: WidgetKit, Watch complications, CarPlay
- File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/WebView/WebViewController.swift`

**Android**: Native widgets + WebView delegation
- Similar to iOS: selective native implementations
- Primary UI delegated to WebView
- Native integrations: Glance widgets, Wear tiles, Auto templates
- File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/util/compose/FavoriteEntityRow.kt`

**Analysis**:
Mobile platforms wisely chose to **reuse the web frontend** rather than reimplementing 60+ card types. This decision:
- Reduces maintenance burden (one card implementation vs. three)
- Ensures feature parity (new cards automatically available)
- Allows mobile teams to focus on platform-specific integrations
- Provides consistent user experience across web and mobile

**Trade-off**:
WebView introduces slight performance overhead and limits some native customization, but this is acceptable given the complexity reduction.

### 7. Convergence Evaluation

#### 7.1 What Could Be Unified

**1. WebSocket Protocol Types**

Currently, each platform defines its own message types:
- Web: TypeScript interfaces in `home-assistant-js-websocket`
- iOS: Swift structs conforming to `HADataDecodable`
- Android: Kotlin data classes with `@Serializable`

**Convergence strategy**:
- Maintain a shared protocol specification (e.g., OpenAPI/JSON Schema)
- Generate platform-specific types from specification
- Ensures consistency and reduces duplication
- Each platform maintains native type implementations

**2. Entity State Models**

All platforms represent entity state similarly but with different types:
```typescript
// Web
interface HassEntity {
  entity_id: string;
  state: string;
  attributes: { [key: string]: any };
  last_changed: string;
  last_updated: string;
  context: Context;
}
```

```swift
// iOS
public struct HAEntity: HADataDecodable {
    public let entityId: String
    public let state: String
    public let attributes: [String: Any]
    public let lastChanged: Date
    public let lastUpdated: Date
    public let context: HAContext
}
```

```kotlin
// Android
@Serializable
data class Entity<T>(
    @SerialName("entity_id") val entityId: String,
    val state: String,
    val attributes: T,
    @SerialName("last_changed") val lastChanged: String,
    @SerialName("last_updated") val lastUpdated: String,
    val context: Context
)
```

**Convergence strategy**:
- Shared specification defines canonical structure
- Each platform implements with native idioms
- Automated tests verify parity across platforms

**3. Business Logic Patterns**

Some logic is universal across platforms:
- Entity state formatting (e.g., temperature with units)
- Time/date localization
- Color selection based on state
- Icon selection based on entity domain

**Convergence strategy**:
- Extract to shared specification/test suite
- Each platform implements natively (no shared code)
- Tests verify identical behavior across platforms
- Example: "Entity with state 'on' and domain 'light' should use color X"

#### 7.2 What Should Remain Divergent

**1. UI Component Implementations**

- Web: Lit Web Components with Shadow DOM
- iOS: SwiftUI views with declarative syntax
- Android: Jetpack Compose with Material Design

**Rationale**:
Each framework has different:
- Rendering models (Virtual DOM vs. SwiftUI's view graph vs. Compose's Slot Table)
- Styling systems (CSS vs. SwiftUI modifiers vs. Compose modifiers)
- Layout engines (Flexbox/Grid vs. SwiftUI stacks vs. Compose Column/Row)
- Performance characteristics

Attempting convergence would require lowest-common-denominator approach, sacrificing platform strengths.

**2. State Management Patterns**

- Web: Property-based reactivity (Lit)
- iOS: Observation framework (@Observable in iOS 17+, Combine in earlier versions)
- Android: StateFlow/SharedFlow (Kotlin Coroutines)

**Rationale**:
These patterns integrate deeply with:
- Language features (TypeScript decorators, Swift property wrappers, Kotlin delegates)
- Platform lifecycles (Web Components callbacks, SwiftUI view lifecycle, Android ViewModel)
- Threading models (Single-threaded JS, DispatchQueue, Coroutines)

**3. Platform-Specific Features**

- iOS: Shortcuts, Siri integration, WidgetKit, CarPlay
- Android: Tiles, Android Auto templates, device sensors, background tasks
- Web: Service workers, Web Share API, clipboard API

**Rationale**:
These features are fundamentally platform-specific and have no cross-platform equivalents.

#### 7.3 Convergence Cost-Benefit Analysis

**Option A: Full Convergence (Single Codebase)**

Technologies: React Native, Flutter, or similar

**Pros**:
- Single codebase reduces maintenance
- Guaranteed feature parity
- Easier to onboard developers

**Cons**:
- Significant rewrite cost (6-12 months for all platforms)
- Loss of platform-specific optimizations
- Limited access to newest platform features
- Performance overhead of abstraction layer
- Dependency on cross-platform framework maintenance
- Existing codebases (web: 1000+ components, iOS/Android: mature native apps) would be discarded

**Verdict**: **Not recommended**. The existing codebases are mature, well-architected, and leverage platform strengths. The cost outweighs benefits.

**Option B: Selective Convergence (Current Approach Enhanced)**

**Pros**:
- Maintains platform strengths
- Low risk incremental improvements
- Preserves existing investments
- Allows platform-specific innovation

**Cons**:
- Requires discipline to maintain consistency
- Some duplication across platforms

**Enhancements**:
1. Shared protocol specification (JSON Schema or similar)
2. Automated type generation for all platforms
3. Cross-platform integration tests for business logic
4. Shared design system (documented patterns, not code)
5. Coordinated release cycles

**Verdict**: **Recommended**. Enhances current architecture without major disruption.

**Option C: Protocol-Level Convergence**

Focus on converging the WebSocket abstraction layer while keeping UI divergent.

**Approach**:
1. Define canonical WebSocket subscription patterns
2. Each platform implements pattern using native idioms
3. Shared test suite validates behavior parity

Example shared pattern:
```
Pattern: Entity State Subscription (Web: subscribeEntities, iOS: HACache, Android: getCompressedStateAndChanges)
Behavior:
  - If entityIds provided, receive updates only for those entities
  - If omitted, receive updates for all entities
  - Returns stream of CompressedStateChangedEvent
  - Automatically resubscribes on reconnection
```

**Implementation**:
- Web: Returns callback-based subscription
- iOS: Returns HACache<[HAEntity]>
- Android: Returns Flow<CompressedStateChangedEvent>

**Verdict**: **Recommended** as part of Option B.

### 8. Architecture Diagrams

#### 8.1 Web Frontend Architecture

```mermaid
graph TB
    subgraph "Web Frontend Architecture"
        User[User Browser]

        subgraph "Lit Component Layer"
            Panel[ha-panel-lovelace<br/>Panel Container]
            Card1[hui-entity-card<br/>Entity Display]
            Card2[hui-light-card<br/>Light Controls]
            Card3[hui-media-control-card<br/>Media Controls]
            Dialog[dialog-*<br/>Modal Interactions]
        end

        subgraph "State Management Layer"
            Hass[HomeAssistant Object<br/>Central State Container]
            ConnMixin[connectionMixin<br/>WebSocket Setup]
            SubMixin[SubscribeMixin<br/>Component Subscriptions]
        end

        subgraph "Communication Layer"
            WSLib[home-assistant-js-websocket<br/>WebSocket Library]
            RestAPI[REST API Client]
        end

        subgraph "Backend"
            HACore[Home Assistant Core<br/>WebSocket API]
        end
    end

    User -->|Navigate| Panel
    Panel -->|Contains| Card1
    Panel -->|Contains| Card2
    Panel -->|Contains| Card3
    User -->|Interact| Dialog

    Panel -.->|Reads| Hass
    Card1 -.->|Reads| Hass
    Card2 -.->|Reads| Hass
    Card3 -.->|Reads| Hass
    Dialog -.->|Reads/Writes| Hass

    Hass -->|Manages| ConnMixin
    ConnMixin -->|Uses| WSLib
    Card1 -->|Uses| SubMixin
    Card2 -->|Uses| SubMixin

    WSLib <-->|WebSocket<br/>state_changed events| HACore
    RestAPI <-->|HTTP<br/>REST calls| HACore

    ConnMixin -.->|Updates states<br/>entities, devices| Hass
    SubMixin -.->|Custom<br/>subscriptions| WSLib

    style Hass fill:#e1f5ff
    style WSLib fill:#fff4e1
    style HACore fill:#ffe1e1
```

#### 8.2 iOS Frontend Architecture

```mermaid
graph TB
    subgraph "iOS Frontend Architecture"
        User[iOS User]

        subgraph "UI Layer"
            Settings[SettingsView<br/>SwiftUI Native]
            Widgets[WidgetKit Widgets<br/>Home Screen]
            Watch[Watch App<br/>watchOS]
            WebViewVC[WebViewController<br/>Main Dashboard]
            WebView[WKWebView<br/>Embedded Web Frontend]
        end

        subgraph "Bridge Layer"
            JSBridge[WebSocketBridge.js<br/>JavaScript Injection]
            MessageHandler[WKScriptMessageHandler<br/>Native-Web Communication]
        end

        subgraph "State Management"
            ViewModel[View Models<br/>@StateObject/@ObservedObject]
            API[HomeAssistantAPI<br/>Connection Management]
        end

        subgraph "Communication Layer"
            HAKit[HAKit Library<br/>HAConnection]
            HACache[HACache System<br/>Reactive Subscriptions]
            TokenMgr[TokenManager<br/>OAuth Tokens]
        end

        subgraph "Backend"
            HACore[Home Assistant Core<br/>WebSocket API]
        end
    end

    User -->|Interact| Settings
    User -->|View| Widgets
    User -->|View| Watch
    User -->|Navigate| WebViewVC

    WebViewVC -->|Contains| WebView
    WebView -->|Loads| JSBridge
    JSBridge <-->|postMessage| MessageHandler
    MessageHandler <-->|Notifications| WebViewVC

    Settings -.->|Observes| ViewModel
    Widgets -.->|Observes| ViewModel
    Watch -.->|Observes| ViewModel

    ViewModel -->|Uses| API
    API -->|Manages| HAKit
    API -->|Manages| TokenMgr
    HAKit -->|Uses| HACache

    HAKit <-->|WebSocket<br/>Typed Requests| HACore
    TokenMgr -->|Refresh| HACore

    HACache -.->|State Updates| ViewModel

    style API fill:#e1f5ff
    style HAKit fill:#fff4e1
    style HACore fill:#ffe1e1
    style WebView fill:#f0f0f0
```

#### 8.3 Android Frontend Architecture

```mermaid
graph TB
    subgraph "Android Frontend Architecture"
        User[Android User]

        subgraph "Presentation Layer :app"
            WebViewAct[WebViewActivity<br/>@AndroidEntryPoint]
            ComposeUI[Jetpack Compose UI<br/>@Composable Functions]
            ViewModel[ViewModels<br/>StateFlow Exposure]
            Widgets[Glance Widgets<br/>Home Screen]
            WearUI[Wear OS App<br/>:wear module]
        end

        subgraph "WebView Layer"
            AndroidWebView[Android WebView<br/>Web Frontend]
            JSInterface[JavascriptInterface<br/>Native-Web Bridge]
        end

        subgraph "Domain Layer :common"
            Repo[Repositories<br/>WebSocketRepository]
            UseCase[Use Cases<br/>Business Logic]
        end

        subgraph "Data Layer :common"
            WSCore[WebSocketCoreImpl<br/>OkHttp WebSocket]
            MsgQueue[Message Queue<br/>Channel<Job>]
            ActiveMsgs[Active Messages<br/>ConcurrentHashMap]
            Room[Room Database<br/>Local Storage]
        end

        subgraph "Backend"
            HACore[Home Assistant Core<br/>WebSocket API]
        end
    end

    User -->|Interact| WebViewAct
    User -->|View| Widgets
    User -->|View| WearUI

    WebViewAct -->|setContent| ComposeUI
    WebViewAct -->|Contains| AndroidWebView
    AndroidWebView <-->|evaluateJavascript| JSInterface

    ComposeUI -.->|collectAsStateWithLifecycle| ViewModel
    Widgets -.->|Observes| Repo
    WearUI -.->|Observes| ViewModel

    ViewModel -->|Calls| Repo
    ViewModel -->|Calls| UseCase
    UseCase -->|Calls| Repo

    Repo -->|subscribeTo<br/>sendMessage| WSCore

    WSCore -->|Manages| MsgQueue
    WSCore -->|Tracks| ActiveMsgs
    WSCore <-->|WebSocket<br/>JSON Messages| HACore

    Repo -->|Stores| Room

    MsgQueue -.->|Sequential Processing| WSCore
    ActiveMsgs -.->|Request Tracking| WSCore

    ViewModel -.->|StateFlow/Flow| ComposeUI
    Repo -.->|Flow Emissions| ViewModel

    style ViewModel fill:#e1f5ff
    style Repo fill:#fff4e1
    style WSCore fill:#ffe8cc
    style HACore fill:#ffe1e1
    style AndroidWebView fill:#f0f0f0
```

#### 8.4 Real-Time Entity Update Flow Comparison

```mermaid
sequenceDiagram
    participant Backend as HA Core
    participant WS as WebSocket

    box Web Platform
        participant WebLib as home-assistant-js-websocket
        participant ConnMixin as connectionMixin
        participant Hass as HomeAssistant Object
        participant Card as hui-entity-card
        participant Lit as Lit Renderer
    end

    Backend->>WS: state_changed event
    WS->>WebLib: onMessage
    WebLib->>ConnMixin: subscribeEntities callback
    ConnMixin->>Hass: _updateHass({ states })
    Hass->>Card: Property change detected
    Card->>Lit: Trigger re-render
    Lit->>Card: execute render()
    Card->>Lit: Return template
    Lit->>Card: Update DOM (minimal diff)

    Note over WebLib,Lit: ~5-20ms total latency (estimate)

    box iOS Platform
        participant HAKit as HAKit Connection
        participant Cache as HACache
        participant VM as ViewModel
        participant View as SwiftUI View
        participant SwiftUI as SwiftUI Engine
    end

    Backend->>WS: state_changed event
    WS->>HAKit: onMessage
    HAKit->>Cache: Update cached entities
    Cache->>VM: @Published property change
    VM->>View: objectWillChange
    View->>SwiftUI: Body re-evaluation
    SwiftUI->>View: Render updates

    Note over HAKit,SwiftUI: ~10-30ms total latency (estimate)

    box Android Platform
        participant OkHttp as OkHttp WebSocket
        participant Core as WebSocketCoreImpl
        participant Queue as Message Queue
        participant Repo as Repository
        participant VMAndroid as ViewModel
        participant Compose as Composable
        participant ComposeRT as Compose Runtime
    end

    Backend->>WS: state_changed event
    WS->>OkHttp: onMessage
    OkHttp->>Core: Parse JSON
    Core->>Queue: Enqueue message job
    Queue->>Core: Sequential processing
    Core->>Repo: Flow emission
    Repo->>VMAndroid: Flow.collect
    VMAndroid->>Compose: StateFlow update
    Compose->>ComposeRT: Recomposition scheduled
    ComposeRT->>Compose: Smart recomposition

    Note over OkHttp,ComposeRT: ~15-40ms total latency (estimate)
```

**Note**: Latency estimates shown above are approximate and vary based on device performance, network conditions, and backend response time.

#### 8.5 WebSocket Subscription Pattern Comparison

```mermaid
graph TB
    subgraph "Web Subscription Pattern"
        WebSub[Component with SubscribeMixin]
        WebHassSubscribe[hassSubscribe method]
        WebUnsub[__unsubs array]
        WebCallback[Callback function]

        WebSub -->|"implements"| WebHassSubscribe
        WebHassSubscribe -->|"returns"| WebUnsub
        WebUnsub -->|"stores"| WebCallback
        WebCallback -->|"called on events"| WebSub

        WebConnected[connectedCallback]
        WebDisconnected[disconnectedCallback]

        WebConnected -->|"calls"| WebHassSubscribe
        WebDisconnected -->|"cleans up"| WebUnsub
    end

    subgraph "iOS Subscription Pattern"
        iOSView[SwiftUI View]
        iOSCache[HACache subscription]
        iOSVM[ViewModel @StateObject]
        iOSPublished[@Published property]

        iOSView -->|"observes"| iOSVM
        iOSVM -->|"contains"| iOSPublished
        iOSCache -->|"updates"| iOSPublished

        iOSAppear[onAppear]
        iOSDisappear[onDisappear]

        iOSAppear -->|"activates"| iOSCache
        iOSDisappear -->|"deactivates"| iOSCache
    end

    subgraph "Android Subscription Pattern"
        AndroidCompose[@Composable function]
        AndroidFlow[Flow from Repository]
        AndroidVM[ViewModel]
        AndroidStateFlow[StateFlow]

        AndroidCompose -->|"observes via<br/>collectAsStateWithLifecycle"| AndroidStateFlow
        AndroidVM -->|"exposes"| AndroidStateFlow
        AndroidFlow -->|"collects in viewModelScope"| AndroidVM

        AndroidLaunch[LaunchedEffect]
        AndroidDispose[DisposableEffect]

        AndroidLaunch -->|"starts collection"| AndroidFlow
        AndroidDispose -->|"cancels"| AndroidFlow
    end

    style WebSub fill:#e1f5ff
    style iOSVM fill:#fff4e1
    style AndroidVM fill:#ffe8cc
```

---

## Extensive References

### Web Frontend References

1. **Types and Core Interfaces**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/types.ts`
   - Lines: 221-301 (HomeAssistant interface)
   - Lines: 137-145 (PanelInfo interface)
   - Lines: 308-313 (PanelElement interface)

2. **Connection Management**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/state/connection-mixin.ts`
   - Lines: 1-351 (Complete connection mixin)
   - Lines: 40-220 (initializeHass and connection setup)
   - Lines: 222-324 (hassConnected and subscriptions)
   - Lines: 239-306 (Core subscriptions: entities, registries, config)
   - Lines: 326-342 (hassReconnected)

3. **Subscription Pattern**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/mixins/subscribe-mixin.ts`
   - Lines: 1-78 (Complete SubscribeMixin implementation)
   - Lines: 21-39 (connectedCallback/disconnectedCallback lifecycle)
   - Lines: 58-74 (hassSubscribe pattern)

4. **Lovelace Panel**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/ha-panel-lovelace.ts`
   - Lines: 1-150 (Panel structure and state management)
   - Lines: 62-76 (Property definitions)
   - Lines: 83-118 (Subscription management)
   - Lines: 126-150 (Rendering logic)

5. **Entity Card Example**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/hui-entity-card.ts`
   - Lines: 1-150 (Complete card implementation)
   - Lines: 42-62 (Card interface implementation)
   - Lines: 82-97 (setConfig validation)
   - Lines: 108-150 (Render method with state access)

6. **Card Implementations** (Examples from glob results)
   - Directory: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/cards/`
   - 60+ card files including:
     - hui-light-card.ts
     - hui-media-control-card.ts
     - hui-climate-card.ts
     - hui-gauge-card.ts
     - hui-history-graph-card.ts
     - And many more specialized cards

7. **Card Features**
   - Directory: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/lovelace/card-features/`
   - 50+ feature implementations for card customization

### iOS Frontend References

8. **Core API**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/HAAPI.swift`
   - Lines: 15-116 (HomeAssistantAPI initialization)
   - Lines: 34-104 (Connection setup with HAKit)
   - Lines: 170-200 (Connect method)

9. **WebView Controller**
   - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/WebView/WebViewController.swift`
   - Lines: 22-200 (WebViewController implementation)
   - Lines: 99-125 (Initialization)
   - Lines: 150-200 (viewDidLoad and WebView setup)
   - Lines: 164-173 (WebSocket bridge injection)

10. **SwiftUI Settings View**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/App/Settings/Settings/SettingsView.swift`
    - Lines: 5-150 (SwiftUI view structure)
    - Lines: 6-28 (State management with property wrappers)
    - Lines: 30-82 (macOS view implementation)
    - Lines: 84-150 (iOS view implementation)

11. **HAPanel Data Model**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/Shared/API/WebSocket/HAPanel.swift`
    - Lines: 1-137 (Complete panel implementation)
    - Lines: 7-48 (HAPanel struct)
    - Lines: 114-136 (HATypedRequest and cache pattern)

12. **iOS Source Structure**
    - Directory: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/`
    - Subdirectories: App, CarPlay, Extensions, Shared, Watch, WatchApp

13. **ViewModel Examples** (from grep results)
    - Files include:
      - WatchAssistViewModel.swift
      - WatchHomeViewModel.swift
      - CarPlayServerListViewModel.swift
      - ThreadCredentialsManagementViewModel.swift

### Android Frontend References

14. **WebView Activity**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/webview/WebViewActivity.kt`
    - Lines: 1-200 (excerpt from 1972 line file showing initialization)
    - Lines: 146-169 (Companion object and constants)
    - Lines: 170-200 (Coroutine scope and dependency injection)

15. **WebSocket Core Implementation**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketCoreImpl.kt`
    - Lines: 95-174 (Class documentation and structure)
    - Lines: 130-173 (Constructor and fields)
    - Lines: 169-173 (Message queue implementation)
    - Lines: 177-200 (Connect method beginning)

16. **WebSocket Repository**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketRepositoryImpl.kt`
    - Lines: 254-320 (Subscription methods)
    - Lines: 290-299 (Entity subscription methods)
    - Lines: 302-314 (Registry update subscriptions)
    - Lines: 316-320 (Template rendering subscription)

17. **Compose Entity Row**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/util/compose/FavoriteEntityRow.kt`
    - Lines: 1-85 (Complete Composable implementation)
    - Lines: 34-85 (FavoriteEntityRow Composable function)
    - Lines: 43-83 (Surface and Row layout)

18. **Android Source Structure**
    - Directory: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/app/src/main/kotlin/io/homeassistant/companion/android/`
    - Subdirectories include:
      - assist/ - Voice assistant integration
      - sensors/ - Background sensor collection
      - notifications/ - FCM and local notifications
      - settings/ - App configuration
      - onboarding/ - Initial setup flow
      - webview/ - Main Activity with external bus
      - widgets/ - Android widgets (Glance)

19. **Module Structure**
    - Root: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/`
    - Modules: app, automotive, wear, common, onboarding, testing-unit, lint

20. **CLAUDE.md Documentation**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/CLAUDE.md`
    - Complete architectural guidelines for Android app

21. **ViewModel Pattern Examples** (from grep results)
    - Files include:
      - ServerDiscoveryViewModel.kt
      - ConnectionViewModel.kt
      - ManualServerViewModel.kt
      - ComplicationConfigViewModel.kt (Wear)
      - MainViewModel.kt (Wear)

### Cross-Platform References

22. **WebSocket Constants**
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/common/src/main/kotlin/io/homeassistant/companion/android/common/data/websocket/impl/WebSocketConstants.kt`
    - Defines shared event types: EVENT_STATE_CHANGED, SUBSCRIBE_TYPE_SUBSCRIBE_ENTITIES, etc.

23. **Component Documentation** (Web)
    - File: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/CLAUDE.md`
    - Complete guidelines for web frontend development
    - Component patterns, state management, code style

24. **Directory Structures**
    - Web: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/`
    - iOS: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/iOS/Sources/`
    - Android: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/android/`

---

## Conclusion

The Open Home Foundation's frontend architecture demonstrates thoughtful divergence across three platforms, with each implementation optimized for its respective ecosystem. The analysis reveals:

1. **Justified Divergence**: Each platform's architectural choices align with native conventions and leverage platform-specific strengths. Attempting forced convergence would sacrifice developer productivity, user experience, and access to platform features.

2. **Smart Reuse**: Mobile platforms wisely delegate the complex dashboard UI to the web frontend via WebView, reducing maintenance burden while maintaining platform-specific integrations (widgets, notifications, system features).

3. **Sophisticated Implementations**: Each platform demonstrates engineering excellence:
   - Web: Standards-based Web Components with efficient reactivity
   - iOS: Clean SwiftUI integration with HAKit's reactive caching
   - Android: Advanced WebSocket implementation with sophisticated reconnection logic

4. **Convergence Opportunities**: While full convergence is impractical, selective improvements are recommended:
   - Shared protocol specifications (not implementations)
   - Type generation from canonical definitions
   - Cross-platform behavior test suites
   - Coordinated release cycles

5. **Maintenance Strategy**: The current hybrid approach (native + WebView) represents an optimal balance:
   - Web team focuses on comprehensive card library
   - Mobile teams focus on platform integrations
   - Shared backend protocol ensures consistency
   - Each platform leverages native capabilities

The architecture successfully balances code reuse with platform optimization, demonstrating that strategic divergence, not forced convergence, produces the best results for a multi-platform home automation ecosystem.
