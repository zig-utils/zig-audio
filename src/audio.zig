// Home Audio Library
// A comprehensive, dependency-free audio processing library
// for the Home programming language, implemented in pure Zig.
//
// Supported formats:
// - WAV  (read/write) - Waveform Audio File Format
// - MP3  (read)       - MPEG Audio Layer III
// - FLAC (read/write) - Free Lossless Audio Codec
// - OGG  (read)       - Ogg Vorbis
// - AAC  (read)       - Advanced Audio Coding (ADTS)
// - AIFF (read/write) - Audio Interchange File Format
// - Opus (read)       - Opus Audio Codec (in OGG container)
// - WMA  (read)       - Windows Media Audio (ASF container)
// - M4A  (read)       - MPEG-4 Audio (AAC/ALAC in MP4 container)
// - MKA  (read)       - Matroska Audio / WebM
// - CAF  (read)       - Core Audio Format (Apple)
// - DSD  (read)       - Direct Stream Digital (DSF/DSDIFF)
// - APE  (read)       - Monkey's Audio
// - TTA  (read)       - True Audio
// - WavPack (read)    - WavPack hybrid lossless

const std = @import("std");
const build_options = @import("build_options");

pub const version = std.SemanticVersion.parse(build_options.version) catch unreachable;
pub const cpu = @import("cpu.zig");

// ============================================================================
// Core Types
// ============================================================================

pub const types = @import("core/types.zig");
pub const AudioFormat = types.AudioFormat;
pub const SampleFormat = types.SampleFormat;
pub const ChannelLayout = types.ChannelLayout;
pub const ChannelType = types.ChannelType;
pub const AudioCodec = types.AudioCodec;
pub const Timestamp = types.Timestamp;
pub const Duration = types.Duration;
pub const QualityPreset = types.QualityPreset;
pub const EncoderOptions = types.EncoderOptions;
pub const Metadata = types.Metadata;

// ============================================================================
// Frame Types
// ============================================================================

pub const frame = @import("core/frame.zig");
pub const AudioFrame = frame.AudioFrame;
pub const AudioBuffer = frame.AudioBuffer;

// ============================================================================
// Error Types
// ============================================================================

pub const err = @import("core/error.zig");
pub const AudioError = err.AudioError;
pub const ErrorContext = err.ErrorContext;
pub const Result = err.Result;
pub const makeError = err.makeError;
pub const isRecoverable = err.isRecoverable;
pub const getUserMessage = err.getUserMessage;
pub const getCategory = err.getCategory;
pub const ErrorCategory = err.ErrorCategory;

// ============================================================================
// Format Modules
// ============================================================================

pub const wav = @import("formats/wav.zig");
pub const WavReader = wav.WavReader;
pub const WavWriter = wav.WavWriter;
pub const WavHeader = wav.WavHeader;

pub const mp3 = @import("formats/mp3.zig");
pub const Mp3Reader = mp3.Mp3Reader;
pub const Mp3FrameHeader = mp3.Mp3FrameHeader;
pub const MpegVersion = mp3.MpegVersion;
pub const MpegLayer = mp3.MpegLayer;
pub const ChannelMode = mp3.ChannelMode;
pub const Id3Tag = mp3.Id3Tag;
pub const Id3Version = mp3.Id3Version;

pub const flac = @import("formats/flac.zig");
pub const FlacReader = flac.FlacReader;
pub const StreamInfo = flac.StreamInfo;
pub const VorbisComment = flac.VorbisComment;
pub const FlacFrameHeader = flac.FlacFrameHeader;

pub const ogg = @import("formats/ogg.zig");
pub const OggReader = ogg.OggReader;
pub const OggPage = ogg.OggPage;
pub const OggPageWriter = ogg.OggPageWriter;
pub const VorbisIdHeader = ogg.VorbisIdHeader;
pub const VorbisCommentHeader = ogg.VorbisCommentHeader;

pub const aac = @import("formats/aac.zig");
pub const AacReader = aac.AacReader;
pub const AdtsHeader = aac.AdtsHeader;
pub const AdtsParser = aac.AdtsParser;
pub const AudioObjectType = aac.AudioObjectType;
pub const AudioSpecificConfig = aac.AudioSpecificConfig;

pub const aiff = @import("formats/aiff.zig");
pub const AiffReader = aiff.AiffReader;
pub const AiffWriter = aiff.AiffWriter;
pub const AiffHeader = aiff.AiffHeader;

pub const opus = @import("formats/opus.zig");
pub const OpusReader = opus.OpusReader;
pub const OpusHeader = opus.OpusHeader;

pub const wma = @import("formats/wma.zig");
pub const WmaReader = wma.WmaReader;
pub const WmaFormat = wma.WmaFormat;

pub const interruptible = @import("io/interruptible.zig");
pub const m4a = @import("formats/m4a.zig");
pub const M4aReader = m4a.M4aReader;

pub const flac_writer = @import("formats/flac_writer.zig");
pub const FlacWriter = flac_writer.FlacWriter;

pub const matroska = @import("formats/matroska.zig");
pub const MatroskaReader = matroska.MatroskaReader;
pub const MatroskaCodec = matroska.MatroskaCodec;

pub const caf = @import("formats/caf.zig");
pub const CafReader = caf.CafReader;
pub const CafFormatCode = caf.CafFormatCode;

pub const dsd = @import("formats/dsd.zig");
pub const DsfReader = dsd.DsfReader;
pub const DsdiffReader = dsd.DsdiffReader;
pub const DsdRate = dsd.DsdRate;

pub const ape = @import("formats/ape.zig");
pub const ApeReader = ape.ApeReader;
pub const ApeCompression = ape.ApeCompression;

pub const tta = @import("formats/tta.zig");
pub const TtaReader = tta.TtaReader;
pub const TtaFormat = tta.TtaFormat;

pub const wavpack = @import("formats/wavpack.zig");
pub const WavPackReader = wavpack.WavPackReader;
pub const WavPackFlags = wavpack.WavPackFlags;

pub const midi = @import("formats/midi.zig");
pub const MidiReader = midi.MidiReader;
pub const MidiFormat = midi.MidiFormat;
pub const MidiEvent = midi.MidiEvent;
pub const MidiTrack = midi.MidiTrack;

// ============================================================================
// Processing Modules
// ============================================================================

pub const processing = @import("processing/processing.zig");
pub const Resampler = processing.Resampler;
pub const ResampleQuality = processing.ResampleQuality;
pub const Mixer = processing.Mixer;
pub const PanLaw = processing.PanLaw;
pub const BiquadFilter = processing.BiquadFilter;
pub const Compressor = processing.Compressor;
pub const NoiseGate = processing.NoiseGate;
pub const Delay = processing.Delay;
pub const Chorus = processing.Chorus;
pub const LFO = processing.LFO;

