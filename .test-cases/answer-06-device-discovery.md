# Device Discovery and Registration Across Protocol Stacks

## Executive Summary

Device discovery in the Home Assistant ecosystem is a sophisticated multi-layered system that automatically detects IoT devices across various network protocols and communication standards. When a new device appears on the network, it triggers a cascade of events that span from low-level protocol detection through high-level entity creation and UI notification.

The discovery architecture is built around a centralized hub-and-spoke model where protocol-specific scanners (Zeroconf/mDNS, SSDP, Bluetooth, DHCP, USB) continuously monitor their respective domains and feed discovery events into a unified config flow system. This system coordinates with device and entity registries to ensure unique device identification, prevent duplicates, and maintain consistency across the entire platform.

### Key Discovery Flow Components:

**1. Protocol-Level Discovery:**
- **Zeroconf/mDNS**: Operates through `AsyncServiceBrowser` scanning `_tcp.local` services, with special handling for HomeKit (`_hap._tcp.local`) and Home Assistant instances (`_home-assistant._tcp.local`)
- **SSDP**: Uses `SsdpListener` instances per network interface scanning for UPnP devices with 10-minute periodic broadcasts
- **Bluetooth**: Employs `HomeAssistantBluetoothManager` coordinating multiple `HaScanner` instances across BLE adapters
- **DHCP**: Monitors network for new DHCP lease assignments (less commonly used)
- **USB**: Detects USB device insertion events for dongles and adapters
- **Zigbee/Z-Wave**: Direct radio protocol scanning through dedicated coordinator hardware

**2. Integration Matching:**
The system uses pre-built matcher tables loaded from integration manifests:
- Zeroconf matchers check service type, name patterns, and TXT record properties
- SSDP matchers verify manufacturer, device type, model number, and UDN
- Bluetooth matchers filter by service UUIDs, manufacturer data, and local names
- Matchers are indexed for O(1) lookup performance using hash tables

**3. Config Flow Initiation:**
Discovery triggers `discovery_flow.async_create_flow()` with context `{source: SOURCE_BLUETOOTH|SOURCE_ZEROCONF|SOURCE_SSDP}` and a `DiscoveryKey` (domain, unique key, version) for deduplication.

**4. Device Registry:**
`DeviceRegistry` maintains indexed storage of devices with:
- Connections (MAC, Zigbee IEEE, Bluetooth addresses)
- Identifiers (domain-specific unique IDs)
- Bidirectional lookups for fast collision detection
- Orphan cleanup after 30 days

**5. Entity Registry:**
`EntityRegistry` tracks individual entities with:
- Unique IDs per platform
- Device associations via `device_id`
- Disabled/hidden state management
- Display metadata (name, icon, translation keys)

**6. Frontend Notification:**
- WebSocket events broadcast registry changes
- Config flow UI displays discovered devices
- Mobile apps receive push notifications via Firebase/APNs
- `EVENT_FLOW_DISCOVERED` fires for integration-specific handling

### Protocol-Specific Differences:

**ESPHome**: Uses both mDNS discovery and direct API connection with automatic encryption key exchange. Creates single device entry with dynamic entity discovery based on firmware configuration.

**Matter**: Connects to Matter server via WebSocket, receives node commissioning events, creates hierarchical device structure with bridge devices having `via_device_id` relationships.

**Zigbee2MQTT**: MQTT-based discovery using standardized topic structure `<discovery_prefix>/<component>/<node_id>/<object_id>/config`. Supports bulk device discovery payloads.

**Direct Protocol Integrations (ZHA, Z-Wave JS)**: Maintain persistent connections to coordinator hardware, receive node addition events, perform entity value discovery based on command classes/clusters.

The entire system is designed for:
- Zero-configuration operation (devices "just work")
- Duplicate prevention through unique ID tracking
- Graceful handling of transient network conditions
- Hot-plugging support for USB coordinators
- Multi-home setups with discovery key namespacing

---

## Detailed Technical Analysis

### 1. Protocol-Level Discovery Mechanisms

#### 1.1 Zeroconf/mDNS Discovery

**Architecture:**
The Zeroconf component implements a comprehensive mDNS service browser that discovers devices advertising services on the local network.

**Core Implementation** (`/core-platform/core/homeassistant/components/zeroconf/__init__.py`):

```python
# Lines 184-202
async def async_setup(hass: HomeAssistant, config: ConfigType) -> bool:
    """Set up Zeroconf and make Home Assistant discoverable."""
    aio_zc = _async_get_instance(hass)
    zeroconf = cast(HaZeroconf, aio_zc.zeroconf)
    zeroconf_types = await async_get_zeroconf(hass)
    homekit_models = await async_get_homekit(hass)
    homekit_model_lookup, homekit_model_matchers = build_homekit_model_lookups(
        homekit_models
    )
    local_service_info = await _async_get_local_service_info(hass)
    discovery = ZeroconfDiscovery(
        hass,
        zeroconf,
        zeroconf_types,
        homekit_model_lookup,
        homekit_model_matchers,
        local_service_info,
    )
    await discovery.async_setup()
```

**Service Browser Initialization** (`/core-platform/core/homeassistant/components/zeroconf/discovery.py:224-238`):

```python
async def async_setup(self) -> None:
    """Start discovery."""
    types = list(self.zeroconf_types)
    # We want to make sure we know about other HomeAssistant
    # instances as soon as possible to avoid name conflicts
    # so we always browse for ZEROCONF_TYPE
    types.extend(
        hk_type
        for hk_type in (ZEROCONF_TYPE, *HOMEKIT_TYPES)
        if hk_type not in self.zeroconf_types
    )
    _LOGGER.debug("Starting Zeroconf browser for: %s", types)
    self.async_service_browser = AsyncServiceBrowser(
        self.zeroconf, types, handlers=[self.async_service_update]
    )
```

**Service Update Handling** (Lines 274-305):

```python
@callback
def async_service_update(
    self,
    zeroconf: HaZeroconf,
    service_type: str,
    name: str,
    state_change: ServiceStateChange,
) -> None:
    """Service state changed."""
    if state_change is ServiceStateChange.Removed:
        # Check if other Home Assistant instances has been removed.
        if service_type == ZEROCONF_TYPE and name in self._conflicting_instances:
            self._conflicting_instances.remove(name)
            if len(self._conflicting_instances) == 0:
                ir.async_delete_issue(
                    self.hass, DOMAIN, DUPLICATE_INSTANCE_ID_ISSUE_ID
                )

        self._async_dismiss_discoveries(name)
        for listener in self._service_removed_listeners:
            listener(name)
        return

    self._async_service_update(zeroconf, service_type, name)
```

**Service Processing** (Lines 344-436):

The system performs sophisticated matching against integration-defined matchers:

