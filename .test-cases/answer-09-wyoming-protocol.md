# Wyoming Protocol Version Compatibility Across Voice AI Ecosystem

## Executive Summary

The Wyoming protocol is a peer-to-peer communication protocol used across the Open Home Foundation voice AI ecosystem for connecting voice services. The protocol is implemented as JSONL (JSON Lines) with optional binary payloads, primarily for PCM audio data. Version compatibility is managed through a version field in each event message, with the current implementations ranging from Wyoming library v1.5.4 to v1.8.0 across different components.

**Version Implementation Status:**
- **Core Wyoming Library**: v1.8.0 (latest) - `/voice-ai/wyoming/pyproject.toml:3`
- **Home Assistant Integration**: v1.7.2 - `/core-platform/core/homeassistant/components/wyoming/manifest.json:16`
- **Wyoming Faster-Whisper (STT)**: v3.0.2, Requires Wyoming >=1.8,<2 - `/voice-ai/wyoming-faster-whisper/pyproject.toml:3,25`
- **Wyoming OpenWakeWord**: v2.1.0, Requires Wyoming >=1.8,<2 - `/voice-ai/wyoming-openwakeword/pyproject.toml:7,29`
- **Wyoming Satellite**: v1.4.1, Uses Wyoming ==1.5.4 (pinned) - `/voice-ai/wyoming-satellite/pyproject.toml:7,27`

**Protocol Version Mechanism:**
The protocol includes a `version` field in every event header written to the wire (lines 114, 192 in `/voice-ai/wyoming/wyoming/event.py`). However, the reading side does NOT validate or enforce version compatibility - it simply parses whatever version is present. This creates a forward-compatible protocol where newer clients can communicate with older servers as long as they don't use newer event types.

**Breaking Change Risk Areas:**
1. **New Event Types**: Adding new event types is backward compatible (older clients ignore unknown types)
2. **Modified Event Fields**: Changing required fields in existing events breaks compatibility
3. **Audio Format Assumptions**: Hardcoded sample rates (16kHz STT, 22.05kHz TTS) in Home Assistant
4. **Streaming Support Flags**: New streaming capabilities require info message coordination

**Audio Format Negotiation:**
The protocol uses an explicit audio format declaration with each audio stream via `AudioStart` events containing `rate`, `width`, and `channels` fields (lines 88-116 in `/voice-ai/wyoming/wyoming/audio.py`). The `AudioChunkConverter` class (lines 142-198) provides runtime format conversion using `audioop`/`pyaudioop` for sample rate, bit depth, and channel conversion. However, Home Assistant hardcodes audio parameters (16kHz, 16-bit, mono for STT; accepts variable formats for TTS) rather than negotiating dynamically.

**Complete Voice Pipeline Flow:**
```
Satellite → Wake Word Detection → STT → Intent Recognition → Intent Handling → TTS → Audio Output
```
Each stage communicates via Wyoming protocol events with specific audio format requirements at handoff points.

**Coordination Required for Upgrades:**
When upgrading any single component, version compatibility follows these patterns:
- Wyoming Library upgrades: Generally safe if using semantic versioning ranges (>=1.x,<2)
- Wyoming Satellite: Pinned to 1.5.4, requires explicit upgrade coordination
- Home Assistant: Lags behind (1.7.2) but compatible with newer services due to forward compatibility
- Service Components: Use flexible version ranges for automatic updates within major version

## Detailed Analysis

### Wyoming Protocol Architecture

The Wyoming protocol is fundamentally a line-oriented JSON protocol with optional binary payloads, designed for simplicity and language/platform independence. The specification is documented in `/voice-ai/wyoming/README.md:1-435`.

#### Protocol Message Format

Each message consists of three parts (lines 5-52 in `/voice-ai/wyoming/README.md`):

1. **JSON Header Line** (UTF-8, ends with `\n`):
   ```json
   {"type": "event-type", "data": {...}, "data_length": N, "payload_length": M, "version": "X.Y.Z"}\n
   ```

2. **Additional Data** (optional, exactly `data_length` bytes):
   - Extended JSON object merged with header `data`
   - Used when event data is too large for single line

3. **Binary Payload** (optional, exactly `payload_length` bytes):
   - Raw PCM audio samples for audio-chunk events
   - Immediately follows additional data or header

#### Version Field Implementation

The version field is automatically injected during event serialization:

**Writing Events** (`/voice-ai/wyoming/wyoming/event.py:112-138`):
```python
async def async_write_event(event: Event, writer: asyncio.StreamWriter):
    event_dict: Dict[str, Any] = event.to_dict()
    event_dict[_VERSION] = _VERSION_NUMBER  # Line 114: Adds version from __version__

    data_dict = event_dict.pop(_DATA, None)
    data_bytes: Optional[bytes] = None
    if data_dict:
        data_bytes = json.dumps(data_dict, ensure_ascii=False).encode("utf-8")
        event_dict[_DATA_LENGTH] = len(data_bytes)

    if event.payload:
        event_dict[_PAYLOAD_LENGTH] = len(event.payload)
```

**Reading Events** (`/voice-ai/wyoming/wyoming/event.py:82-109`):
```python
async def async_read_event(reader: asyncio.StreamReader) -> Optional[Event]:
    try:
        json_line = await reader.readline()
        if not json_line:
            return None

        event_dict = json.loads(json_line)
        # Note: Version field is parsed but NOT validated

        data_length = event_dict.get(_DATA_LENGTH)
        if (data_length is not None) and (data_length > 0):
            # Merge data
            data_bytes = await reader.readexactly(data_length)
            data_dict = event_dict.get(_DATA, {})
            data_dict.update(json.loads(data_bytes))
            event_dict[_DATA] = data_dict

        payload_length = event_dict.get(_PAYLOAD_LENGTH)
        payload: Optional[bytes] = None
        if (payload_length is not None) and (payload_length > 0):
            payload = await reader.readexactly(payload_length)

        return Event(
            type=event_dict[_TYPE],
            data=event_dict.get(_DATA, {}),
            payload=payload
        )
```

**Critical Observation**: The version field is present in the wire format but is never validated during deserialization. This means:
- Clients can send any version string
- Servers ignore version mismatches
- Compatibility is enforced only through event type checking and field presence

### Version Distribution Across Components

#### Wyoming Core Library

**Location**: `/voice-ai/wyoming/`
**Current Version**: 1.8.0 (`/voice-ai/wyoming/pyproject.toml:3`)

This is the reference implementation providing:
- Event serialization/deserialization (`event.py`)
- Audio format handling (`audio.py`)
- Client/server abstractions (`client.py`, `server.py`)
- Info message structures (`info.py`)
- Domain-specific events (ASR, TTS, wake, handle, intent)

**Version History** (`/voice-ai/wyoming/CHANGELOG.md:1-94`):
- **1.8.0**: ZeroConf fixes
- **1.7.2**: Fix event data being None
- **1.7.1**: Loosen Python version requirement
- **1.7.0**: Add streaming support for TTS, handle, and ASR; add context to more events
- **1.6.2**: Fix HTTP requirements
- **1.6.1**: Migrate to pyproject.toml, add language to transcript
- **1.6.0**: Update run-pipeline bidirectional communication, satellite info updates, mic/snd to info
- **1.5.4**: Add voice timer support, phrase field to wake model info
- **1.5.3**: Add phrase to wake word model, tests to CI
- **1.5.2**: Fix missing VERSION file
- **1.5.1**: Add version to info artifacts, use Python package version in Wyoming JSON header
- **1.5.0**: Add ping/pong, satellite connection messages
- **1.4.2**: Add streaming-started and streaming-stopped
- **1.3.0**: Add intent and satellite to info, context to intent/handle, internal audioop replacement, zeroconf