// Extended processing
pub const converter = @import("processing/converter.zig");
pub const channels = @import("processing/channels.zig");
pub const loudness = @import("processing/loudness.zig");
pub const fft = @import("processing/fft.zig");
pub const simd_fft = @import("dsp/simd_fft.zig");
pub const pitch = @import("processing/pitch.zig");
pub const timestretch = @import("processing/timestretch.zig");
pub const reverb = @import("processing/reverb.zig");

// Processing types
pub const LoudnessMeter = loudness.LoudnessMeter;
pub const LoudnessResult = loudness.LoudnessResult;
pub const SpectrumAnalyzer = fft.SpectrumAnalyzer;
pub const WindowType = fft.WindowType;
pub const FFT = simd_fft.FFT;
pub const RealFFT = simd_fft.RealFFT;
pub const RealFft400 = simd_fft.RealFft400;
pub const PitchDetector = pitch.PitchDetector;
pub const Note = pitch.Note;
pub const TimeStretcher = timestretch.TimeStretcher;
pub const Reverb = reverb.Reverb;
pub const ReverbPreset = reverb.ReverbPreset;
pub const DownmixCoefficients = channels.DownmixCoefficients;

// ============================================================================
// Metadata Modules
// ============================================================================

pub const metadata = @import("metadata/metadata.zig");
pub const ReplayGain = metadata.ReplayGain;
pub const CueSheet = metadata.CueSheet;
pub const CueTrack = metadata.CueTrack;
pub const CueTimestamp = metadata.Timestamp;

// Extended processing
pub const equalizer = @import("processing/equalizer.zig");
pub const limiter = @import("processing/limiter.zig");
pub const deesser = @import("processing/deesser.zig");
pub const stereo = @import("processing/stereo.zig");
pub const noise = @import("processing/noise.zig");
pub const convolution = @import("processing/convolution.zig");
pub const vocoder = @import("processing/vocoder.zig");
pub const crossfade = @import("processing/crossfade.zig");
pub const gapless = @import("processing/gapless.zig");
pub const multiband = @import("processing/multiband.zig");
pub const modulation = @import("processing/modulation.zig");
pub const sidechain = @import("processing/sidechain.zig");
pub const tape = @import("processing/tape.zig");
pub const phasevocoder = @import("processing/phasevocoder.zig");

// Effects types
pub const ParametricEQ = equalizer.ParametricEQ;
pub const GraphicEQ = equalizer.GraphicEQ;
pub const ParametricBand = equalizer.ParametricBand;
pub const FilterType = equalizer.FilterType;
pub const BrickwallLimiter = limiter.BrickwallLimiter;
pub const LookAheadLimiter = limiter.LookAheadLimiter;
pub const SoftKneeLimiter = limiter.SoftKneeLimiter;
pub const Deesser = deesser.Deesser;
pub const MultibandDeesser = deesser.MultibandDeesser;
pub const StereoWidener = stereo.StereoWidener;
pub const StereoBalance = stereo.StereoBalance;
pub const MidSideProcessor = stereo.MidSideProcessor;
pub const StereoCorrelation = stereo.StereoCorrelation;
pub const HaasWidener = stereo.HaasWidener;
pub const NoiseReductionGate = noise.NoiseGate;
pub const Expander = noise.Expander;
pub const SpectralNoiseReducer = noise.SpectralNoiseReducer;
pub const ConvolutionReverb = convolution.ConvolutionReverb;
pub const ReverbSpace = convolution.ReverbSpace;
pub const Vocoder = vocoder.Vocoder;
pub const VocoderPreset = vocoder.VocoderPreset;
pub const Crossfader = crossfade.Crossfader;
pub const CrossfadeCurve = crossfade.CrossfadeCurve;
pub const CrossfadeDetector = crossfade.CrossfadeDetector;
pub const GaplessPlayer = gapless.GaplessPlayer;
pub const GapAnalyzer = gapless.GapAnalyzer;
pub const GapInfo = gapless.GapInfo;
pub const MultibandCompressor = multiband.MultibandCompressor;
pub const BandConfig = multiband.BandConfig;
pub const MultibandPreset = multiband.MultibandPreset;
pub const Tremolo = modulation.Tremolo;
pub const Vibrato = modulation.Vibrato;
pub const RingModulator = modulation.RingModulator;
pub const Flanger = modulation.Flanger;
pub const Phaser = modulation.Phaser;
pub const SidechainCompressor = sidechain.SidechainCompressor;
pub const SidechainGate = sidechain.SidechainGate;
pub const DuckingPreset = sidechain.DuckingPreset;
pub const TapeSaturation = tape.TapeSaturation;
pub const TapePreset = tape.TapePreset;
pub const TubeSaturation = tape.TubeSaturation;
pub const PhaseVocoder = phasevocoder.PhaseVocoder;
pub const SimpleTimeStretcher = phasevocoder.SimpleTimeStretcher;

// ============================================================================
// I/O Modules
// ============================================================================

pub const io = @import("io/io.zig");
pub const AudioOutput = io.AudioOutput;
pub const CoreAudioOutput = io.CoreAudioOutput;
pub const AlsaOutput = io.AlsaOutput;
pub const WasapiOutput = io.WasapiOutput;
pub const AudioRecorder = io.AudioRecorder;
pub const RecordingState = io.RecordingState;
pub const VoiceActivityDetector = io.VoiceActivityDetector;

// ============================================================================
// Analysis Modules
// ============================================================================

pub const analysis = @import("analysis/analysis.zig");
pub const OnsetDetector = analysis.OnsetDetector;
pub const TempoEstimator = analysis.TempoEstimator;
pub const BeatTracker = analysis.BeatTracker;
pub const WaveformGenerator = analysis.WaveformGenerator;
pub const WaveformPoint = analysis.WaveformPoint;
pub const WaveformStats = analysis.WaveformStats;
pub const SilenceDetector = analysis.SilenceDetector;
pub const AudioSplitter = analysis.AudioSplitter;
pub const SilenceRemover = analysis.SilenceRemover;
pub const AudioFingerprinter = analysis.AudioFingerprinter;
pub const FingerprintDatabase = analysis.FingerprintDatabase;
pub const AudioFingerprint = analysis.AudioFingerprint;

// Chord/key detection
pub const chords = @import("analysis/chords.zig");
pub const PitchClass = chords.PitchClass;
pub const ChordQuality = chords.ChordQuality;
pub const Chord = chords.Chord;
pub const Key = chords.Key;
pub const Chromagram = chords.Chromagram;
pub const ChordDetector = chords.ChordDetector;
pub const KeyDetector = chords.KeyDetector;

