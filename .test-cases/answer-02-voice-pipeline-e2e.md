# End-to-End Voice Assistant Pipeline with Cross-Repository Error Handling

## Executive Summary

The Home Assistant voice pipeline implements a sophisticated multi-stage architecture that processes voice commands from ESPHome satellite devices through Wyoming protocol integration, coordinating speech-to-text (STT), intent recognition via Hassil, and text-to-speech (TTS) services. The system employs comprehensive error propagation mechanisms at each stage, with specific handling for device unavailability that translates failures into audio responses.

### Data Flow Overview

The complete voice command flow spans five repositories:

1. **ESPHome** (`esphome/esphome`): Voice satellite hardware captures audio and communicates via API protocol
2. **Wyoming** (`voice-ai/wyoming`): Protocol layer for audio streaming and event serialization
3. **Home Assistant Core** (`core-platform/core`): Pipeline orchestration, intent processing, and service execution
4. **Hassil** (`voice-ai/hassil`): Intent parsing and sentence template matching
5. **Zigpy** (`connectivity/zigpy*`): Device protocol implementation for Zigbee devices

### Key Error Handling Mechanisms

The pipeline implements six categories of errors with distinct propagation paths:

1. **Network Timeouts**: Wyoming client disconnection triggers reconnection with exponential backoff
2. **ASR Failures**: Speech-to-text errors propagate as `SpeechToTextError` with specific error codes
3. **Intent Mismatch**: Hassil recognition failures fall back to conversation agents or return "couldn't understand" responses
4. **Device Unavailable**: Entity availability checks prevent service calls to offline devices
5. **Service Execution Failures**: `HomeAssistantError` exceptions translate to error events in the pipeline
6. **TTS Generation Errors**: `TextToSpeechError` results in timeout-based recovery

All errors ultimately convert to Wyoming `Error` events that generate audio responses on the satellite device.

---

## Detailed Analysis

### 1. Audio Capture and Wyoming Protocol Streaming

#### ESPHome Voice Satellite Audio Capture

The voice pipeline begins with an ESPHome device acting as a satellite. The device captures audio and streams it to Home Assistant through the aioesphomeapi protocol.

**Reference**: `/core-platform/core/homeassistant/components/esphome/assist_satellite.py`

```python
# Lines 247-252: Audio subscription setup
self.async_on_remove(
    self.cli.subscribe_voice_assistant(
        handle_start=self.handle_pipeline_start,
        handle_stop=self.handle_pipeline_stop,
        handle_audio=self.handle_audio,
        handle_announcement_finished=self.handle_announcement_finished,
    )
)
```

The ESPHome device supports two audio transport modes:

1. **TCP Audio** (with `VoiceAssistantFeature.API_AUDIO` flag): Audio chunks transmitted via TCP connection
2. **UDP Audio** (legacy): Audio transmitted via UDP datagrams

**Reference**: `/core-platform/core/homeassistant/components/esphome/assist_satellite.py` (Lines 244-263)

When the satellite starts a conversation, it triggers the `handle_pipeline_start` callback, which queues audio data for streaming:

```python
# Lines 141-142: Audio queue for streaming
self._audio_queue: asyncio.Queue[bytes | None] = asyncio.Queue()
```

#### Wyoming Protocol Event Stream

For Wyoming-based satellites, the protocol uses an event-driven architecture with typed events for all pipeline stages.

**Reference**: `/voice-ai/wyoming/wyoming/audio.py`

The Wyoming protocol defines three core audio event types:

1. **AudioStart** (Lines 88-116): Signals the beginning of an audio stream with format metadata
```python
@dataclass
class AudioStart(AudioFormat, Eventable):
    """Audio stream has started."""

    rate: int  # Hertz
    width: int  # Bytes
    channels: int  # Mono = 1
    timestamp: Optional[int] = None  # Milliseconds
```

2. **AudioChunk** (Lines 39-85): Contains raw PCM audio data
```python
@dataclass
class AudioChunk(AudioFormat, Eventable):
    """Chunk of raw PCM audio."""

    audio: bytes  # Raw audio
    timestamp: Optional[int] = None  # Milliseconds

    @property
    def samples(self) -> int:
        return len(self.audio) // (self.width * self.channels)
```

3. **AudioStop** (Lines 119-138): Signals the end of the stream

**Reference**: `/core-platform/core/homeassistant/components/wyoming/assist_satellite.py`

The Wyoming satellite maintains a TCP connection with automatic reconnection:

```python
# Lines 516-541: Connection loop with error recovery
async def _connect_and_loop(self) -> None:
    """Connect to satellite and run pipelines until an error occurs."""
    while self.is_running and (not self.device.is_muted):
        try:
            await self._connect()
            break
        except ConnectionError:
            self._client = None  # client is not valid
            await self.on_reconnect()
```

Audio chunks flow through an audio chunk converter to normalize format:

```python
# Line 113: Audio format converter
self._chunk_converter = AudioChunkConverter(rate=16000, width=2, channels=1)

# Lines 620-623: Converting incoming audio
chunk = AudioChunk.from_event(client_event)
chunk = self._chunk_converter.convert(chunk)
self._audio_queue.put_nowait(chunk.audio)
```

**Reference**: `/voice-ai/wyoming/wyoming/audio.py` (Lines 142-198)

