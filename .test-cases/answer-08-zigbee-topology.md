# Zigbee Network Topology Management Across Hardware Abstraction Layers

## Executive Summary

Zigbee network topology management in the Open Home Foundation ecosystem involves a sophisticated multi-layer architecture that abstracts radio-specific implementations through zigpy's common interface and integrates with Home Assistant's device registry. The system handles neighbor discovery, routing table management, and network visualization across multiple radio hardware implementations (TI CC2531/CC2652 via zigpy-znp, dresden elektronik ConBee/RaspBee via zigpy-deconz, Silicon Labs EZSP, XBee, ZiGate) while providing a unified topology view to Home Assistant's ZHA component.

**Key architectural components:**

1. **Radio-Specific Layer**: Each radio library (zigpy-znp, zigpy-deconz, zigpy-xbee, etc.) implements vendor-specific commands for topology discovery, but delegates the actual topology scanning logic to the shared zigpy core.

2. **Zigpy Abstraction Layer**: The `zigpy.topology.Topology` class provides a unified interface for network scanning, executing ZDO (Zigbee Device Object) commands `Mgmt_Lqi_req` (Link Quality Indicator) and `Mgmt_Rtg_req` (Routing Table) across all devices, collecting neighbor relationships and routing information regardless of coordinator hardware.

3. **ZHA Integration**: Home Assistant's ZHA component exposes topology scanning via WebSocket API (`zha/topology/update`) and maintains device relationships in the device registry, mapping zigpy devices to Home Assistant entities with proper parent-child relationships.

4. **Zigbee2MQTT Parallel Path**: Operating independently via MQTT, Zigbee2MQTT performs its own topology scans using the zigbee-herdsman library and publishes results to MQTT topics (`bridge/response/networkmap`) in multiple formats (raw, graphviz, plantuml), providing an alternative visualization mechanism.

**Topology change propagation:**
- Radio hardware detects device joins/leaves through ZDO callbacks
- Zigpy processes these events and triggers topology rescans
- Results are persisted to SQLite database (`zigbee.db`)
- ZHA receives updates via zigpy's listener pattern
- Device registry updates reflect changes in parent-child relationships
- MQTT integration publishes state changes for external consumers

**Coordination and conflict prevention:**
- ZHA and Zigbee2MQTT operate on **different serial ports** or use **different physical coordinators** - they cannot share the same hardware
- No device duplication occurs because they manage separate Zigbee networks
- Users must choose one solution per coordinator
- Both tools can exist in the same Home Assistant instance managing different networks
- Each maintains its own device database (ZHA in SQLite, Z2M in separate files)

The topology information flows from hardware-specific radio commands through zigpy's abstraction layer, gets stored in a persistent database, and surfaces in Home Assistant's device registry where entities maintain references to their parent devices, enabling proper hierarchical visualization and network management.

## Detailed Analysis

### 1. Radio-Specific Topology Discovery

#### 1.1 Zigpy-ZNP (Texas Instruments CC2531/CC2652)

The zigpy-znp library implements topology discovery for Texas Instruments Z-Stack coordinators through the ZNP (Zigbee Network Processor) protocol. Unlike the common misconception, zigpy-znp **does not implement custom topology scanning logic** - it relies entirely on zigpy's shared `Topology` class.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-znp/zigpy_znp/zigbee/application.py`

The ZNP application inherits from `zigpy.application.ControllerApplication` (line 55), which provides the topology scanner:

```python
class ControllerApplication(zigpy.application.ControllerApplication):
    SCHEMA = conf.CONFIG_SCHEMA
```

When ZHA triggers a topology scan, zigpy-znp's role is limited to:

1. **Device Communication**: Forwarding ZDO requests to the radio via the ZNP serial protocol (lines 69-90, `connect()` method sets up the ZNP API interface)

2. **ZDO Message Routing**: The `on_zdo_message()` callback (lines 395-456) processes incoming ZDO responses including `Mgmt_Lqi_rsp` and `Mgmt_Rtg_rsp`, forwarding them to zigpy's packet processing:

```python
async def on_zdo_message(self, msg: c.ZDO.MsgCbIncoming.Callback) -> None:
    """Global callback for all ZDO messages."""
    # ... validation code ...

    packet = zigpy.types.ZigbeePacket(
        src=zigpy.types.AddrModeAddress(
            addr_mode=zigpy.types.AddrMode.NWK,
            address=msg.Src,
        ),
        src_ep=ZDO_ENDPOINT,
        dst=dst,
        dst_ep=ZDO_ENDPOINT,
        tsn=msg.TSN,
        profile_id=ZDO_PROFILE,
        cluster_id=msg.ClusterId,
        data=t.SerializableBytes(t.uint8_t(msg.TSN).serialize() + msg.Data),
        # ...
    )

    self.packet_received(packet)  # Forward to zigpy core
```

**Reference**: Lines 395-456 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-znp/zigpy_znp/zigbee/application.py`

3. **Network State Management**: ZNP-specific behaviors like route discovery optimization (lines 843-863, `_discover_route()` method) and source routing (lines 696-1001, `send_packet()` method with relay support)

**Key ZNP-Specific Behaviors**:
- Z-Stack 1.2 and 3.0.2 on CC2531 has poor route discovery performance, so it's skipped on firmware < 3.30 (lines 850-853)
- Source routing support for explicit parent relay paths (line 741, `SourceRoute=relays`)
- Route status checking before ZDO requests (lines 905-922, `ExtRouteChk.Req`)

#### 1.2 Zigpy-deCONZ (dresden elektronik ConBee/RaspBee)

The zigpy-deconz implementation follows a similar pattern but includes hardware-specific optimizations for ConBee devices.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-deconz/zigpy_deconz/zigbee/application.py`

**ConBee-Specific Topology Features**:

1. **Neighbor Table Restoration** (lines 618-655, `restore_neighbours()` method): After network startup, ConBee devices restore direct children to the neighbor table to prevent communication failures:

```python
async def restore_neighbours(self) -> None:
    """Restore children."""
    coord = self.get_device(ieee=self.state.node_info.ieee)

    for neighbor in self.topology.neighbors[coord.ieee]:
        try:
            device = self.get_device(ieee=neighbor.ieee)
        except KeyError:
            continue

        descr = device.node_desc
        # Only restore end devices (battery-powered sensors)
        if (
            descr is None
            or descr.is_full_function_device
            or descr.is_receiver_on_when_idle
        ):
            continue

        LOGGER.debug("Restoring %s as direct child", device)

        try:
            await self._api.add_neighbour(
                nwk=device.nwk,
                ieee=device.ieee,
                mac_capability_flags=descr.mac_capability_flags,
            )
        except zigpy_deconz.exception.CommandError as ex:
            LOGGER.debug("Failed to add device to neighbor table: %s", ex)
```

**Reference**: Lines 618-655 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-deconz/zigpy_deconz/zigbee/application.py`

This restoration happens only on firmware >= protocol version 0x0107 for ConBee/ConBee II and >= 0x264D0900 for ConBee III (lines 135-139).

2. **Delayed Neighbor Scanning** (lines 656-660, `_delayed_neighbour_scan()` method): ConBee coordinators wait 1500 seconds (25 minutes) after startup before performing the initial topology scan to reduce network congestion:

```python
async def _delayed_neighbour_scan(self) -> None:
    """Scan coordinator's neighbours."""
    await asyncio.sleep(DELAY_NEIGHBOUR_SCAN_S)  # 1500 seconds
    coord = self.get_device(ieee=self.state.node_info.ieee)
    await self.topology.scan(devices=[coord])
```

**Reference**: Lines 656-660, constant DELAY_NEIGHBOUR_SCAN_S = 1500 at line 50 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-deconz/zigpy_deconz/zigbee/application.py`

#### 1.3 Common Radio Abstraction Pattern

All radio libraries (zigpy-znp, zigpy-deconz, zigpy-xbee, zigpy-zigate) follow the same pattern:

1. Inherit from `zigpy.application.ControllerApplication`
2. Implement radio-specific packet transmission (`send_packet()`)
3. Handle radio-specific callbacks and forward to `packet_received()`
4. Let zigpy core handle all topology scanning logic

**The actual topology discovery algorithm is implemented ONCE in zigpy and shared across all radio implementations.**

### 2. Zigpy's Unified Topology Abstraction

#### 2.1 Topology Class Architecture

The core topology management lives in `zigpy.topology.Topology` class, providing a hardware-agnostic interface for network scanning.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`

**Class Structure** (lines 38-56):
```python
class Topology(zigpy.util.ListenableMixin):
    """Topology scanner."""

    def __init__(self, app: zigpy.application.ControllerApplication) -> None:
        self._app: zigpy.application.ControllerApplication = app
        self._listeners: dict = {}
        self._scan_task: asyncio.Task | None = None
        self._scan_loop_task: asyncio.Task | None = None

        # Track devices that don't support scanning
        self._neighbors_unsupported: set[t.EUI64] = set()
        self._routes_unsupported: set[t.EUI64] = set()

        # Storage for scan results
        self.neighbors: dict[t.EUI64, list[zdo_t.Neighbor]] = collections.defaultdict(list)
        self.routes: dict[t.EUI64, list[zdo_t.Route]] = collections.defaultdict(list)
```

**Key Data Structures**:
- `neighbors`: Maps device IEEE addresses to lists of `Neighbor` descriptors
- `routes`: Maps device IEEE addresses to lists of `Route` entries
- `_neighbors_unsupported`, `_routes_unsupported`: Cache devices that don't respond to topology queries

#### 2.2 Neighbor Discovery Algorithm

The topology scanner uses the ZDO `Mgmt_Lqi_req` command to discover device neighbors. This is a standard Zigbee command defined in the ZDO specification.

**Reference**: Lines 126-140 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`

```python
async def _scan_neighbors(
    self, device: zigpy.device.Device
) -> list[zdo_t.Neighbor]:
    if device.ieee in self._neighbors_unsupported:
        return []

    LOGGER.debug("Scanning neighbors of %s", device)

    try:
        table = await self._scan_table(device.zdo.Mgmt_Lqi_req, "NeighborTableList")
    except ScanNotSupported:
        table = []
        self._neighbors_unsupported.add(device.ieee)

    return [n for n in table if n.ieee not in INVALID_NEIGHBOR_IEEES]
```

**Invalid Neighbor Filtering** (lines 32-35):
```python
INVALID_NEIGHBOR_IEEES = {
    t.EUI64.convert("00:00:00:00:00:00:00:00"),
    t.EUI64.convert("ff:ff:ff:ff:ff:ff:ff:ff"),
}
```

Some devices (notably Xiaomi sensors) report invalid IEEE addresses like all zeros or all FFs. These are filtered out to prevent database corruption.

#### 2.3 Routing Table Discovery

The `Mgmt_Rtg_req` command retrieves the routing table from each router device, showing which devices are reachable through which next-hop addresses.

**Reference**: Lines 142-154 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`

```python
async def _scan_routes(self, device: zigpy.device.Device) -> list[zdo_t.Route]:
    if device.ieee in self._routes_unsupported:
        return []

    LOGGER.debug("Scanning routing table of %s", device)

    try:
        table = await self._scan_table(device.zdo.Mgmt_Rtg_req, "RoutingTableList")
    except ScanNotSupported:
        table = []
        self._routes_unsupported.add(device.ieee)

    return table
```

**Table Scanning Implementation** (lines 98-124):
The generic table scanner handles pagination for devices with large neighbor/routing tables:

```python
async def _scan_table(
    self, scan_request: typing.Callable, entries_attr: str
) -> list[typing.Any]:
    """Scan a device table by sending ZDO requests."""

    index = 0
    table = []

    while True:
        status, rsp = await RETRY_SLOW(scan_request)(index)

        if status != zdo_t.Status.SUCCESS:
            raise ScanNotSupported

        entries = getattr(rsp, entries_attr)

        table.extend(entries)
        index += len(entries)

        # Sleep between requests to avoid overwhelming device
        await asyncio.sleep(random.uniform(*REQUEST_DELAY))  # 1.0-1.5 seconds

        if index >= rsp.Entries or not entries:
            break

    return table
```

**Rate Limiting** (line 19): `REQUEST_DELAY = (1.0, 1.5)` - Random 1-1.5 second delays between requests prevent network congestion.

**Retry Logic** (line 25): `RETRY_SLOW = zigpy.util.retryable_request(tries=3, delay=1)` - Failed requests retry 3 times with 1-second delays.

#### 2.4 Full Network Scan

The main scan orchestrates topology discovery across all routers and coordinators in the network.

**Reference**: Lines 156-221 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`

```python
async def _scan(
    self, devices: typing.Iterable[zigpy.device.Device] | None = None
) -> None:
    """Scan topology."""

    if devices is None:
        # Scan all devices
        devices = list(self._app.devices.values())

    for index, device in enumerate(devices):
        LOGGER.debug(
            "Scanning topology (%d/%d) of %s", index + 1, len(devices), device
        )

        # Only scan routers and coordinators
        if device.node_desc is None or not (
            device.node_desc.is_router or device.node_desc.is_coordinator
        ):
            continue

        # Skip devices that don't support any scanning
        if (
            device.ieee in self._neighbors_unsupported
            and device.ieee in self._routes_unsupported
        ):
            continue

        # Skip coordinator if configured
        if (
            self._app.config[zigpy.config.CONF_TOPO_SKIP_COORDINATOR]
            and device is self._app._device
        ):
            continue

        try:
            self.neighbors[device.ieee] = await self._scan_neighbors(device)
        except Exception as e:
            LOGGER.debug("Failed to scan neighbors of %s", device, exc_info=e)
        else:
            LOGGER.debug(
                "Scanned neighbors of %s: %s", device, self.neighbors[device.ieee]
            )

        # Emit neighbor update event
        self.listener_event(
            "neighbors_updated", device.ieee, self.neighbors[device.ieee]
        )

        try:
            # Filter out inactive routes
            routes = await self._scan_routes(device)
            self.routes[device.ieee] = [
                route
                for route in routes
                if route.RouteStatus != zdo_t.RouteStatus.Inactive
            ]
        except Exception as e:
            LOGGER.debug("Failed to scan routes of %s", device, exc_info=e)
        else:
            LOGGER.debug(
                "Scanned routes of %s: %s", device, self.routes[device.ieee]
            )

        # Emit route update event
        self.listener_event("routes_updated", device.ieee, self.routes[device.ieee])

    LOGGER.debug("Finished scanning neighbors for all devices")
    await self._find_unknown_devices(neighbors=self.neighbors, routes=self.routes)
```

**End Device Exclusion** (lines 170-174): End devices (battery-powered sensors) are skipped because they don't maintain neighbor tables or routing information.

**Coordinator Scan Optional** (lines 184-188): Some coordinators have issues with loopback scans, so the config option `CONF_TOPO_SKIP_COORDINATOR` allows skipping them.

**Listener Events** (lines 199-201, 218): After each device scan, events are emitted to notify listeners (like the database persistence layer) of topology updates.

#### 2.5 Unknown Device Discovery

After scanning, zigpy analyzes the topology to find devices referenced in neighbor/routing tables but not yet in the device database.