// ============================================================================
// Synthesis Modules
// ============================================================================

pub const synthesis = @import("synthesis/synth.zig");
pub const Waveform = synthesis.Waveform;
pub const Envelope = synthesis.Envelope;
pub const Voice = synthesis.Voice;
pub const Synthesizer = synthesis.Synthesizer;
pub const FMSynth = synthesis.FMSynth;
pub const midiToFreq = synthesis.midiToFreq;

// ============================================================================
// Streaming Modules
// ============================================================================

pub const streaming = @import("streaming/http_stream.zig");
pub const StreamingClient = streaming.StreamingClient;
pub const StreamMetadata = streaming.StreamMetadata;
pub const StreamState = streaming.StreamState;
pub const RingBuffer = streaming.RingBuffer;

// ============================================================================
// Codec Modules (Full Decoders)
// ============================================================================

pub const codecs = @import("codecs/codecs.zig");
pub const Mp3Decoder = codecs.Mp3Decoder;
pub const AacDecoder = codecs.AacDecoder;
pub const VorbisDecoder = codecs.VorbisDecoder;
pub const OpusDecoder = codecs.OpusDecoder;

// ============================================================================
// Encoding Modules
// ============================================================================

pub const encoding = @import("encoding/encoding.zig");
pub const Mp3Encoder = encoding.Mp3Encoder;
pub const Mp3Quality = encoding.Mp3Quality;
pub const Id3v2Writer = encoding.Id3v2Writer;
pub const AacEncoder = encoding.AacEncoder; // Legacy encode rejects; use NativeAacEncoder.
pub const NativeAacEncoder = encoding.NativeAacEncoder;
pub const AacQuality = encoding.AacQuality;
pub const AacProfile = encoding.AacProfile;
pub const OpusEncoder = encoding.OpusEncoder;
pub const OpusQuality = encoding.OpusQuality;
pub const OggOpusWriter = encoding.OggOpusWriter;

// ============================================================================
// Utility Modules
// ============================================================================

pub const utils = @import("utils/utils.zig");
pub const Playlist = utils.Playlist;
pub const PlaylistEntry = utils.PlaylistEntry;
pub const M3uParser = utils.M3uParser;
pub const PlsParser = utils.PlsParser;
pub const M3uWriter = utils.M3uWriter;
pub const PlsWriter = utils.PlsWriter;
pub const BatchConverter = utils.BatchConverter;
pub const BatchOptions = utils.BatchOptions;
pub const ConversionPreset = utils.ConversionPreset;

// ============================================================================
// High-Level API
// ============================================================================

const pcm_output = @import("core/pcm_sink.zig");

pub const PcmSink = pcm_output.Sink;
pub const PcmFormat = pcm_output.Format;

/// Decode borrowed container bytes into synchronous interleaved f32 blocks.
/// A callback error is returned unchanged. Earlier blocks may already have been delivered.
pub fn decodeCompressed(allocator: std.mem.Allocator, data: []const u8, sink: PcmSink) !PcmFormat {
    return switch (AudioFormat.fromMagicBytes(data)) {
        .mp3 => codecs.mp3.decodeAllTo(allocator, data, sink),
        .flac => flac.decodeTo(allocator, data, sink),
        .ogg => codecs.vorbis.decodeOggTo(allocator, data, sink),
        .opus => codecs.opus.decodeOggOpusTo(allocator, data, sink),
        .aac => codecs.aac.decodeAdtsTo(allocator, data, sink),
        .m4a, .alac => codecs.aac.decodeM4aTo(allocator, data, sink),
        .webm => decodeWebmTo(allocator, data, sink),
        else => AudioError.UnsupportedFormat,
    };
}

/// Decode a forward-only compressed stream. The caller provides a buffered
/// reader (at least 12 bytes) and owns its lifetime. A failing sink stops
/// input immediately, even if more packets are already buffered.
pub fn decodeCompressedReader(allocator: std.mem.Allocator, input: *std.Io.Reader, sink: PcmSink) !PcmFormat {
    if (input.buffer.len < 12) return error.BufferTooSmall;
    try @import("core/encoded.zig").skipTags(input);
    return switch (AudioFormat.fromMagicBytes(try input.peek(12))) {
        .mp3 => codecs.mp3.decodeReader(allocator, input, sink),
        .flac => flac.decodeReader(allocator, input, sink),
        .ogg, .opus => ogg.decodeLinks(allocator, input, sink, true),
        .webm => blk: {
            var blocks = matroska.OpusBlocks{ .input = input, .allocator = allocator, .selected = sink.track_id };
            defer blocks.deinit();
            try blocks.findTrack();
            break :blk codecs.opus.decodePacketsTo(allocator, blocks.channels, .{ .skip = blocks.skip }, blocks.gain, &blocks, sink);
        },
        .m4a, .alac => codecs.aac.decodeM4aReader(allocator, input, sink),
        .aac => codecs.aac.decodeAdtsReader(allocator, input, sink),
        else => AudioError.UnsupportedFormat,
    };
}

fn decodeWebmTo(allocator: std.mem.Allocator, data: []const u8, sink: pcm_output.Sink) !pcm_output.Format {
    var reader = std.Io.Reader.fixed(data);
    return decodeCompressedReader(allocator, &reader, sink);
}