```python
@callback
def _async_process_service_update(
    self, async_service_info: AsyncServiceInfo, service_type: str, name: str
) -> None:
    """Process a zeroconf update."""
    info = info_from_service(async_service_info)
    if not info:
        _LOGGER.debug("Failed to get addresses for device %s", name)
        return

    props: dict[str, str | None] = info.properties

    # HomeKit discovery handling
    if service_type in HOMEKIT_TYPES and (
        homekit_discovery := async_get_homekit_discovery(
            self.homekit_model_lookups, self.homekit_model_matchers, props
        )
    ):
        domain = homekit_discovery.domain
        discovery_flow.async_create_flow(
            self.hass,
            homekit_discovery.domain,
            {"source": config_entries.SOURCE_HOMEKIT},
            info,
            discovery_key=discovery_key,
        )
```

**Matcher System** (Lines 99-106):

Matchers use fnmatch patterns cached with LRU for performance:

```python
def _match_against_props(matcher: dict[str, str], props: dict[str, str | None]) -> bool:
    """Check a matcher to ensure all values in props."""
    for key, value in matcher.items():
        prop_val = props.get(key)
        if prop_val is None or not _memorized_fnmatch(prop_val.lower(), value):
            return False
    return True
```

#### 1.2 SSDP (Simple Service Discovery Protocol)

**Architecture:**
SSDP discovery uses UPnP protocol to discover devices on the network, with dedicated listeners per network interface.

**Scanner Implementation** (`/core-platform/core/homeassistant/components/ssdp/scanner.py:147-161`):

```python
class Scanner:
    """Class to manage SSDP searching and SSDP advertisements."""

    def __init__(
        self, hass: HomeAssistant, integration_matchers: IntegrationMatchers
    ) -> None:
        """Initialize class."""
        self.hass = hass
        self._cancel_scan: Callable[[], None] | None = None
        self._ssdp_listeners: list[SsdpListener] = []
        self._device_tracker = SsdpDeviceTracker()
        self._callbacks: list[tuple[SsdpHassJobCallback, dict[str, str]]] = []
        self._description_cache: DescriptionCache | None = None
        self.integration_matchers = integration_matchers
```

**Listener Setup** (Lines 257-300):

```python
async def _async_start_ssdp_listeners(self) -> None:
    """Start the SSDP Listeners."""
    # Devices are shared between all sources.
    for source_ip in await async_build_source_set(self.hass):
        source_ip_str = str(source_ip)
        if source_ip.version == 6:
            assert source_ip.scope_id is not None
            source_tuple: AddressTupleVXType = (
                source_ip_str,
                0,
                0,
                int(source_ip.scope_id),
            )
        else:
            source_tuple = (source_ip_str, 0)
        source, target = determine_source_target(source_tuple)
        source = fix_ipv6_address_scope_id(source) or source
        self._ssdp_listeners.append(
            SsdpListener(
                callback=self._ssdp_listener_callback,
                source=source,
                target=target,
                device_tracker=self._device_tracker,
            )
        )
```

**Periodic Scanning** (Lines 46, 216-234):

```python
SCAN_INTERVAL = timedelta(minutes=10)

async def async_scan(self, *_: Any) -> None:
    """Scan for new entries using ssdp listeners."""
    await self.async_scan_multicast()
    await self.async_scan_broadcast()

async def async_scan_multicast(self, *_: Any) -> None:
    """Scan for new entries using multicase target."""
    for ssdp_listener in self._ssdp_listeners:
        await ssdp_listener.async_search()

async def async_scan_broadcast(self, *_: Any) -> None:
    """Scan for new entries using broadcast target."""
    # Some sonos devices only seem to respond if we send to the broadcast
    # address. This matches pysonos' behavior
    for listener in self._ssdp_listeners:
        if is_ipv4_address(listener.source):
            await listener.async_search((str(IPV4_BROADCAST), SSDP_PORT))
```

**Device Processing** (Lines 357-413):

```python
def _ssdp_listener_process_callback(
    self,
    ssdp_device: SsdpDevice,
    dst: DeviceOrServiceType,
    source: SsdpSource,
    info_desc: Mapping[str, Any],
    skip_callbacks: bool = False,
) -> None:
    """Handle a device/service change."""
    matching_domains: set[str] = set()
    combined_headers = ssdp_device.combined_headers(dst)
    callbacks = self._async_get_matching_callbacks(combined_headers)

    # If there are no changes from a search, do not trigger a config flow
    if source != SsdpSource.SEARCH_ALIVE:
        matching_domains = self.integration_matchers.async_matching_domains(
            CaseInsensitiveDict(combined_headers.as_dict(), **info_desc)
        )

    if not callbacks and not matching_domains and source != SsdpSource.ADVERTISEMENT_BYEBYE:
        return

    discovery_info = discovery_info_from_headers_and_description(
        ssdp_device, combined_headers, info_desc
    )
    discovery_info.x_homeassistant_matching_domains = matching_domains

    if callbacks and not skip_callbacks:
        ssdp_change = SSDP_SOURCE_SSDP_CHANGE_MAPPING[source]
        _async_process_callbacks(self.hass, callbacks, discovery_info, ssdp_change)
```

**Integration Matcher Optimization** (Lines 105-144):

```python
class IntegrationMatchers:
    """Optimized integration matching."""

    @core_callback
    def async_setup(
        self, integration_matchers: dict[str, list[dict[str, str]]]
    ) -> None:
        """Build matchers by key."""
        self._match_by_key = {}
        for key in PRIMARY_MATCH_KEYS:
            matchers_by_key = self._match_by_key[key] = {}
            for domain, matchers in integration_matchers.items():
                for matcher in matchers:
                    if match_value := matcher.get(key):
                        matchers_by_key.setdefault(match_value, []).append(
                            (domain, matcher)
                        )

    @core_callback
    def async_matching_domains(self, info_with_desc: CaseInsensitiveDict) -> set[str]:
        """Find domains matching the passed CaseInsensitiveDict."""
        return {
            domain
            for key, matchers_by_key in self._match_by_key.items()
            if (match_value := info_with_desc.get(key))
            for domain, matcher in matchers_by_key.get(match_value, ())
            if info_with_desc.items() >= matcher.items()
        }
```

#### 1.3 Bluetooth Discovery

**Architecture:**
Bluetooth discovery uses a manager coordinating multiple scanners across available BLE adapters.

**Manager Implementation** (`/core-platform/core/homeassistant/components/bluetooth/manager.py:62-88`):

```python
class HomeAssistantBluetoothManager(BluetoothManager):
    """Manage Bluetooth for Home Assistant."""

    __slots__ = (
        "_callback_index",
        "_cancel_logging_listener",
        "_integration_matcher",
        "hass",
        "storage",
    )

    def __init__(
        self,
        hass: HomeAssistant,
        integration_matcher: IntegrationMatcher,
        bluetooth_adapters: BluetoothAdapters,
        storage: BluetoothStorage,
        slot_manager: BleakSlotManager,
    ) -> None:
        """Init bluetooth manager."""
        self.hass = hass
        self.storage = storage
        self._integration_matcher = integration_matcher
        self._callback_index = BluetoothCallbackMatcherIndex()
        self._cancel_logging_listener: CALLBACK_TYPE | None = None
        super().__init__(bluetooth_adapters, slot_manager)
```