**Reference**: Lines 223-254 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`

```python
async def _find_unknown_devices(
    self,
    *,
    neighbors: dict[t.EUI64, list[zdo_t.Neighbor]],
    routes: dict[t.EUI64, list[zdo_t.Route]],
) -> None:
    """Discover unknown devices discovered during topology scanning"""
    unknown_nwks = set()

    # Check neighbors for unknown devices
    for neighbor in itertools.chain.from_iterable(neighbors.values()):
        try:
            self._app.get_device(nwk=neighbor.nwk)
        except KeyError:
            unknown_nwks.add(neighbor.nwk)

    # Check routes for unknown devices
    for route in itertools.chain.from_iterable(routes.values()):
        if route.RouteStatus != zdo_t.RouteStatus.Active:
            continue

        for nwk in (route.DstNWK, route.NextHop):
            try:
                self._app.get_device(nwk=nwk)
            except KeyError:
                unknown_nwks.add(nwk)

    # Try to discover each unknown device
    for nwk in unknown_nwks:
        LOGGER.debug("Found unknown device nwk=%s", nwk)
        await self._app._discover_unknown_device(nwk)
        await asyncio.sleep(random.uniform(*REQUEST_DELAY))
```

This mechanism allows zigpy to automatically discover devices that joined the network but haven't been fully initialized yet.

#### 2.6 Periodic Scanning

The topology scanner supports automatic periodic rescans to keep topology data fresh.

**Reference**: Lines 57-85 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`

```python
def start_periodic_scans(self, period: float) -> None:
    self.stop_periodic_scans()
    self._scan_loop_task = asyncio.create_task(self._scan_loop(period))

def stop_periodic_scans(self) -> None:
    if self._scan_loop_task is not None:
        self._scan_loop_task.cancel()

async def _scan_loop(self, period: float) -> None:
    """Delay scan by creating a task."""

    while True:
        await asyncio.sleep(period)

        # Don't run a scheduled scan if a scan is already running
        if self._scan_task is not None and not self._scan_task.done():
            continue

        LOGGER.debug("Starting scheduled neighbor scan")

        try:
            await self.scan()
        except asyncio.CancelledError:
            LOGGER.debug("Topology scan cancelled")
        except (Exception, asyncio.CancelledError):
            LOGGER.debug("Topology scan failed", exc_info=True)
```

Configuration in zigpy application (lines 263-267 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/application.py`):

```python
if self.config[conf.CONF_TOPO_SCAN_ENABLED]:
    # Config specifies the period in minutes, not seconds
    self.topology.start_periodic_scans(
        period=(60 * self.config[zigpy.config.CONF_TOPO_SCAN_PERIOD])
    )
```

Default scan period is typically 15-30 minutes, configurable via zigpy's configuration system.

#### 2.7 ZDO Type Definitions

Zigpy defines structured data types for neighbor and route information based on the Zigbee specification.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/zdo/types.py`

**Neighbor Descriptor** (lines 286-310):
```python
class Neighbor(t.Struct):
    """Neighbor Descriptor"""

    PermitJoins = _NeighborEnums.PermitJoins
    DeviceType = _NeighborEnums.DeviceType
    RxOnWhenIdle = _NeighborEnums.RxOnWhenIdle
    Relationship = _NeighborEnums.Relationship

    # Extended PAN ID
    ext_pan_id: t.ExtendedPanId
    # IEEE Address
    ieee: t.EUI64
    # Network Address
    nwk: t.NWK
    # Device type (coordinator, router, end device)
    device_type: _NeighborEnums.DeviceType
    # Receiver on when idle flag
    rx_on_when_idle: _NeighborEnums.RxOnWhenIdle
    # Relationship (parent, child, sibling, etc.)
    relationship: _NeighborEnums.Relationship
    # Reserved field
    reserved1: t.uint2_t
    # Permit joining flag
    permit_joining: _NeighborEnums.PermitJoins
    # Reserved field
    reserved2: t.uint6_t
    # Depth in the network
    depth: t.uint8_t
    # Link quality indicator (0-255)
    lqi: t.uint8_t
```

**Route Descriptor** (lines 346-363):
```python
class Route(t.Struct):
    """Route Descriptor"""

    RouteStatus: RouteStatus

    # Destination network address
    DstNWK: t.NWK
    # Route status (active, inactive, etc.)
    RouteStatus: RouteStatus
    # Memory constrained flag
    MemoryConstrained: t.uint1_t
    # Many-to-one flag
    ManyToOne: t.uint1_t
    # Route record required flag
    RouteRecordRequired: t.uint1_t
    # Reserved field
    Reserved: t.uint5_t
    # Next hop network address
    NextHop: t.NWK
```

**Mgmt_Lqi_rsp Structure** (lines 325-330):
```python
class Neighbors(t.Struct):
    """Mgmt_Lqi_rsp"""

    Entries: t.uint8_t  # Total number of entries
    StartIndex: t.uint8_t  # Starting index
    NeighborTableList: t.LVList[Neighbor]  # List of neighbors
```

**Mgmt_Rtg_rsp Structure** (lines 366-369):
```python
class Routes(t.Struct):
    Entries: t.uint8_t
    StartIndex: t.uint8_t
    RoutingTableList: t.LVList[Route]
```

These structures are automatically serialized/deserialized by zigpy's type system when sending/receiving ZDO commands.

### 3. Topology Persistence and Database Integration

#### 3.1 Database Listener Pattern

Zigpy uses a listener pattern to persist topology data to SQLite. The `PersistingListener` class subscribes to topology events and updates the database.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/appdb.py`

**Listener Registration** (lines 134-137 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/application.py`):
```python
def _add_db_listeners(self):
    if self._dblistener is None:
        return

    self.add_listener(self._dblistener)
    self.groups.add_listener(self._dblistener)
    self.backups.add_listener(self._dblistener)
    self.topology.add_listener(self._dblistener)  # Subscribe to topology events
```

#### 3.2 Neighbor Table Persistence

When topology scan completes, the `neighbors_updated` event triggers database updates.

**Reference**: Lines 362-376 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/appdb.py`

```python
def neighbors_updated(self, ieee: t.EUI64, neighbors: list[zdo_t.Neighbor]) -> None:
    """Neighbor update from Mgmt_Lqi_req."""
    self.enqueue("_neighbors_updated", ieee, neighbors)

async def _neighbors_updated(
    self, ieee: t.EUI64, neighbors: list[zdo_t.Neighbor]
) -> None:
    await self.execute(f"DELETE FROM neighbors{DB_V} WHERE device_ieee = ?", [ieee])

    rows = [(ieee, *neighbor.as_tuple()) for neighbor in neighbors]

    await self.executemany(
        f"INSERT INTO neighbors{DB_V} VALUES (?,?,?,?,?,?,?,?,?,?,?,?)", rows
    )
```

**Database Schema**: The neighbors table stores 12 columns:
1. device_ieee (device being scanned)
2. ext_pan_id (neighbor's extended PAN ID)
3. ieee (neighbor's IEEE address)
4. nwk (neighbor's network address)
5. device_type (coordinator/router/end device)
6. rx_on_when_idle (always listening?)
7. relationship (parent/child/sibling)
8. reserved1
9. permit_joining
10. reserved2
11. depth (hops from coordinator)
12. lqi (link quality 0-255)

#### 3.3 Routing Table Persistence

Similar pattern for routing table updates.

**Reference**: Lines 378-389 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/appdb.py`

```python
def routes_updated(self, ieee: t.EUI64, routes: list[zdo_t.Route]) -> None:
    """Route update from Mgmt_Rtg_req."""
    self.enqueue("_routes_updated", ieee, routes)

async def _routes_updated(self, ieee: t.EUI64, routes: list[zdo_t.Route]) -> None:
    await self.execute(f"DELETE FROM routes{DB_V} WHERE device_ieee = ?", [ieee])

    rows = [(ieee, *route.as_tuple()) for route in routes]

    await self.executemany(
        f"INSERT INTO routes{DB_V} VALUES (?,?,?,?,?,?,?,?)", rows
    )
```

**Database Schema**: The routes table stores 8 columns:
1. device_ieee (device being scanned)
2. DstNWK (destination network address)
3. RouteStatus (active/inactive/etc)
4. MemoryConstrained
5. ManyToOne
6. RouteRecordRequired
7. Reserved
8. NextHop (next hop network address)

#### 3.4 Database Loading on Startup

When zigpy initializes, it loads topology data from the database to restore the network map.