/// Audio file for simple operations
pub const Audio = struct {
    frames: std.ArrayList(AudioFrame),
    sample_rate: u32,
    channels: u8,
    format: SampleFormat,
    metadata: ?Metadata,
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Load audio from file (auto-detects format)
    pub fn load(allocator: std.mem.Allocator, path: []const u8) !Self {
        return loadWithIo(allocator, std.Io.Threaded.global_single_threaded.io(), path);
    }

    /// Load audio from file using the caller's I/O implementation.
    pub fn loadWithIo(allocator: std.mem.Allocator, io_context: std.Io, path: []const u8) !Self {
        const data = try std.Io.Dir.cwd().readFileAlloc(
            io_context,
            path,
            allocator,
            .limited(1024 * 1024 * 1024),
        );
        defer allocator.free(data);

        return loadFromMemory(allocator, data);
    }

    /// Load audio from memory (auto-detects format)
    pub fn loadFromMemory(allocator: std.mem.Allocator, data: []const u8) !Self {
        const format_type = AudioFormat.fromMagicBytes(data);

        return switch (format_type) {
            .wav => loadWav(allocator, data),
            .aiff => loadAiff(allocator, data),
            .mp3 => loadMp3Info(allocator, data),
            .flac => loadFlacInfo(allocator, data),
            .ogg => loadOggInfo(allocator, data),
            .opus => loadOpus(allocator, data),
            .aac => loadAacInfo(allocator, data),
            .m4a, .alac => loadM4a(allocator, data),
            .webm => loadWebm(allocator, data),
            else => AudioError.UnsupportedFormat,
        };
    }

    fn loadWav(allocator: std.mem.Allocator, data: []const u8) !Self {
        var reader = try WavReader.fromMemory(allocator, data);

        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        while (try reader.readFrames(4096)) |audio_frame| {
            var owned_frame = audio_frame;
            errdefer owned_frame.deinit();
            try frames.append(allocator, owned_frame);
        }

        return Self{
            .frames = frames,
            .sample_rate = reader.header.sample_rate,
            .channels = @intCast(reader.header.channels),
            .format = reader.header.getSampleFormat() orelse .s16le,
            .metadata = null,
            .allocator = allocator,
        };
    }

    fn loadAiff(allocator: std.mem.Allocator, data: []const u8) !Self {
        var reader = try AiffReader.fromMemory(allocator, data);

        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        while (try reader.readFrames(4096)) |audio_frame| {
            var owned_frame = audio_frame;
            errdefer owned_frame.deinit();
            try frames.append(allocator, owned_frame);
        }

        return Self{
            .frames = frames,
            .sample_rate = @intFromFloat(reader.header.sample_rate),
            .channels = @intCast(reader.header.channels),
            .format = reader.header.getSampleFormat() orelse .s16be,
            .metadata = null,
            .allocator = allocator,
        };
    }

    fn loadMp3Info(allocator: std.mem.Allocator, data: []const u8) !Self {
        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try codecs.mp3.decodeAll(allocator, data);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        var meta: ?Metadata = null;
        if (Mp3Reader.fromMemory(allocator, data)) |r| {
            var reader = r;
            defer reader.deinit();
            meta = reader.getMetadata();
        } else |_| {}

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = meta,
            .allocator = allocator,
        };
    }

    fn loadFlacInfo(allocator: std.mem.Allocator, data: []const u8) !Self {
        var reader = try FlacReader.fromMemory(allocator, data);
        defer reader.deinit();

        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try flac.decode(allocator, data);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = reader.getMetadata(),
            .allocator = allocator,
        };
    }

    fn loadOggInfo(allocator: std.mem.Allocator, data: []const u8) !Self {
        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try codecs.vorbis.decodeOgg(allocator, data);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = null,
            .allocator = allocator,
        };
    }

    fn loadOpus(allocator: std.mem.Allocator, data: []const u8) !Self {
        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try codecs.opus.decodeOggOpus(allocator, data);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = null,
            .allocator = allocator,
        };
    }

    fn loadAacInfo(allocator: std.mem.Allocator, data: []const u8) !Self {
        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try codecs.aac.decodeAdts(allocator, data);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = null,
            .allocator = allocator,
        };
    }

    fn loadM4a(allocator: std.mem.Allocator, data: []const u8) !Self {
        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try codecs.aac.decodeM4a(allocator, data);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = null,
            .allocator = allocator,
        };
    }

    fn loadWebm(allocator: std.mem.Allocator, data: []const u8) !Self {
        var frames: std.ArrayList(AudioFrame) = .empty;
        errdefer {
            for (frames.items) |*f| f.deinit();
            frames.deinit(allocator);
        }

        var decoded = try pcm_output.collect(allocator, data, decodeWebmTo);
        errdefer decoded.deinit();
        try frames.append(allocator, decoded);

        return Self{
            .frames = frames,
            .sample_rate = decoded.sample_rate,
            .channels = decoded.channels,
            .format = decoded.format,
            .metadata = null,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.frames.items) |*f| {
            f.deinit();
        }
        self.frames.deinit(self.allocator);
        if (self.metadata) |*m| {
            m.deinit();
        }
    }

    /// Save audio to file (format determined by extension)
    pub fn save(self: *const Self, path: []const u8) !void {
        return self.saveWithIo(std.Io.Threaded.global_single_threaded.io(), path);
    }

    /// Save audio to file using the caller's I/O implementation.
    pub fn saveWithIo(self: *const Self, io_context: std.Io, path: []const u8) !void {
        const ext = std.fs.path.extension(path);
        const format_type = AudioFormat.fromExtension(ext);

        try self.saveAsWithIo(io_context, path, format_type);
    }

    /// Save audio as specific format
    pub fn saveAs(self: *const Self, path: []const u8, format_type: AudioFormat) !void {
        return self.saveAsWithIo(std.Io.Threaded.global_single_threaded.io(), path, format_type);
    }

    /// Save audio as a specific format using the caller's I/O implementation.
    pub fn saveAsWithIo(self: *const Self, io_context: std.Io, path: []const u8, format_type: AudioFormat) !void {
        const data = try self.encode(format_type);
        defer self.allocator.free(data);

        const file = try std.Io.Dir.cwd().createFile(io_context, path, .{});
        defer file.close(io_context);
        try file.writeStreamingAll(io_context, data);
    }

    /// Encode to specific format
    pub fn encode(self: *const Self, format_type: AudioFormat) ![]u8 {
        return switch (format_type) {
            .wav => self.encodeWav(),
            .aiff => self.encodeAiff(),
            else => AudioError.UnsupportedFormat,
        };
    }

    fn encodeWav(self: *const Self) ![]u8 {
        var writer = try WavWriter.init(self.allocator, self.channels, self.sample_rate, self.format);
        defer writer.deinit();

        for (self.frames.items) |*audio_frame| {
            try writer.writeFrame(audio_frame);
        }

        return try writer.finalize();
    }

    fn encodeAiff(self: *const Self) ![]u8 {
        const bits = self.format.bitsPerSample();
        var writer = try AiffWriter.init(self.allocator, self.channels, self.sample_rate, bits);
        defer writer.deinit();

        for (self.frames.items) |*audio_frame| {
            try writer.writeFrame(audio_frame);
        }

        return try writer.finalize();
    }

    /// Get duration in seconds
    pub fn duration(self: *const Self) f64 {
        var total_samples: u64 = 0;
        for (self.frames.items) |f| {
            total_samples += f.num_samples;
        }
        return @as(f64, @floatFromInt(total_samples)) / @as(f64, @floatFromInt(self.sample_rate));
    }

    /// Get total number of samples (per channel)
    pub fn totalSamples(self: *const Self) u64 {
        var total: u64 = 0;
        for (self.frames.items) |f| {
            total += f.num_samples;
        }
        return total;
    }

    /// Check if audio data is loaded (vs just metadata)
    pub fn hasAudioData(self: *const Self) bool {
        return self.frames.items.len > 0;
    }

    /// Get a sample value
    pub fn getSample(self: *const Self, sample_idx: u64, channel: u8) ?f32 {
        var offset: u64 = 0;
        for (self.frames.items) |*audio_frame| {
            if (sample_idx < offset + audio_frame.num_samples) {
                return audio_frame.getSampleF32(sample_idx - offset, channel);
            }
            offset += audio_frame.num_samples;
        }
        return null;
    }
};