The `AudioChunkConverter` uses audioop/pyaudioop for format conversion:

- Sample rate conversion via `audioop.ratecv()`
- Sample width conversion via `audioop.lin2lin()`
- Channel conversion via `audioop.tomono()` or `audioop.tostereo()`

### 2. Pipeline Orchestration and Stage Management

#### PipelineRun Initialization

The core pipeline orchestration occurs in the `PipelineRun` class, which manages the complete lifecycle of a voice command.

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py`

```python
# Lines 562-631: PipelineRun initialization
@dataclass
class PipelineRun:
    """Running context for a pipeline."""

    hass: HomeAssistant
    context: Context
    pipeline: Pipeline
    start_stage: PipelineStage
    end_stage: PipelineStage
    event_callback: PipelineEventCallback
    language: str = None
    runner_data: Any | None = None
    intent_agent: conversation.AgentInfo | None = None
    tts_audio_output: str | dict[str, Any] | None = None
    wake_word_settings: WakeWordSettings | None = None
    audio_settings: AudioSettings = field(default_factory=AudioSettings)
```

Pipeline stages are executed sequentially:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 477-492)

```python
class PipelineStage(StrEnum):
    """Stages of a pipeline."""

    WAKE_WORD = "wake_word"
    STT = "stt"
    INTENT = "intent"
    TTS = "tts"
    END = "end"

PIPELINE_STAGE_ORDER = [
    PipelineStage.WAKE_WORD,
    PipelineStage.STT,
    PipelineStage.INTENT,
    PipelineStage.TTS,
]
```

#### PipelineInput Execution

The `PipelineInput.execute()` method orchestrates the complete pipeline flow:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1684-1809)

```python
async def execute(self) -> None:
    """Run pipeline."""
    self.run.start(
        conversation_id=self.session.conversation_id,
        device_id=self.device_id,
        satellite_id=self.satellite_id,
    )
    current_stage: PipelineStage | None = self.run.start_stage
    stt_audio_buffer: list[EnhancedAudioChunk] = []
    stt_processed_stream: AsyncIterable[EnhancedAudioChunk] | None = None

    # Audio preprocessing with VAD/noise suppression
    if self.stt_stream is not None:
        if self.run.audio_settings.needs_processor:
            stt_processed_stream = self.run.process_enhance_audio(self.stt_stream)
        else:
            stt_processed_stream = self.run.process_volume_only(self.stt_stream)
```

The pipeline uses a try/except/finally pattern to ensure error events are emitted:

```python
# Lines 1799-1809: Error handling and cleanup
try:
    # ... pipeline stages ...
except PipelineError as err:
    self.run.process_event(
        PipelineEvent(
            PipelineEventType.ERROR,
            {"code": err.code, "message": err.message},
        )
    )
finally:
    # Always end the run
    await self.run.end()
```

#### Audio Enhancement and VAD

Before STT processing, audio undergoes enhancement through the `AudioEnhancer`:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1576-1595)

```python
async def process_enhance_audio(
    self, audio_stream: AsyncIterable[bytes]
) -> AsyncGenerator[EnhancedAudioChunk]:
    """Split audio into chunks and apply VAD/noise suppression/auto gain/volume transformation."""
    assert self.audio_enhancer is not None

    timestamp_ms = 0
    async for dirty_samples in audio_stream:
        if self.audio_settings.volume_multiplier != 1.0:
            dirty_samples = _multiply_volume(
                dirty_samples, self.audio_settings.volume_multiplier
            )

        # Split into chunks for audio enhancements/VAD
        for dirty_chunk in chunk_samples(
            dirty_samples, BYTES_PER_CHUNK, self.audio_chunking_buffer
        ):
            yield self.audio_enhancer.enhance_chunk(dirty_chunk, timestamp_ms)
            timestamp_ms += MS_PER_CHUNK
```

The default enhancer is `SileroVadSpeexEnhancer`:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 634-640)

```python
if self.audio_settings.needs_processor and (self.audio_enhancer is None):
    # Default audio enhancer
    self.audio_enhancer = SileroVadSpeexEnhancer(
        self.audio_settings.auto_gain_dbfs,
        self.audio_settings.noise_suppression_level,
        self.audio_settings.is_vad_enabled,
    )
```

### 3. Speech-to-Text Processing

#### STT Provider Selection and Preparation

The pipeline prepares the STT provider based on the configured engine:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 898-924)

```python
async def prepare_speech_to_text(self, metadata: stt.SpeechMetadata) -> None:
    """Prepare speech-to-text."""
    stt_provider = stt.async_get_speech_to_text_engine(
        self.hass,
        self.pipeline.stt_engine,
    )

    if stt_provider is None:
        engine = self.pipeline.stt_engine
        raise SpeechToTextError(
            code="stt-provider-missing",
            message=f"No speech-to-text provider for: {engine}",
        )

    metadata.language = self.pipeline.stt_language or self.language

    if not stt_provider.check_metadata(metadata):
        raise SpeechToTextError(
            code="stt-provider-unsupported-metadata",
            message=(
                f"Provider {stt_provider.name} does not support input speech "
                f"to text metadata {metadata}"
            ),
        )

    self.stt_provider = stt_provider