**Reference**: Lines 843-853 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/appdb.py`

```python
async def _load_neighbors(self) -> None:
    async with self.execute(f"SELECT * FROM neighbors{DB_V}") as cursor:
        async for (ieee, *fields) in cursor:
            neighbor = zdo_t.Neighbor(*fields)
            self._application.topology.neighbors[ieee].append(neighbor)

async def _load_routes(self) -> None:
    async with self.execute(f"SELECT * FROM routes{DB_V}") as cursor:
        async for (ieee, *fields) in cursor:
            route = zdo_t.Route(*fields)
            self._application.topology.routes[ieee].append(route)
```

Called during database initialization (lines 692-693):
```python
await self._load_neighbors()
await self._load_routes()
```

This allows ZHA to immediately have topology information available after Home Assistant restart without needing to rescan the entire network.

#### 3.5 Database Schema Evolution

The topology tables have evolved through multiple schema versions to support new features and fix bugs.

**References**: Lines 1025-1277 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/appdb.py`

**Version 4** (line 1025): Expanded neighbor table columns
**Version 11** (line 1221): Added routes table
**Version 13** (current): Latest schema version

Schema migrations ensure existing installations smoothly upgrade without losing topology data.

### 4. ZHA Component Integration

#### 4.1 ZHA Initialization and Device Registry

When ZHA sets up, it integrates zigpy's device information with Home Assistant's device registry, creating bidirectional mappings.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/__init__.py`

**Device Registry Setup** (lines 231-239):
```python
device_registry.async_get_or_create(
    config_entry_id=config_entry.entry_id,
    connections={(dr.CONNECTION_ZIGBEE, str(zha_gateway.state.node_info.ieee))},
    identifiers={(DOMAIN, str(zha_gateway.state.node_info.ieee))},
    name="Zigbee Coordinator",
    manufacturer=manufacturer,
    model=model,
    sw_version=zha_gateway.state.node_info.version,
)
```

This creates the coordinator device in Home Assistant's device registry with:
- Connection type: `CONNECTION_ZIGBEE` with IEEE address
- Identifier: Domain (zha) + IEEE address
- Device information: manufacturer, model, software version

**Device Trigger Cache** (lines 160-177): ZHA pre-loads device automation triggers by scanning all zigpy devices:

```python
device_registry = dr.async_get(hass)
radio_mgr = ZhaRadioManager.from_config_entry(hass, config_entry)

async with radio_mgr.create_zigpy_app(connect=False) as app:
    for dev in app.devices.values():
        dev_entry = device_registry.async_get_device(
            identifiers={(DOMAIN, str(dev.ieee))},
            connections={(dr.CONNECTION_ZIGBEE, str(dev.ieee))},
        )

        if dev_entry is None:
            continue

        zha_lib_data.device_trigger_cache[dev_entry.id] = (
            str(dev.ieee),
            get_device_automation_triggers(dev),
        )
    ha_zha_data.device_trigger_cache = zha_lib_data.device_trigger_cache
```

This creates a mapping from Home Assistant device IDs to zigpy device IEEE addresses and their available automation triggers.

#### 4.2 ZHA Entity Device Info

ZHA entities reference their parent devices using Home Assistant's device info system.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/entity.py`

**Entity Device Link** (line 22):
```python
from homeassistant.helpers.device_registry import CONNECTION_ZIGBEE, DeviceInfo
```

ZHA entities use `DeviceInfo` to declare their parent device relationship:
```python
_attr_device_info = DeviceInfo(
    connections={(CONNECTION_ZIGBEE, str(device.ieee))},
    identifiers={(DOMAIN, str(device.ieee))},
    name=device.name,
    manufacturer=device.manufacturer,
    model=device.model,
)
```

This links entities to their parent devices in the UI, showing the device card with all its entities grouped together.

#### 4.3 Device Relationship Management

ZHA's helper classes manage device relationships and expose them to Home Assistant.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/helpers.py`

**Device Registry Updates** (lines 835-851):
```python
device_registry = dr.async_get(self.hass)
device_registry_device = device_registry.async_get_or_create(
    config_entry_id=self.gateway_proxy.config_entry.entry_id,
    connections={(CONNECTION_ZIGBEE, str(zha_device.ieee))},
    identifiers={(DOMAIN, str(zha_device.ieee))},
    # Device information
)

zha_device_proxy.device_id = device_registry_device.id

# Update via_device to show parent-child relationships
device_registry.async_update_device(
    device_registry_device.id,
    via_device=(DOMAIN, str(self.gateway_proxy.gateway.state.node_info.ieee)),
)
```

The `via_device` parameter creates a parent-child relationship in Home Assistant's device registry, showing which devices are connected through the coordinator.

**Device Removal** (lines 969-972): When devices leave the network:
```python
device_registry = dr.async_get(self.hass)
reg_device = device_registry.async_get(device.device_id)
if reg_device:
    device_registry.async_remove_device(reg_device.id)
```

#### 4.4 WebSocket API for Topology

ZHA exposes topology scanning through Home Assistant's WebSocket API, allowing the frontend to trigger scans.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/websocket_api.py`

**Topology Update Command** (lines 662-671):
```python
@websocket_api.require_admin
@websocket_api.websocket_command(
    {
        vol.Required(TYPE): "zha/topology/update",
    }
)
@websocket_api.async_response
async def websocket_update_topology(
    hass: HomeAssistant, connection: ActiveConnection, msg: dict[str, Any]
) -> None:
    """Update the ZHA network topology."""
    zha_gateway = get_zha_gateway(hass)
    hass.async_create_task(zha_gateway.application_controller.topology.scan())
    connection.send_result(msg[ID])
```

**WebSocket Registration** (line 1584):
```python
websocket_api.async_register_command(hass, websocket_update_topology)
```

The frontend can send a WebSocket message to trigger a full network topology scan:
```json
{
  "id": 1,
  "type": "zha/topology/update"
}
```

This immediately starts an asynchronous topology scan across all devices, with results stored in the database and available for visualization.

#### 4.5 ZHA Network Visualization

The ZHA frontend uses the topology data to render interactive network maps showing device relationships and link quality.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/frontend/frontend/src/panels/config/integrations/integration-panels/zha/zha-network-visualization-page.ts`

The visualization page fetches topology data via WebSocket and renders it using d3.js or similar graphing libraries, showing:
- Nodes: Devices colored by type (coordinator, router, end device)
- Edges: Links between devices with LQI values
- Parent-child relationships from device registry
- Route information for multi-hop paths

### 5. Zigbee2MQTT Topology Management

Zigbee2MQTT operates completely independently of ZHA, using its own topology scanning and MQTT publishing system.

#### 5.1 Network Map Extension

Zigbee2MQTT's `NetworkMap` extension handles topology scanning and visualization.

**Reference**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/external-collab/zigbee2mqtt/lib/extension/networkMap.ts`

**MQTT Topic** (line 17):
```typescript
#topic = `${settings.get().mqtt.base_topic}/bridge/request/networkmap`;
```

Default: `zigbee2mqtt/bridge/request/networkmap`

**Supported Formats** (line 11):
```typescript
const SUPPORTED_FORMATS = ["raw", "graphviz", "plantuml"];
```

Users can request topology in different formats for different visualization tools.

#### 5.2 Network Scanning Implementation

Zigbee2MQTT scans the network using zigbee-herdsman (the underlying Zigbee library).