#### Home Assistant Wyoming Integration

**Location**: `/core-platform/core/homeassistant/components/wyoming/`
**Wyoming Version**: 1.7.2 (`/core-platform/core/homeassistant/components/wyoming/manifest.json:16`)

**Integration Responsibilities**:
1. **Service Discovery**: Connects to Wyoming services via TCP
2. **Info Retrieval**: Queries service capabilities via Describe→Info exchange
3. **Platform Setup**: Creates STT, TTS, Wake Word, Conversation entities based on info
4. **Request Handling**: Translates Home Assistant requests to Wyoming protocol events

**Service Info Loading** (`/core-platform/core/homeassistant/components/wyoming/data.py:101-134`):
```python
async def load_wyoming_info(
    host: str,
    port: int,
    retries: int = _INFO_RETRIES,
    retry_wait: float = _INFO_RETRY_WAIT,
    timeout: float = _INFO_TIMEOUT,
) -> Info | None:
    """Load info from Wyoming server."""
    wyoming_info: Info | None = None

    for _ in range(retries + 1):
        try:
            async with AsyncTcpClient(host, port) as client, asyncio.timeout(timeout):
                # Describe -> Info
                await client.write_event(Describe().event())
                while True:
                    event = await client.read_event()
                    if event is None:
                        raise WyomingError("Connection closed unexpectedly")

                    if Info.is_type(event.type):
                        wyoming_info = Info.from_event(event)
                        break  # while
```

This info exchange establishes capability discovery:
- Available ASR/TTS/Wake/Intent models
- Supported languages per model
- Streaming capabilities flags
- Audio format preferences (mic/snd)

#### Wyoming Faster-Whisper (STT Service)

**Location**: `/voice-ai/wyoming-faster-whisper/`
**Version**: 3.0.2 (`/voice-ai/wyoming-faster-whisper/pyproject.toml:3`)
**Wyoming Dependency**: `wyoming>=1.8,<2` (`/voice-ai/wyoming-faster-whisper/pyproject.toml:25`)

Implements speech-to-text using Faster Whisper library. Key integration points:

**Service Initialization** (`/voice-ai/wyoming-faster-whisper/wyoming_faster_whisper/__main__.py:20-150`):
```python
from wyoming.info import AsrModel, AsrProgram, Attribution, Info
from wyoming.server import AsyncServer, AsyncTcpServer

async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--uri", required=True, help="unix:// or tcp://")
    parser.add_argument("--model", default=AUTO_MODEL)
    parser.add_argument("--language", default=AUTO_LANGUAGE)
    # ... more arguments
    args = parser.parse_args()

    # Create Info message describing ASR capabilities
    # Start server accepting Wyoming protocol connections
```

**Audio Processing**: Expects 16kHz, 16-bit, mono PCM audio. The service handles:
- `Transcribe` event to start recognition (with optional language parameter)
- `AudioStart`, `AudioChunk`, `AudioStop` events for audio stream
- Returns `Transcript` event with recognized text

#### Wyoming OpenWakeWord (Wake Detection)

**Location**: `/voice-ai/wyoming-openwakeword/`
**Version**: 2.1.0 (`/voice-ai/wyoming-openwakeword/pyproject.toml:7`)
**Wyoming Dependency**: `wyoming>=1.8,<2` (`/voice-ai/wyoming-openwakeword/pyproject.toml:29`)

Implements wake word detection using OpenWakeWord models.

**Service Flow** (`/voice-ai/wyoming-openwakeword/wyoming_openwakeword/__main__.py:19-139`):
```python
async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--uri", default="stdio://", help="unix:// or tcp://")
    parser.add_argument("--custom-model-dir", action="append", default=[])
    parser.add_argument("--threshold", type=float, default=0.5)
    parser.add_argument("--trigger-level", type=int, default=1)
    args = parser.parse_args()

    state = State()

    # Load custom wake word models
    for custom_model_dir_str in args.custom_model_dir:
        custom_model_dir = Path(custom_model_dir_str)
        for model_path in custom_model_dir.glob("*.tflite"):
            # Register model

    # Start server
    server = AsyncServer.from_uri(args.uri)
    await server.run(partial(OpenWakeWordEventHandler, args.threshold, ...))
```

Processes `Detect` requests with continuous audio stream, emits `Detection` when wake word detected.

#### Wyoming Satellite

**Location**: `/voice-ai/wyoming-satellite/`
**Version**: 1.4.1 (`/voice-ai/wyoming-satellite/pyproject.toml:7`)
**Wyoming Dependency**: `wyoming==1.5.4` (PINNED) (`/voice-ai/wyoming-satellite/pyproject.toml:27`)

**Critical Version Pinning**: Unlike other services, the satellite pins Wyoming to exactly 1.5.4. This is significant because:

1. **Missing Features**: Version 1.5.4 predates several protocol additions:
   - Streaming ASR/TTS/Handle (added in 1.7.0)
   - Updated run-pipeline bidirectional communication (added in 1.6.0)
   - Language field in transcript (added in 1.6.1)

2. **Compatibility Strategy**: By pinning to 1.5.4, satellite maintains compatibility with this older protocol version while servers can be newer (forward compatible).

**Satellite Architecture** (`/voice-ai/wyoming-satellite/wyoming_satellite/satellite.py:1-300`):
```python
class SatelliteBase:
    """Base class for satellites."""

    def __init__(self, settings: SatelliteSettings) -> None:
        self.settings = settings
        self.server_id: Optional[str] = None
        self._state = State.NOT_STARTED

        # Microphone, speaker, wake, event task management
        self._mic_task: Optional[asyncio.Task] = None
        self._snd_task: Optional[asyncio.Task] = None
        self._wake_task: Optional[asyncio.Task] = None
        self._event_task: Optional[asyncio.Task] = None
```

The satellite coordinates:
- Local microphone input
- Local wake word detection (optional)
- Audio streaming to server
- TTS audio output
- Event command execution

### Audio Format Negotiation and Conversion

#### Audio Format Declaration

Audio format is explicitly declared in every audio stream via `AudioStart` events:

**AudioFormat Dataclass** (`/voice-ai/wyoming/wyoming/audio.py:24-36`):
```python
@dataclass
class AudioFormat(DataClassJsonMixin):
    """Base class for events with audio format information."""

    rate: int
    """Hertz"""

    width: int
    """Bytes"""

    channels: int
    """Mono = 1"""
```

**AudioStart Event** (`/voice-ai/wyoming/wyoming/audio.py:88-116`):
```python
@dataclass
class AudioStart(AudioFormat, Eventable):
    """Audio stream has started."""

    timestamp: Optional[int] = None
    """Milliseconds"""

    @staticmethod
    def is_type(event_type: str) -> bool:
        return event_type == _START_TYPE

    def event(self) -> Event:
        return Event(
            type=_START_TYPE,
            data={
                "rate": self.rate,
                "width": self.width,
                "channels": self.channels,
                "timestamp": self.timestamp,
            },
        )
```

#### Audio Chunk Conversion

The `AudioChunkConverter` class provides runtime format conversion:

**Converter Implementation** (`/voice-ai/wyoming/wyoming/audio.py:142-198`):
```python
@dataclass
class AudioChunkConverter:
    """Converts audio chunks using audioop/pyaudioop."""

    rate: Optional[int] = None
    width: Optional[int] = None
    channels: Optional[int] = None
    _ratecv_state = None

    def convert(self, chunk: AudioChunk) -> AudioChunk:
        """Converts sample rate, width, and channels as necessary."""
        if (
            ((self.rate is None) or (chunk.rate == self.rate))
            and ((self.width is None) or (chunk.width == self.width))
            and ((self.channels is None) or (chunk.channels == self.channels))
        ):
            return chunk  # No conversion needed

        audio_bytes = chunk.audio
        width = chunk.width

        # 1. Convert sample width (bit depth)
        if (self.width is not None) and (chunk.width != self.width):
            audio_bytes = audioop.lin2lin(audio_bytes, chunk.width, self.width)
            width = self.width

        # 2. Convert channels (mono/stereo)
        channels = chunk.channels
        if (self.channels is not None) and (chunk.channels != self.channels):
            if self.channels == 1:
                audio_bytes = audioop.tomono(audio_bytes, width, 1.0, 1.0)
            elif self.channels == 2:
                audio_bytes = audioop.tostereo(audio_bytes, width, 1.0, 1.0)
            else:
                raise ValueError(f"Cannot convert to channels: {self.channels}")
            channels = self.channels

        # 3. Resample (change sample rate)
        rate = chunk.rate
        if (self.rate is not None) and (chunk.rate != self.rate):
            audio_bytes, self._ratecv_state = audioop.ratecv(
                audio_bytes,
                width,
                channels,
                chunk.rate,
                self.rate,
                self._ratecv_state,
            )
            rate = self.rate

        return AudioChunk(rate, width, channels, audio_bytes, timestamp=chunk.timestamp)
```

**Conversion Capabilities**:
- **Sample Rate**: Any-to-any resampling using linear interpolation
- **Bit Depth**: Conversion between 8-bit, 16-bit, 24-bit, 32-bit
- **Channels**: Mono ↔ Stereo conversion
- **State Preservation**: Maintains `_ratecv_state` for continuous resampling

#### Home Assistant Audio Format Constraints

**STT Constants** (`/core-platform/core/homeassistant/components/wyoming/const.py:1-11`):
```python
DOMAIN = "wyoming"

SAMPLE_RATE = 16000
SAMPLE_WIDTH = 2
SAMPLE_CHANNELS = 1

ATTR_SPEAKER = "speaker"
```

**STT Implementation** (`/core-platform/core/homeassistant/components/wyoming/stt.py:88-136`):
```python
async def async_process_audio_stream(
    self, metadata: stt.SpeechMetadata, stream: AsyncIterable[bytes]
) -> stt.SpeechResult:
    """Process an audio stream to STT service."""
    try:
        async with AsyncTcpClient(self.service.host, self.service.port) as client:
            # Set transcription language
            await client.write_event(Transcribe(language=metadata.language).event())

            # Begin audio stream with HARDCODED format
            await client.write_event(
                AudioStart(
                    rate=SAMPLE_RATE,      # 16000 Hz
                    width=SAMPLE_WIDTH,    # 2 bytes (16-bit)
                    channels=SAMPLE_CHANNELS,  # 1 (mono)
                ).event(),
            )

            async for audio_bytes in stream:
                chunk = AudioChunk(
                    rate=SAMPLE_RATE,
                    width=SAMPLE_WIDTH,
                    channels=SAMPLE_CHANNELS,
                    audio=audio_bytes,
                )
                await client.write_event(chunk.event())
```

**TTS Implementation** (`/core-platform/core/homeassistant/components/wyoming/tts.py:118-161`):
```python
async def async_get_tts_audio(self, message, language, options):
    """Load TTS from TCP socket."""
    # ... setup ...

    async with AsyncTcpClient(self.service.host, self.service.port) as client:
        synthesize = Synthesize(text=message, voice=voice)
        await client.write_event(synthesize.event())

        with io.BytesIO() as wav_io:
            wav_writer: wave.Wave_write | None = None
            while True:
                event = await client.read_event()
                if AudioChunk.is_type(event.type):
                    chunk = AudioChunk.from_event(event)
                    if wav_writer is None:
                        # Extract format from first chunk
                        wav_writer = wave.open(wav_io, "wb")
                        wav_writer.setframerate(chunk.rate)
                        wav_writer.setsampwidth(chunk.width)
                        wav_writer.setnchannels(chunk.channels)

                    wav_writer.writeframes(chunk.audio)
```

**Key Observations**:
1. **STT**: Home Assistant sends audio at fixed 16kHz, 16-bit, mono
2. **TTS**: Home Assistant accepts any format returned by service
3. **No Dynamic Negotiation**: Formats are predetermined, not negotiated
4. **Service Responsibility**: Services must handle format conversion internally if needed

#### Satellite Audio Format Handling

**Microphone Settings** (`/voice-ai/wyoming-satellite/wyoming_satellite/settings.py:40-60`):
```python
@dataclass
class MicSettings:
    """Microphone settings."""

    rate: int = 16000
    """Sample rate of mic audio (hertz)"""

    width: int = 2
    """Sample width of mic audio (bytes)"""

    channels: int = 1
    """Sample channels in mic audio"""

    samples_per_chunk: int = 1024
    """Number of samples per audio chunk"""

    volume_multiplier: float = 1.0
    """Multiply audio samples by this value"""

    channel_index: Optional[int] = None
    """Index of microphone channel to use. When not set, all input channels are used as-is."""
```

**Sound Output Settings** (`/voice-ai/wyoming-satellite/wyoming_satellite/settings.py:86-93`):
```python
@dataclass
class SndSettings:
    """Sound output settings."""

    rate: int = 22050
    """Sample rate of output audio (hertz)"""

    width: int = 2
    """Sample width of output audio (bytes)"""

    channels: int = 1
    """Sample channels in output audio"""
```

**Wake Word Settings** (`/voice-ai/wyoming-satellite/wyoming_satellite/settings.py:122-126`):
```python
@dataclass
class WakeSettings:
    """Wake word detection settings."""

    rate: int = 16000
    """Sample rate of wake word audio (hertz)"""

    width: int = 2
    """Sample width of wake word audio (bytes)"""
```

The satellite uses external processes for audio I/O and can specify different formats for each service via command-line arguments (`/voice-ai/wyoming-satellite/wyoming_satellite/__main__.py:51-146`).

### Complete Voice Pipeline Flow

The following diagrams illustrate the complete voice interaction pipeline from wake word to response:

```mermaid
graph TB
    subgraph "Wyoming Satellite"
        MIC[Microphone Input<br/>16kHz 16-bit mono]
        WAKE_LOCAL[Local Wake Detection<br/>Optional]
        SPEAKER[Speaker Output<br/>22.05kHz 16-bit]
    end

    subgraph "Wyoming Services"
        WAKE_SVC[Wake Service<br/>wyoming-openwakeword]
        STT_SVC[STT Service<br/>wyoming-faster-whisper]
        TTS_SVC[TTS Service<br/>wyoming-piper]
    end

    subgraph "Home Assistant Server"
        PIPELINE[Voice Pipeline]
        INTENT[Intent Recognition]
        HANDLE[Intent Handler]
    end

    MIC -->|Audio Stream| WAKE_LOCAL
    WAKE_LOCAL -->|Detection| PIPELINE
    MIC -->|Audio Stream via TCP| WAKE_SVC
    WAKE_SVC -->|Detection Event| PIPELINE
    PIPELINE -->|Audio Stream| STT_SVC
    STT_SVC -->|Transcript Event| INTENT
    INTENT -->|Intent Event| HANDLE
    HANDLE -->|Response Text| TTS_SVC
    TTS_SVC -->|Audio Stream| SPEAKER

    style MIC fill:#e1f5ff
    style SPEAKER fill:#e1f5ff
    style PIPELINE fill:#ffe1e1
    style STT_SVC fill:#f0f0f0
    style TTS_SVC fill:#f0f0f0
    style WAKE_SVC fill:#f0f0f0
```