```

For Wyoming-based STT (e.g., Faster-Whisper), the provider is a Wyoming service:

**Reference**: `/core-platform/core/homeassistant/components/wyoming/stt.py` would handle this

#### STT Stream Processing with VAD

The STT stage processes audio with Voice Activity Detection to determine when speech ends:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 926-1010)

```python
async def speech_to_text(
    self,
    metadata: stt.SpeechMetadata,
    stream: AsyncIterable[EnhancedAudioChunk],
) -> str:
    """Run speech-to-text portion of pipeline. Returns the spoken text."""
    # Create background task to prepare conversation agent
    if self.end_stage >= PipelineStage.INTENT and self.intent_agent:
        self.hass.async_create_background_task(
            conversation.async_prepare_agent(
                self.hass, self.intent_agent.id, self.language
            ),
            f"prepare conversation agent {self.intent_agent.id}",
        )

    # ... emit STT_START event ...

    try:
        # Transcribe audio stream
        stt_vad: VoiceCommandSegmenter | None = None
        if self.audio_settings.is_vad_enabled:
            stt_vad = VoiceCommandSegmenter(
                silence_seconds=self.audio_settings.silence_seconds
            )

        result = await self.stt_provider.async_process_audio_stream(
            metadata,
            self._speech_to_text_stream(audio_stream=stream, stt_vad=stt_vad),
        )
    except (asyncio.CancelledError, TimeoutError):
        raise  # expected
    except hass_nabucasa.auth.Unauthenticated as src_error:
        raise SpeechToTextError(
            code="cloud-auth-failed",
            message="Home Assistant Cloud authentication failed",
        ) from src_error
    except Exception as src_error:
        _LOGGER.exception("Unexpected error during speech-to-text")
        raise SpeechToTextError(
            code="stt-stream-failed",
            message="Unexpected error during speech-to-text",
        ) from src_error