**Reference**: Lines 187-329 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/external-collab/zigbee2mqtt/lib/extension/networkMap.ts`

```typescript
async networkScan(includeRoutes: boolean): Promise<Zigbee2MQTTNetworkMap> {
    logger.info(`Starting network scan (includeRoutes '${includeRoutes}')`);
    const lqis = new Map<Device, LQITableEntry[]>();
    const routingTables = new Map<Device, RoutingTableEntry[]>();
    const failed = new Map<Device, string[]>();

    // Retry logic for congested networks
    const requestWithRetry = async <T>(request: () => Promise<T>): Promise<T> => {
        try {
            return await request();
        } catch {
            // Network congested, sleep 5 seconds
            await utils.sleep(5);
            return await request();
        }
    };

    // Scan routers and coordinators only
    for (const device of this.zigbee.devicesIterator(
        (d) => d.type !== "GreenPower" && d.type !== "EndDevice"
    )) {
        if (device.options.disabled) {
            continue;
        }

        const deviceFailures: string[] = [];
        failed.set(device, deviceFailures);
        await utils.sleep(1); // 1 second between scans

        // LQI scan
        try {
            const result = await requestWithRetry<LQITableEntry[]>(
                async () => await device.zh.lqi()
            );
            lqis.set(device, result);
            logger.debug(`LQI succeeded for '${device.name}'`);
        } catch (error) {
            deviceFailures.push("lqi");
            logger.error(`Failed to execute LQI for '${device.name}'`);
        }

        // Routing table scan (optional)
        if (includeRoutes) {
            try {
                const result = await requestWithRetry<RoutingTableEntry[]>(
                    async () => await device.zh.routingTable()
                );
                routingTables.set(device, result);
                logger.debug(`Routing table succeeded for '${device.name}'`);
            } catch (error) {
                deviceFailures.push("routingTable");
                logger.error(`Failed to execute routing table for '${device.name}'`);
            }
        }
    }

    logger.info("Network scan finished");

    // Build topology structure
    const topology: Zigbee2MQTTNetworkMap = {nodes: [], links: []};

    // ... (node and link building code)

    return topology;
}
```

**Key Differences from Zigpy**:
1. **JavaScript/TypeScript**: Zigbee2MQTT is written in Node.js, not Python
2. **Zigbee-herdsman**: Uses different underlying library than zigpy
3. **MQTT-first**: Results published to MQTT topics instead of stored in SQLite
4. **Visualization-focused**: Generates graphviz/plantuml output for immediate visualization

#### 5.3 Topology Data Structure

Zigbee2MQTT builds a comprehensive topology structure including device metadata.

**Reference**: Lines 240-326 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/external-collab/zigbee2mqtt/lib/extension/networkMap.ts`

```typescript
// Add nodes
for (const device of this.zigbee.devicesIterator((d) => d.type !== "GreenPower")) {
    if (device.options.disabled) {
        continue;
    }

    const definition = device.definition
        ? {
              model: device.definition.model,
              vendor: device.definition.vendor,
              description: device.definition.description,
              supports: Array.from(
                  new Set(
                      device.exposes().map((e) => {
                          return e.name ?? `${e.type} (${e.features?.map((f) => f.name).join(", ")})`;
                      }),
                  ),
              ).join(", "),
          }
        : undefined;

    topology.nodes.push({
        ieeeAddr: device.ieeeAddr,
        friendlyName: device.name,
        type: device.zh.type,
        networkAddress: device.zh.networkAddress,
        manufacturerName: device.zh.manufacturerName,
        modelID: device.zh.modelID,
        failed: failed.get(device),
        lastSeen: device.zh.lastSeen,
        definition,
    });
}

// Add links
for (const [device, table] of lqis) {
    for (const neighbor of table) {
        if (neighbor.relationship > 3) {
            // Relationship is not active, skip it
            continue;
        }

        let neighborEui64 = neighbor.eui64;

        // Handle Xiaomi devices returning 0x00 as neighbor IEEE
        if (neighborEui64 === "0x0000000000000000") {
            const neighborDevice = this.zigbee.deviceByNetworkAddress(neighbor.nwkAddress);
            if (neighborDevice) {
                neighborEui64 = neighborDevice.ieeeAddr as Eui64;
            }
        }

        const link: Zigbee2MQTTNetworkMap["links"][number] = {
            source: {ieeeAddr: neighborEui64, networkAddress: neighbor.nwkAddress},
            target: {ieeeAddr: device.ieeeAddr, networkAddress: device.zh.networkAddress},
            deviceType: neighbor.deviceType,
            rxOnWhenIdle: neighbor.rxOnWhenIdle,
            relationship: neighbor.relationship,
            permitJoining: neighbor.permitJoining,
            depth: neighbor.depth,
            lqi: neighbor.lqi,
            routes: [],
            // deprecated fields for backwards compatibility
            sourceIeeeAddr: neighborEui64,
            targetIeeeAddr: device.ieeeAddr,
            sourceNwkAddr: neighbor.nwkAddress,
            linkquality: neighbor.lqi,
        };

        const routingTable = routingTables.get(device);

        // Add routing information
        if (routingTable) {
            for (const entry of routingTable) {
                if (entry.nextHopAddress === neighbor.nwkAddress) {
                    link.routes.push(entry);
                }
            }
        }

        topology.links.push(link);
    }
}
```

#### 5.4 Graphviz Visualization

Zigbee2MQTT generates Graphviz DOT format for network visualization tools.

**Reference**: Lines 65-132 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/external-collab/zigbee2mqtt/lib/extension/networkMap.ts`

```typescript
graphviz(topology: Zigbee2MQTTNetworkMap): string {
    const colors = settings.get().map_options.graphviz.colors;

    let text = "digraph G {\nnode[shape=record];\n";
    let style = "";

    for (const node of topology.nodes) {
        const labels = [];

        // Add friendly name
        labels.push(`${node.friendlyName}`);

        // Add IEEE address and network address
        labels.push(
            `${node.ieeeAddr} (${utils.toNetworkAddressHex(node.networkAddress)})` +
            `${node.failed?.length ? `failed: ${node.failed.join(",")}` : ""}`
        );

        // Add device model
        if (node.type !== "Coordinator") {
            labels.push(
                `${node.definition?.vendor} ${node.definition?.description} ` +
                `(${node.definition?.model})`
            );
        }

        // Add last seen timestamp
        let lastSeen = "unknown";
        const date = node.type === "Coordinator" ? Date.now() : node.lastSeen;
        if (date) {
            lastSeen = utils.formatDate(date, "relative") as string;
        }
        labels.push(lastSeen);

        // Style based on device type
        if (node.type === "Coordinator") {
            style = `style="bold, filled", fillcolor="${colors.fill.coordinator}", ` +
                   `fontcolor="${colors.font.coordinator}"`;
        } else if (node.type === "Router") {
            style = `style="rounded, filled", fillcolor="${colors.fill.router}", ` +
                   `fontcolor="${colors.font.router}"`;
        } else {
            style = `style="rounded, dashed, filled", fillcolor="${colors.fill.enddevice}", ` +
                   `fontcolor="${colors.font.enddevice}"`;
        }

        // Add node to graph
        text += `  "${node.ieeeAddr}" [${style}, label="{${labels.join("|")}}"];\n`;

        // Add edges with link quality
        for (const link of topology.links) {
            if (link.source.ieeeAddr === node.ieeeAddr) {
                const lineStyle = node.type === "EndDevice"
                    ? "penwidth=1, "
                    : !link.routes.length
                        ? "penwidth=0.5, "
                        : "penwidth=2, ";
                const lineWeight = !link.routes.length
                    ? `weight=0, color="${colors.line.inactive}", `
                    : `weight=1, color="${colors.line.active}", `;
                const textRoutes = link.routes.map((r) =>
                    utils.toNetworkAddressHex(r.destinationAddress)
                );
                const lineLabels = !link.routes.length
                    ? `label="${link.linkquality}"`
                    : `label="${link.linkquality} (routes: ${textRoutes.join(",")})"`;
                text += `  "${node.ieeeAddr}" -> "${link.target.ieeeAddr}"`;
                text += ` [${lineStyle}${lineWeight}${lineLabels}]\n`;
            }
        }
    }

    text += "}";

    return text.replace(/\0/g, "");
}
```

This generates DOT graph notation that can be rendered by Graphviz tools like `dot`, `neato`, etc.

#### 5.5 MQTT Publication

Zigbee2MQTT publishes topology results to MQTT for consumption by Home Assistant and other systems.

**Reference**: Lines 24-58 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/external-collab/zigbee2mqtt/lib/extension/networkMap.ts`

