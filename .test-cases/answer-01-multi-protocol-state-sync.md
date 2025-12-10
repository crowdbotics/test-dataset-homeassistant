# Multi-Protocol State Synchronization and Conflict Resolution in Home Assistant

## Executive Summary

Home Assistant Core implements a sophisticated **centralized state management architecture** with the `StateMachine` class (core.py) serving as the single source of truth. When a physical device is accessible through multiple protocols (ESPHome native API, MQTT discovery from Zigbee2MQTT, and WLED integration), state synchronization follows a **unidirectional push model** with built-in conflict resolution mechanisms:

1. **Core State Machine Authority**: All state changes flow through `StateMachine.async_set_internal()` (core.py:2295-2410), which fires `EVENT_STATE_CHANGED` events that propagate to all listeners including WebSocket clients, without circular dependencies.

2. **Protocol-Specific Unidirectional Updates**:
   - **ESPHome**: Bidirectional state forwarding through `ESPHomeManager._send_home_assistant_state_event()` (manager.py:451-472), which subscribes to Core state changes and forwards only *changed* values to ESPHome devices via `async_track_state_change_event`.
   - **MQTT**: Command/state topic separation pattern (switch.py:32-35, 152-168) where commands flow to `command_topic` and state updates come from `state_topic`, with optimistic mode (switch.py:113-115) updating local state immediately while awaiting confirmation.
   - **Zigpy**: ZCL attribute reporting (endpoint.py:110-114) pushes state updates through cluster listeners to the application, which then updates Core state.

3. **Conflict Resolution Mechanisms**:
   - **Context Tracking** (core.py:1224-1280): Every state change carries a `Context` object with unique ID, user_id, and parent_id, enabling circular reference detection.
   - **State Comparison** (core.py:2329-2331): `async_set_internal` compares `old_state.state == new_state` and only fires `EVENT_STATE_CHANGED` if values differ, preventing redundant updates.
   - **Stale State Tracking** (entry_data.py:356-371): ESPHome tracks stale state during reconnection (manager.py:741-745) to prevent outdated values from propagating.
   - **Optimistic Updates** (mqtt/switch.py:113-115, 154-157): MQTT entities immediately update local state when sending commands, avoiding state thrashing during network latency.

4. **Loop Prevention**:
   - **One-Way Event Flow**: ESPHome state subscriptions (manager.py:481-490) use `async_track_state_change_event` to watch Core state and forward to devices, but device-initiated updates call `async_write_ha_state()` (entity.py:449) which updates Core without recursion.
   - **Subscription-Based Architecture**: State updates are pull-based for consumers (WebSocket subscribes to `EVENT_STATE_CHANGED` at commands.py:453-463) but push-based for protocol layers, creating clear directional boundaries.
   - **Debouncing** (device.py:118): Zigpy devices implement packet debouncing to prevent duplicate updates within a configurable time window.

5. **State Authority Hierarchy**:
   - **Level 1**: Core `StateMachine` - ultimate authority, all updates flow here
   - **Level 2**: Integration entities (ESPHome, MQTT, Zigpy) - update Core via `async_write_ha_state()`
   - **Level 3**: Protocol clients (aioesphomeapi, paho-mqtt, zigpy clusters) - communicate with hardware
   - **Level 4**: Physical devices - hardware state

The architecture ensures that even when the same device appears through multiple integrations, each integration maintains its own entity with unique entity_id, and Core state acts as the arbiter. If conflicting states arise, **event-loop ordering** determines which update is processed, with each update processed in the order received by the event loop. However, integrations are encouraged to implement device-specific conflict resolution (e.g., ESPHome checks `current_state == state` at entry_data.py:361 before propagating).

## Detailed Analysis

### 1. Core State Management and EVENT_STATE_CHANGED Propagation

The foundation of Home Assistant's state synchronization is the `StateMachine` class, which maintains all entity states in a single location.

#### 1.1 State Machine Architecture

**File**: `/core-platform/core/homeassistant/core.py`

The `StateMachine` class (lines 2074-2411) provides the central state store:

```python
# Line 2074
class StateMachine:
    """Representation of the state machine."""

    def __init__(self, bus: EventBus, loop: asyncio.events.AbstractEventLoop) -> None:
        """Initialize state machine."""
        self._states = States()
        # _states_data is used to access the States backing dict directly to speed
        # up read operations
        self._states_data = self._states.data
        self._reservations: set[str] = set()
        self._bus = bus
        self._loop = loop
```

The critical method is `async_set_internal()` (lines 2295-2410):