#### Stage 1: Wake Word Detection

**Local Wake Detection Path** (when satellite has local wake service):

```mermaid
sequenceDiagram
    participant Mic as Microphone
    participant Sat as Wyoming Satellite
    participant Wake as Wake Service<br/>(Local)
    participant Server as Home Assistant

    Mic->>Sat: Continuous Audio<br/>(16kHz 16-bit mono)
    Sat->>Wake: detect event
    Sat->>Wake: audio-start (rate=16000, width=2, channels=1)
    loop Until Detection
        Sat->>Wake: audio-chunk + payload
    end
    Wake->>Sat: detection (name=wake_word, timestamp=X)
    Sat->>Server: run-pipeline (wake_word_name=wake_word)
    Sat->>Server: streaming-started
```

**Files**:
- Satellite wake handling: `/voice-ai/wyoming-satellite/wyoming_satellite/satellite.py:283-289`
- Detection event: `/voice-ai/wyoming/wyoming/wake.py`

**Remote Wake Detection Path** (when satellite connects to remote wake service):

```mermaid
sequenceDiagram
    participant Sat as Wyoming Satellite
    participant WakeSvc as wyoming-openwakeword
    participant Server as Home Assistant

    Sat->>WakeSvc: detect event (names=[wake_word_1, wake_word_2])
    Sat->>WakeSvc: audio-start (rate=16000, width=2, channels=1)
    loop Until Detection
        Sat->>WakeSvc: audio-chunk + PCM payload
    end
    WakeSvc->>Sat: detection (name=detected_word, timestamp=X)
    Sat->>Server: run-pipeline (wake_word_name=detected_word)
```

**Event Types** (`/voice-ai/wyoming/README.md:204-214`):
- `detect`: Request detection with optional list of wake word names
- `detection`: Wake word detected with name and timestamp
- `not-detected`: Audio stream ended without detection

#### Stage 2: Speech-to-Text (STT)

```mermaid
sequenceDiagram
    participant Server as Home Assistant
    participant STT as wyoming-faster-whisper
    participant Sat as Wyoming Satellite

    Server->>STT: describe
    STT->>Server: info (asr models, languages, streaming support)

    Note over Server,STT: Pipeline begins
    Sat->>Server: Audio stream starts
    Server->>STT: transcribe (language=en)
    Server->>STT: audio-start (rate=16000, width=2, channels=1)
    loop Audio Streaming
        Sat->>Server: audio-chunk + PCM payload
        Server->>STT: audio-chunk + PCM payload
    end
    Sat->>Server: audio-stop
    Server->>STT: audio-stop

    alt Non-Streaming
        STT->>Server: transcript (text="turn on the lights")
    else Streaming (if supports_transcript_streaming=true)
        STT->>Server: transcript-start
        STT->>Server: transcript-chunk (text="turn on")
        STT->>Server: transcript-chunk (text=" the lights")
        STT->>Server: transcript (text="turn on the lights")
        STT->>Server: transcript-stop
    end
```

**Files**:
- Home Assistant STT: `/core-platform/core/homeassistant/components/wyoming/stt.py:88-136`
- Wyoming ASR events: `/voice-ai/wyoming/wyoming/asr.py`
- Faster Whisper handler: `/voice-ai/wyoming-faster-whisper/wyoming_faster_whisper/faster_whisper_handler.py`

**Audio Format Requirements**:
- Input: 16kHz, 16-bit, mono PCM (hardcoded in Home Assistant)
- Services handle format internally if they need different rates

**Streaming Protocol** (added in Wyoming 1.7.0):
- `transcript-start`: Begin streaming transcript
- `transcript-chunk`: Partial transcript text
- `transcript`: Final complete transcript (for backward compatibility)
- `transcript-stop`: End streaming

#### Stage 3: Intent Recognition and Handling

```mermaid
sequenceDiagram
    participant Server as Home Assistant
    participant Intent as Intent Service
    participant Handle as Handle Service

    Server->>Intent: recognize (text="turn on the lights")

    alt Intent Recognized
        Intent->>Server: intent (name="TurnOn", entities=[{name:"device", value:"lights"}])
        Server->>Handle: intent + entity data

        alt Handle Successful
            Handle->>Server: handled (text="I've turned on the lights")
        else Handle Failed
            Handle->>Server: not-handled (text="I couldn't do that")
        end
    else Intent Not Recognized
        Intent->>Server: not-recognized (text="I didn't understand")
    end
```

**Files**:
- Intent events: `/voice-ai/wyoming/wyoming/intent.py`
- Handle events: `/voice-ai/wyoming/wyoming/handle.py`
- Home Assistant conversation: `/core-platform/core/homeassistant/components/wyoming/conversation.py`

**Streaming Handle Support** (added in Wyoming 1.7.0):
```mermaid
sequenceDiagram
    participant Server as Home Assistant
    participant Handle as Handle Service

    Server->>Handle: transcript (text="tell me about Wyoming")
    Handle->>Server: handled-start (context={})
    Handle->>Server: handled-chunk (text="Wyoming is ")
    Handle->>Server: handled-chunk (text="a voice protocol")
    Handle->>Server: handled (text="Wyoming is a voice protocol")
    Handle->>Server: handled-stop
```

#### Stage 4: Text-to-Speech (TTS)

```mermaid
sequenceDiagram
    participant Server as Home Assistant
    participant TTS as wyoming-piper
    participant Sat as Wyoming Satellite

    Server->>TTS: describe
    TTS->>Server: info (tts voices, languages, speakers, streaming support)

    Server->>TTS: synthesize (text="I've turned on the lights", voice={name:"en_US-amy"})

    TTS->>Server: audio-start (rate=22050, width=2, channels=1)
    loop Audio Generation
        TTS->>Server: audio-chunk + PCM payload
        Server->>Sat: audio-chunk + PCM payload
    end
    TTS->>Server: audio-stop
    Server->>Sat: audio-stop
```

**Files**:
- Home Assistant TTS: `/core-platform/core/homeassistant/components/wyoming/tts.py:118-161`
- Wyoming TTS events: `/voice-ai/wyoming/wyoming/tts.py`

**Audio Format**:
- TTS services can output any format
- Commonly 22.05kHz for speech synthesis
- Home Assistant accepts format from AudioStart event

**Streaming TTS** (added in Wyoming 1.7.0):
```mermaid
sequenceDiagram
    participant Server as Home Assistant
    participant TTS as TTS Service

    Server->>TTS: synthesize-start (voice={name:"en_US-amy"})
    Server->>TTS: synthesize-chunk (text="Wyoming is ")
    Server->>TTS: synthesize-chunk (text="a voice protocol")
    Server->>TTS: synthesize (text="Wyoming is a voice protocol")
    Server->>TTS: synthesize-stop

    TTS->>Server: audio-start
    loop As Text Chunks Arrive
        TTS->>Server: audio-chunk + payload
    end
    TTS->>Server: audio-stop
    TTS->>Server: synthesize-stopped
```

#### Stage 5: Audio Output

```mermaid
sequenceDiagram
    participant Sat as Wyoming Satellite
    participant Snd as Sound Service
    participant Speaker as Speaker Hardware

    Sat->>Snd: audio-start (rate=22050, width=2, channels=1)
    loop Until Complete
        Sat->>Snd: audio-chunk + PCM payload
    end
    Sat->>Snd: audio-stop
    Snd->>Speaker: Play audio
    Snd->>Sat: played
```