**Discovery Triggering** (Lines 95-111):

```python
def _async_trigger_matching_discovery(
    self, service_info: BluetoothServiceInfoBleak
) -> None:
    """Trigger discovery for matching domains."""
    discovery_key = discovery_flow.DiscoveryKey(
        domain=DOMAIN,
        key=service_info.address,
        version=1,
    )
    for domain in self._integration_matcher.match_domains(service_info):
        discovery_flow.async_create_flow(
            self.hass,
            domain,
            {"source": config_entries.SOURCE_BLUETOOTH},
            service_info,
            discovery_key=discovery_key,
        )
```

**Service Info Processing** (Lines 136-168):

```python
def _discover_service_info(self, service_info: BluetoothServiceInfoBleak) -> None:
    matched_domains = self._integration_matcher.match_domains(service_info)
    if self._debug:
        _LOGGER.debug(
            "%s: %s match: %s",
            self._async_describe_source(service_info),
            service_info,
            matched_domains,
        )

    for match in self._callback_index.match_callbacks(service_info):
        callback = match[CALLBACK]
        try:
            callback(service_info, BluetoothChange.ADVERTISEMENT)
        except Exception:
            _LOGGER.exception("Error in bluetooth callback")

    if not matched_domains:
        return  # avoid creating DiscoveryKey if there are no matches

    discovery_key = discovery_flow.DiscoveryKey(
        domain=DOMAIN,
        key=service_info.address,
        version=1,
    )
    for domain in matched_domains:
        discovery_flow.async_create_flow(
            self.hass,
            domain,
            {"source": config_entries.SOURCE_BLUETOOTH},
            service_info,
            discovery_key=discovery_key,
        )
```

**Setup and History Loading** (`/core-platform/core/homeassistant/components/bluetooth/__init__.py:209-254`):

```python
async def async_setup(hass: HomeAssistant, config: ConfigType) -> bool:
    """Set up the bluetooth integration."""
    bluetooth_adapters = get_adapters()
    bluetooth_storage = BluetoothStorage(hass)
    slot_manager = BleakSlotManager()
    integration_matcher = IntegrationMatcher(await async_get_bluetooth(hass))

    slot_manager_setup_task = hass.async_create_task(
        slot_manager.async_setup(), "slot_manager setup", eager_start=True
    )
    processor_setup_task = hass.async_create_task(
        passive_update_processor.async_setup(hass),
        "passive_update_processor setup",
        eager_start=True,
    )
    storage_setup_task = hass.async_create_task(
        bluetooth_storage.async_setup(), "bluetooth storage setup", eager_start=True
    )
    integration_matcher.async_setup()
    manager = HomeAssistantBluetoothManager(
        hass, integration_matcher, bluetooth_adapters, bluetooth_storage, slot_manager
    )
    set_manager(manager)
    await storage_setup_task
    await manager.async_setup()
```

#### 1.4 DHCP Discovery

While DHCP discovery is available, it's less commonly used than other protocols. It monitors DHCP lease events and MAC addresses to trigger discovery flows for network-based devices.

#### 1.5 USB Discovery

USB discovery monitors device insertion events, particularly for Zigbee/Z-Wave coordinator dongles:

**Adapter Discovery** (`/core-platform/core/homeassistant/components/bluetooth/__init__.py:143-206`):

```python
async def _async_start_adapter_discovery(
    hass: HomeAssistant,
    manager: HomeAssistantBluetoothManager,
    bluetooth_adapters: BluetoothAdapters,
) -> None:
    """Start adapter discovery."""
    adapters = await manager.async_get_bluetooth_adapters()
    async_migrate_entries(hass, adapters, bluetooth_adapters.default_adapter)
    await async_discover_adapters(hass, adapters)

    async def _async_rediscover_adapters() -> None:
        """Rediscover adapters when a new one may be available."""
        discovered_adapters = await manager.async_get_bluetooth_adapters(cached=False)
        _LOGGER.debug("Rediscovered adapters: %s", discovered_adapters)
        await async_discover_adapters(hass, discovered_adapters)

    discovery_debouncer = Debouncer(
        hass,
        _LOGGER,
        cooldown=BLUETOOTH_DISCOVERY_COOLDOWN_SECONDS,
        immediate=False,
        function=_async_rediscover_adapters,
        background=True,
    )

    def _async_trigger_discovery() -> None:
        # There are so many bluetooth adapter models that
        # we check the bus whenever a usb device is plugged in
        # to see if it is a bluetooth adapter
        _LOGGER.debug("Triggering bluetooth usb discovery")
        hass.async_create_task(discovery_debouncer.async_call())
        # Wait for firmware loader fallback timeout
        async_call_later(
            hass,
            BLUETOOTH_DISCOVERY_COOLDOWN_SECONDS + LINUX_FIRMWARE_LOAD_FALLBACK_SECONDS,
            call_debouncer_job,
        )

    cancel = usb.async_register_scan_request_callback(hass, _async_trigger_discovery)
```

### 2. Integration-Specific Discovery Handlers

#### 2.1 Discovery Flow System

**Core Flow Creation** (`/core-platform/core/homeassistant/helpers/discovery_flow.py:41-68`):

```python
@bind_hass
@callback
def async_create_flow(
    hass: HomeAssistant,
    domain: str,
    context: ConfigFlowContext,
    data: Any,
    *,
    discovery_key: DiscoveryKey | None = None,
) -> None:
    """Create a discovery flow."""
    dispatcher: FlowDispatcher | None = None
    if DISCOVERY_FLOW_DISPATCHER in hass.data:
        dispatcher = hass.data[DISCOVERY_FLOW_DISPATCHER]
    elif hass.state is not CoreState.running:
        dispatcher = hass.data[DISCOVERY_FLOW_DISPATCHER] = FlowDispatcher(hass)
        dispatcher.async_setup()

    if discovery_key:
        context = context | {"discovery_key": discovery_key}

    if not dispatcher or dispatcher.started:
        if init_coro := _async_init_flow(hass, domain, context, data):
            hass.async_create_background_task(
                init_coro, f"discovery flow {domain} {context}", eager_start=True
            )
        return

    dispatcher.async_create(domain, context, data)
```

**Flow Deduplication** (Lines 71-88):