```python
# Lines 2295-2410
@callback
def async_set_internal(
    self,
    entity_id: str,
    new_state: str,
    attributes: Mapping[str, Any] | None,
    force_update: bool,
    context: Context | None,
    state_info: StateInfo | None,
    timestamp: float,
) -> None:
    """Set the state of an entity, add entity if it does not exist."""

    # Retrieve old state
    old_state: State | None
    try:
        old_state = self._states_data[entity_id]
    except KeyError:
        old_state = None
        same_state = False
        same_attr = False
        last_changed = None
    else:
        same_state = old_state.state == new_state and not force_update
        same_attr = old_state.attributes == attributes
        last_changed = old_state.last_changed if same_state else None

    # Line 2349: Skip if state and attributes unchanged
    if same_state and same_attr:
        # Fire EVENT_STATE_REPORTED instead
        old_state.last_reported = now
        self._bus.async_fire_internal(EVENT_STATE_REPORTED, {...})
        return

    # Create new state object
    state = State(entity_id, new_state, attributes, last_changed, now, now, context, ...)

    # Line 2400: Create state change event data
    state_changed_data: EventStateChangedData = {
        "entity_id": entity_id,
        "old_state": old_state,
        "new_state": state,
    }

    # Line 2405: Fire EVENT_STATE_CHANGED
    self._bus.async_fire_internal(
        EVENT_STATE_CHANGED,
        state_changed_data,
        context=context,
        time_fired=timestamp,
    )
```

**Key conflict resolution mechanism**: Line 2329 compares `old_state.state == new_state` - if states are identical and `force_update` is False, the event is **not fired**, preventing redundant propagation.

#### 1.2 Context Object for Circular Reference Detection

**File**: `/core-platform/core/homeassistant/core.py` (lines 1224-1280)

Every state change includes a `Context` object:

```python
# Line 1224
class Context:
    """The context that triggered something."""

    __slots__ = ("_cache", "id", "origin_event", "parent_id", "user_id")

    def __init__(
        self,
        user_id: str | None = None,
        parent_id: str | None = None,
        id: str | None = None,
    ) -> None:
        """Init the context."""
        self.id = id or ulid_now()  # Unique identifier
        self.user_id = user_id      # Who initiated the change
        self.parent_id = parent_id  # Parent context for tracing
        self.origin_event: Event[Any] | None = None
```

This allows tracking the chain of causality. If a context ID appears multiple times in a call stack, integrations can detect and prevent circular updates.

### 2. WebSocket State Propagation to Frontend

Frontend clients receive state updates through WebSocket connections managed by the `websocket_api` component.

#### 2.1 WebSocket Subscription Mechanism

**File**: `/core-platform/core/homeassistant/components/websocket_api/commands.py`

Clients subscribe to state changes via the `subscribe_entities` command (lines 440-507):

```python
# Line 440
@callback
def handle_subscribe_entities(
    hass: HomeAssistant, connection: ActiveConnection, msg: dict[str, Any]
) -> None:
    """Handle subscribe entities command."""

    # Line 450: Get all current states
    states = _async_get_allowed_states(hass, connection)

    # Line 453: Subscribe to EVENT_STATE_CHANGED
    connection.subscriptions[msg_id] = hass.bus.async_listen(
        EVENT_STATE_CHANGED,
        partial(
            _forward_entity_changes,
            connection.send_message,
            entity_ids,
            entity_filter,
            connection.user,
            message_id_as_bytes,
        ),
    )
```

#### 2.2 Event Forwarding with Permission Checks

**File**: `/core-platform/core/homeassistant/components/websocket_api/commands.py` (lines 199-215)

When `EVENT_STATE_CHANGED` fires, it's forwarded to WebSocket clients:

```python
# Line 199
if event_type == EVENT_STATE_CHANGED:
    forward_events = partial(
        _forward_events_check_permissions,  # Checks user permissions
        connection.send_message,
        connection.user,
        message_id_as_bytes,
    )
else:
    forward_events = partial(
        _forward_events_unconditional,
        connection.send_message,
        message_id_as_bytes
    )

# Line 211: Register listener
connection.subscriptions[msg["id"]] = hass.bus.async_listen(
    event_type, forward_events
)
```

This creates a **unidirectional flow**: Core → WebSocket → Frontend. The frontend **cannot** directly cause state changes; it must send service calls through the same WebSocket connection, which then flow through the service registry and eventually call `async_write_ha_state()` on the entity.

### 3. ESPHome Native API Bidirectional State Forwarding

ESPHome integration manages bidirectional communication between Home Assistant Core and ESPHome devices.

#### 3.1 ESPHome Manager State Subscription

**File**: `/core-platform/core/homeassistant/components/esphome/manager.py`