**Files**:
- Satellite sound handling: `/voice-ai/wyoming-satellite/wyoming_satellite/satellite.py:271-282`
- Sound events: `/voice-ai/wyoming/wyoming/snd.py`

### Protocol Version Compatibility Matrix

| Component | Wyoming Version | Compatible With | Breaking Changes Risk |
|-----------|----------------|-----------------|----------------------|
| Wyoming Core Library | 1.8.0 | All versions (forward compatible) | Low - additive changes only |
| Home Assistant | 1.7.2 | 1.5.x - 1.8.x | Low - ignores unknown events |
| Faster Whisper | >=1.8,<2 | 1.8.x | Low - uses stable event types |
| OpenWakeWord | >=1.8,<2 | 1.8.x | Low - uses stable event types |
| Satellite | ==1.5.4 | 1.5.4 - 1.8.x (forward compatible) | **HIGH** - pinned to old version |

**Version Compatibility Analysis**:

1. **Forward Compatibility**: Protocol is forward compatible through event type checking
   - Older clients ignore unknown event types
   - Required fields in existing events must remain stable
   - New optional fields can be added without breaking older clients

2. **Backward Compatibility**: Not guaranteed
   - Newer clients using new event types fail with older servers
   - Example: Satellite on Wyoming 1.5.4 cannot use streaming features (added in 1.7.0)

3. **Semantic Versioning**: Components use `>=X.Y,<Z` ranges
   - Major version (1.x) indicates protocol compatibility
   - Minor versions (1.y) add features but maintain compatibility
   - Patch versions (1.x.z) are bug fixes

### Breaking Change Scenarios

#### Scenario 1: Adding Required Fields to Existing Events

**Example**: Adding required `context` field to `Transcript` event

**Impact**:
- Old clients reading new server responses fail due to missing required field
- Old servers cannot process new client requests with additional field

**Mitigation**:
- Always make new fields optional with default values
- Use separate event types for incompatible changes

#### Scenario 2: Changing Audio Format Requirements

**Example**: Service requires 24kHz instead of 16kHz

**Current Handling**:
- Home Assistant hardcodes 16kHz for STT
- Service must accept 16kHz or reject connection

**Proper Handling**:
- Service should advertise required format in `info` message
- Client should convert audio before sending
- Use `AudioChunkConverter` for runtime conversion

**Current Gap**:
The `info` message includes `mic_format` and `snd_format` fields (added in Wyoming 1.6.0), but Home Assistant doesn't use them for format negotiation:

```python
# From /voice-ai/wyoming/wyoming/info.py:206-223
@dataclass
class MicProgram(Artifact):
    """Microphone information."""

    mic_format: AudioFormat
    """Input audio format."""

@dataclass
class SndProgram(Artifact):
    """Sound output information."""

    snd_format: AudioFormat
    """Output audio format."""
```

Home Assistant should query these fields and convert audio accordingly, but currently uses hardcoded constants.

#### Scenario 3: New Event Type Usage

**Example**: Satellite upgraded to Wyoming 1.7.0 to use streaming transcripts

**Problem**:
- Satellite sends `transcript-start`, `transcript-chunk` events
- Server on Wyoming 1.6.x doesn't understand these events
- Ignores streaming events, waits for `transcript` event
- Works due to backward compatibility requirement: final `transcript` still sent

**Protocol Guarantee** (`/voice-ai/wyoming/README.md:170-177`):
> Streaming:
> 3. Original `transcript` event must be sent for backwards compatibility

This design ensures old clients work with new streaming servers.

#### Scenario 4: Protocol Version Negotiation Failure

**Current Reality**: No version negotiation exists

**What Happens**:
1. Client writes event with version "1.8.0"
2. Server reads event, ignores version field
3. Server processes based on event type and available fields
4. If event type unknown → ignored
5. If required field missing → exception

**Better Approach** (not implemented):
```mermaid
sequenceDiagram
    participant Client
    participant Server

    Client->>Server: describe (client_version="1.8.0")
    Server->>Client: info (server_version="1.7.0", capabilities=[...])

    alt Versions Compatible
        Client->>Server: Use common feature set
    else Versions Incompatible
        Client->>Client: Disconnect or use compatibility mode
    end
```

### Serialization and Deserialization Points

#### JSON Serialization

**Event to Dict** (`/voice-ai/wyoming/wyoming/event.py:26-31`):
```python
@dataclass
class Event:
    type: str
    data: Dict[str, Any] = field(default_factory=dict)
    payload: Optional[bytes] = None

    def to_dict(self) -> Dict[str, Any]:
        return {_TYPE: self.type, _DATA: self.data}
```

**Event from Dict** (`/voice-ai/wyoming/wyoming/event.py:29-31`):
```python
@staticmethod
def from_dict(event_dict: Dict[str, Any]) -> "Event":
    return Event(type=event_dict["type"], data=event_dict.get("data", {}))
```

#### Domain-Specific Event Serialization

Each domain (ASR, TTS, Wake, etc.) implements the `Eventable` interface:

**Example: Transcript Event** (`/voice-ai/wyoming/wyoming/asr.py:17-49`):
```python
@dataclass
class Transcript(Eventable):
    """Result of speech to text."""

    text: str
    """Transcribed text."""

    language: Optional[str] = None
    """Language code of transcript (BCP 47)."""

    context: Optional[Dict[str, Any]] = None
    """Context for next interaction."""

    @staticmethod
    def is_type(event_type: str) -> bool:
        return event_type == _TRANSCRIPT_TYPE

    def event(self) -> Event:
        return Event(
            type=_TRANSCRIPT_TYPE,
            data={
                "text": self.text,
                "language": self.language,
                "context": self.context,
            },
        )

    @staticmethod
    def from_event(event: Event) -> "Transcript":
        return Transcript(
            text=event.data["text"],
            language=event.data.get("language"),
            context=event.data.get("context"),
        )
```

**Breaking Change Risk**:
- Changing `text` from required to optional → breaks old clients
- Adding optional `language` field → safe (old clients ignore)
- Renaming `text` to `transcript_text` → breaks all clients

#### DataClass JSON Mixing

The `DataClassJsonMixin` provides automatic serialization for info structures:

**Implementation** (`/voice-ai/wyoming/wyoming/util/dataclasses_json.py`):
```python
class DataClassJsonMixin:
    """Mixin for dataclasses to support JSON serialization."""

    def to_dict(self) -> Dict[str, Any]:
        """Convert dataclass to dictionary."""
        return asdict(self)

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "DataClassJsonMixin":
        """Create dataclass from dictionary."""
        return cls(**data)
```

**Used By**:
- `Attribution` (model attribution info)
- `Artifact` (base class for models/voices)
- `AsrModel`, `TtsVoice`, `WakeModel`, etc.
- `AudioFormat`

**Serialization Points**:
1. **Event Writing**: `/voice-ai/wyoming/wyoming/event.py:112-138` (async), `187-216` (sync)
2. **Event Reading**: `/voice-ai/wyoming/wyoming/event.py:82-109` (async), `148-184` (sync)
3. **Info Message**: `/voice-ai/wyoming/wyoming/info.py:260-292`
4. **Domain Events**: Individual `event()` and `from_event()` methods in each domain module

### Audio Format Incompatibility Handling

#### Runtime Format Conversion

When audio format mismatches occur, the `AudioChunkConverter` provides runtime conversion:

**Usage Example** (`/voice-ai/wyoming/wyoming/audio.py:236-277`):
```python
def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--rate", type=int)
    parser.add_argument("--width", type=int)
    parser.add_argument("--channels", type=int)
    parser.add_argument("--samples-per-chunk", type=int, default=1024)
    args = parser.parse_args()

    converter = AudioChunkConverter(
        rate=args.rate, width=args.width, channels=args.channels
    )

    with io.BytesIO(sys.stdin.buffer.read()) as input_wav_io, \
         io.BytesIO() as output_wav_io:
        input_wav_file: wave.Wave_read = wave.open(input_wav_io, "rb")
        output_wav_file: wave.Wave_write = wave.open(output_wav_io, "wb")

        with input_wav_file, output_wav_file:
            rate = input_wav_file.getframerate()
            width = input_wav_file.getsampwidth()
            channels = input_wav_file.getnchannels()

            output_wav_file.setframerate(args.rate if args.rate is not None else rate)
            output_wav_file.setsampwidth(args.width if args.width is not None else width)
            output_wav_file.setnchannels(args.channels if args.channels is not None else channels)

            audio_bytes = input_wav_file.readframes(args.samples_per_chunk)
            while audio_bytes:
                chunk = converter.convert(
                    AudioChunk(rate, width, channels, audio_bytes)
                )
                output_wav_file.writeframes(chunk.audio)
                audio_bytes = input_wav_file.readframes(args.samples_per_chunk)
```

#### Satellite Format Handling

The satellite can interface with services expecting different audio formats:

**Microphone to Wake Service** (from `/voice-ai/wyoming-satellite/wyoming_satellite/__main__.py:360-362`):
```python
mic_settings=MicSettings(
    rate=args.mic_command_rate,      # Default: 16000
    width=args.mic_command_width,    # Default: 2
    channels=args.mic_command_channels,  # Default: 1
)
```

**Wake Service Format** (from `/voice-ai/wyoming-satellite/wyoming_satellite/__main__.py:131-146`):
```python
--wake-command-rate  # Default: 16000
--wake-command-width  # Default: 2
--wake-command-channels  # Default: 1
```

**Sound Output Format** (from `/voice-ai/wyoming-satellite/wyoming_satellite/__main__.py:393-395`):
```python
snd_settings=SndSettings(
    rate=args.snd_command_rate,      # Default: 22050
    width=args.snd_command_width,    # Default: 2
    channels=args.snd_command_channels,  # Default: 1
)
```

The satellite spawns external processes for each service and can convert between formats as needed.

#### Format Negotiation Gaps

**Current Implementation Gaps**:

1. **No Dynamic Negotiation**: Formats are predetermined by configuration, not negotiated at runtime

2. **Info Message Ignored**: The `mic_format` and `snd_format` fields in info messages are not used by Home Assistant for format conversion

3. **Hardcoded Assumptions**: Home Assistant assumes:
   - STT accepts 16kHz, 16-bit, mono
   - TTS returns any format (reads from AudioStart)
   - Wake services accept 16kHz, 16-bit, mono

4. **No Format Capability Advertising**: Services don't advertise:
   - Supported input formats
   - Preferred format
   - Format conversion capabilities

**Ideal Implementation**:

```mermaid
sequenceDiagram
    participant Client as Home Assistant
    participant Server as Wyoming Service

    Client->>Server: describe
    Server->>Client: info (required_format={rate:16000, width:2, channels:1}, supported_formats=[...])

    alt Client Can Provide Required Format
        Client->>Server: audio-start with required format
        Client->>Server: audio chunks
    else Client Cannot Provide Required Format
        alt Server Advertises Format Conversion
            Client->>Server: audio-start with client format
            Note over Server: Server converts internally
        else No Conversion Available
            Client->>Client: Use AudioChunkConverter
            Client->>Server: audio-start with required format
            Client->>Server: converted audio chunks
        end
    end
```

### Coordination Required for Component Upgrades

#### Upgrade Scenario Matrix

| Upgrade Path | Compatibility | Notes |
|--------------|---------------|-------|
| Wyoming Library 1.7.x → 1.8.x | ✅ Compatible | Additive changes only |
| Home Assistant 1.7.2 → 1.8.0 | ✅ Compatible | Forward compatible event handling |
| Satellite 1.5.4 → 1.8.0 | ⚠️ Requires Testing | Pinned dependency needs explicit update |
| Service >=1.8,<2 with HA 1.7.2 | ✅ Compatible | Services use newer features, HA ignores unknown events |
| Service 1.5.x with HA 1.7.2 | ✅ Compatible | HA doesn't use streaming features if not advertised |

#### Upgrading Wyoming Core Library

**Steps**:
1. Review CHANGELOG for breaking changes (`/voice-ai/wyoming/CHANGELOG.md`)
2. Test with existing service implementations
3. Update service dependencies in `pyproject.toml`
4. Verify info message compatibility
5. Test event serialization round-trips

**Version 1.7.0 → 1.8.0 Example**:
- No breaking changes
- Only ZeroConf fixes
- All components remain compatible

#### Upgrading Service Components (Faster Whisper, OpenWakeWord)

**Steps**:
1. Check Wyoming dependency range: `wyoming>=X.Y,<Z`
2. Install updated Wyoming library
3. Test info message generation
4. Verify audio event handling
5. Test with Home Assistant integration
6. Update service container/package

**Compatibility Guarantee**:
Services using `>=1.8,<2` automatically receive Wyoming 1.8.x updates without code changes, assuming semantic versioning is followed.

#### Upgrading Home Assistant Integration

**Steps**:
1. Update `manifest.json` Wyoming requirement
2. Test with all service types (ASR, TTS, Wake, Intent, Handle)
3. Verify config flow still works
4. Test device discovery (ZeroConf)
5. Run integration tests
6. Deploy to production

**Critical Test Points**:
- Service info retrieval (`/core-platform/core/homeassistant/components/wyoming/data.py:101-134`)
- STT audio streaming (`/core-platform/core/homeassistant/components/wyoming/stt.py:88-136`)
- TTS audio reception (`/core-platform/core/homeassistant/components/wyoming/tts.py:118-161`)
- Wake word event handling (`/core-platform/core/homeassistant/components/wyoming/wake_word.py`)

#### Upgrading Wyoming Satellite (High Risk)

**Current State**: Pinned to Wyoming 1.5.4

**Risks of Upgrading to 1.8.0**:
1. **Missing Protocol Features**:
   - Streaming ASR (added 1.7.0)
   - Updated run-pipeline bidirectional (added 1.6.0)
   - Language in transcript (added 1.6.1)

2. **Code Dependencies**: Satellite may assume 1.5.4 event structures

3. **Testing Requirements**:
   - All satellite modes (always streaming, VAD streaming, wake streaming)
   - Local vs. remote wake word detection
   - Event command execution
   - TTS playback

**Upgrade Process**:
1. **Review Changes**: Read CHANGELOG.md from 1.5.4 to 1.8.0
2. **Update Code**:
   - Check for new event types used
   - Update info message handling
   - Test satellite-specific events (satellite-connected, streaming-started, etc.)
3. **Update Dependencies**: Change `wyoming==1.5.4` to `wyoming>=1.8,<2`
4. **Comprehensive Testing**:
   - Test matrix: All satellite modes × All wake modes × All TTS modes
   - Verify backward compatibility with servers on 1.5.4-1.8.0
5. **Staged Rollout**: Test on development satellites before production