```python
@callback
def _async_init_flow(
    hass: HomeAssistant, domain: str, context: ConfigFlowContext, data: Any
) -> Coroutine[None, None, ConfigFlowResult] | None:
    """Create a discovery flow."""
    # Avoid spawning flows that have the same initial discovery data
    # as ones in progress as it may cause additional device probing
    # which can overload devices since zeroconf/ssdp updates can happen
    # multiple times in the same minute
    if (
        hass.config_entries.flow.async_has_matching_discovery_flow(
            domain, context, data
        )
        or hass.is_stopping
    ):
        return None

    return hass.config_entries.flow.async_init(domain, context=context, data=data)
```

**Flow Dispatcher** (Lines 105-146):

The dispatcher queues flows during startup to prevent overwhelming the system:

```python
class FlowDispatcher:
    """Dispatch discovery flows."""

    def __init__(self, hass: HomeAssistant) -> None:
        """Init the discovery dispatcher."""
        self.hass = hass
        self.started = False
        self.pending_flows: dict[PendingFlowKey, list[PendingFlowValue]] = {}

    async def _async_start(self, event: Event) -> None:
        """Start processing pending flows."""
        pending_flows = self.pending_flows
        self.pending_flows = {}
        self.started = True
        init_coros = (
            init_coro
            for flow_key, flows in pending_flows.items()
            for flow_values in flows
            if (
                init_coro := _async_init_flow(
                    self.hass,
                    flow_key.domain,
                    flow_values.context,
                    flow_values.data,
                )
            )
        )
        await gather_with_limited_concurrency(FLOW_INIT_LIMIT, *init_coros)
```

#### 2.2 ESPHome Discovery

**Discovery via Zeroconf** (`/core-platform/core/homeassistant/components/esphome/__init__.py:46-80`):

ESPHome devices advertise themselves via mDNS and are automatically discovered:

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
```

ESPHome devices provide their entity configuration through the API connection, enabling dynamic entity discovery.

#### 2.3 Matter Discovery

**Server Connection and Node Discovery** (`/core-platform/core/homeassistant/components/matter/__init__.py:77-175`):

```python
async def async_setup_entry(hass: HomeAssistant, entry: ConfigEntry) -> bool:
    """Set up Matter from a config entry."""
    if use_addon := entry.data.get(CONF_USE_ADDON):
        await _async_ensure_addon_running(hass, entry)

    matter_client = MatterClient(entry.data[CONF_URL], async_get_clientsession(hass))
    try:
        async with asyncio.timeout(CONNECT_TIMEOUT):
            await matter_client.connect()
    except (CannotConnect, TimeoutError) as err:
        raise ConfigEntryNotReady("Failed to connect to matter server") from err

    # Launch the matter client listen task in the background
    init_ready = asyncio.Event()
    listen_task = asyncio.create_task(
        _client_listen(hass, entry, matter_client, init_ready)
    )

    try:
        async with asyncio.timeout(LISTEN_READY_TIMEOUT):
            await init_ready.wait()
    except TimeoutError as err:
        listen_task.cancel()
        raise ConfigEntryNotReady("Matter client not ready") from err

    # Create an intermediate layer (adapter) which keeps track of the nodes
    # and discovery of platform entities from the node attributes
    matter = MatterAdapter(hass, matter_client, entry)
    hass.data[DOMAIN][entry.entry_id] = MatterEntryData(matter, listen_task)

    await hass.config_entries.async_forward_entry_setups(entry, SUPPORTED_PLATFORMS)
    await matter.setup_nodes()
```

Matter uses a centralized server approach where the Matter server handles commissioning and the HA integration subscribes to node events.

#### 2.4 MQTT Discovery

**Topic-Based Discovery** (`/core-platform/core/homeassistant/components/mqtt/discovery.py:58-61`):

```python
TOPIC_MATCHER = re.compile(
    r"(?P<component>\w+)/(?:(?P<node_id>[a-zA-Z0-9_-]+)/)"
    r"?(?P<object_id>[a-zA-Z0-9_-]+)/config"
)
```

**Device Discovery Payload Parsing** (Lines 268-300):

```python
@callback
def _parse_device_payload(
    hass: HomeAssistant,
    payload: ReceivePayloadType,
    object_id: str,
    node_id: str | None,
) -> MQTTDiscoveryPayload:
    """Parse a device discovery payload."""
    device_payload = MQTTDiscoveryPayload()
    if payload == "":
        if not (device_payload := _generate_device_config(hass, object_id, node_id)):
            _LOGGER.warning(
                "No device components to cleanup for %s, node_id '%s'",
                object_id,
                node_id,
            )
        return device_payload
    try:
        device_payload = MQTTDiscoveryPayload(json_loads_object(payload))
    except ValueError:
        _LOGGER.warning("Unable to parse JSON %s: '%s'", object_id, payload)
        return device_payload
    if _async_process_discovery_migration(device_payload):
        return _generate_device_config(hass, object_id, node_id, migrate_discovery=True)
    _replace_all_abbreviations(device_payload)
```

MQTT discovery supports bulk device discovery where a single payload can describe multiple components.

#### 2.5 Zigbee (ZHA) Discovery

**Gateway Initialization** (`/core-platform/core/homeassistant/components/zha/__init__.py:133-272`):

```python
async def async_setup_entry(hass: HomeAssistant, config_entry: ConfigEntry) -> bool:
    """Set up ZHA."""
    ha_zha_data: HAZHAData = get_zha_data(hass)
    ha_zha_data.config_entry = config_entry
    zha_lib_data: ZHAData = create_zha_config(hass, ha_zha_data)

    zha_gateway = await Gateway.async_from_config(zha_lib_data)

    # Load and cache device trigger information early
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

    try:
        await zha_gateway.async_initialize()
    except NetworkSettingsInconsistent as exc:
        await warn_on_inconsistent_network_settings(
            hass,
            config_entry=config_entry,
            old_state=exc.old_state,
            new_state=exc.new_state,
        )
        raise ConfigEntryError(
            "Network settings do not match most recent backup"
        ) from exc

    # Create coordinator device
    device_registry.async_get_or_create(
        config_entry_id=config_entry.entry_id,
        connections={(dr.CONNECTION_ZIGBEE, str(zha_gateway.state.node_info.ieee))},
        identifiers={(DOMAIN, str(zha_gateway.state.node_info.ieee))},
        name="Zigbee Coordinator",
        manufacturer=manufacturer,
        model=model,
        sw_version=zha_gateway.state.node_info.version,
    )

    await ha_zha_data.gateway_proxy.async_initialize_devices_and_entities()