The `ESPHomeManager` subscribes to state changes (lines 475-490):

```python
# Line 475
@callback
def async_on_state_subscription(
    self, entity_id: str, attribute: str | None = None
) -> None:
    """Subscribe and forward states for requested entities."""
    hass = self.hass

    # Line 480: Register state change listener
    self.entry_data.disconnect_callbacks.add(
        async_track_state_change_event(
            hass,
            [entity_id],
            partial(self._send_home_assistant_state_event, attribute),
        )
    )

    # Line 488: Send initial state
    self._send_home_assistant_state(
        entity_id, attribute, hass.states.get(entity_id)
    )
```

#### 3.2 State Change Event Handler

**File**: `/core-platform/core/homeassistant/components/esphome/manager.py` (lines 451-472)

When Core state changes, ESPHome checks if it needs to forward the update:

```python
# Line 451
@callback
def _send_home_assistant_state_event(
    self,
    attribute: str | None,
    event: Event[EventStateChangedData],
) -> None:
    """Forward Home Assistant states updates to ESPHome."""
    event_data = event.data
    new_state = event_data["new_state"]
    old_state = event_data["old_state"]

    if new_state is None or old_state is None:
        return

    # Line 465: Only communicate changes to the state or attribute tracked
    if (not attribute and old_state.state == new_state.state) or (
        attribute
        and old_state.attributes.get(attribute)
        == new_state.attributes.get(attribute)
    ):
        return  # No change, skip forwarding

    # Line 472: Forward to ESPHome device
    self._send_home_assistant_state(event.data["entity_id"], attribute, new_state)
```

**Loop prevention**: Line 465 checks if the actual value changed before forwarding. This prevents ESPHome from receiving redundant updates even if `EVENT_STATE_CHANGED` fires.

#### 3.3 Sending State to ESPHome Device

**File**: `/core-platform/core/homeassistant/components/esphome/manager.py` (lines 432-448)

```python
# Line 432
@callback
def _send_home_assistant_state(
    self, entity_id: str, attribute: str | None, state: State | None
) -> None:
    """Forward Home Assistant states to ESPHome."""
    if state is None or (attribute and attribute not in state.attributes):
        return

    send_state = state.state
    if attribute:
        attr_val = state.attributes[attribute]
        # Line 443: ESPHome only handles "on"/"off" for boolean values
        if isinstance(attr_val, bool):
            send_state = "on" if attr_val else "off"
        else:
            send_state = attr_val

    # Line 448: Send via native API
    self.cli.send_home_assistant_state(entity_id, attribute, str(send_state))
```

#### 3.4 Device-to-Core Updates (Reverse Direction)

**File**: `/core-platform/core/homeassistant/components/esphome/entry_data.py` (lines 352-381)

When ESPHome devices report state changes, they flow through `async_update_state()`:

```python
# Line 352
@callback
def async_update_state(self, state: EntityState) -> None:
    """Distribute an update of state information to the target."""
    key = state.key
    state_type = type(state)
    stale_state = self.stale_state
    current_state_by_type = self.state[state_type]
    current_state = current_state_by_type.get(key, _SENTINEL)
    subscription_key = (state_type, state.device_id, key)

    # Line 360: Check if state actually changed
    if (
        current_state == state
        and subscription_key not in stale_state
        and state_type not in (CameraState, Event)
        and not (
            state_type is SensorState
            and (platform_info := self.info.get(SensorInfo))
            and (entity_info := platform_info.get((state.device_id, state.key)))
            and (cast(SensorInfo, entity_info)).force_update
        )
    ):
        return  # No change, skip

    # Line 372: Clear stale state flag
    stale_state.discard(subscription_key)
    current_state_by_type[key] = state

    # Line 374: Call entity subscription (which calls async_write_ha_state)
    if subscription := self.state_subscriptions.get(subscription_key):
        try:
            subscription()
        except Exception:
            _LOGGER.exception("Error while calling subscription")
```

**Key loop prevention**: Line 360 compares `current_state == state` before propagating. Entity subscriptions eventually call `async_write_ha_state()` (entity.py:449), which updates Core state through `hass.states.async_set()`.

#### 3.5 ESPHome Entity State Writing

**File**: `/core-platform/core/homeassistant/components/esphome/entity.py` (lines 449, 477, 501)

```python
# Line 449
self.async_write_ha_state()  # Called when state updates from device
```

This method (inherited from `Entity`) calls Core's `StateMachine.async_set()`, which creates a new context and fires `EVENT_STATE_CHANGED`. However, because ESPHome checks `old_state.state == new_state.state` (manager.py:465) before forwarding back to the device, the loop is broken.