// ============================================================================
// Format Detection
// ============================================================================

/// Detect audio format from file extension
pub fn formatFromExtension(ext: []const u8) AudioFormat {
    return AudioFormat.fromExtension(ext);
}

/// Detect audio format from magic bytes
pub fn formatFromMagic(data: []const u8) AudioFormat {
    return AudioFormat.fromMagicBytes(data);
}

/// Check if format is supported for reading
pub fn canRead(format_type: AudioFormat) bool {
    return switch (format_type) {
        .wav, .mp3, .flac, .ogg, .aac, .m4a, .aiff, .opus, .wma => true,
        else => false,
    };
}

/// Check if format is supported for writing
pub fn canWrite(format_type: AudioFormat) bool {
    return switch (format_type) {
        .wav, .aiff => true,
        else => false,
    };
}

// ============================================================================
// Version Information
// ============================================================================

pub const VERSION = struct {
    pub const MAJOR: u32 = @intCast(version.major);
    pub const MINOR: u32 = @intCast(version.minor);
    pub const PATCH: u32 = @intCast(version.patch);

    pub fn string() []const u8 {
        return build_options.version;
    }
};

// ============================================================================
// Tests
// ============================================================================

test "Audio library imports" {
    // Verify all modules can be imported
    _ = types;
    _ = frame;
    _ = err;
    _ = wav;
    _ = mp3;
    _ = flac;
    _ = ogg;
    _ = aac;
    _ = aiff;
    _ = opus;
    _ = wma;
    _ = m4a;
    _ = flac_writer;
    _ = matroska;
    _ = caf;
    _ = dsd;
    _ = ape;
    _ = tta;
    _ = wavpack;
    _ = midi;
    _ = processing;
    _ = converter;
    _ = channels;
    _ = loudness;
    _ = fft;
    _ = pitch;
    _ = timestretch;
    _ = reverb;
    _ = metadata;
    _ = equalizer;
    _ = limiter;
    _ = deesser;
    _ = stereo;
    _ = noise;
    _ = convolution;
    _ = vocoder;
    _ = crossfade;
    _ = gapless;
    _ = io;
    _ = analysis;
    _ = encoding;
    _ = utils;
}

test "Format detection" {
    try std.testing.expectEqual(AudioFormat.wav, AudioFormat.fromExtension(".wav"));
    try std.testing.expectEqual(AudioFormat.mp3, AudioFormat.fromExtension(".mp3"));
    try std.testing.expectEqual(AudioFormat.flac, AudioFormat.fromExtension(".flac"));
    try std.testing.expectEqual(AudioFormat.ogg, AudioFormat.fromExtension(".ogg"));
    try std.testing.expectEqual(AudioFormat.aac, AudioFormat.fromExtension(".aac"));
    try std.testing.expectEqual(AudioFormat.aiff, AudioFormat.fromExtension(".aiff"));
}

test "Format capabilities" {
    try std.testing.expect(canRead(.wav));
    try std.testing.expect(canRead(.mp3));
    try std.testing.expect(canWrite(.wav));
    try std.testing.expect(!canWrite(.mp3));
}

test "Timestamp basic" {
    const ts = Timestamp.fromSeconds(1.5);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), ts.toSeconds(), 0.0001);
}

test "Duration basic" {
    const d = Duration.fromSeconds(60.0);
    try std.testing.expectEqual(@as(u64, 60000), d.toMilliseconds());
}

test "SampleFormat" {
    try std.testing.expectEqual(@as(u8, 2), SampleFormat.s16le.bytesPerSample());
    try std.testing.expectEqual(@as(u8, 4), SampleFormat.f32le.bytesPerSample());
    try std.testing.expect(SampleFormat.f32le.isFloat());
    try std.testing.expect(!SampleFormat.s16le.isFloat());
}

test "ChannelLayout" {
    try std.testing.expectEqual(@as(u8, 2), ChannelLayout.stereo.channelCount());
    try std.testing.expectEqual(@as(u8, 6), ChannelLayout.surround_51.channelCount());
}

test "Audio file round-trip uses explicit std.Io" {
    const allocator = std.testing.allocator;
    var original = Audio{
        .frames = .empty,
        .sample_rate = 44100,
        .channels = 2,
        .format = .s16le,
        .metadata = null,
        .allocator = allocator,
    };
    defer original.deinit();

    {
        var audio_frame = try AudioFrame.init(allocator, 16, .s16le, 2, 44100);
        errdefer audio_frame.deinit();
        audio_frame.setSampleF32(0, 0, 0.5);
        audio_frame.setSampleF32(0, 1, -0.5);
        try original.frames.append(allocator, audio_frame);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fs.path.join(allocator, &.{ root, "round-trip.wav" });
    defer allocator.free(path);

    try original.saveAsWithIo(std.testing.io, path, .wav);

    var loaded = try Audio.loadWithIo(allocator, std.testing.io, path);
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u32, 44100), loaded.sample_rate);
    try std.testing.expectEqual(@as(u8, 2), loaded.channels);
    try std.testing.expectEqual(@as(usize, 1), loaded.frames.items.len);
    try std.testing.expectEqual(@as(u64, 16), loaded.frames.items[0].num_samples);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), loaded.frames.items[0].getSampleF32(0, 0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), loaded.frames.items[0].getSampleF32(0, 1), 0.001);
}

// Import tests from all new modules
test {
    _ = multiband;
    _ = modulation;
    _ = sidechain;
    _ = tape;
    _ = phasevocoder;
    _ = chords;
    _ = synthesis;
    _ = simd_fft;
    _ = streaming;
    _ = codecs;
}

const BlockProbe = struct {
    expected: []const u8 = &.{},
    frames: usize = 0,
    calls: usize = 0,
    cancel: bool = false,

    fn write(ctx: *anyopaque, samples: []const f32, format: PcmFormat) !void {
        const self: *BlockProbe = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (self.cancel) return error.Cancelled;
        try std.testing.expectEqual(48000, format.sample_rate);
        try std.testing.expectEqual(2, format.channels);
        try std.testing.expect(samples.len != 0 and samples.len <= 8192 and samples.len % 2 == 0);
        if (self.expected.len != 0) {
            const start = self.frames * 8;
            try std.testing.expect(start + samples.len * 4 <= self.expected.len);
            for (samples, 0..) |v, i| {
                const bits = std.mem.readInt(u32, self.expected[start + i * 4 ..][0..4], .little);
                try std.testing.expectEqual(bits, @as(u32, @bitCast(v)));
            }
        }
        self.frames += samples.len / 2;
    }

    fn sink(self: *BlockProbe) PcmSink {
        return .{ .context = self, .writeFn = write };
    }
};