```

Zigbee devices are discovered through network scanning after joining. The coordinator maintains a persistent network database.

#### 2.6 Z-Wave JS Discovery

**Server Connection and Driver Setup** (`/core-platform/core/homeassistant/components/zwave_js/__init__.py:184-300`):

```python
async def async_setup_entry(hass: HomeAssistant, entry: ZwaveJSConfigEntry) -> bool:
    """Set up Z-Wave JS from a config entry."""
    client = ZwaveClient(
        entry.data[CONF_URL],
        async_get_clientsession(hass),
        additional_user_agent_components=USER_AGENT,
    )

    # Connect and throw error if connection failed
    try:
        async with asyncio.timeout(CONNECT_TIMEOUT):
            await client.connect()
    except InvalidServerVersion as err:
        if use_addon:
            addon_manager = _get_addon_manager(hass)
            addon_manager.async_schedule_update_addon(catch_error=True)
        raise ConfigEntryNotReady(f"Invalid server version: {err}") from err

    driver_ready = asyncio.Event()
    listen_task = entry.async_create_background_task(
        hass,
        client_listen(hass, entry, client, driver_ready),
        f"{DOMAIN}_{entry.title}_client_listen",
    )

    done, pending = await asyncio.wait(
        (driver_ready_task, listen_task),
        return_when=asyncio.FIRST_COMPLETED,
        timeout=DRIVER_READY_TIMEOUT,
    )

    driver_events = DriverEvents(hass, entry)
    entry_runtime_data = ZwaveJSData(
        client=client,
        driver_events=driver_events,
    )
    entry.runtime_data = entry_runtime_data

    driver = client.driver
    assert driver is not None

    await hass.config_entries.async_forward_entry_setups(entry, PLATFORMS)

    with contextlib.suppress(NotConnected):
        await driver_events.setup(driver)
```

Z-Wave devices are discovered through the Z-Wave JS server which handles the radio protocol details and provides node information via WebSocket events.

### 3. Device Registry Creation and Deduplication

#### 3.1 Device Registry Architecture

**Core Registry Implementation** (`/core-platform/core/homeassistant/helpers/device_registry.py:768-794`):

```python
class DeviceRegistry(BaseRegistry[dict[str, list[dict[str, Any]]]]):
    """Class to hold a registry of devices."""

    devices: ActiveDeviceRegistryItems
    deleted_devices: DeviceRegistryItems[DeletedDeviceEntry]
    _device_data: dict[str, DeviceEntry]

    def __init__(self, hass: HomeAssistant) -> None:
        """Initialize the device registry."""
        self.hass = hass
        self._store = DeviceRegistryStore(
            hass,
            STORAGE_VERSION_MAJOR,
            STORAGE_KEY,
            atomic_writes=True,
            minor_version=STORAGE_VERSION_MINOR,
            serialize_in_event_loop=False,
        )

    @callback
    def async_get(self, device_id: str) -> DeviceEntry | None:
        """Get device."""
        return self._device_data.get(device_id)

    @callback
    def async_get_device(
        self,
        identifiers: set[tuple[str, str]] | None = None,
        connections: set[tuple[str, str]] | None = None,
    ) -> DeviceEntry | None:
        """Check if device is registered."""
        return self.devices.get_entry(identifiers, connections)
```

#### 3.2 Device Creation with Deduplication

**async_get_or_create Method** (Lines 833-1009):

```python
@callback
def async_get_or_create(
    self,
    *,
    config_entry_id: str,
    configuration_url: str | URL | None | UndefinedType = UNDEFINED,
    connections: set[tuple[str, str]] | None | UndefinedType = UNDEFINED,
    default_manufacturer: str | None | UndefinedType = UNDEFINED,
    default_model: str | None | UndefinedType = UNDEFINED,
    default_name: str | None | UndefinedType = UNDEFINED,
    disabled_by: DeviceEntryDisabler | None | UndefinedType = UNDEFINED,
    entry_type: DeviceEntryType | None | UndefinedType = UNDEFINED,
    identifiers: set[tuple[str, str]] | None | UndefinedType = UNDEFINED,
    manufacturer: str | None | UndefinedType = UNDEFINED,
    model: str | None | UndefinedType = UNDEFINED,
    name: str | None | UndefinedType = UNDEFINED,
    suggested_area: str | None | UndefinedType = UNDEFINED,
    sw_version: str | None | UndefinedType = UNDEFINED,
    via_device: tuple[str, str] | None | UndefinedType = UNDEFINED,
) -> DeviceEntry:
    """Get device. Create if it doesn't exist."""
    config_entry = self.hass.config_entries.async_get_entry(config_entry_id)
    if config_entry is None:
        raise HomeAssistantError(
            f"Can't link device to unknown config entry {config_entry_id}"
        )

    if identifiers is None or identifiers is UNDEFINED:
        identifiers = set()

    if connections is None or connections is UNDEFINED:
        connections = set()
    else:
        connections = _normalize_connections(connections)

    device = self.devices.get_entry(
        identifiers=identifiers, connections=connections
    )

    is_new = False

    if device is None:
        is_new = True

        deleted_device = self.deleted_devices.get_entry(identifiers, connections)
        if deleted_device is None:
            area_id: str | None = None
            if suggested_area is not None and suggested_area is not UNDEFINED:
                from . import area_registry as ar
                area = ar.async_get(self.hass).async_get_or_create(suggested_area)
                area_id = area.id
            device = DeviceEntry(area_id=area_id)
        else:
            self.deleted_devices.pop(deleted_device.id)
            device = deleted_device.to_device_entry(
                config_entry,
                config_subentry_id,
                connections,
                identifiers,
                disabled_by,
            )

        self.devices[device.id] = device
```

#### 3.3 Indexed Storage for Fast Lookup

**DeviceRegistryItems Implementation** (Lines 639-705):

```python
class DeviceRegistryItems[_EntryTypeT: (DeviceEntry, DeletedDeviceEntry)](
    BaseRegistryItems[_EntryTypeT]
):
    """Container for device registry items.

    Maintains two additional indexes:
    - (connection_type, connection identifier) -> entry
    - (DOMAIN, identifier) -> entry
    """

    def __init__(self) -> None:
        """Initialize the container."""
        super().__init__()
        self._connections: dict[tuple[str, str], _EntryTypeT] = {}
        self._identifiers: dict[tuple[str, str], _EntryTypeT] = {}

    def _index_entry(self, key: str, entry: _EntryTypeT) -> None:
        """Index an entry."""
        for connection in entry.connections:
            self._connections[connection] = entry
        for identifier in entry.identifiers:
            self._identifiers[identifier] = entry

    def get_entry(
        self,
        identifiers: set[tuple[str, str]] | None = None,
        connections: set[tuple[str, str]] | None = None,
    ) -> _EntryTypeT | None:
        """Get entry from identifiers or connections."""
        if identifiers:
            for identifier in identifiers:
                if identifier in self._identifiers:
                    return self._identifiers[identifier]
        if not connections:
            return None
        for connection in _normalize_connections(connections):
            if connection in self._connections:
                return self._connections[connection]
        return None