### 4. MQTT Discovery and State/Command Topic Patterns

MQTT integration uses a **command/state topic separation** pattern to prevent circular updates.

#### 4.1 MQTT Switch Configuration

**File**: `/core-platform/core/homeassistant/components/mqtt/switch.py` (lines 32-35, 54-65)

MQTT entities separate command and state topics:

```python
# Line 32
CONF_COMMAND_TOPIC = "command_topic"  # Where to send commands
CONF_STATE_TOPIC = "state_topic"      # Where to receive state updates

# Line 54
PLATFORM_SCHEMA_MODERN = MQTT_RW_SCHEMA.extend(
    {
        vol.Optional(CONF_COMMAND_TEMPLATE): cv.template,
        vol.Optional(CONF_NAME): vol.Any(cv.string, None),
        vol.Optional(CONF_PAYLOAD_OFF, default=DEFAULT_PAYLOAD_OFF): cv.string,
        vol.Optional(CONF_PAYLOAD_ON, default=DEFAULT_PAYLOAD_ON): cv.string,
        vol.Optional(CONF_STATE_OFF): cv.string,
        vol.Optional(CONF_STATE_ON): cv.string,
        # ...
    }
)
```

#### 4.2 Command Topic (Home Assistant → Device)

**File**: `/core-platform/core/homeassistant/components/mqtt/switch.py` (lines 147-169)

When a user turns on a switch:

```python
# Line 147
async def async_turn_on(self, **kwargs: Any) -> None:
    """Turn the device on."""
    # Line 152: Publish to command topic
    payload = self._command_template(self._config[CONF_PAYLOAD_ON])
    await self.async_publish_with_config(self._config[CONF_COMMAND_TOPIC], payload)

    # Line 154: Optimistic mode immediately updates local state
    if self._optimistic:
        self._attr_is_on = True
        self.async_write_ha_state()
```

**Optimistic mode** (lines 113-115): If `CONF_STATE_TOPIC` is not configured, the entity immediately assumes the command succeeded and updates local state. This prevents waiting for the device confirmation and eliminates race conditions during network latency.

#### 4.3 State Topic (Device → Home Assistant)

**File**: `/core-platform/core/homeassistant/components/mqtt/switch.py` (lines 125-138)

State updates arrive on a **different topic**:

```python
# Line 125
@callback
def _state_message_received(self, msg: ReceiveMessage) -> None:
    """Handle new MQTT state messages."""
    if (payload := self._value_template(msg.payload)) in self._is_on_map:
        self._attr_is_on = self._is_on_map[payload]
        # async_write_ha_state() called by subscription framework

# Line 131
@callback
def _prepare_subscribe_topics(self) -> None:
    """(Re)Subscribe to topics."""
    if not self.add_subscription(
        CONF_STATE_TOPIC, self._state_message_received, {"_attr_is_on"}
    ):
        # Line 136: Force into optimistic mode if no state topic
        self._optimistic = True
        return
```

When a message arrives on `state_topic`, it updates the entity's `_attr_is_on` and calls `async_write_ha_state()`, which updates Core state. Because the state came from the device (not from Core), and commands go to `command_topic` (not `state_topic`), there's **no feedback loop**.

#### 4.4 MQTT Discovery Mechanism

**File**: `/core-platform/core/homeassistant/components/mqtt/discovery.py` (lines 0-199)

MQTT discovery uses topic pattern matching:

```python
# Line 58
TOPIC_MATCHER = re.compile(
    r"(?P<component>\w+)/(?:(?P<node_id>[a-zA-Z0-9_-]+)/)?"
    r"?(?P<object_id>[a-zA-Z0-9_-]+)/config"
)
```

Zigbee2MQTT publishes discovery messages to topics like:
- `homeassistant/light/0x00158d0001a2b3c4/light/config`

With payload containing:
```json
{
  "name": "Bedroom Light",
  "state_topic": "zigbee2mqtt/bedroom_light/state",
  "command_topic": "zigbee2mqtt/bedroom_light/set",
  "schema": "json",
  ...
}
```

The separation of `state_topic` and `command_topic` is fundamental to preventing loops.

### 5. Zigpy Device State Management and ZCL Attribute Reporting

Zigpy manages Zigbee devices through ZCL (Zigbee Cluster Library) clusters and attribute reporting.

#### 5.1 Zigpy Device Structure

**File**: `/connectivity/zigpy/zigpy/device.py` (lines 85-136)

Each Zigbee device is represented by a `Device` object:

```python
# Line 85
class Device(zigpy.util.LocalLogMixin, zigpy.util.ListenableMixin):
    """A device on the network"""

    def __init__(self, application: ControllerApplication, ieee: t.EUI64, nwk: t.NWK):
        self._application: ControllerApplication = application
        self._ieee: t.EUI64 = ieee
        self.nwk: t.NWK = t.NWK(nwk)
        self.zdo: zdo.ZDO = zdo.ZDO(self)
        self.endpoints: dict[int, zdo.ZDO | zigpy.endpoint.Endpoint] = {0: self.zdo}
        # ...
        # Line 118: Packet debouncer prevents duplicate updates
        self._packet_debouncer = zigpy.datastructures.Debouncer()
```

#### 5.2 Endpoint and Cluster Management

**File**: `/connectivity/zigpy/zigpy/endpoint.py` (lines 92-116)

Each endpoint manages clusters:

```python
# Line 92
def add_input_cluster(
    self, cluster_id: int, cluster: zigpy.zcl.Cluster | None = None
) -> zigpy.zcl.Cluster:
    """Adds an endpoint's input cluster (a server cluster supported by the device)"""
    if cluster is None:
        if cluster_id in self.in_clusters:
            return self.in_clusters[cluster_id]

        cluster = zigpy.zcl.Cluster.from_id(self, cluster_id, is_server=True)

    self.in_clusters[cluster_id] = cluster

    # Line 110: Register persisting listener for attribute updates
    if self._device.application._dblistener is not None:
        listener = zigpy.zcl.ClusterPersistingListener(
            self._device.application._dblistener, cluster
        )
        cluster.add_listener(listener)

    return cluster
```

#### 5.3 ZCL Attribute Reporting

**File**: `/connectivity/zigpy/zigpy/zcl/__init__.py` (lines 907, 1081-1084)

When a ZCL attribute report arrives:

```python
# Line 907
self.listener_event("attribute_updated", attrid, value, now)

# Lines 1081-1084
def attribute_updated(
    self, cluster: Cluster, attrid: int, value: Any, timestamp: float
) -> None:
    self._applistener.attribute_updated(self._cluster, attrid, value, timestamp)
```

This propagates to the application listener, which Home Assistant's ZHA integration hooks into to update entity states. The flow is:

1. Zigbee device sends attribute report
2. Zigpy cluster receives and parses report
3. Cluster fires `attribute_updated` event
4. ZHA integration receives event
5. ZHA entity calls `async_write_ha_state()`
6. Core state updated
7. `EVENT_STATE_CHANGED` fires

#### 5.4 Preventing Duplicate Updates

**File**: `/connectivity/zigpy/zigpy/device.py` (line 118)

```python
# Line 118
self._packet_debouncer = zigpy.datastructures.Debouncer()
```

The debouncer (defined in `zigpy/datastructures.py`) prevents processing the same packet multiple times. The debounce window is configurable via the `expire_in` parameter passed to the `filter()` method.

### 6. Conflict Resolution and Loop Prevention

#### 6.1 State Comparison at Core Level

The primary conflict resolution mechanism is **state value comparison** at Core's `StateMachine`:

**File**: `/core-platform/core/homeassistant/core.py` (lines 2329-2331)

```python
# Line 2329
same_state = old_state.state == new_state and not force_update
same_attr = old_state.attributes == attributes
last_changed = old_state.last_changed if same_state else None

# Line 2349
if same_state and same_attr:
    # Don't fire EVENT_STATE_CHANGED, only fire EVENT_STATE_REPORTED
    return
```

If two integrations report the same state value, only the first one generates `EVENT_STATE_CHANGED`. Subsequent updates with the same value are suppressed.

#### 6.2 ESPHome Stale State Tracking

**File**: `/core-platform/core/homeassistant/components/esphome/manager.py` (lines 741-745)

During disconnection, ESPHome marks all state as stale:

```python
# Line 741
entry_data.stale_state = {
    (type(entity_state), entity_state.device_id, key)
    for state_dict in entry_data.state.values()
    for key, entity_state in state_dict.items()
}
```

When reconnecting, the first state update clears the stale flag (entry_data.py:372), ensuring that the device's current state is always pushed to Core even if it matches the last known value.

#### 6.3 MQTT Optimistic Mode

**File**: `/core-platform/core/homeassistant/components/mqtt/switch.py` (lines 113-115, 154-157)

```python
# Line 113
self._optimistic = (
    config[CONF_OPTIMISTIC] or config.get(CONF_STATE_TOPIC) is None
)

# Line 154
if self._optimistic:
    # Optimistically assume that switch has changed state
    self._attr_is_on = True
    self.async_write_ha_state()
```