test "compressed blocks match owned output and propagate consumer errors" {
    const cases = [_]struct { bytes: []const u8, frames: usize }{
        .{ .bytes = @embedFile("fixtures/tone.aac"), .frames = 16384 },
        .{ .bytes = @embedFile("fixtures/tone.alac.m4a"), .frames = 14880 },
        .{ .bytes = @embedFile("fixtures/tone.flac"), .frames = 14880 },
        .{ .bytes = @embedFile("fixtures/tone.m4a"), .frames = 14880 },
        .{ .bytes = @embedFile("fixtures/tone.mp3"), .frames = 14880 },
        // The Vorbis EOS granule and libsndfile both report 14912 at 48 kHz.
        // Decoding through the full final transform would incorrectly give 15360.
        .{ .bytes = @embedFile("fixtures/tone.ogg"), .frames = 14912 },
        .{ .bytes = @embedFile("fixtures/tone.opus"), .frames = 14880 },
        .{ .bytes = @embedFile("fixtures/tone.pcm.mov"), .frames = 14880 },
        .{ .bytes = @embedFile("fixtures/tone.webm"), .frames = 14880 },
    };
    const a = std.testing.allocator;
    for (cases) |case| {
        var owned = try Audio.loadFromMemory(a, case.bytes);
        defer owned.deinit();
        try std.testing.expectEqual(case.frames, owned.totalSamples());
        var probe = BlockProbe{ .expected = owned.frames.items[0].data };
        _ = try decodeCompressed(a, case.bytes, probe.sink());
        try std.testing.expectEqual(case.frames, probe.frames);
        try std.testing.expect(probe.calls > 1);
        probe = .{ .cancel = true };
        try std.testing.expectError(error.Cancelled, decodeCompressed(a, case.bytes, probe.sink()));
        try std.testing.expectEqual(1, probe.calls);
    }
}