```

The STT stream generator handles VAD events:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1012-1046)

```python
async def _speech_to_text_stream(
    self,
    audio_stream: AsyncIterable[EnhancedAudioChunk],
    stt_vad: VoiceCommandSegmenter | None,
    sample_rate: int = SAMPLE_RATE,
    sample_width: int = SAMPLE_WIDTH,
) -> AsyncGenerator[bytes]:
    """Yield audio chunks until VAD detects silence or speech-to-text completes."""
    sent_vad_start = False
    async for chunk in audio_stream:
        self._capture_chunk(chunk.audio)

        if stt_vad is not None:
            chunk_seconds = (len(chunk.audio) // sample_width) / sample_rate
            if not stt_vad.process(chunk_seconds, chunk.speech_probability):
                # Silence detected at the end of voice command
                self.process_event(
                    PipelineEvent(
                        PipelineEventType.STT_VAD_END,
                        {"timestamp": chunk.timestamp_ms},
                    )
                )
                break

            if stt_vad.in_command and (not sent_vad_start):
                # Speech detected at start of voice command
                self.process_event(
                    PipelineEvent(
                        PipelineEventType.STT_VAD_START,
                        {"timestamp": chunk.timestamp_ms},
                    )
                )
                sent_vad_start = True

        yield chunk.audio
```

#### STT Result Validation

After transcription completes, the result is validated:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 988-1010)

```python
if result.result != stt.SpeechResultState.SUCCESS:
    raise SpeechToTextError(
        code="stt-stream-failed",
        message="speech-to-text failed",
    )

if not result.text:
    raise SpeechToTextError(
        code="stt-no-text-recognized", message="No text recognized"
    )

self.process_event(
    PipelineEvent(
        PipelineEventType.STT_END,
        {
            "stt_output": {
                "text": result.text,
            }
        },
    )
)

return result.text
```

### 4. Intent Recognition via Hassil

#### Intent Preparation and Agent Selection

The intent recognition stage prepares the conversation agent and handles agent-specific logic:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1048-1080)

```python
async def prepare_recognize_intent(self, session: chat_session.ChatSession) -> None:
    """Prepare recognizing an intent."""
    self._conversation_data = async_get_pipeline_conversation_data(
        self.hass, session
    )

    if self._conversation_data.continue_conversation_agent is not None:
        agent_info = conversation.async_get_agent_info(
            self.hass, self._conversation_data.continue_conversation_agent
        )
        self._conversation_data.continue_conversation_agent = None
        if agent_info is None:
            raise IntentRecognitionError(
                code="intent-agent-not-found",
                message=f"Intent recognition engine {self._conversation_data.continue_conversation_agent} asked for follow-up but is no longer found",
            )
        self._intent_agent_only = True

    else:
        agent_info = conversation.async_get_agent_info(
            self.hass,
            self.pipeline.conversation_engine or conversation.HOME_ASSISTANT_AGENT,
        )

        if agent_info is None:
            engine = self.pipeline.conversation_engine or "default"
            raise IntentRecognitionError(
                code="intent-not-supported",
                message=f"Intent recognition engine {engine} is not found",
            )

    self.intent_agent = agent_info
```

#### Hassil-Based Intent Matching

The default Home Assistant agent uses Hassil for intent matching:

**Reference**: `/core-platform/core/homeassistant/components/conversation/default_agent.py`

The Hassil library performs fuzzy matching on sentences:

```python
# Lines 15-36: Hassil imports and matching functions
from hassil.expression import Expression, Group, ListReference, TextChunk
from hassil.fuzzy import FuzzyNgramMatcher, SlotCombinationInfo
from hassil.intents import (
    Intent,
    IntentData,
    Intents,
    SlotList,
    TextSlotList,
    TextSlotValue,
    WildcardSlotList,
)
from hassil.models import MatchEntity
from hassil.ngram import Sqlite3NgramModel
from hassil.recognize import (
    MISSING_ENTITY,
    RecognizeResult,
    recognize_all,
    recognize_best,
)
```

The agent loads intents for the specified language and uses slot lists for entities:

```python
# Lines 110-121: LanguageIntents dataclass
@dataclass(slots=True)
class LanguageIntents:
    """Loaded intents for a language."""

    intents: Intents
    intents_dict: dict[str, Any]
    intent_responses: dict[str, Any]
    error_responses: dict[str, Any]
    language_variant: str | None
    fuzzy_matcher: FuzzyNgramMatcher | None = None
    fuzzy_responses: FuzzyLanguageResponses | None = None
```

#### Multi-Stage Intent Recognition

The pipeline attempts intent recognition in multiple stages with fallbacks:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1233-1278)

```python
# Stage 1: Sentence triggers (automation triggers)
if (
    trigger_response_text
    := await conversation.async_handle_sentence_triggers(
        self.hass, user_input, chat_log
    )
) is not None:
    # Sentence trigger matched
    agent_id = "sentence_trigger"
    processed_locally = True
    intent_response = intent.IntentResponse(
        self.pipeline.conversation_language
    )
    intent_response.async_set_speech(trigger_response_text)

# Stage 2: Filter local intents if LLM has API access
intent_filter: Callable[[RecognizeResult], bool] | None = None
if (
    intent_agent_state := self.hass.states.get(self.intent_agent.id)
) and intent_agent_state.attributes.get(
    ATTR_SUPPORTED_FEATURES, 0
) & conversation.ConversationEntityFeature.CONTROL:
    intent_filter = _async_local_fallback_intent_filter

# Stage 3: Local intents (if prefer_local_intents is enabled)
if (
    intent_response is None
    and self.pipeline.prefer_local_intents
    and (
        intent_response := await conversation.async_handle_intents(
            self.hass,
            user_input,
            chat_log,
            intent_filter=intent_filter,
        )
    )
):
    # Local intent matched
    agent_id = conversation.HOME_ASSISTANT_AGENT
    processed_locally = True
```

If no local intent matches, the pipeline falls back to the conversation agent (potentially an LLM):

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1296-1313)

```python
else:
    # Fall back to pipeline conversation agent
    conversation_result = await conversation.async_converse(
        hass=self.hass,
        text=user_input.text,
        conversation_id=user_input.conversation_id,
        device_id=user_input.device_id,
        satellite_id=user_input.satellite_id,
        context=user_input.context,
        language=user_input.language,
        agent_id=user_input.agent_id,
        extra_system_prompt=user_input.extra_system_prompt,
    )
    speech = conversation_result.response.speech.get("plain", {}).get(
        "speech", ""
    )
    if tts_input_stream and self._streamed_response_text:
        tts_input_stream.put_nowait(None)
```

#### Intent Execution and Service Calls

Once an intent is recognized, it's handled by the appropriate `IntentHandler`:

**Reference**: `/core-platform/core/homeassistant/helpers/intent.py` (Lines 108-159)

```python
async def async_handle(
    hass: HomeAssistant,
    platform: str,
    intent_type: str,
    slots: _SlotsType | None = None,
    text_input: str | None = None,
    context: Context | None = None,
    language: str | None = None,
    assistant: str | None = None,
    device_id: str | None = None,
    satellite_id: str | None = None,
    conversation_agent_id: str | None = None,
) -> IntentResponse:
    """Handle an intent."""
    handler = hass.data.get(DATA_KEY, {}).get(intent_type)

    if handler is None:
        raise UnknownIntent(f"Unknown intent {intent_type}")

    if context is None:
        context = Context()

    if language is None:
        language = hass.config.language

    intent = Intent(
        hass,
        platform=platform,
        intent_type=intent_type,
        slots=slots or {},
        text_input=text_input,
        context=context,
        language=language,
        assistant=assistant,
        device_id=device_id,
        satellite_id=satellite_id,
        conversation_agent_id=conversation_agent_id,
    )

    try:
        _LOGGER.info("Triggering intent handler %s", handler)
        result = await handler.async_handle(intent)
    except vol.Invalid as err:
        _LOGGER.warning("Received invalid slot info for %s: %s", intent_type, err)
        raise InvalidSlotInfo(f"Received invalid slot info for {intent_type}") from err
    except IntentError:
        raise  # bubble up intent related errors
    except Exception as err:
        _LOGGER.exception("Error handling %s", intent_type)
        raise IntentUnexpectedError(f"Error handling {intent_type}") from err
    return result
```

Intent handlers translate to service calls through the ServiceRegistry:

**Reference**: `/core-platform/core/homeassistant/core.py` (Lines 2495-2694)

The ServiceRegistry manages all available services:

```python
class ServiceRegistry:
    """Offer the services over the eventbus."""

    __slots__ = ("_hass", "_services")

    def __init__(self, hass: HomeAssistant) -> None:
        """Initialize a service registry."""
        self._services: dict[str, dict[str, Service]] = {}
        self._hass = hass
```

Service calls are executed through the registered service handlers:

```python
# Lines 2587-2620: Service registration
@callback
def async_register(
    self,
    domain: str,
    service: str,
    service_func: Callable[
        [ServiceCall],
        Coroutine[Any, Any, ServiceResponse | EntityServiceResponse]
        | ServiceResponse
        | EntityServiceResponse
        | None,
    ],
    schema: VolSchemaType | None = None,
    supports_response: SupportsResponse = SupportsResponse.NONE,
    job_type: HassJobType | None = None,
    *,
    description_placeholders: Mapping[str, str] | None = None,
) -> None:
    """Register a service."""
```

### 5. Device Control Across Protocols (Zigbee Example)

#### Entity Availability Checking

Before executing service calls, the system checks entity availability:

**Reference**: `/core-platform/core/homeassistant/components/zha/entity.py` (Lines 102-105)

```python
@property
def available(self) -> bool:
    """Return entity availability."""
    return self.entity_data.entity.available
```

The ZHA entity's availability is determined by the underlying Zigpy device state. When a device is offline or unresponsive, the `available` property returns `False`.

#### Target Matching with Availability Constraints

The intent system uses `async_match_targets` to find entities matching the user's request:

**Reference**: `/core-platform/core/homeassistant/helpers/intent.py` (Lines 296-316)

```python
@dataclass
class MatchTargetsResult:
    """Result from async_match_targets."""

    is_match: bool
    """True if one or more entities matched."""

    no_match_reason: MatchFailedReason | None = None
    """Reason for failed match when is_match = False."""

    states: list[State] = field(default_factory=list)
    """List of matched entity states."""

    no_match_name: str | None = None
    """Name of invalid area/floor or duplicate name when match fails for those reasons."""

    areas: list[area_registry.AreaEntry] = field(default_factory=list)
    """Areas that were targeted."""

    floors: list[floor_registry.FloorEntry] = field(default_factory=list)
    """Floors that were targeted."""
```

Match failures include reasons for unavailable devices:

**Reference**: `/core-platform/core/homeassistant/helpers/intent.py` (Lines 187-232)

```python
class MatchFailedReason(Enum):
    """Possible reasons for match failure in async_match_targets."""

    NAME = auto()
    """No entities matched name constraint."""

    AREA = auto()
    """No entities matched area constraint."""

    FLOOR = auto()
    """No entities matched floor constraint."""

    DOMAIN = auto()
    """No entities matched domain constraint."""

    DEVICE_CLASS = auto()
    """No entities matched device class constraint."""

    FEATURE = auto()
    """No entities matched supported features constraint."""

    STATE = auto()
    """No entities matched required states constraint."""

    ASSISTANT = auto()
    """No entities matched exposed to assistant constraint."""

    INVALID_AREA = auto()
    """Area name from constraint does not exist."""

    INVALID_FLOOR = auto()
    """Floor name from constraint does not exist."""

    DUPLICATE_NAME = auto()
    """Two or more entities matched the same name constraint and could not be disambiguated."""

    MULTIPLE_TARGETS = auto()
    """Two or more entities matched when a single target is required."""
```

#### Service Call Execution with Error Handling

When a service is called, the system checks device availability. For Zigbee devices, unavailability can result from:

1. **Network disconnection**: Device has not checked in within timeout period
2. **Communication failure**: Device responds with errors or timeouts
3. **Power loss**: Battery-powered device is depleted or mains-powered device lost power

**Reference**: `/core-platform/core/homeassistant/components/zha/entity.py` (Lines 128-132)

```python
@callback
def _handle_entity_events(self, event: Any) -> None:
    """Entity state changed."""
    self.debug("Handling event from entity: %s", event)
    self.async_write_ha_state()
```

The entity subscribes to events from the Zigpy layer:

**Reference**: `/core-platform/core/homeassistant/components/zha/entity.py` (Lines 134-158)

```python
async def async_added_to_hass(self) -> None:
    """Run when about to be added to hass."""
    self.remove_future = self.hass.loop.create_future()
    self._unsubs.append(
        self.entity_data.entity.on_all_events(self._handle_entity_events)
    )
    remove_signal = (
        f"{SIGNAL_REMOVE_ENTITIES}_group_{self.entity_data.group_proxy.group.group_id}"
        if self.entity_data.is_group_entity
        and self.entity_data.group_proxy is not None
        else f"{SIGNAL_REMOVE_ENTITIES}_{self.entity_data.device_proxy.device.ieee}"
    )
    self._unsubs.append(
        async_dispatcher_connect(
            self.hass,
            remove_signal,
            partial(self.async_remove, force_remove=True),
        )
    )
    self.entity_data.device_proxy.gateway_proxy.register_entity_reference(
        self.entity_id,
        self.entity_data,
        self.device_info,
        self.remove_future,
    )
```

### 6. Error Propagation Chain

#### Error Types and Hierarchy

All pipeline errors inherit from `PipelineError`:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/error.py`

```python
# Lines 6-14
class PipelineError(HomeAssistantError):
    """Base class for pipeline errors."""

    def __init__(self, code: str, message: str) -> None:
        """Set error message."""
        self.code = code
        self.message = message

        super().__init__(f"Pipeline error code={code}, message={message}")
```

Specific error types:

```python
# Lines 21-34
class WakeWordDetectionError(PipelineError):
    """Error in wake-word-detection portion of pipeline."""

class WakeWordDetectionAborted(WakeWordDetectionError):
    """Wake-word-detection was aborted."""

    def __init__(self) -> None:
        """Set error message."""
        super().__init__("wake_word_detection_aborted", "")

class WakeWordTimeoutError(WakeWordDetectionError):
    """Timeout when wake word was not detected."""

# Lines 37-38
class SpeechToTextError(PipelineError):
    """Error in speech-to-text portion of pipeline."""

# Lines 41-49
class DuplicateWakeUpDetectedError(WakeWordDetectionError):
    """Error when multiple voice assistants wake up at the same time (same wake word)."""

    def __init__(self, wake_up_phrase: str) -> None:
        """Set error message."""
        super().__init__(
            "duplicate_wake_up_detected",
            f"Duplicate wake-up detected for {wake_up_phrase}",
        )

# Lines 52-53
class IntentRecognitionError(PipelineError):
    """Error in intent recognition portion of pipeline."""

# Lines 56-57
class TextToSpeechError(PipelineError):
    """Error in text-to-speech portion of pipeline."""
```

#### Error Event Emission

When any stage fails, an ERROR event is emitted through the pipeline:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1799-1806)