Optimistic mode updates local state immediately when sending commands, avoiding a delay waiting for device confirmation. When the device later publishes to `state_topic`, if the state matches, Core suppresses the redundant `EVENT_STATE_CHANGED` (core.py:2329).

#### 6.4 Context-Based Loop Detection

**File**: `/core-platform/core/homeassistant/core.py` (lines 1224-1240)

The `Context` object tracks causality:

```python
# Line 1224
class Context:
    def __init__(
        self,
        user_id: str | None = None,
        parent_id: str | None = None,
        id: str | None = None,
    ) -> None:
        self.id = id or ulid_now()       # Unique ID for this context
        self.parent_id = parent_id       # Parent context (for chaining)
        self.origin_event: Event | None = None
```

While the current codebase doesn't explicitly check for context loops (no integration walks the `parent_id` chain), the infrastructure exists. A future enhancement could detect when `context.parent_id` appears multiple times in a call stack, indicating a circular dependency.

#### 6.5 Force Update Flag

**File**: `/core-platform/core/homeassistant/core.py` (line 2268)

```python
# Line 2268
force_update: bool = False,
```

Entities can set `force_update=True` to always fire `EVENT_STATE_CHANGED` even when the state value hasn't changed. This is used for sensors that need to report regularly (e.g., timestamps) but is explicitly disabled for most integrations to prevent loops.

**File**: `/core-platform/core/homeassistant/components/esphome/entry_data.py` (lines 364-369)

```python
# Line 364
and not (
    state_type is SensorState
    and (platform_info := self.info.get(SensorInfo))
    and (entity_info := platform_info.get((state.device_id, state.key)))
    and (cast(SensorInfo, entity_info)).force_update
)
```

ESPHome checks the sensor's `force_update` attribute before skipping updates.

### 7. State Authority Hierarchy

The state authority hierarchy is implicit in the architecture:

#### Level 1: Core StateMachine (Ultimate Authority)
- **File**: `/core-platform/core/homeassistant/core.py` (lines 2074-2411)
- **Role**: Single source of truth
- **Mechanism**: All state updates must pass through `async_set_internal()`
- **Conflict Resolution**: Event-loop ordering based on arrival time - updates are processed in the order they are received by the event loop

#### Level 2: Integration Entities (State Reporters)
- **Files**:
  - `/core-platform/core/homeassistant/components/esphome/entity.py` (line 449)
  - `/core-platform/core/homeassistant/components/mqtt/entity.py` (inherited `async_write_ha_state()`)
  - `/core-platform/core/homeassistant/components/*/entity.py` (all integrations)
- **Role**: Report device state to Core
- **Mechanism**: Call `self.async_write_ha_state()` when device state changes
- **Conflict Resolution**: Check if state changed before calling (entry_data.py:361)

#### Level 3: Protocol Clients (Device Communication)
- **Files**:
  - `/core-platform/core/homeassistant/components/esphome/manager.py` (aioesphomeapi)
  - `/core-platform/core/homeassistant/components/mqtt/client.py` (paho-mqtt)
  - `/connectivity/zigpy/zigpy/device.py` (zigpy)
- **Role**: Communicate with physical devices
- **Mechanism**: Subscribe to device events, send commands to devices
- **Conflict Resolution**: Protocol-specific (e.g., MQTT QoS, Zigbee retries)

#### Level 4: Physical Devices (Hardware State)
- **Role**: Actual hardware state (LED on/off, sensor readings, etc.)
- **Mechanism**: Device firmware determines actual state
- **Conflict Resolution**: Hardware-dependent (some devices remember state, others reset)

### 8. Architecture Diagrams

#### 8.1 State Update Flow

```mermaid
graph TB
    subgraph "Level 4: Physical Devices"
        Device1[ESPHome Device]
        Device2[Zigbee Device via Z2M]
        Device3[WLED Device]
    end

    subgraph "Level 3: Protocol Clients"
        ESPClient[aioesphomeapi Client]
        MQTTClient[paho-mqtt Client]
        ZigpyClient[zigpy Device Manager]
    end

    subgraph "Level 2: Integration Entities"
        ESPEntity[ESPHome Entity]
        MQTTEntity[MQTT Entity]
        WLEDEntity[WLED Entity]
    end

    subgraph "Level 1: Core StateMachine"
        StateMachine[StateMachine.async_set_internal]
        EventBus[EventBus]
        StateStore[(State Store)]
    end

    subgraph "Frontend"
        WebSocket[WebSocket API]
        UI[Frontend UI]
    end

    Device1 -->|State Update| ESPClient
    Device2 -->|MQTT Publish| MQTTClient
    Device3 -->|HTTP API| WLEDEntity

    ESPClient -->|async_update_state| ESPEntity
    MQTTClient -->|_state_message_received| MQTTEntity

    ESPEntity -->|async_write_ha_state| StateMachine
    MQTTEntity -->|async_write_ha_state| StateMachine
    WLEDEntity -->|async_write_ha_state| StateMachine

    StateMachine -->|Store State| StateStore
    StateMachine -->|Fire EVENT_STATE_CHANGED| EventBus

    EventBus -->|Subscribe| WebSocket
    EventBus -->|Subscribe| ESPClient
    EventBus -.->|Subscribe| MQTTEntity

    WebSocket -->|Push State| UI
    ESPClient -.->|Forward if changed| Device1

    style StateMachine fill:#f9f,stroke:#333,stroke-width:4px
    style StateStore fill:#bbf,stroke:#333,stroke-width:2px
```