**Why Pinned?**:
The satellite likely pins Wyoming 1.5.4 because:
- Satellite-specific events were added in 1.5.0 (`satellite-connected`, etc.)
- Major satellite info updates in 1.6.0 required code changes
- Conservative approach: pin to known-working version
- Satellite is edge device with less frequent updates

### Protocol Extension Strategy

#### Adding New Event Types (Safe)

**Process**:
1. Define new event in appropriate domain module
2. Add event type constant
3. Implement `Eventable` interface
4. Add to README.md event types section
5. Update CHANGELOG.md

**Example: Adding Voice Timer Events** (Wyoming 1.5.4):

```python
# /voice-ai/wyoming/wyoming/timer.py
@dataclass
class TimerStarted(Eventable):
    """A new timer has started."""

    id: str
    total_seconds: int
    name: Optional[str] = None
    start_hours: Optional[int] = None
    start_minutes: Optional[int] = None
    start_seconds: Optional[int] = None
    command: Optional[Dict[str, Any]] = None

    @staticmethod
    def is_type(event_type: str) -> bool:
        return event_type == _TIMER_STARTED_TYPE

    def event(self) -> Event:
        return Event(
            type=_TIMER_STARTED_TYPE,
            data={
                "id": self.id,
                "total_seconds": self.total_seconds,
                "name": self.name,
                # ... other fields
            },
        )
```

**Compatibility**: Old clients ignore unknown `timer-started` events.

#### Adding Optional Fields to Existing Events (Safe)

**Process**:
1. Add field to dataclass with default value
2. Include in `event()` serialization
3. Handle missing field in `from_event()` deserialization
4. Update README.md
5. Update CHANGELOG.md

**Example: Adding Language to Transcript** (Wyoming 1.6.1):

```python
@dataclass
class Transcript(Eventable):
    text: str
    language: Optional[str] = None  # Added in 1.6.1
    context: Optional[Dict[str, Any]] = None

    def event(self) -> Event:
        return Event(
            type=_TRANSCRIPT_TYPE,
            data={
                "text": self.text,
                "language": self.language,  # Included in output
                "context": self.context,
            },
        )

    @staticmethod
    def from_event(event: Event) -> "Transcript":
        return Transcript(
            text=event.data["text"],
            language=event.data.get("language"),  # .get() handles missing field
            context=event.data.get("context"),
        )
```

**Compatibility**: Old clients ignore `language` field; new clients receive `None` if not provided.

#### Adding Streaming Variants (Safe with Fallback)

**Process**:
1. Define `*-start`, `*-chunk`, `*-stop` events
2. Add `supports_*_streaming` flag to info message
3. Implement both streaming and non-streaming paths
4. **Critical**: Always send non-streaming event for backward compatibility

**Example: Streaming Transcripts** (Wyoming 1.7.0):

```python
# Server implementation
async def handle_transcribe(self, audio_stream):
    if self.supports_streaming:
        await self.write_event(TranscriptStart().event())
        async for chunk in self.transcribe_streaming(audio_stream):
            await self.write_event(TranscriptChunk(text=chunk).event())

        # CRITICAL: Send final transcript for backward compatibility
        await self.write_event(Transcript(text=final_text).event())
        await self.write_event(TranscriptStop().event())
    else:
        text = await self.transcribe_complete(audio_stream)
        await self.write_event(Transcript(text=text).event())
```

**Client compatibility**:
- Old clients ignore `transcript-start`, `transcript-chunk`, `transcript-stop`
- Old clients process final `transcript` event
- New clients can use streaming chunks for progressive UI updates

#### Breaking Changes (Avoid)

**Never Do**:
1. ❌ Remove event types
2. ❌ Remove required fields from events
3. ❌ Change field types incompatibly (string → int)
4. ❌ Rename fields in existing events
5. ❌ Change event type names

**If Breaking Change Required**:
1. Create new event type (e.g., `transcript-v2`)
2. Maintain old event type for compatibility window
3. Add `deprecated` flag to info message for old type
4. Document migration path in CHANGELOG
5. Coordinate major version bump (2.0.0)

## Extensive References

### Wyoming Core Library

- **Protocol Specification**: `/voice-ai/wyoming/README.md:1-435`
- **Event Serialization**: `/voice-ai/wyoming/wyoming/event.py:1-217`
  - Version field injection: Lines 114, 192
  - Event reading (no validation): Lines 82-109, 148-184
- **Audio Handling**: `/voice-ai/wyoming/wyoming/audio.py:1-281`
  - AudioFormat definition: Lines 24-36
  - AudioChunk: Lines 39-85
  - AudioStart: Lines 88-116
  - AudioStop: Lines 119-138
  - AudioChunkConverter: Lines 142-198
- **Info Messages**: `/voice-ai/wyoming/wyoming/info.py:1-293`
  - AsrProgram streaming support: Lines 73-81
  - TtsProgram streaming support: Lines 106-114
  - HandleProgram streaming support: Lines 128-136
  - MicProgram format: Lines 206-212
  - SndProgram format: Lines 217-223
- **Version Management**: `/voice-ai/wyoming/wyoming/version.py:1-7`
- **CHANGELOG**: `/voice-ai/wyoming/CHANGELOG.md:1-94`

### Home Assistant Integration

- **Manifest**: `/core-platform/core/homeassistant/components/wyoming/manifest.json:1-18`
  - Wyoming version requirement: Line 16 (`wyoming==1.7.2`)
- **Service Discovery**: `/core-platform/core/homeassistant/components/wyoming/data.py:1-134`
  - Info loading: Lines 101-134
  - WyomingService class: Lines 19-99
- **Constants**: `/core-platform/core/homeassistant/components/wyoming/const.py:1-11`
  - Hardcoded audio format: Lines 5-7
- **STT Implementation**: `/core-platform/core/homeassistant/components/wyoming/stt.py:1-137`
  - Audio streaming: Lines 88-136
  - Hardcoded format usage: Lines 99-113
- **TTS Implementation**: `/core-platform/core/homeassistant/components/wyoming/tts.py:1-240`
  - Non-streaming: Lines 118-161
  - Streaming: Lines 167-240
  - Format extraction from AudioChunk: Lines 143-150
- **Integration Setup**: `/core-platform/core/homeassistant/components/wyoming/__init__.py:1-100`

### Wyoming Faster-Whisper (STT)

- **Project Config**: `/voice-ai/wyoming-faster-whisper/pyproject.toml`
  - Version: Line 3 (`version = "3.0.2"`)
  - Wyoming dependency: Line 25 (`"wyoming>=1.8,<2"`)
- **Main Entry**: `/voice-ai/wyoming-faster-whisper/wyoming_faster_whisper/__main__.py:1-150`
  - Info message creation: Lines 20-150

### Wyoming OpenWakeWord

- **Project Config**: `/voice-ai/wyoming-openwakeword/pyproject.toml`
  - Version: Line 7 (`version = "2.1.0"`)
  - Wyoming dependency: Line 29 (`"wyoming>=1.8,<2"`)
- **Main Entry**: `/voice-ai/wyoming-openwakeword/wyoming_openwakeword/__main__.py:1-139`
  - Model loading: Lines 79-93
  - Server initialization: Lines 98-122

### Wyoming Satellite

- **Project Config**: `/voice-ai/wyoming-satellite/pyproject.toml`
  - Version: Line 7 (`version = "1.4.1"`)
  - Wyoming dependency: Line 27 (`"wyoming==1.5.4"`) **PINNED**
- **Main Entry**: `/voice-ai/wyoming-satellite/wyoming_satellite/__main__.py:1-400`
  - Audio format arguments: Lines 51-146
  - Microphone settings: Lines 360-362
  - Sound settings: Lines 393-395