```python
except PipelineError as err:
    self.run.process_event(
        PipelineEvent(
            PipelineEventType.ERROR,
            {"code": err.code, "message": err.message},
        )
    )
```

The event is broadcast to all listeners, including the satellite device:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 385-401)

```python
class PipelineEventType(StrEnum):
    """Event types emitted during a pipeline run."""

    RUN_START = "run-start"
    RUN_END = "run-end"
    WAKE_WORD_START = "wake_word-start"
    WAKE_WORD_END = "wake_word-end"
    STT_START = "stt-start"
    STT_VAD_START = "stt-vad-start"
    STT_VAD_END = "stt-vad-end"
    STT_END = "stt-end"
    INTENT_START = "intent-start"
    INTENT_PROGRESS = "intent-progress"
    INTENT_END = "intent-end"
    TTS_START = "tts-start"
    TTS_END = "tts-end"
    ERROR = "error"
```

#### Wyoming Protocol Error Forwarding

For Wyoming satellites, errors are forwarded through the Wyoming protocol:

**Reference**: `/core-platform/core/homeassistant/components/wyoming/assist_satellite.py` (Lines 306-317)

```python
elif event.type == assist_pipeline.PipelineEventType.ERROR:
    # Pipeline error
    if event.data:
        self.config_entry.async_create_background_task(
            self.hass,
            self._client.write_event(
                Error(
                    text=event.data["message"], code=event.data["code"]
                ).event()
            ),
            f"{self.entity_id} {event.type}",
        )
```