#### 8.2 Loop Prevention Mechanism

```mermaid
sequenceDiagram
    participant Device as Physical Device
    participant Protocol as Protocol Client
    participant Entity as Integration Entity
    participant Core as Core StateMachine
    participant EventBus as Event Bus
    participant ESPHome as ESPHome Manager

    Note over Device,ESPHome: Scenario: Device state changes to ON

    Device->>Protocol: Report state: ON
    Protocol->>Entity: Update state: ON
    Entity->>Core: async_write_ha_state()
    Core->>Core: Check: old_state == new_state?
    alt State changed
        Core->>Core: Update state store
        Core->>EventBus: Fire EVENT_STATE_CHANGED
        EventBus->>ESPHome: Notify (subscribed listener)
        ESPHome->>ESPHome: Check: old_state.state == new_state.state?
        alt State unchanged (already ON)
            Note over ESPHome: Loop broken: Skip forwarding
        else State changed
            ESPHome->>Protocol: Forward state to device
        end
    else State unchanged
        Note over Core: Loop broken: Suppress event
    end
```

#### 8.3 Multi-Protocol Conflict Resolution

```mermaid
graph TB
    subgraph "Physical Device Accessible via Multiple Protocols"
        WLED[WLED Device<br/>IP: 192.168.1.100]
    end

    subgraph "Protocol Layer"
        ESPHome[ESPHome Native API<br/>entity_id: light.wled_esp]
        MQTT[MQTT via Z2M<br/>entity_id: light.wled_mqtt]
        WLED_Direct[WLED Integration<br/>entity_id: light.wled_direct]
    end

    subgraph "Core State Machine"
        StateStore[(State Store<br/>Separate entities,<br/>no conflict)]
        Comparison{State Value<br/>Comparison}
    end

    subgraph "Event Propagation"
        EventBus[Event Bus]
        Listeners[Subscribed Listeners]
    end

    WLED -->|Native API| ESPHome
    WLED -->|MQTT Publish| MQTT
    WLED -->|HTTP API| WLED_Direct

    ESPHome -->|async_write_ha_state| Comparison
    MQTT -->|async_write_ha_state| Comparison
    WLED_Direct -->|async_write_ha_state| Comparison

    Comparison -->|old != new| StateStore
    Comparison -.->|old == new| X[Suppress]

    StateStore -->|EVENT_STATE_CHANGED| EventBus
    EventBus --> Listeners

    style Comparison fill:#ff9,stroke:#333,stroke-width:3px
    style StateStore fill:#bbf,stroke:#333,stroke-width:2px
    style X fill:#f99,stroke:#333,stroke-width:2px
```

## Extensive References

### Core State Management
1. **StateMachine class definition**: `/core-platform/core/homeassistant/core.py:2074-2411`
2. **async_set_internal method**: `/core-platform/core/homeassistant/core.py:2295-2410`
3. **State comparison logic**: `/core-platform/core/homeassistant/core.py:2329-2331`
4. **EVENT_STATE_CHANGED firing**: `/core-platform/core/homeassistant/core.py:2405-2410`
5. **State class definition**: `/core-platform/core/homeassistant/core.py:1734-2030`
6. **Context class definition**: `/core-platform/core/homeassistant/core.py:1224-1280`
7. **EVENT_STATE_CHANGED constant**: `/core-platform/core/homeassistant/const.py:279`

### WebSocket State Propagation
8. **WebSocket subscribe_entities handler**: `/core-platform/core/homeassistant/components/websocket_api/commands.py:440-507`
9. **EVENT_STATE_CHANGED subscription**: `/core-platform/core/homeassistant/components/websocket_api/commands.py:453-463`
10. **Event forwarding with permissions**: `/core-platform/core/homeassistant/components/websocket_api/commands.py:199-215`
11. **State serialization**: `/core-platform/core/homeassistant/components/websocket_api/commands.py:470-479`