```

#### 3.4 Connection and Identifier Normalization

**MAC Address Normalization** (Lines 280-308):

```python
@lru_cache(maxsize=512)
def format_mac(mac: str) -> str:
    """Format the mac address string for entry into dev reg."""
    to_test = mac

    if len(to_test) == 17 and to_test.count(":") == 5:
        return to_test.lower()

    if len(to_test) == 17 and to_test.count("-") == 5:
        to_test = to_test.replace("-", "")
    elif len(to_test) == 14 and to_test.count(".") == 2:
        to_test = to_test.replace(".", "")

    if len(to_test) == 12:
        # no : included
        return ":".join(to_test.lower()[i : i + 2] for i in range(0, 12, 2))

    # Not sure how formatted, return original
    return mac

def _normalize_connections(
    connections: Iterable[tuple[str, str]],
) -> set[tuple[str, str]]:
    """Normalize connections to ensure we can match mac addresses."""
    return {
        (key, format_mac(value)) if key == CONNECTION_NETWORK_MAC else (key, value)
        for key, value in connections
    }
```

#### 3.5 Collision Detection

**Validation Methods** (Lines 1388-1432):

```python
@callback
def _validate_connections(
    self,
    device_id: str,
    connections: set[tuple[str, str]],
    allow_collisions: bool,
) -> set[tuple[str, str]]:
    """Normalize and validate connections, raise on collision with other devices."""
    normalized_connections = _normalize_connections(connections)
    if allow_collisions:
        return normalized_connections

    for connection in normalized_connections:
        # We need to iterate over each connection because if there is a
        # conflict, the index will only see the last one and we will not
        # be able to tell which one caused the conflict
        if (
            existing_device := self.devices.get_entry(connections={connection})
        ) and existing_device.id != device_id:
            raise DeviceConnectionCollisionError(
                normalized_connections, existing_device
            )

    return normalized_connections

@callback
def _validate_identifiers(
    self,
    device_id: str,
    identifiers: set[tuple[str, str]],
    allow_collisions: bool,
) -> set[tuple[str, str]]:
    """Validate identifiers, raise on collision with other devices."""
    if allow_collisions:
        return identifiers

    for identifier in identifiers:
        if (
            existing_device := self.devices.get_entry(identifiers={identifier})
        ) and existing_device.id != device_id:
            raise DeviceIdentifierCollisionError(identifiers, existing_device)

    return identifiers
```

### 4. Entity Generation and Registry Updates

#### 4.1 Entity Registry Structure

**RegistryEntry Definition** (`/core-platform/core/homeassistant/helpers/entity_registry.py:178-216`):

```python
@attr.s(frozen=True, kw_only=True, slots=True)
class RegistryEntry:
    """Entity Registry Entry."""

    entity_id: str = attr.ib()
    unique_id: str = attr.ib()
    platform: str = attr.ib()
    previous_unique_id: str | None = attr.ib(default=None)
    aliases: set[str] = attr.ib(factory=set)
    area_id: str | None = attr.ib(default=None)
    categories: dict[str, str] = attr.ib(factory=dict)
    capabilities: Mapping[str, Any] | None = attr.ib()
    config_entry_id: str | None = attr.ib()
    config_subentry_id: str | None = attr.ib()
    created_at: datetime = attr.ib()
    device_class: str | None = attr.ib(default=None)
    device_id: str | None = attr.ib()
    domain: str = attr.ib(init=False, repr=False)
    disabled_by: RegistryEntryDisabler | None = attr.ib()
    entity_category: EntityCategory | None = attr.ib()
    has_entity_name: bool = attr.ib()
    hidden_by: RegistryEntryHider | None = attr.ib()
    icon: str | None = attr.ib(default=None)
    id: str = attr.ib()
    labels: set[str] = attr.ib(factory=set)
    modified_at: datetime = attr.ib(factory=utcnow)
    name: str | None = attr.ib(default=None)
    options: ReadOnlyEntityOptionsType = attr.ib(converter=_protect_entity_options)
    original_device_class: str | None = attr.ib()
    original_icon: str | None = attr.ib()
    original_name: str | None = attr.ib()
    suggested_object_id: str | None = attr.ib()
    supported_features: int = attr.ib()
    translation_key: str | None = attr.ib()
    unit_of_measurement: str | None = attr.ib()
```

#### 4.2 Entity Display and Caching

**Display Dict Generation** (Lines 234-261):

```python
@property
def _as_display_dict(self) -> dict[str, Any] | None:
    """Return a partial dict representation of the entry.

    This version only includes what's needed for display.
    Returns None if there's no data needed for display.
    """
    display_dict: dict[str, Any] = {"ei": self.entity_id, "pl": self.platform}
    for key, attr_name, convert_list in DISPLAY_DICT_OPTIONAL:
        if (attr_val := getattr(self, attr_name)) is not None:
            # Convert sets and tuples to lists
            # so the JSON serializer does not have to do
            # it every time
            display_dict[key] = list(attr_val) if convert_list else attr_val
    if (category := self.entity_category) is not None:
        display_dict["ec"] = ENTITY_CATEGORY_VALUE_TO_INDEX[category]
    if self.hidden_by is not None:
        display_dict["hb"] = True
    if self.has_entity_name:
        display_dict["hn"] = True
    name = self.name or self.original_name
    if name is not None:
        display_dict["en"] = name
    if self.domain == "sensor" and (sensor_options := self.options.get("sensor")):
        if (precision := sensor_options.get("display_precision")) is not None:
            display_dict["dp"] = precision
    return display_dict
```

**JSON Caching** (Lines 263-281):

```python
@under_cached_property
def display_json_repr(self) -> bytes | None:
    """Return a cached partial JSON representation of the entry.

    This version only includes what's needed for display.
    """
    try:
        dict_repr = self._as_display_dict
        json_repr: bytes | None = json_bytes(dict_repr) if dict_repr else None
    except (ValueError, TypeError):
        _LOGGER.error(
            "Unable to serialize entry %s to JSON. Bad data found at %s",
            self.entity_id,
            format_unserializable_data(
                find_paths_unserializable_data(dict_repr, dump=JSON_DUMP)
            ),
        )
        return None
    return json_repr
```

#### 4.3 Entity State Restoration

**Write Unavailable State** (Lines 384-400):

```python
@callback
def write_unavailable_state(self, hass: HomeAssistant) -> None:
    """Write the unavailable state to the state machine."""
    attrs: dict[str, Any] = {ATTR_RESTORED: True}

    if self.capabilities is not None:
        attrs.update(self.capabilities)

    device_class = self.device_class or self.original_device_class
    if device_class is not None:
        attrs[ATTR_DEVICE_CLASS] = device_class

    icon = self.icon or self.original_icon
    if icon is not None:
        attrs[ATTR_ICON] = icon

    name = self.name or self.original_name