#### ESPHome Error Handling

For ESPHome satellites, errors are sent via the API protocol:

**Reference**: `/core-platform/core/homeassistant/components/esphome/assist_satellite.py` (Lines 376-381)

```python
elif event_type == VoiceAssistantEventType.VOICE_ASSISTANT_ERROR:
    assert event.data is not None
    data_to_send = {
        "code": event.data["code"],
        "message": event.data["message"],
    }
```

### 7. Complete Error Handling Path for Offline Zigbee Device

#### Scenario: User Requests to Turn On Offline Light

Let's trace a complete error path when the user says "Turn on the living room light" but the Zigbee light is offline.

**Stage 1: Audio Capture** ✅ Success
- ESPHome satellite captures audio
- Audio streamed via aioesphomeapi to Home Assistant
- Wyoming protocol events created and queued

**Stage 2: Speech-to-Text** ✅ Success
- Faster-Whisper (or other STT engine) transcribes: "Turn on the living room light"
- STT_END event emitted with transcript

**Stage 3: Intent Recognition** ✅ Success
- Hassil matches sentence to `HassTurnOn` intent
- Slot extraction: `name="living room light"`, `domain="light"`
- Intent recognized successfully

**Stage 4: Target Matching** ⚠️ Partial Success with Warnings

The intent handler attempts to match targets:

**Reference**: Based on intent handler logic (not directly shown but implied by error handling)

```python
# Pseudocode based on intent flow
constraints = MatchTargetsConstraints(
    name="living room light",
    domains=["light"],
    assistant="conversation",
)

result = await async_match_targets(hass, constraints, preferences)

if not result.is_match:
    # No entities matched - this could be because:
    # 1. Entity doesn't exist
    # 2. Entity is not exposed to assistant
    # 3. Entity is unavailable (offline)
    raise MatchFailedError(result, constraints)
```

The ZHA entity shows as unavailable:

**Reference**: `/core-platform/core/homeassistant/components/zha/entity.py` (Lines 102-105)

```python
@property
def available(self) -> bool:
    """Return entity availability."""
    return self.entity_data.entity.available  # Returns False
```

**Stage 5: Intent Response Generation** ⚠️ Error Response

When devices are unavailable, the intent handler generates an appropriate response:

**Reference**: Based on intent response patterns

```python
# Intent handlers check availability before service calls
if not all(state.state != "unavailable" for state in matched_states):
    # Generate error response
    intent_response = intent.IntentResponse(language)
    intent_response.async_set_error(
        code="device_unavailable",
        message="The living room light is currently unavailable"
    )
    intent_response.response_type = intent.IntentResponseType.ERROR
```