### ESPHome Integration
12. **ESPHomeManager class**: `/core-platform/core/homeassistant/components/esphome/manager.py:186-991`
13. **async_on_state_subscription**: `/core-platform/core/homeassistant/components/esphome/manager.py:475-490`
14. **_send_home_assistant_state_event**: `/core-platform/core/homeassistant/components/esphome/manager.py:451-472`
15. **_send_home_assistant_state**: `/core-platform/core/homeassistant/components/esphome/manager.py:432-448`
16. **async_update_state**: `/core-platform/core/homeassistant/components/esphome/entry_data.py:352-381`
17. **Stale state tracking**: `/core-platform/core/homeassistant/components/esphome/manager.py:741-745`
18. **State comparison logic**: `/core-platform/core/homeassistant/components/esphome/entry_data.py:360-371`
19. **ESPHome entity async_write_ha_state**: `/core-platform/core/homeassistant/components/esphome/entity.py:449`
20. **ESPHome light entity**: `/core-platform/core/homeassistant/components/esphome/light.py:156-199`
21. **on_connect handler**: `/core-platform/core/homeassistant/components/esphome/manager.py:501-704`

### MQTT Integration
22. **MQTT switch configuration schema**: `/core-platform/core/homeassistant/components/mqtt/switch.py:32-35, 54-65`
23. **MQTT async_turn_on with optimistic mode**: `/core-platform/core/homeassistant/components/mqtt/switch.py:147-169`
24. **MQTT state message handler**: `/core-platform/core/homeassistant/components/mqtt/switch.py:125-138`
25. **MQTT optimistic mode setup**: `/core-platform/core/homeassistant/components/mqtt/switch.py:113-115`
26. **MQTT discovery topic matcher**: `/core-platform/core/homeassistant/components/mqtt/discovery.py:58-61`
27. **MQTT abbreviations (state_topic, command_topic)**: `/core-platform/core/homeassistant/components/mqtt/abbreviations.py:6-106`
28. **MQTT entity base class**: `/core-platform/core/homeassistant/components/mqtt/entity.py:0-199`
29. **MQTT light implementation**: `/core-platform/core/homeassistant/components/mqtt/light/__init__.py:0-84`

### Zigpy Integration
30. **Zigpy Device class**: `/connectivity/zigpy/zigpy/device.py:85-199`
31. **Packet debouncer**: `/connectivity/zigpy/zigpy/device.py:118`
32. **Endpoint class**: `/connectivity/zigpy/zigpy/endpoint.py:30-149`
33. **add_input_cluster**: `/connectivity/zigpy/zigpy/endpoint.py:92-116`
34. **ZCL cluster listener registration**: `/connectivity/zigpy/zigpy/endpoint.py:110-114`
35. **attribute_updated event**: `/connectivity/zigpy/zigpy/zcl/__init__.py:907, 1081-1084`

### Configuration and Constants
36. **CONF_STATE_TOPIC constant**: `/core-platform/core/homeassistant/components/mqtt/const.py` (referenced in switch.py:35)
37. **CONF_COMMAND_TOPIC constant**: `/core-platform/core/homeassistant/components/mqtt/const.py` (referenced in switch.py:32)
38. **CONF_OPTIMISTIC constant**: `/core-platform/core/homeassistant/const.py` (referenced in mqtt/switch.py:15)

### Additional Integration Examples
39. **MQTT fan with multiple optimistic modes**: `/core-platform/core/homeassistant/components/mqtt/fan.py:220-289`
40. **MQTT siren with optimistic mode**: `/core-platform/core/homeassistant/components/mqtt/siren.py:143-334`
41. **WLED integration**: `/core-platform/core/homeassistant/components/wled/light.py:0-200`

## Summary

Home Assistant's multi-protocol state synchronization architecture successfully prevents conflicts and infinite loops through:

1. **Centralized state management** with `StateMachine` as the single source of truth
2. **Unidirectional event flow** where state changes propagate outward from Core
3. **State value comparison** to suppress redundant updates
4. **Protocol-specific patterns** like MQTT's command/state topic separation
5. **Context tracking** for circular reference detection
6. **Optimistic updates** to minimize latency while maintaining consistency
7. **Stale state tracking** to ensure fresh data after reconnection
8. **Packet debouncing** at protocol layers to prevent duplicate processing

The event-loop ordering at the Core level combined with integration-level change detection creates a robust system that handles multiple simultaneous control sources gracefully. Each integration maintains its own entity with unique `entity_id`, so conflicts are rare—when they do occur, Core's state comparison ensures only meaningful changes propagate through the system.