```typescript
@bind async onMQTTMessage(data: eventdata.MQTTMessage): Promise<void> {
    if (data.topic === this.#topic) {
        const message = utils.parseJSON(data.message, data.message) as
            Zigbee2MQTTAPI["bridge/request/networkmap"];

        try {
            const type = typeof message === "object" ? message.type : message;

            if (!SUPPORTED_FORMATS.includes(type)) {
                throw new Error(
                    `Type '${type}' not supported, allowed are: ${SUPPORTED_FORMATS.join(",")}`
                );
            }

            const routes = typeof message === "object" && message.routes;
            const topology = await this.networkScan(routes);
            let responseData: Zigbee2MQTTAPI["bridge/response/networkmap"];

            switch (type) {
                case "raw": {
                    responseData = {type, routes, value: this.raw(topology)};
                    break;
                }
                case "graphviz": {
                    responseData = {type, routes, value: this.graphviz(topology)};
                    break;
                }
                case "plantuml": {
                    responseData = {type, routes, value: this.plantuml(topology)};
                    break;
                }
            }

            await this.mqtt.publish(
                "bridge/response/networkmap",
                stringify(utils.getResponse(message, responseData))
            );
        } catch (error) {
            await this.mqtt.publish(
                "bridge/response/networkmap",
                stringify(utils.getResponse(message, {}, (error as Error).message))
            );
        }
    }
}
```

**MQTT Message Flow**:
1. User/frontend publishes to `zigbee2mqtt/bridge/request/networkmap` with `{"type": "graphviz"}`
2. Zigbee2MQTT scans the network (30-120 seconds depending on network size)
3. Results published to `zigbee2mqtt/bridge/response/networkmap` with graph data
4. Home Assistant or other MQTT clients receive and visualize the data

### 6. Topology Change Propagation

#### 6.1 Device Join Events

When a device joins the Zigbee network, multiple layers detect and process the event.