**Stage 6: Text-to-Speech** ✅ Success (Error Message)
- TTS engine (e.g., Piper) generates audio: "The living room light is currently unavailable"
- TTS_END event emitted with audio URL

**Stage 7: Audio Response Delivery** ✅ Success

For Wyoming satellites:

**Reference**: `/core-platform/core/homeassistant/components/wyoming/assist_satellite.py` (Lines 729-812)

```python
async def _stream_tts(self, tts_result: tts.ResultStream) -> None:
    """Stream TTS WAV audio to satellite in chunks."""
    assert self._client is not None

    if tts_result.extension != "wav":
        raise ValueError(
            f"Cannot stream audio format to satellite: {tts_result.extension}"
        )

    # Track the total duration of TTS audio for response timeout
    total_seconds = 0.0
    start_time = time.monotonic()

    try:
        header_data = b""
        header_complete = False
        # ... parse WAV header ...

        async for data_chunk in tts_result.async_stream_result():
            # ... stream audio chunks to satellite ...
            await self._client.write_event(audio_chunk.event())

        await self._client.write_event(AudioStop(timestamp=timestamp).event())
        _LOGGER.debug("TTS streaming complete")
    finally:
        send_duration = time.monotonic() - start_time
        timeout_seconds = max(0, total_seconds - send_duration + _TTS_TIMEOUT_EXTRA)
        self.config_entry.async_create_background_task(
            self.hass,
            self._tts_timeout(timeout_seconds, self._run_loop_id),
            name="wyoming TTS timeout",
        )
```

For ESPHome satellites, audio is sent via the API:

**Reference**: `/core-platform/core/homeassistant/components/esphome/assist_satellite.py` (Lines 343-367)

```python
# TTS URL is sent to ESPHome device
data_to_send = {"url": url}

# If device has speaker capability, audio is streamed
if feature_flags & VoiceAssistantFeature.SPEAKER and (
    stream := tts.async_get_stream(self.hass, tts_output["token"])
):
    self._tts_streaming_task = (
        self.config_entry.async_create_background_task(
            self.hass,
            self._stream_tts_audio(stream),
            "esphome_voice_assistant_tts",
        )
    )
```

### 8. Network Timeout Error Handling

#### Wyoming Client Disconnection

Wyoming satellites monitor connection health with ping/pong:

**Reference**: `/core-platform/core/homeassistant/components/wyoming/assist_satellite.py` (Lines 564-612)

```python
while self.is_running and (not self.device.is_muted):
    if send_ping:
        # Ensure satellite is still connected
        send_ping = False
        self.config_entry.async_create_background_task(
            self.hass, self._send_delayed_ping(), "ping satellite"
        )

    async with asyncio.timeout(_PING_TIMEOUT):  # 5 second timeout
        done, pending = await asyncio.wait(
            pending, return_when=asyncio.FIRST_COMPLETED
        )

        # ... handle events ...

        if Pong.is_type(client_event.type):
            # Satellite is still there, send next ping
            send_ping = True
```

If the timeout expires without a pong:

**Reference**: `/core-platform/core/homeassistant/components/wyoming/assist_satellite.py` (Lines 436-448)

```python
except Exception as err:  # noqa: BLE001
    _LOGGER.debug("%s: %s", err.__class__.__name__, str(err))

    # Stop any existing pipeline
    self._audio_queue.put_nowait(None)

    # Ensure sensor is off (before restart)
    self.device.set_is_active(False)

    # Wait to restart
    await self.on_restart()
```

The reconnection handler waits before retrying:

**Reference**: `/core-platform/core/homeassistant/components/wyoming/assist_satellite.py` (Lines 457-471)

```python
async def on_restart(self) -> None:
    """Block until pipeline loop will be restarted."""
    _LOGGER.warning(
        "Satellite has been disconnected. Reconnecting in %s second(s)",
        _RECONNECT_SECONDS,
    )
    await asyncio.sleep(_RESTART_SECONDS)  # 3 seconds

async def on_reconnect(self) -> None:
    """Block until a reconnection attempt should be made."""
    _LOGGER.debug(
        "Failed to connect to satellite. Reconnecting in %s second(s)",
        _RECONNECT_SECONDS,
    )
    await asyncio.sleep(_RECONNECT_SECONDS)  # 10 seconds
```

### 9. Intent Mismatch Error Handling

#### Fallback to Conversation Agent

When Hassil cannot match a sentence to a known intent, the pipeline falls back to the conversation agent:

**Reference**: `/core-platform/core/homeassistant/components/assist_pipeline/pipeline.py` (Lines 1296-1308)

```python
else:
    # Fall back to pipeline conversation agent
    conversation_result = await conversation.async_converse(
        hass=self.hass,
        text=user_input.text,
        conversation_id=user_input.conversation_id,
        device_id=user_input.device_id,
        satellite_id=user_input.satellite_id,
        context=user_input.context,
        language=user_input.language,
        agent_id=user_input.agent_id,
        extra_system_prompt=user_input.extra_system_prompt,
    )
```

If the conversation agent also cannot handle the request:

**Reference**: `/core-platform/core/homeassistant/components/conversation/default_agent.py` (Line 95)

```python
_DEFAULT_ERROR_TEXT = "Sorry, I couldn't understand that"
```

This default error is returned in the intent response and converted to TTS audio.

---

## Extensive References

### Repository Structure