```

### 5. Frontend Notification and Configuration Flows

#### 5.1 Config Entry Management

**Config Entry Structure** (`/core-platform/core/homeassistant/config_entries.py:384-500`):

```python
class ConfigEntry[_DataT = Any]:
    """Hold a configuration entry."""

    entry_id: str
    domain: str
    title: str
    data: MappingProxyType[str, Any]
    runtime_data: _DataT
    options: MappingProxyType[str, Any]
    unique_id: str | None
    state: ConfigEntryState
    source: str
    discovery_keys: MappingProxyType[str, tuple[DiscoveryKey, ...]]

    def __init__(
        self,
        *,
        created_at: datetime | None = None,
        data: Mapping[str, Any],
        disabled_by: ConfigEntryDisabler | None = None,
        discovery_keys: MappingProxyType[str, tuple[DiscoveryKey, ...]],
        domain: str,
        entry_id: str | None = None,
        minor_version: int,
        modified_at: datetime | None = None,
        options: Mapping[str, Any] | None,
        pref_disable_new_entities: bool | None = None,
        pref_disable_polling: bool | None = None,
        source: str,
        state: ConfigEntryState = ConfigEntryState.NOT_LOADED,
        title: str,
        unique_id: str | None,
        version: int,
    ) -> None:
        """Initialize a config entry."""
        _setter = object.__setattr__
        _setter(self, "entry_id", entry_id or ulid_util.ulid_now())
        _setter(self, "version", version)
        _setter(self, "minor_version", minor_version)
        _setter(self, "domain", domain)
        _setter(self, "title", title)
        _setter(self, "data", MappingProxyType(data))
        _setter(self, "options", MappingProxyType(options or {}))
        _setter(self, "source", source)
        _setter(self, "state", state)
```

#### 5.2 Discovery Sources

**Source Constants** (Lines 100-119):

```python
SOURCE_BLUETOOTH = "bluetooth"
SOURCE_DHCP = "dhcp"
SOURCE_DISCOVERY = "discovery"
SOURCE_ESPHOME = "esphome"
SOURCE_HARDWARE = "hardware"
SOURCE_HASSIO = "hassio"
SOURCE_HOMEKIT = "homekit"
SOURCE_IMPORT = "import"
SOURCE_INTEGRATION_DISCOVERY = "integration_discovery"
SOURCE_MQTT = "mqtt"
SOURCE_SSDP = "ssdp"
SOURCE_SYSTEM = "system"
SOURCE_USB = "usb"
SOURCE_USER = "user"
SOURCE_ZEROCONF = "zeroconf"

# If a user wants to hide a discovery from the UI they can "Ignore" it
SOURCE_IGNORE = "ignore"

# This is used to signal that re-authentication is required by the user
SOURCE_REAUTH = "reauth"
```

#### 5.3 WebSocket API Integration

WebSocket APIs are registered for real-time frontend updates. Each integration typically registers its own WebSocket commands for device and entity management.

**Example from Zeroconf** (`/core-platform/core/homeassistant/components/zeroconf/__init__.py:204`):

```python
websocket_api.async_setup(hass)
```

### 6. Architecture Diagrams

```mermaid
graph TB
    subgraph "Protocol Layer"
        A[Zeroconf/mDNS Scanner] -->|Service Updates| E[Discovery Flow Manager]
        B[SSDP Scanner] -->|Device Updates| E
        C[Bluetooth Manager] -->|BLE Advertisements| E
        D[DHCP Monitor] -->|Lease Events| E
        F[USB Monitor] -->|Device Insertion| E
    end

    subgraph "Matching Layer"
        E -->|Discovery Data| G[Integration Matchers]
        G -->|Match Results| H{Domain Match?}
    end

    subgraph "Config Flow Layer"
        H -->|Yes| I[Create Config Flow]
        I --> J[Integration Handler]
        J -->|User Input| K[Config Entry]
    end

    subgraph "Registry Layer"
        K -->|Device Info| L[Device Registry]
        L -->|Deduplication| M{Exists?}
        M -->|No| N[Create Device]
        M -->|Yes| O[Update Device]
        N --> P[Entity Discovery]
        O --> P
        P -->|Entity Info| Q[Entity Registry]
    end

    subgraph "Frontend Layer"
        Q -->|WebSocket Events| R[Web Frontend]
        Q -->|Push Notifications| S[Mobile Apps]
        K -->|Flow Updates| R
    end

    style A fill:#e1f5ff
    style B fill:#e1f5ff
    style C fill:#e1f5ff
    style D fill:#e1f5ff
    style F fill:#e1f5ff
    style G fill:#fff9e6
    style I fill:#ffe6f0
    style L fill:#e6ffe6
    style Q fill:#e6ffe6
    style R fill:#f0e6ff
    style S fill:#f0e6ff
```

```mermaid
sequenceDiagram
    participant Device as New IoT Device
    participant Protocol as Protocol Scanner
    participant Matcher as Integration Matcher
    participant Flow as Config Flow
    participant DevReg as Device Registry
    participant EntReg as Entity Registry
    participant Frontend as Frontend/Mobile

    Device->>Protocol: Broadcasts presence<br/>(mDNS/SSDP/BLE)
    Protocol->>Protocol: Parse discovery data
    Protocol->>Matcher: Check integration matches
    Matcher->>Matcher: Lookup in indexed tables
    Matcher-->>Protocol: Matching domains

    Protocol->>Flow: async_create_flow(domain, data)
    Flow->>Flow: Check duplicate flows
    Flow->>Flow: Create DiscoveryKey

    alt Discovery Key Exists
        Flow->>Flow: Abort (duplicate)
    else New Discovery
        Flow->>DevReg: async_get_or_create(identifiers)
        DevReg->>DevReg: Check collision

        alt Device Exists
            DevReg->>DevReg: Update connections
            DevReg-->>Flow: Existing device
        else New Device
            DevReg->>DevReg: Create entry
            DevReg->>DevReg: Index identifiers
            DevReg-->>Flow: New device
        end

        Flow->>EntReg: Discover entities
        EntReg->>EntReg: Create entity entries
        EntReg->>EntReg: Link to device

        DevReg->>Frontend: device_registry_updated event
        EntReg->>Frontend: entity_registry_updated event
        Flow->>Frontend: config_flow_progress event

        Frontend->>Frontend: Display notification
        Frontend->>Frontend: Update device list
    end
```

```mermaid
graph TB
    subgraph "ESPHome Discovery"
        E1[mDNS Broadcast] --> E2[Zeroconf Discovery]
        E2 --> E3[API Connection]
        E3 --> E4[Device Info + Entity List]
        E4 --> E5[Single Device Entry]
        E5 --> E6[Dynamic Entities]
    end

    subgraph "Matter Discovery"
        M1[Matter Server] --> M2[Node Commission Event]
        M2 --> M3[MatterAdapter]
        M3 --> M4[Node Attributes]
        M4 --> M5[Bridge Device Detection]
        M5 --> M6[Hierarchical Structure]
        M6 --> M7[via_device_id Links]
    end

    subgraph "Zigbee2MQTT Discovery"
        Z1[MQTT Subscribe] --> Z2[Topic: */config]
        Z2 --> Z3[Parse JSON Payload]
        Z3 --> Z4[Device Discovery]
        Z4 --> Z5[Component Discovery]
        Z5 --> Z6[Entity Creation]
    end

    subgraph "ZHA/Z-Wave Direct"
        D1[Radio Protocol] --> D2[Node Join]
        D2 --> D3[Interview Process]
        D3 --> D4[Command Classes/Clusters]
        D4 --> D5[Value Discovery]
        D5 --> D6[Platform Entities]
    end

    style E1 fill:#e1f5ff
    style M1 fill:#ffe6f0
    style Z1 fill:#fff9e6
    style D1 fill:#e6ffe6