**Radio Layer** - ZNP Example (lines 475-512 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-znp/zigpy_znp/zigbee/application.py`):

```python
def on_zdo_tc_device_join(self, msg: c.ZDO.TCDevInd.Callback) -> None:
    """ZDO trust center device join callback."""

    LOGGER.info("TC device join: %s", msg)

    # Perform route discovery when a device joins
    self.create_task(self._discover_route(msg.SrcNwk))

    if msg.SrcIEEE in self._join_announce_tasks:
        self._join_announce_tasks.pop(msg.SrcIEEE).cancel()

    # If the device already exists, immediately trigger a join to update its NWK
    try:
        self.get_device(ieee=msg.SrcIEEE)
    except KeyError:
        pass
    else:
        self.handle_join(
            nwk=msg.SrcNwk,
            ieee=msg.SrcIEEE,
            parent_nwk=msg.ParentNwk,
        )
        return

    # Wait for device announcement before initializing
    self._join_announce_tasks[msg.SrcIEEE] = asyncio.get_running_loop().call_later(
        DEVICE_JOIN_MAX_DELAY,
        lambda: self.handle_join(
            nwk=msg.SrcNwk,
            ieee=msg.SrcIEEE,
            parent_nwk=msg.ParentNwk,
        ),
    )
```

The `handle_join()` method comes from the base `ControllerApplication` class and triggers device initialization, which includes topology scanning.

#### 6.2 Device Leave Events

Device removal similarly propagates through the stack.

**Reference**: Lines 514-516 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-znp/zigpy_znp/zigbee/application.py`

```python
def on_zdo_device_leave(self, msg: c.ZDO.LeaveInd.Callback) -> None:
    LOGGER.info("ZDO device left: %s", msg)
    self.handle_leave(nwk=msg.NWK, ieee=msg.IEEE)
```

The `handle_leave()` method removes the device from zigpy's device dictionary and triggers database cleanup, which cascades to removing neighbor and route entries.

#### 6.3 Topology Rescan Triggers

Several events trigger topology rescans:

1. **Periodic Timer**: Configured scan interval (typically 15-30 minutes)
2. **Manual Request**: WebSocket API call from ZHA frontend
3. **Device Join**: New devices trigger localized scans
4. **Network Changes**: Channel changes, coordinator restarts

**Configuration** (lines 263-267 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/application.py`):

```python
if self.config[conf.CONF_TOPO_SCAN_ENABLED]:
    # Config specifies the period in minutes, not seconds
    self.topology.start_periodic_scans(
        period=(60 * self.config[zigpy.config.CONF_TOPO_SCAN_PERIOD])
    )
```

#### 6.4 Database Update Flow

When topology changes are detected, updates flow through the listener pattern:

```mermaid
graph TB
    A[Device Scan] --> B[Topology.neighbors_updated event]
    B --> C[PersistingListener.neighbors_updated]
    C --> D[Database DELETE old entries]
    D --> E[Database INSERT new entries]
    E --> F[zigbee.db updated]

    A --> G[Topology.routes_updated event]
    G --> H[PersistingListener.routes_updated]
    H --> I[Database DELETE old routes]
    I --> J[Database INSERT new routes]
    J --> F
```

This ensures the SQLite database always reflects the current network topology, allowing ZHA to visualize relationships even after Home Assistant restarts.

#### 6.5 ZHA Device Registry Updates

When devices join/leave, ZHA updates Home Assistant's device registry to reflect the changes.

**Device Addition** (lines 835-851 in `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/helpers.py`):

```python
device_registry = dr.async_get(self.hass)
device_registry_device = device_registry.async_get_or_create(
    config_entry_id=self.gateway_proxy.config_entry.entry_id,
    connections={(CONNECTION_ZIGBEE, str(zha_device.ieee))},
    identifiers={(DOMAIN, str(zha_device.ieee))},
    # ... device info ...
)

zha_device_proxy.device_id = device_registry_device.id

# Set parent device relationship
device_registry.async_update_device(
    device_registry_device.id,
    via_device=(DOMAIN, str(self.gateway_proxy.gateway.state.node_info.ieee)),
)
```

**Device Removal** (lines 969-972):

```python
device_registry = dr.async_get(self.hass)
reg_device = device_registry.async_get(device.device_id)
if reg_device:
    device_registry.async_remove_device(reg_device.id)
```

These updates trigger UI refreshes in Home Assistant's device and entity dashboards.

### 7. Coordination Between ZHA and Zigbee2MQTT

#### 7.1 Architectural Independence

**ZHA and Zigbee2MQTT are mutually exclusive per coordinator** - they cannot share the same Zigbee radio hardware. This prevents device duplication at the hardware level.

**Why They Can't Coexist on Same Hardware**:

1. **Serial Port Exclusivity**: Both ZHA and Zigbee2MQTT need exclusive access to the coordinator's serial port. The operating system only allows one process to open `/dev/ttyUSB0` (or similar) at a time.

2. **Firmware State Management**: The coordinator firmware maintains network state (PAN ID, network key, device table). If two processes tried to control it simultaneously, they would corrupt this state.

3. **ZDO Command Conflicts**: Both systems would send ZDO requests (like `Mgmt_Lqi_req`) to the same devices, causing response confusion and potential radio overload.

**Valid Multi-Coordinator Scenarios**:

1. **Multiple Physical Coordinators**: User can run ZHA on `/dev/ttyUSB0` and Zigbee2MQTT on `/dev/ttyUSB1`, managing two separate Zigbee networks.

2. **Different Integration per Network**: Home for ZHA devices, garage for Z2M devices, completely independent operation.

3. **Migration**: User can migrate from ZHA to Z2M (or vice versa) by:
   - Backing up network settings
   - Unloading one integration
   - Loading the other with restored settings
   - Devices retain their network membership

#### 7.2 Home Assistant Integration Coexistence

While ZHA and Zigbee2MQTT can't share hardware, they can coexist in the same Home Assistant instance managing different networks.

**ZHA Device Registry Entries**:
```python
identifiers={(DOMAIN, str(zha_device.ieee))},  # DOMAIN = "zha"
connections={(CONNECTION_ZIGBEE, str(zha_device.ieee))},
```

**Zigbee2MQTT Device Registry Entries** (via MQTT discovery):
```python
identifiers={(DOMAIN, device_id)},  # DOMAIN = "mqtt"
# No CONNECTION_ZIGBEE - uses MQTT connection type
```

These different identifier patterns prevent device registry collisions even if the same IEEE address appears in both networks (which shouldn't happen in practice).

#### 7.3 Database Separation

Each system maintains its own persistent storage:

**ZHA**:
- Database: `{config_dir}/zigbee.db` (SQLite)
- Contains: Device table, endpoint table, cluster table, attribute table, neighbors table, routes table
- Managed by: `zigpy.appdb.PersistingListener`

**Zigbee2MQTT**:
- Database: `{data_dir}/database.db` (different location)
- Contains: Device definitions, state, configuration
- Managed by: Zigbee-herdsman's database layer

No shared state means no synchronization issues.

#### 7.4 MQTT Bridge Pattern

For users wanting unified control, a bridge pattern can integrate Zigbee2MQTT devices into ZHA's interface (or vice versa) without touching the underlying Zigbee network:

```mermaid
graph TB
    A[Zigbee Device] --> B[Zigbee2MQTT]
    B --> C[MQTT Broker]
    C --> D[Home Assistant MQTT]
    D --> E[HA Entity]

    F[Zigbee Device] --> G[ZHA]
    G --> H[HA Device Registry]
    H --> I[HA Entity]

    E --> J[Unified Dashboard]
    I --> J
```

Both entity types appear in the same Home Assistant UI, but ZHA devices use the Zigbee protocol directly while Z2M devices go through MQTT translation.

#### 7.5 Migration Strategies

Users can migrate between ZHA and Zigbee2MQTT while preserving the network:

**Network Backup Compatibility**:
Both systems use zigpy's backup format (since Zigbee2MQTT uses zigbee-herdsman which is based on zigpy's design):

```python
# ZHA backup
backup = zigpy.backups.NetworkBackup(
    node_info=node_info,
    network_info=network_info,
)

# Can be restored to Zigbee2MQTT via:
# zigbee2mqtt/bridge/request/backup
```

**Migration Process**:
1. Create network backup from source system
2. Stop source integration in Home Assistant
3. Install target integration
4. Restore backup
5. Devices remain on network without re-pairing

This allows users to switch implementations without rebuilding their entire Zigbee network.

## Extensive References

### Zigpy Core

1. **Topology Scanner**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/topology.py`
   - Lines 38-56: `Topology` class initialization
   - Lines 86-96: `scan()` method entry point
   - Lines 98-124: `_scan_table()` generic table scanner
   - Lines 126-140: `_scan_neighbors()` neighbor discovery
   - Lines 142-154: `_scan_routes()` routing table discovery
   - Lines 156-221: `_scan()` full network scan
   - Lines 223-254: `_find_unknown_devices()` automatic device discovery

2. **Application Controller**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/application.py`
   - Line 81: `self.topology = zigpy.topology.Topology(self)` instantiation
   - Lines 134-137: Database listener registration
   - Lines 263-267: Periodic topology scan startup

3. **ZDO Types**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/zdo/types.py`
   - Lines 286-310: `Neighbor` struct definition
   - Lines 325-330: `Neighbors` (Mgmt_Lqi_rsp) definition
   - Lines 346-363: `Route` struct definition
   - Lines 366-369: `Routes` (Mgmt_Rtg_rsp) definition
   - Lines 489-490: ZDO command IDs for Mgmt_Lqi_req and Mgmt_Rtg_req
   - Lines 528-529: ZDO command IDs for responses

4. **Database Persistence**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/appdb.py`
   - Lines 362-376: `neighbors_updated()` and `_neighbors_updated()` methods
   - Lines 378-389: `routes_updated()` and `_routes_updated()` methods
   - Lines 843-853: `_load_neighbors()` and `_load_routes()` restoration
   - Lines 1025-1277: Database schema evolution through versions

5. **Device Management**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy/zigpy/device.py`
   - Lines 85-130: `Device` class initialization
   - Line 94: `self.zdo = zdo.ZDO(self)` ZDO interface
   - Lines 291-300: `get_node_descriptor()` device discovery

### Zigpy-ZNP (Texas Instruments)

1. **Application Controller**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-znp/zigpy_znp/zigbee/application.py`
   - Lines 55-67: `ControllerApplication` inheritance from zigpy
   - Lines 69-90: `connect()` ZNP API setup
   - Lines 350-382: ZDO callback binding
   - Lines 395-456: `on_zdo_message()` ZDO packet forwarding
   - Lines 475-512: `on_zdo_tc_device_join()` device join handling
   - Lines 514-516: `on_zdo_device_leave()` device leave handling
   - Lines 843-863: `_discover_route()` ZNP-specific route discovery
   - Lines 696-1001: `send_packet()` with source routing support

### Zigpy-deCONZ (dresden elektronik)

1. **Application Controller**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/connectivity/zigpy-deconz/zigpy_deconz/zigbee/application.py`
   - Lines 60-82: `ControllerApplication` initialization
   - Lines 122-143: `start_network()` with neighbor restoration
   - Lines 618-655: `restore_neighbours()` ConBee-specific feature
   - Lines 656-660: `_delayed_neighbour_scan()` startup delay
   - Line 50: `DELAY_NEIGHBOUR_SCAN_S = 1500` constant

### Home Assistant ZHA Component

1. **Integration Setup**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/__init__.py`
   - Lines 160-177: Device registry and trigger cache initialization
   - Lines 231-239: Coordinator device registration
   - Line 30: `from homeassistant.helpers import device_registry as dr`

2. **Entity Base**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/entity.py`
   - Line 22: `from homeassistant.helpers.device_registry import CONNECTION_ZIGBEE, DeviceInfo`

3. **Helper Functions**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/helpers.py`
   - Lines 835-851: Device registry creation and via_device setting
   - Lines 969-972: Device removal from registry
   - Lines 417-418: Device registry lookup
   - Lines 1104-1105: Device ID to registry device mapping

4. **WebSocket API**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/components/zha/websocket_api.py`
   - Lines 662-671: `websocket_update_topology()` command handler
   - Line 1584: WebSocket command registration

### Zigbee2MQTT

1. **Network Map Extension**: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/external-collab/zigbee2mqtt/lib/extension/networkMap.ts`
   - Line 17: MQTT topic definition
   - Lines 24-58: `onMQTTMessage()` request handler
   - Lines 187-329: `networkScan()` implementation
   - Lines 240-326: Topology data structure building
   - Lines 65-132: `graphviz()` visualization generation

## Mermaid Diagrams

### Overall Architecture

```mermaid
graph TB
    subgraph "Radio Hardware Layer"
        TI[TI CC2531/CC2652<br/>ZNP Protocol]
        ConBee[dresden elektronik<br/>ConBee/RaspBee]
        EZSP[Silicon Labs<br/>EZSP Protocol]
        XBee[Digi XBee]
        ZiGate[ZiGate]
    end

    subgraph "Radio Abstraction Layer"
        ZNP[zigpy-znp]
        DeCONZ[zigpy-deconz]
        EZSPLIB[zigpy-ezsp]
        XBEELIB[zigpy-xbee]
        ZIGATELIB[zigpy-zigate]
    end

    subgraph "Core Zigpy Layer"
        APP[ControllerApplication]
        TOPO[Topology Scanner]
        DB[AppDB Persistence]
        DEV[Device Manager]
    end

    subgraph "Home Assistant Layer"
        ZHA[ZHA Component]
        DEVREG[Device Registry]
        WEBSOCKET[WebSocket API]
        UI[Frontend Visualization]
    end

    subgraph "Alternative: Zigbee2MQTT"
        Z2M[Zigbee2MQTT]
        HERDSMAN[zigbee-herdsman]
        MQTT[MQTT Broker]
    end

    TI --> ZNP
    ConBee --> DeCONZ
    EZSP --> EZSPLIB
    XBee --> XBEELIB
    ZiGate --> ZIGATELIB

    ZNP --> APP
    DeCONZ --> APP
    EZSPLIB --> APP
    XBEELIB --> APP
    ZIGATELIB --> APP

    APP --> TOPO
    APP --> DEV
    TOPO --> DB
    DEV --> DB

    APP --> ZHA
    ZHA --> DEVREG
    ZHA --> WEBSOCKET
    WEBSOCKET --> UI

    TI -.->|Alternative| Z2M
    Z2M --> HERDSMAN
    Z2M --> MQTT
    MQTT --> ZHA
```

### Topology Scan Flow

```mermaid
sequenceDiagram
    participant UI as ZHA Frontend
    participant WS as WebSocket API
    participant ZHA as ZHA Component
    participant APP as zigpy Application
    participant TOPO as Topology Scanner
    participant DEV as Zigbee Device
    participant DB as SQLite Database

    UI->>WS: zha/topology/update
    WS->>ZHA: Request scan
    ZHA->>APP: gateway.topology.scan()
    APP->>TOPO: scan()

    loop For each router/coordinator
        TOPO->>DEV: Mgmt_Lqi_req (neighbors)
        DEV-->>TOPO: Mgmt_Lqi_rsp (neighbor list)
        TOPO->>TOPO: Filter invalid neighbors
        TOPO->>DB: neighbors_updated event
        DB->>DB: DELETE old entries
        DB->>DB: INSERT new entries

        TOPO->>DEV: Mgmt_Rtg_req (routes)
        DEV-->>TOPO: Mgmt_Rtg_rsp (routing table)
        TOPO->>TOPO: Filter inactive routes
        TOPO->>DB: routes_updated event
        DB->>DB: DELETE old routes
        DB->>DB: INSERT new routes

        TOPO->>TOPO: Sleep 1-1.5s (rate limit)
    end

    TOPO->>TOPO: Find unknown devices
    TOPO->>APP: _discover_unknown_device()
    APP-->>ZHA: Scan complete
    ZHA-->>WS: Success response
    WS-->>UI: Scan finished
```

### Device Join Flow

```mermaid
sequenceDiagram
    participant HW as Radio Hardware
    participant RADIO as Radio Library<br/>(zigpy-znp/deconz)
    participant APP as zigpy Application
    participant DEV as Device Manager
    participant TOPO as Topology Scanner
    participant DB as SQLite Database
    participant ZHA as ZHA Component
    participant DEVREG as Device Registry

    HW->>RADIO: TC Device Join (ZDO callback)
    RADIO->>RADIO: Parse join parameters
    RADIO->>APP: handle_join(nwk, ieee, parent_nwk)

    APP->>DEV: Get or create device
    DEV->>DEV: Create Device object
    DEV->>DB: Save device to database

    APP->>DEV: schedule_initialize()
    DEV->>HW: Node_Desc_req
    HW-->>DEV: Node descriptor
    DEV->>HW: Active_EP_req
    HW-->>DEV: Endpoint list

    loop For each endpoint
        DEV->>HW: Simple_Desc_req
        HW-->>DEV: Endpoint descriptor
    end

    DEV->>DB: Save device endpoints
    DEV->>APP: device_initialized event

    APP->>TOPO: Scan new device neighbors
    TOPO->>HW: Mgmt_Lqi_req
    HW-->>TOPO: Neighbor list
    TOPO->>DB: Update neighbor table

    APP->>ZHA: New device notification
    ZHA->>DEVREG: async_get_or_create
    DEVREG->>DEVREG: Create device entry
    ZHA->>DEVREG: async_update_device (via_device)
    DEVREG->>DEVREG: Set parent relationship

    ZHA->>ZHA: Create entities
    ZHA-->>UI: Device available
```

### Zigbee2MQTT Network Map Flow

```mermaid
sequenceDiagram
    participant CLIENT as MQTT Client
    participant MQTT as MQTT Broker
    participant Z2M as Zigbee2MQTT
    participant HERDSMAN as zigbee-herdsman
    participant DEV as Zigbee Device

    CLIENT->>MQTT: Publish request<br/>zigbee2mqtt/bridge/request/networkmap<br/>{"type": "graphviz", "routes": true}
    MQTT->>Z2M: Message received
    Z2M->>Z2M: Parse request

    loop For each router/coordinator
        Z2M->>HERDSMAN: device.zh.lqi()
        HERDSMAN->>DEV: Mgmt_Lqi_req
        DEV-->>HERDSMAN: Neighbor list
        HERDSMAN-->>Z2M: LQITableEntry[]

        alt If routes requested
            Z2M->>HERDSMAN: device.zh.routingTable()
            HERDSMAN->>DEV: Mgmt_Rtg_req
            DEV-->>HERDSMAN: Routing table
            HERDSMAN-->>Z2M: RoutingTableEntry[]
        end

        Z2M->>Z2M: Sleep 1 second
    end

    Z2M->>Z2M: Build topology structure
    Z2M->>Z2M: Generate graphviz DOT
    Z2M->>MQTT: Publish response<br/>zigbee2mqtt/bridge/response/networkmap<br/>{type, routes, value}
    MQTT->>CLIENT: Deliver response
    CLIENT->>CLIENT: Render graph visualization
```

### Database Schema Relationships

```mermaid
erDiagram
    DEVICES ||--o{ ENDPOINTS : has
    DEVICES ||--o{ NEIGHBORS : scans
    DEVICES ||--o{ ROUTES : maintains
    DEVICES ||--o{ ATTRIBUTES : stores

    DEVICES {
        bytes ieee PK
        int nwk
        string manufacturer
        string model
        blob node_descriptor
        float last_seen
    }

    ENDPOINTS {
        bytes device_ieee FK
        int endpoint_id
        int profile_id
        int device_type
        blob input_clusters
        blob output_clusters
    }

    NEIGHBORS {
        bytes device_ieee FK
        bytes ext_pan_id
        bytes neighbor_ieee
        int neighbor_nwk
        int device_type
        int rx_on_when_idle
        int relationship
        int permit_joining
        int depth
        int lqi
    }

    ROUTES {
        bytes device_ieee FK
        int dst_nwk
        int route_status
        int memory_constrained
        int many_to_one
        int route_record_required
        int next_hop
    }

    ATTRIBUTES {
        bytes device_ieee FK
        int endpoint_id
        int cluster_id
        int attribute_id
        blob value
    }
```

### ZHA Device Registry Integration

```mermaid
graph TB
    subgraph "zigpy Layer"
        ZD[zigpy.device.Device]
        ZE[zigpy.endpoint.Endpoint]
    end

    subgraph "ZHA Layer"
        ZDP[ZHADeviceProxy]
        ZEP[ZHAEntityProxy]
    end

    subgraph "Home Assistant Core"
        DEVREG[Device Registry]
        ENTREG[Entity Registry]
        STATE[State Machine]
    end

    ZD -->|wrapped by| ZDP
    ZE -->|wrapped by| ZEP

    ZDP -->|creates| DEVREG
    ZDP -.->|device_id reference| DEVREG

    ZEP -->|creates| ENTREG
    ENTREG -->|device_id FK| DEVREG

    ZEP -->|updates| STATE

    DEVREG -->|connections| CONNECTION[("CONNECTION_ZIGBEE<br/>IEEE Address")]
    DEVREG -->|identifiers| IDENT[("Domain: zha<br/>ID: IEEE Address")]
    DEVREG -->|via_device| PARENT[("Coordinator<br/>IEEE Address")]
```

This comprehensive analysis demonstrates how Zigbee network topology flows from radio-specific implementations through zigpy's abstraction layer to Home Assistant's device registry, with parallel but independent paths through Zigbee2MQTT's MQTT-based system, all while preventing device duplication through careful architectural separation and unique identification schemes.