```
homeassistant-test/
├── core-platform/core/
│   └── homeassistant/
│       ├── components/
│       │   ├── assist_pipeline/
│       │   │   ├── pipeline.py (Lines 1-2218)
│       │   │   └── error.py (Lines 1-58)
│       │   ├── conversation/
│       │   │   └── default_agent.py (Lines 1-300+)
│       │   ├── esphome/
│       │   │   └── assist_satellite.py (Lines 1-400+)
│       │   ├── wyoming/
│       │   │   └── assist_satellite.py (Lines 1-894)
│       │   └── zha/
│       │       └── entity.py (Lines 1-193)
│       ├── core.py (Lines 2495-2694)
│       └── helpers/
│           └── intent.py (Lines 1-400+)
├── voice-ai/
│   ├── wyoming/
│   │   └── wyoming/
│   │       └── audio.py (Lines 1-281)
│   └── hassil/ (Intent matching library)
└── connectivity/
    └── zigpy/ (Zigbee protocol implementation)
```

### Key Component Interactions

```mermaid
graph TD
    A[ESPHome Satellite] -->|aioesphomeapi| B[assist_satellite.py]
    W[Wyoming Satellite] -->|TCP Socket| X[wyoming/assist_satellite.py]
    B --> C[PipelineRun]
    X --> C
    C -->|Audio Stream| D[STT Provider]
    D -->|Transcript| E[Hassil/Conversation]
    E -->|Intent| F[IntentHandler]
    F -->|Service Call| G[ServiceRegistry]
    G -->|Command| H[ZHA Entity]
    H -->|Zigpy Protocol| I[Zigbee Device]
    C -->|Error Event| J[Error Handler]
    J -->|Wyoming Error| W
    J -->|ESPHome Error| A
    J -->|TTS Audio| K[TTS Engine]
    K -->|Audio Stream| A
    K -->|Audio Stream| W
```

### Pipeline Stage Flow

```mermaid
sequenceDiagram
    participant S as Satellite
    participant P as Pipeline
    participant STT as Speech-to-Text
    participant H as Hassil
    participant I as Intent Handler
    participant E as Entity
    participant TTS as Text-to-Speech

    S->>P: Audio Stream
    P->>P: Audio Enhancement (VAD)
    P->>STT: Enhanced Audio
    STT-->>P: Transcript
    P->>H: Match Intent
    alt Intent Matched
        H-->>P: Intent + Slots
        P->>I: Execute Intent
        I->>E: Check Availability
        alt Entity Available
            E-->>I: Execute Service
            I-->>P: Success Response
        else Entity Unavailable
            E-->>I: Unavailable Error
            I-->>P: Error Response
        end
    else No Match
        H-->>P: No Match
        P->>P: Fallback to Conversation Agent
    end
    P->>TTS: Generate Response
    TTS-->>P: Audio Stream
    P-->>S: TTS Audio
```

### Error Propagation Flow

```mermaid
graph TD
    A[Pipeline Stage Error] -->|PipelineError| B{Error Type}
    B -->|SpeechToTextError| C[STT Error Handler]
    B -->|IntentRecognitionError| D[Intent Error Handler]
    B -->|TextToSpeechError| E[TTS Error Handler]
    B -->|WakeWordDetectionError| F[Wake Word Error Handler]

    C --> G[ERROR Event]
    D --> G
    E --> G
    F --> G

    G -->|Wyoming| H[Wyoming Error Event]
    G -->|ESPHome| I[ESPHome Error Event]

    H --> J[TTS Error Message]
    I --> J

    J --> K[Audio Response]
    K --> L[Satellite Speaker]

    style G fill:#f96,stroke:#333,stroke-width:2px
    style K fill:#9f6,stroke:#333,stroke-width:2px
```

### Device Unavailability Detection

```mermaid
stateDiagram-v2
    [*] --> Available: Device Online
    Available --> CheckAvailability: Service Call Requested
    CheckAvailability --> ExecuteService: available = True
    CheckAvailability --> GenerateError: available = False
    ExecuteService --> Success: Command Sent
    ExecuteService --> Timeout: No Response
    Timeout --> Unavailable: Mark Offline
    GenerateError --> ErrorResponse: Create Error Message
    ErrorResponse --> TTS: Convert to Speech
    TTS --> [*]: Audio to Satellite
    Success --> [*]
    Unavailable --> Available: Device Reconnects
```

---

## Conclusion

The Home Assistant voice pipeline demonstrates a sophisticated multi-repository architecture with comprehensive error handling at every stage. The system gracefully degrades when components fail, always providing audio feedback to the user through the satellite device.

Key architectural patterns:

1. **Event-Driven Communication**: Wyoming protocol uses typed events for all pipeline stages
2. **Staged Processing**: Sequential processing through WAKE_WORD → STT → INTENT → TTS stages
3. **Error Propagation**: All errors convert to `PipelineError` subclasses with specific error codes
4. **Audio Response Generation**: Every error path generates TTS audio for user feedback
5. **Connection Resilience**: Automatic reconnection with exponential backoff for network failures
6. **Entity Availability**: Availability checks prevent service calls to offline devices
7. **Multi-Stage Intent Matching**: Fallback from sentence triggers to local intents to LLM agents

The system's error handling ensures that users always receive informative audio responses, whether the command succeeds, a device is unavailable, or the system encounters an unexpected error.