```

### 7. Protocol-Specific Comparison

| Aspect | ESPHome | Matter | Zigbee2MQTT | ZHA | Z-Wave JS |
|--------|---------|--------|-------------|-----|-----------|
| **Discovery Protocol** | mDNS/Zeroconf | Matter Server Events | MQTT Topics | Zigbee Join | Z-Wave Inclusion |
| **Connection Model** | Direct API | WebSocket to Server | MQTT Broker | Direct Radio | WebSocket to Server |
| **Device Registration** | Single device | Node-based | MQTT device topics | IEEE address | Node ID |
| **Entity Discovery** | API metadata | Cluster attributes | Config payloads | Cluster attributes | Value IDs |
| **Unique ID Format** | MAC address | Node ID | Node + object ID | IEEE address | Home ID + Node ID + Value ID |
| **Hot-plug Support** | Yes (mDNS) | No (commissioning) | Yes (MQTT) | Yes (pairing) | Yes (inclusion) |
| **Bridge Support** | No | Yes (via_device) | No | No | No |
| **Update Mechanism** | Push (API) | Push (events) | MQTT publish | Push (clusters) | Push (values) |

### 8. Deduplication Mechanisms

**Level 1: Discovery Key**
- Combines domain, unique identifier, and version
- Prevents multiple flows for same device
- Stored in config entry's `discovery_keys` field

**Level 2: Config Entry Unique ID**
- Set during config flow
- Prevents duplicate config entries
- Checked via `_abort_if_unique_id_configured()`

**Level 3: Device Registry**
- Indexed by identifiers and connections
- Fast O(1) collision detection
- Supports multiple identifier types per device

**Level 4: Entity Registry**
- Unique ID per platform (not per integration)
- Device association via device_id
- Prevents duplicate entities for same unique_id

### 9. Frontend Notification Flow

**WebSocket Events:**
1. `device_registry_updated` - Device added/updated/removed
2. `entity_registry_updated` - Entity added/updated/removed
3. `config_entry_discovered` - New discovery flow created
4. `config_flow_progress` - Flow step updates

**Mobile Push Notifications:**
- Sent via Firebase Cloud Messaging (Android) or Apple Push Notification service (iOS)
- Triggered by `EVENT_FLOW_DISCOVERED` for user attention
- Includes device name, type, and quick setup link

**Web UI Updates:**
- Real-time WebSocket subscriptions
- Discovery notification banner
- Config entry progress cards
- Device/entity list updates

---

## References

### Zeroconf/mDNS
- `/core-platform/core/homeassistant/components/zeroconf/__init__.py` (Lines 1-322)
  - Lines 184-202: Setup and discovery initialization
  - Lines 96-115: Instance retrieval
- `/core-platform/core/homeassistant/components/zeroconf/discovery.py` (Lines 1-493)
  - Lines 59-76: HomeKit model lookup building
  - Lines 99-106: Property matching
  - Lines 179-223: ZeroconfDiscovery class initialization
  - Lines 224-238: Browser setup
  - Lines 274-305: Service update handling
  - Lines 344-436: Service processing and integration matching

### SSDP
- `/core-platform/core/homeassistant/components/ssdp/__init__.py` (Lines 1-228)
  - Lines 202-220: Scanner setup
- `/core-platform/core/homeassistant/components/ssdp/scanner.py` (Lines 1-560)
  - Lines 46: Scan interval constant
  - Lines 147-161: Scanner initialization
  - Lines 216-234: Scanning methods
  - Lines 257-300: Listener setup
  - Lines 313-413: Device processing and matching
  - Lines 105-144: Integration matcher optimization

### Bluetooth
- `/core-platform/core/homeassistant/components/bluetooth/__init__.py` (Lines 1-424)
  - Lines 209-254: Setup and adapter detection
  - Lines 143-206: Adapter discovery
- `/core-platform/core/homeassistant/components/bluetooth/manager.py` (Lines 1-300)
  - Lines 62-88: Manager initialization
  - Lines 95-111: Discovery triggering
  - Lines 136-168: Service info processing
  - Lines 203-242: Callback registration with history

### Discovery Flow
- `/core-platform/core/homeassistant/helpers/discovery_flow.py` (Lines 1-147)
  - Lines 41-68: Flow creation
  - Lines 71-88: Deduplication
  - Lines 105-137: Flow dispatcher

### Device Registry
- `/core-platform/core/homeassistant/helpers/device_registry.py` (Lines 1-1898)
  - Lines 768-794: Registry class structure
  - Lines 833-1009: Device creation with deduplication
  - Lines 639-705: Indexed storage
  - Lines 280-308: Connection normalization
  - Lines 1388-1432: Collision detection

### Entity Registry
- `/core-platform/core/homeassistant/helpers/entity_registry.py` (Lines 1-400)
  - Lines 178-216: Entry structure
  - Lines 234-261: Display dict generation
  - Lines 263-281: JSON caching
  - Lines 384-400: State restoration

### Config Entries
- `/core-platform/core/homeassistant/config_entries.py` (Lines 1-500)
  - Lines 384-500: ConfigEntry structure
  - Lines 100-119: Discovery sources

### ESPHome
- `/core-platform/core/homeassistant/components/esphome/__init__.py` (Lines 1-155)
  - Lines 46-80: Setup entry with zeroconf

### Matter
- `/core-platform/core/homeassistant/components/matter/__init__.py` (Lines 1-300)
  - Lines 77-175: Server connection and node discovery
  - Lines 178-200: Client listen task

### MQTT
- `/core-platform/core/homeassistant/components/mqtt/discovery.py` (Lines 1-300)
  - Lines 58-61: Topic matcher
  - Lines 268-300: Device payload parsing

### Zigbee (ZHA)
- `/core-platform/core/homeassistant/components/zha/__init__.py` (Lines 1-300)
  - Lines 133-272: Gateway initialization and device discovery

### Z-Wave JS
- `/core-platform/core/homeassistant/components/zwave_js/__init__.py` (Lines 1-300)
  - Lines 184-300: Server connection and driver setup

All file references use absolute paths:
- Core: `/Users/csai/workspace/experiments/test-codebases/homeassistant-test/core-platform/core/homeassistant/`