test "compressed FLAC decoding uses fixed scratch across repeated blocks" {
    const a = std.testing.allocator;
    const source = @embedFile("fixtures/tone.flac");
    var reader = try FlacReader.fromMemory(a, source);
    defer reader.deinit();
    const offset = reader.audio_data_start;
    const frames = source[offset..];
    const repeats = 24;
    const input = try a.alloc(u8, offset + frames.len * repeats);
    defer a.free(input);
    @memcpy(input[0..offset], source[0..offset]);
    for (0..repeats) |i| @memcpy(input[offset + frames.len * i ..][0..frames.len], frames);
    const scratch = try a.alloc(u8, 64 * 1024);
    defer a.free(scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    var probe = BlockProbe{};
    _ = try decodeCompressed(fixed.allocator(), input, probe.sink());
    try std.testing.expectEqual(14880 * repeats, probe.frames);
    fixed.reset();
    var buf: [509]u8 = undefined;
    var stream = ShortReader.init(&buf, input, 113);
    probe = .{};
    _ = try decodeCompressedReader(fixed.allocator(), &stream.interface, probe.sink());
    try std.testing.expectEqual(14880 * repeats, probe.frames);
}

const ShortReader = struct {
    interface: std.Io.Reader,
    remaining: []const u8,
    step: usize,
    cancel_after: ?struct { remaining: usize, flag: *std.atomic.Value(bool) } = null,

    fn init(buf: []u8, bytes: []const u8, step: usize) ShortReader {
        return .{ .interface = .{ .buffer = buf, .seek = 0, .end = 0, .vtable = &.{ .stream = stream } }, .remaining = bytes, .step = step };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ShortReader = @fieldParentPtr("interface", r);
        if (self.remaining.len == 0) return error.EndOfStream;
        const n = try w.write(self.remaining[0..limit.minInt(@min(self.step, self.remaining.len))]);
        self.remaining = self.remaining[n..];
        if (self.cancel_after) |stop| if (self.remaining.len <= stop.remaining) {
            stop.flag.store(true, .release);
        };
        return n;
    }
};

test "forward-only input matches every PCM bit with split headers and stops on cancellation" {
    const a = std.testing.allocator;
    var buf: [37]u8 = undefined;
    for ([_][]const u8{
        @embedFile("fixtures/tone.mp3"),
        @embedFile("fixtures/tone.aac"),
        @embedFile("fixtures/tone.flac"),
        @embedFile("fixtures/tone.ogg"),
        @embedFile("fixtures/tone.opus"),
        @embedFile("fixtures/tone.webm"),
    }) |bytes| {
        var owned = try Audio.loadFromMemory(a, bytes);
        defer owned.deinit();
        for ([_]usize{ 1, 31 }) |step| {
            var source = ShortReader.init(&buf, bytes, step);
            var probe = BlockProbe{ .expected = owned.frames.items[0].data };
            _ = try decodeCompressedReader(a, &source.interface, probe.sink());
            try std.testing.expectEqual(owned.totalSamples(), probe.frames);
        }
        var source = ShortReader.init(&buf, bytes, 1);
        var probe = BlockProbe{ .cancel = true };
        try std.testing.expectError(error.Cancelled, decodeCompressedReader(a, &source.interface, probe.sink()));
        try std.testing.expectEqual(1, probe.calls);
        try std.testing.expect(source.remaining.len > 0);
    }
}

test "forward-only MP4 reads fast-start tables and fragments and identifies late indexes" {
    const a = std.testing.allocator;
    var buf: [19]u8 = undefined;
    for ([_][]const u8{
        @embedFile("fixtures/tone.m4a"),
        @embedFile("fixtures/tone.alac.m4a"),
        @embedFile("fixtures/tone.pcm.mov"),
    }, 0..) |bytes, i| {
        var owned = try Audio.loadFromMemory(a, bytes);
        defer owned.deinit();
        var probe = BlockProbe{ .expected = owned.frames.items[0].data };
        var late = ShortReader.init(&buf, bytes, 1);
        try std.testing.expectError(error.SeekRequired, decodeCompressedReader(a, &late.interface, probe.sink()));
        try std.testing.expect(late.remaining.len > bytes.len / 2);

        // Move the fixture's single track index before mdat and adjust stco.
        const start = std.mem.indexOf(u8, bytes, "mdat").? - 4;
        const moov = std.mem.indexOf(u8, bytes, "moov").? - 4;
        const movie = bytes[moov..];
        const front = try std.mem.concat(a, u8, &.{ bytes[0..start], movie, bytes[start..moov] });
        defer a.free(front);
        const table = std.mem.indexOf(u8, front, "stco").?;
        const count = std.mem.readInt(u32, front[table + 8 ..][0..4], .big);
        for (0..count) |k| {
            const field = front[table + 12 + k * 4 ..][0..4];
            std.mem.writeInt(u32, field, std.mem.readInt(u32, field, .big) + @as(u32, @intCast(movie.len)), .big);
        }
        var source = ShortReader.init(&buf, front, 1);
        const no_disk = codecs.aac.Mp4PipeOptions{ .io = std.testing.io, .temp_dir = "not-a-directory/invalid" };
        _ = try codecs.aac.decodeM4aPipe(a, &source.interface, no_disk, probe.sink());
        try std.testing.expectEqual(owned.totalSamples(), probe.frames);
        if (i == 0) {
            var fragmented = ShortReader.init(&buf, @embedFile("fixtures/tone.fragmented.m4a"), 3);
            var raw = try codecs.aac.decodeM4a(a, @embedFile("fixtures/tone.fragmented.m4a"));
            defer raw.deinit();
            try std.testing.expectEqual(16384, raw.data.len / (4 * @as(usize, owned.channels)));
            try std.testing.expectEqualSlices(u8, raw.data[@as(usize, 4096) * owned.channels ..][0..owned.frames.items[0].data.len], owned.frames.items[0].data);
            probe = .{ .expected = raw.data };
            _ = try codecs.aac.decodeM4aPipe(a, &fragmented.interface, no_disk, probe.sink());
            try std.testing.expectEqual(16384, probe.frames);
        }
    }
}

test "forward-only decoding rejects incomplete packets without swallowing sink errors" {
    const a = std.testing.allocator;
    for ([_][]const u8{
        @embedFile("fixtures/tone.mp3"),
        @embedFile("fixtures/tone.aac"),
        @embedFile("fixtures/tone.flac"),
        @embedFile("fixtures/tone.ogg"),
        @embedFile("fixtures/tone.opus"),
    }) |bytes| {
        var buf: [12]u8 = undefined;
        var reader = ShortReader.init(&buf, bytes[0 .. bytes.len - 1], 11);
        var probe = BlockProbe{};
        if (decodeCompressedReader(a, &reader.interface, probe.sink())) |_| return error.ExpectedTruncation else |failure| {
            try std.testing.expect(failure == error.TruncatedData or failure == error.EndOfStream);
        }
        try std.testing.expect(probe.frames > 0);
    }
}

test "seekable MP4 reads a trailing index then seeks to individual samples" {
    const a = std.testing.allocator;
    const io_context = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = @embedFile("fixtures/tone.m4a");
    try tmp.dir.writeFile(io_context, .{ .sub_path = "late.m4a", .data = bytes });
    const file = try tmp.dir.openFile(io_context, "late.m4a", .{});
    defer file.close(io_context);
    var buf: [79]u8 = undefined;
    var reader = file.reader(io_context, &buf);
    var owned = try Audio.loadFromMemory(a, bytes);
    defer owned.deinit();
    var probe = BlockProbe{ .expected = owned.frames.items[0].data };
    _ = try codecs.aac.decodeM4aFile(a, &reader, probe.sink());
    try std.testing.expectEqual(owned.totalSamples(), probe.frames);
}

test "late MP4 replays only saved media and closes scratch on success, errors and cancellation" {
    const a = std.testing.allocator;
    const io_context = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io_context, ".", a);
    defer a.free(path);
    const decode = codecs.aac.decodeM4aPipe;
    var buf: [127]u8 = undefined;
    for ([_][]const u8{
        @embedFile("fixtures/tone.m4a"),
        @embedFile("fixtures/tone.alac.m4a"),
        @embedFile("fixtures/tone.pcm.mov"),
    }) |bytes| {
        var owned = try Audio.loadFromMemory(a, bytes);
        defer owned.deinit();
        var flag: std.atomic.Value(bool) = .init(false);
        const opts = codecs.aac.Mp4PipeOptions{ .io = io_context, .temp_dir = path, .cancelled = &flag };
        var probe = BlockProbe{ .expected = owned.frames.items[0].data };
        var source = ShortReader.init(&buf, bytes, 91);
        _ = try decode(a, &source.interface, opts, probe.sink());
        try std.testing.expectEqual(owned.totalSamples(), probe.frames);

        var bounded = opts;
        bounded.storage_limit = 16;
        source = ShortReader.init(&buf, bytes, 37);
        try std.testing.expectError(error.TemporaryStorageLimit, decode(a, &source.interface, bounded, probe.sink()));
        var stats: codecs.aac.ReplayStats = .{};
        bounded.storage_limit = bytes.len;
        bounded.stats = &stats;
        probe.frames = 0;
        source = ShortReader.init(&buf, bytes, 97);
        _ = try decode(a, &source.interface, bounded, probe.sink());
        try std.testing.expect(stats.stored_bytes > 16 and stats.stored_bytes <= bytes.len);
        if (std.mem.eql(u8, bytes, @embedFile("fixtures/tone.m4a"))) try std.testing.expectEqual(1, stats.reads);
        const index = std.mem.indexOf(u8, bytes, "moov").? - 4;
        for ([_]usize{ index / 2, index + 14 }) |cut| {
            source = ShortReader.init(&buf, bytes[0..cut], 71);
            try std.testing.expectError(error.EndOfStream, decode(a, &source.interface, opts, probe.sink()));
        }
        source = ShortReader.init(&buf, bytes, 67);
        probe = .{ .cancel = true };
        try std.testing.expectError(error.Cancelled, decode(a, &source.interface, opts, probe.sink()));
        try std.testing.expectEqual(1, probe.calls);

        source = ShortReader.init(&buf, bytes, 83);
        source.cancel_after = .{ .remaining = bytes.len - index / 2, .flag = &flag };
        probe = .{};
        try std.testing.expectError(error.Cancelled, decode(a, &source.interface, opts, probe.sink()));
        try std.testing.expect(source.remaining.len > bytes.len - index);
        try std.testing.expectEqual(0, probe.calls);
        flag.store(false, .release);

        // Fail the movie index allocation after the entire mdat was saved.
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        source = ShortReader.init(&buf, bytes, 97);
        try std.testing.expectError(error.OutOfMemory, decode(failing.allocator(), &source.interface, opts, probe.sink()));
        try std.testing.expect(source.remaining.len < bytes.len - index);
        var iter = tmp.dir.iterate();
        try std.testing.expect(try iter.next(io_context) == null);
    }
}