- **Satellite Base**: `/voice-ai/wyoming-satellite/wyoming_satellite/satellite.py:1-300`
  - Event handling: Lines 252-300
  - Wake detection: Lines 283-289
  - TTS audio: Lines 271-282
- **Settings Dataclasses**: `/voice-ai/wyoming-satellite/wyoming_satellite/settings.py:40-126`
  - MicSettings: Lines 40-60
  - SndSettings: Lines 86-93
  - WakeSettings: Lines 122-126

### Wyoming Event Definitions

- **ASR Events**: `/voice-ai/wyoming/wyoming/asr.py`
  - Transcript streaming: Lines 96-151
- **TTS Events**: `/voice-ai/wyoming/wyoming/tts.py`
  - Synthesize streaming: Lines 78-174
- **Wake Events**: `/voice-ai/wyoming/wyoming/wake.py`
- **Intent Events**: `/voice-ai/wyoming/wyoming/intent.py`
- **Handle Events**: `/voice-ai/wyoming/wyoming/handle.py`
  - Handle streaming: Lines 69-141
- **Satellite Events**: `/voice-ai/wyoming/wyoming/satellite.py`
  - StreamingStarted: Lines 37-61
  - StreamingStopped: Lines 64-80
- **Timer Events**: `/voice-ai/wyoming/wyoming/timer.py`
- **Ping Events**: `/voice-ai/wyoming/wyoming/ping.py`

### Tests

- **Event Tests**: `/voice-ai/wyoming/tests/test_event.py:1-273`
  - Version field in serialization: Lines 72-77, 103-108, 130-135, 151-155
  - Version field in deserialization: Lines 167, 204, 221, 261

## Mermaid Diagrams

### Wyoming Protocol Event Format

```mermaid
graph TD
    A[Wyoming Event] --> B{Has Extended Data?}
    A --> C{Has Binary Payload?}

    B -->|Yes| D["Header + data_length<br/>{type, data_length, payload_length, version}"]
    B -->|No| E["Header Only<br/>{type, version}"]

    D --> F[Extended Data<br/>JSON UTF-8 bytes]
    E --> G{Payload?}
    F --> G

    C -->|Yes| H[Binary Payload<br/>PCM audio or other data]
    C -->|No| I[End of Event]

    G -->|Yes| H
    G -->|No| I

    style A fill:#e1f5ff
    style D fill:#fff4e1
    style F fill:#fff4e1
    style H fill:#ffe1e1
```

### Version Compatibility Flow

```mermaid
graph TD
    START[Component Upgrade] --> CHECK{Check Wyoming<br/>Version Range}

    CHECK -->|Pinned ==X.Y.Z| PINNED[Requires Explicit<br/>Coordination]
    CHECK -->|Range >=X.Y,less than Z| RANGE[Automatic Updates<br/>Within Range]

    PINNED --> TEST1[Update pyproject.toml]
    TEST1 --> TEST2[Run Test Suite]
    TEST2 --> TEST3[Test with All Components]
    TEST3 --> DEPLOY[Staged Rollout]

    RANGE --> VERIFY{New Wyoming<br/>Features Used?}
    VERIFY -->|Yes| TEST2
    VERIFY -->|No| AUTO[Auto-Compatible]

    AUTO --> MONITOR[Monitor in Production]
    DEPLOY --> MONITOR

    style PINNED fill:#ffe1e1
    style RANGE fill:#e1ffe1
    style AUTO fill:#e1ffe1
```

### Audio Format Negotiation (Current vs. Ideal)

```mermaid
graph TB
    subgraph "Current Implementation"
        HA1[Home Assistant] -->|"Hardcoded 16kHz"| STT1[STT Service]
        STT1 -->|"Accepts or Rejects"| HA1

        TTS1[TTS Service] -->|"Any Format in AudioStart"| HA2[Home Assistant]
        HA2 -->|"Reads Format, Accepts"| TTS1
    end

    subgraph "Ideal Implementation"
        HA3[Home Assistant] -->|"describe"| SVC1[Wyoming Service]
        SVC1 -->|"info (required_format, supported_formats)"| HA3
        HA3 -->|"Convert if Needed"| CONV[AudioChunkConverter]
        CONV -->|"Correct Format"| SVC1
    end

    style HA1 fill:#ffe1e1
    style HA3 fill:#e1ffe1
    style CONV fill:#e1f5ff
```

### Service Upgrade Impact Matrix

```mermaid
graph TD
    subgraph "Wyoming 1.5.4 (Satellite)"
        SAT154[Wyoming Satellite 1.4.1]
    end

    subgraph "Wyoming 1.7.2 (Home Assistant)"
        HA172[Home Assistant Integration]
    end

    subgraph "Wyoming >=1.8,<2 (Services)"
        FW[Faster Whisper 3.0.2]
        OWW[OpenWakeWord 2.1.0]
    end

    SAT154 -.->|"Forward Compatible<br/>(ignores new events)"| HA172
    SAT154 -.->|"Forward Compatible<br/>(ignores new events)"| FW
    SAT154 -.->|"Forward Compatible<br/>(ignores new events)"| OWW

    HA172 -.->|"Forward Compatible<br/>(uses available features)"| FW
    HA172 -.->|"Forward Compatible<br/>(uses available features)"| OWW

    FW -.->|"Use Latest Wyoming"| WYCORE[Wyoming Core 1.8.0]
    OWW -.->|"Use Latest Wyoming"| WYCORE
    HA172 -.->|"Uses Wyoming 1.7.2"| WYOLD[Wyoming Core 1.7.2]
    SAT154 -.->|"Uses Wyoming 1.5.4"| WYOLDEST[Wyoming Core 1.5.4]

    style SAT154 fill:#ffe1e1
    style HA172 fill:#fff4e1
    style FW fill:#e1ffe1
    style OWW fill:#e1ffe1
    style WYCORE fill:#e1f5ff
```

## Conclusion

The Wyoming protocol achieves broad compatibility across the Open Home Foundation voice AI ecosystem through a forward-compatible design that relies on event type checking rather than explicit version negotiation. The protocol is currently at version 1.8.0 in the core library, but components use versions ranging from 1.5.4 (satellite, pinned) to 1.8.0 (services with flexible ranges).

**Key Compatibility Mechanisms**:
1. **Additive Evolution**: New features added as optional fields or new event types
2. **Forward Compatibility**: Older clients ignore unknown events and fields
3. **Backward Compatibility Guarantees**: New features include fallback to old protocol (e.g., streaming always sends final non-streaming event)
4. **Version Field**: Present in wire format but not validated, serving documentation purposes only

**Major Compatibility Risks**:
1. **Satellite Version Pin**: Wyoming Satellite's hard pin to 1.5.4 requires explicit coordination for upgrades
2. **Hardcoded Audio Formats**: Home Assistant assumes fixed formats rather than negotiating
3. **No Runtime Version Negotiation**: Components must be pre-configured for compatible versions
4. **Missing Format Negotiation**: Info message format fields (`mic_format`, `snd_format`) not used by clients

**Upgrade Coordination Requirements**:
- **Wyoming Core Library**: Can upgrade with semantic versioning ranges
- **Services**: Use flexible version ranges for automatic updates
- **Home Assistant**: Can upgrade independently, tests with various service versions
- **Satellite**: Requires coordinated upgrade with full integration testing

The ecosystem's version compatibility strategy prioritizes stability and forward compatibility over dynamic negotiation, which works well for the current deployment model but may need enhancement as the protocol evolves toward 2.0.0.