test "late MP4 preserves offsets across multiple media boxes under a fixed memory budget" {
    const a = std.testing.allocator;
    const bytes = @embedFile("fixtures/tone.pcm.mov");
    const start = std.mem.indexOf(u8, bytes, "mdat").? - 4;
    const extra = 2 * 1024 * 1024;
    const encoded = try a.alloc(u8, bytes.len + extra);
    defer a.free(encoded);
    @memcpy(encoded[0..start], bytes[0..start]);
    const first = encoded[start..][0..extra];
    @memset(first, 0);
    std.mem.writeInt(u32, first[0..4], 1, .big);
    @memcpy(first[4..8], "mdat");
    std.mem.writeInt(u64, first[8..16], extra, .big);
    @memcpy(encoded[start + extra ..], bytes[start..]);
    const movie = std.mem.indexOf(u8, encoded, "moov").? - 4;
    std.mem.writeInt(u32, encoded[movie..][0..4], 0, .big);
    const table = std.mem.indexOf(u8, encoded, "stco").?;
    const count = std.mem.readInt(u32, encoded[table + 8 ..][0..4], .big);
    for (0..count) |i| {
        const offset = encoded[table + 12 + i * 4 ..][0..4];
        std.mem.writeInt(u32, offset, std.mem.readInt(u32, offset, .big) + extra, .big);
    }

    const scratch = try a.alloc(u8, 128 * 1024);
    defer a.free(scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    var buf: [8192]u8 = undefined;
    var source = ShortReader.init(&buf, encoded, 4093);
    var owned = try Audio.loadFromMemory(a, bytes);
    defer owned.deinit();
    var probe = BlockProbe{ .expected = owned.frames.items[0].data };
    const io_context = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io_context, ".", a);
    defer a.free(path);
    _ = try codecs.aac.decodeM4aPipe(fixed.allocator(), &source.interface, .{ .io = io_context, .temp_dir = path }, probe.sink());
    try std.testing.expectEqual(owned.totalSamples(), probe.frames);
    // The second mdat header lies between two saved payloads.
    std.mem.writeInt(u32, encoded[table + 12 ..][0..4], @intCast(start + extra), .big);
    source = ShortReader.init(&buf, encoded, 4093);
    try std.testing.expectError(error.TruncatedData, codecs.aac.decodeM4aPipe(a, &source.interface, .{ .io = io_context, .temp_dir = path }, probe.sink()));
    var iter = tmp.dir.iterate();
    try std.testing.expect(try iter.next(io_context) == null);
}

test "ALAC reproduces independent signed PCM vectors across zero runs and frames" {
    const a = std.testing.allocator;
    for ([_][]const u8{ @embedFile("fixtures/predict-16.m4a"), @embedFile("fixtures/predict-24.m4a") }, 1..) |bytes, channel_count| {
        var owned = try Audio.loadFromMemory(a, bytes);
        defer owned.deinit();
        try std.testing.expectEqual(4801, owned.totalSamples());
        const pcm = owned.frames.items[0].data;
        for (0..4801) |i| {
            for (0..channel_count) |c| {
                const signal: i32 = if (i % 511 < 144) 0 else @as(i32, @intCast(i * (i + 17 + c * 12) % 65521)) - 32760;
                const sample: f32 = @bitCast(std.mem.readInt(u32, pcm[(i * channel_count + c) * 4 ..][0..4], .little));
                const expected = @as(f32, @floatFromInt(signal)) * (if (channel_count == 1) @as(f32, 1.0 / 32768.0) else @as(f32, 243.0 / 8388608.0));
                try std.testing.expectEqual(expected, sample);
            }
        }
    }
}

test "chained Ogg resets granules and validates CRC and final page" {
    const a = std.testing.allocator;
    for ([_][]const u8{ @embedFile("fixtures/tone.ogg"), @embedFile("fixtures/tone.opus") }) |bytes| {
        const data = try std.mem.concat(a, u8, &.{ bytes, bytes });
        defer a.free(data);
        var probe = BlockProbe{};
        _ = try decodeCompressed(a, bytes, probe.sink());
        const count = probe.frames;
        probe.frames = 0;
        _ = try decodeCompressed(a, data, probe.sink());
        try std.testing.expectEqual(count * 2, probe.frames);
        var buf: [29]u8 = undefined;
        var source = ShortReader.init(&buf, data, 3);
        probe.frames = 0;
        _ = try decodeCompressedReader(a, &source.interface, probe.sink());
        try std.testing.expectEqual(count * 2, probe.frames);
        const last = std.mem.lastIndexOf(u8, data, "OggS").?;
        try std.testing.expectError(error.TruncatedData, decodeCompressed(a, data[0..last], probe.sink()));
        data[last + 22] ^= 1;
        try std.testing.expectError(error.InvalidFrameData, decodeCompressed(a, data, probe.sink()));
    }
}

test "external cancellation interrupts a stalled media read and reclaims replay storage" {
    const a = std.testing.allocator;
    const io_context = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io_context, ".", a);
    defer a.free(path);
    const Stall = struct {
        flag: std.atomic.Value(bool) = .init(false),
        reader: std.Io.Reader,
        interrupted: bool = false,
        fn stream(r: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            const self: *@This() = @fieldParentPtr("reader", r);
            self.flag.store(true, .release);
            std.testing.io.sleep(.fromSeconds(5), .awake) catch {
                self.interrupted = true;
                return error.ReadFailed;
            };
            return error.EndOfStream;
        }
    };
    var buf = [_]u8{ 0, 0, 1, 0, 'm', 'd', 'a', 't', 1, 2, 3, 4, 5, 6, 7, 8 };
    var st = Stall{ .reader = .{ .buffer = &buf, .end = buf.len, .seek = 0, .vtable = &.{ .stream = Stall.stream } } };
    var probe = BlockProbe{};
    try std.testing.expectError(error.Cancelled, codecs.aac.decodeM4aPipe(a, &st.reader, .{ .io = io_context, .cancelled = &st.flag, .temp_dir = path }, probe.sink()));
    try std.testing.expect(st.interrupted);
    var iter = tmp.dir.iterate();
    try std.testing.expect(try iter.next(io_context) == null);
}

test "Ogg byte prefix consumer stops before an invalid trailing link" {
    for ([_][]const u8{ @embedFile("fixtures/tone.ogg") ++ "OggS", @embedFile("fixtures/tone.opus") ++ "OggS" }) |bytes| {
        var probe = BlockProbe{ .cancel = true };
        try std.testing.expectError(error.Cancelled, decodeCompressed(std.testing.allocator, bytes, probe.sink()));
        try std.testing.expectEqual(1, probe.calls);
    }
}
