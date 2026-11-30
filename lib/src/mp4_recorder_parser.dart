import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// A single timestamped paragraph/line decoded from a Pixel Recorder `.m4a`
/// file's embedded `application/transcription_2` MP4 metadata track.
class RecorderTranscriptLine {
  final int startMs;
  final int endMs;
  final String text;
  final int speakerId;

  const RecorderTranscriptLine({
    required this.startMs,
    required this.endMs,
    required this.text,
    this.speakerId = 0,
  });
}

/// Container metadata + optional embedded transcript extracted from a Pixel
/// Recorder `.m4a` (ISO BMFF / MP4) file.
class RecorderMetadata {
  final DateTime? creationTimeUtc;
  final int? durationMs;
  final String? language;
  final List<RecorderTranscriptLine> transcriptLines;

  const RecorderMetadata({
    this.creationTimeUtc,
    this.durationMs,
    this.language,
    this.transcriptLines = const [],
  });

  bool get hasTranscript => transcriptLines.isNotEmpty;

  /// Render a clean, readable timestamped transcript (with speaker labels only
  /// when more than one distinct speaker is present).
  String formattedTranscript() {
    if (transcriptLines.isEmpty) return '';
    final speakers = {for (final l in transcriptLines) l.speakerId};
    final multiSpeaker = speakers.length > 1;
    final buf = StringBuffer();
    for (var i = 0; i < transcriptLines.length; i++) {
      final line = transcriptLines[i];
      if (i > 0) buf.writeln('\n');
      final stamp = formatTranscriptTime(line.startMs);
      if (multiSpeaker) {
        buf.write('[$stamp] Speaker ${line.speakerId + 1}: ${line.text}');
      } else {
        buf.write('[$stamp] ${line.text}');
      }
    }
    return buf.toString();
  }

  static String formatTranscriptTime(int ms) {
    final totalSec = ms < 0 ? 0 : (ms ~/ 1000);
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }
}

class _BoxHeader {
  final String type;
  final int dataOffset;
  final int endOffset;

  const _BoxHeader(this.type, this.dataOffset, this.endOffset);
}

class _StscEntry {
  final int firstChunk;
  final int samplesPerChunk;
  const _StscEntry(this.firstChunk, this.samplesPerChunk);
}

class _TranscriptTrackIndex {
  final List<int> chunkOffsets;
  final List<_StscEntry> stsc;
  final List<int> sampleSizes;

  const _TranscriptTrackIndex({
    required this.chunkOffsets,
    required this.stsc,
    required this.sampleSizes,
  });

  /// Compute exact `(fileOffset, byteLength)` pairs for every sample in the
  /// metadata track.
  List<(int, int)> sampleRanges() {
    if (chunkOffsets.isEmpty || sampleSizes.isEmpty || stsc.isEmpty) {
      return const [];
    }
    final out = <(int, int)>[];
    var sampleIdx = 0;
    for (var chunkIdx = 0;
        chunkIdx < chunkOffsets.length && sampleIdx < sampleSizes.length;
        chunkIdx++) {
      final chunkNumber1Based = chunkIdx + 1;
      var samplesInChunk = stsc.first.samplesPerChunk;
      for (final entry in stsc) {
        if (entry.firstChunk <= chunkNumber1Based) {
          samplesInChunk = entry.samplesPerChunk;
        } else {
          break;
        }
      }
      var offset = chunkOffsets[chunkIdx];
      for (var s = 0;
          s < samplesInChunk && sampleIdx < sampleSizes.length;
          s++) {
        final sz = sampleSizes[sampleIdx++];
        if (sz > 0) out.add((offset, sz));
        offset += sz;
      }
    }
    return out;
  }
}

/// Pure-Dart parser for MP4/M4A creation time, duration, and Google Pixel
/// Recorder's embedded `application/transcription_2` protobuf metadata track.
class Mp4RecorderParser {
  /// 1904-01-01T00:00:00Z in Unix epoch seconds (`-2082844800`).
  static const int _mp4EpochOffsetSec = 2082844800;

  /// Parse metadata & transcript directly from an on-disk `.m4a` file using
  /// targeted seeks (reads only `moov` + transcript sample ranges, never loads
  /// the entire audio `mdat` payload into memory).
  static Future<RecorderMetadata> parseFile(File file) async {
    RandomAccessFile? raf;
    try {
      raf = await file.open(mode: FileMode.read);
      final fileLen = await raf.length();
      final topBoxes = await _scanTopBoxesRaf(raf, fileLen);
      final moov = topBoxes.where((b) => b.type == 'moov').firstOrNull;
      if (moov == null) return const RecorderMetadata();
      final moovLen = moov.endOffset - moov.dataOffset;
      if (moovLen <= 0 || moovLen > 16 * 1024 * 1024) {
        return const RecorderMetadata();
      }
      await raf.setPosition(moov.dataOffset);
      final moovBytes = await raf.read(moovLen);
      final parsedMoov = _parseMoov(moovBytes);

      final track = parsedMoov.transcriptTrack;
      if (track == null) {
        return RecorderMetadata(
          creationTimeUtc: parsedMoov.creationTimeUtc,
          durationMs: parsedMoov.durationMs,
        );
      }

      final ranges = track.sampleRanges();
      final segments = <_DecodedSegment>[];
      var totalTranscriptBytes = 0;
      for (final (offset, length) in ranges) {
        // Guard against corrupt files; real transcripts are typically < 200 KB.
        if (length <= 4 || offset < 0 || offset + length > fileLen) continue;
        if (totalTranscriptBytes + length > 2 * 1024 * 1024) break;
        totalTranscriptBytes += length;
        await raf.setPosition(offset);
        final sample = await raf.read(length);
        final seg = _decodeTranscriptSample(sample);
        if (seg != null && seg.words.isNotEmpty) segments.add(seg);
      }

      final (lang, lines) = _buildTranscriptLines(segments);
      return RecorderMetadata(
        creationTimeUtc: parsedMoov.creationTimeUtc,
        durationMs: parsedMoov.durationMs,
        language: lang,
        transcriptLines: lines,
      );
    } catch (_) {
      return const RecorderMetadata();
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  /// Parse metadata & transcript from an in-memory `.m4a` byte buffer (ideal
  /// for unit tests).
  static RecorderMetadata parseBytes(Uint8List data) {
    try {
      final topBoxes = _scanBoxes(data, 0, data.length);
      final moov = topBoxes.where((b) => b.type == 'moov').firstOrNull;
      if (moov == null) return const RecorderMetadata();
      final moovBytes = data.sublist(moov.dataOffset, moov.endOffset);
      final parsedMoov = _parseMoov(moovBytes);

      final track = parsedMoov.transcriptTrack;
      if (track == null) {
        return RecorderMetadata(
          creationTimeUtc: parsedMoov.creationTimeUtc,
          durationMs: parsedMoov.durationMs,
        );
      }

      final segments = <_DecodedSegment>[];
      for (final (offset, length) in track.sampleRanges()) {
        if (length <= 4 || offset < 0 || offset + length > data.length) {
          continue;
        }
        final sample = data.sublist(offset, offset + length);
        final seg = _decodeTranscriptSample(sample);
        if (seg != null && seg.words.isNotEmpty) segments.add(seg);
      }

      final (lang, lines) = _buildTranscriptLines(segments);
      return RecorderMetadata(
        creationTimeUtc: parsedMoov.creationTimeUtc,
        durationMs: parsedMoov.durationMs,
        language: lang,
        transcriptLines: lines,
      );
    } catch (_) {
      return const RecorderMetadata();
    }
  }

  static Future<List<_BoxHeader>> _scanTopBoxesRaf(
    RandomAccessFile raf,
    int fileLen,
  ) async {
    final boxes = <_BoxHeader>[];
    var pos = 0;
    while (pos + 8 <= fileLen) {
      await raf.setPosition(pos);
      final hdr = await raf.read(8);
      if (hdr.length < 8) break;
      final bd = ByteData.sublistView(hdr);
      var size = bd.getUint32(0, Endian.big);
      final type = latin1.decode(hdr.sublist(4, 8));
      var headerLen = 8;
      if (size == 1 && pos + 16 <= fileLen) {
        final ext = await raf.read(8);
        if (ext.length < 8) break;
        size = ByteData.sublistView(ext).getUint64(0, Endian.big);
        headerLen = 16;
      } else if (size == 0) {
        size = fileLen - pos;
      }
      if (size < headerLen || pos + size > fileLen) break;
      boxes.add(_BoxHeader(type, pos + headerLen, pos + size));
      pos += size;
    }
    return boxes;
  }

  static List<_BoxHeader> _scanBoxes(Uint8List data, int start, int end) {
    final boxes = <_BoxHeader>[];
    var pos = start;
    while (pos + 8 <= end) {
      final bd = ByteData.sublistView(data, pos, pos + 8);
      var size = bd.getUint32(0, Endian.big);
      final type = latin1.decode(data.sublist(pos + 4, pos + 8));
      var headerLen = 8;
      if (size == 1 && pos + 16 <= end) {
        size = ByteData.sublistView(data, pos + 8, pos + 16)
            .getUint64(0, Endian.big);
        headerLen = 16;
      } else if (size == 0) {
        size = end - pos;
      }
      if (size < headerLen || pos + size > end) break;
      boxes.add(_BoxHeader(type, pos + headerLen, pos + size));
      pos += size;
    }
    return boxes;
  }

  static ({
    DateTime? creationTimeUtc,
    int? durationMs,
    _TranscriptTrackIndex? transcriptTrack,
  }) _parseMoov(Uint8List moov) {
    DateTime? ctime;
    int? durationMs;
    _TranscriptTrackIndex? transcriptTrack;

    for (final box in _scanBoxes(moov, 0, moov.length)) {
      if (box.type == 'mvhd') {
        final (c, d) = _parseMvhd(moov, box.dataOffset, box.endOffset);
        ctime ??= c;
        durationMs ??= d;
      } else if (box.type == 'trak' && transcriptTrack == null) {
        transcriptTrack = _parseTranscriptTrack(
          moov,
          box.dataOffset,
          box.endOffset,
        );
      }
    }
    return (
      creationTimeUtc: ctime,
      durationMs: durationMs,
      transcriptTrack: transcriptTrack,
    );
  }

  static (DateTime?, int?) _parseMvhd(Uint8List buf, int start, int end) {
    final len = end - start;
    if (len < 20) return (null, null);
    final version = buf[start];
    final bd = ByteData.sublistView(buf, start, end);
    int rawCtime;
    int timescale;
    int duration;
    if (version == 0 && len >= 20) {
      rawCtime = bd.getUint32(4, Endian.big);
      timescale = bd.getUint32(12, Endian.big);
      duration = bd.getUint32(16, Endian.big);
    } else if (version == 1 && len >= 32) {
      rawCtime = bd.getUint64(4, Endian.big);
      timescale = bd.getUint32(20, Endian.big);
      duration = bd.getUint64(24, Endian.big);
    } else {
      return (null, null);
    }
    DateTime? ctime;
    if (rawCtime > _mp4EpochOffsetSec) {
      final unixSec = rawCtime - _mp4EpochOffsetSec;
      ctime = DateTime.fromMillisecondsSinceEpoch(
        unixSec * 1000,
        isUtc: true,
      );
    }
    final durMs =
        timescale > 0 ? ((duration * 1000) / timescale).round() : null;
    return (ctime, durMs);
  }

  static _TranscriptTrackIndex? _parseTranscriptTrack(
    Uint8List buf,
    int start,
    int end,
  ) {
    final mdia = _scanBoxes(buf, start, end)
        .where((b) => b.type == 'mdia')
        .firstOrNull;
    if (mdia == null) return null;
    final minf = _scanBoxes(buf, mdia.dataOffset, mdia.endOffset)
        .where((b) => b.type == 'minf')
        .firstOrNull;
    if (minf == null) return null;
    final stbl = _scanBoxes(buf, minf.dataOffset, minf.endOffset)
        .where((b) => b.type == 'stbl')
        .firstOrNull;
    if (stbl == null) return null;

    var isTranscript = false;
    final chunkOffsets = <int>[];
    final stsc = <_StscEntry>[];
    final sampleSizes = <int>[];

    for (final box in _scanBoxes(buf, stbl.dataOffset, stbl.endOffset)) {
      switch (box.type) {
        case 'stsd':
          final raw = latin1.decode(
            buf.sublist(box.dataOffset, box.endOffset),
            allowInvalid: true,
          );
          if (raw.contains('application/transcription')) {
            isTranscript = true;
          }
        case 'stco':
          if (box.endOffset - box.dataOffset >= 8) {
            final bd = ByteData.sublistView(buf, box.dataOffset, box.endOffset);
            final count = bd.getUint32(4, Endian.big);
            for (var i = 0; i < count && 8 + (i + 1) * 4 <= bd.lengthInBytes; i++) {
              chunkOffsets.add(bd.getUint32(8 + i * 4, Endian.big));
            }
          }
        case 'co64':
          if (box.endOffset - box.dataOffset >= 8) {
            final bd = ByteData.sublistView(buf, box.dataOffset, box.endOffset);
            final count = bd.getUint32(4, Endian.big);
            for (var i = 0; i < count && 8 + (i + 1) * 8 <= bd.lengthInBytes; i++) {
              chunkOffsets.add(bd.getUint64(8 + i * 8, Endian.big));
            }
          }
        case 'stsc':
          if (box.endOffset - box.dataOffset >= 8) {
            final bd = ByteData.sublistView(buf, box.dataOffset, box.endOffset);
            final count = bd.getUint32(4, Endian.big);
            for (var i = 0; i < count && 8 + (i + 1) * 12 <= bd.lengthInBytes; i++) {
              final base = 8 + i * 12;
              stsc.add(_StscEntry(
                bd.getUint32(base, Endian.big),
                bd.getUint32(base + 4, Endian.big),
              ));
            }
          }
        case 'stsz':
          if (box.endOffset - box.dataOffset >= 12) {
            final bd = ByteData.sublistView(buf, box.dataOffset, box.endOffset);
            final uniformSize = bd.getUint32(4, Endian.big);
            final count = bd.getUint32(8, Endian.big);
            if (uniformSize > 0) {
              for (var i = 0; i < count; i++) {
                sampleSizes.add(uniformSize);
              }
            } else {
              for (var i = 0;
                  i < count && 12 + (i + 1) * 4 <= bd.lengthInBytes;
                  i++) {
                sampleSizes.add(bd.getUint32(12 + i * 4, Endian.big));
              }
            }
          }
      }
    }

    if (!isTranscript || chunkOffsets.isEmpty || sampleSizes.isEmpty) {
      return null;
    }
    return _TranscriptTrackIndex(
      chunkOffsets: chunkOffsets,
      stsc: stsc,
      sampleSizes: sampleSizes,
    );
  }

  /// Decode one Pixel Recorder `application/transcription_2` sample:
  /// `[4-byte big-endian payload length][protobuf TranscriptSegment]`.
  static _DecodedSegment? _decodeTranscriptSample(Uint8List sample) {
    if (sample.length <= 4) return null;
    final payloadLen = ByteData.sublistView(sample, 0, 4).getUint32(0, Endian.big);
    if (payloadLen == 0) return null;
    final end = (4 + payloadLen).clamp(4, sample.length);
    return _decodeSegmentProto(sample, 4, end);
  }

  static _DecodedSegment _decodeSegmentProto(Uint8List buf, int start, int end) {
    final words = <_DecodedWord>[];
    String? language;
    var pos = start;
    while (pos < end) {
      final (tag, next) = _readVarint(buf, pos, end);
      if (next < 0) break;
      pos = next;
      final field = tag >> 3;
      final wire = tag & 0x07;
      if (wire == 2) {
        final (len, dStart) = _readVarint(buf, pos, end);
        if (dStart < 0 || dStart + len > end) break;
        final dEnd = dStart + len;
        if (field == 1) {
          final w = _decodeWordProto(buf, dStart, dEnd);
          if (w != null) words.add(w);
        } else if (field == 3) {
          language = utf8.decode(buf.sublist(dStart, dEnd), allowMalformed: true);
        }
        pos = dEnd;
      } else {
        pos = _skipField(buf, pos, end, wire);
        if (pos < 0) break;
      }
    }
    return _DecodedSegment(words: words, language: language);
  }

  static _DecodedWord? _decodeWordProto(Uint8List buf, int start, int end) {
    String? raw;
    String? punctuated;
    var startMs = 0;
    var endMs = 0;
    var speakerId = 0;
    var pos = start;
    while (pos < end) {
      final (tag, next) = _readVarint(buf, pos, end);
      if (next < 0) break;
      pos = next;
      final field = tag >> 3;
      final wire = tag & 0x07;
      if (wire == 2) {
        final (len, dStart) = _readVarint(buf, pos, end);
        if (dStart < 0 || dStart + len > end) break;
        final dEnd = dStart + len;
        if (field == 1) {
          raw = utf8.decode(buf.sublist(dStart, dEnd), allowMalformed: true);
        } else if (field == 2) {
          punctuated =
              utf8.decode(buf.sublist(dStart, dEnd), allowMalformed: true);
        } else if (field == 7) {
          speakerId = _decodeSpeakerId(buf, dStart, dEnd);
        }
        pos = dEnd;
      } else if (wire == 0) {
        final (v, vNext) = _readVarint(buf, pos, end);
        if (vNext < 0) break;
        if (field == 3) startMs = v;
        if (field == 4) endMs = v;
        pos = vNext;
      } else {
        pos = _skipField(buf, pos, end, wire);
        if (pos < 0) break;
      }
    }
    final display = (punctuated != null && punctuated.isNotEmpty)
        ? punctuated
        : (raw ?? '');
    if (display.trim().isEmpty) return null;
    final startsParagraph = display.startsWith('\n');
    return _DecodedWord(
      text: display.replaceAll('\r', '').trim(),
      startMs: startMs,
      endMs: endMs,
      speakerId: speakerId,
      startsParagraph: startsParagraph,
    );
  }

  static int _decodeSpeakerId(Uint8List buf, int start, int end) {
    var pos = start;
    while (pos < end) {
      final (tag, next) = _readVarint(buf, pos, end);
      if (next < 0) break;
      pos = next;
      final field = tag >> 3;
      final wire = tag & 0x07;
      if (wire == 0) {
        final (v, vNext) = _readVarint(buf, pos, end);
        if (vNext < 0) break;
        if (field == 1) return v;
        pos = vNext;
      } else {
        pos = _skipField(buf, pos, end, wire);
        if (pos < 0) break;
      }
    }
    return 0;
  }

  static (int, int) _readVarint(Uint8List buf, int pos, int end) {
    var result = 0;
    var shift = 0;
    while (pos < end && shift < 63) {
      final b = buf[pos++];
      result |= (b & 0x7F) << shift;
      if ((b & 0x80) == 0) return (result, pos);
      shift += 7;
    }
    return (0, -1);
  }

  static int _skipField(Uint8List buf, int pos, int end, int wire) {
    switch (wire) {
      case 0:
        final (_, next) = _readVarint(buf, pos, end);
        return next;
      case 1:
        return pos + 8 <= end ? pos + 8 : -1;
      case 2:
        final (len, next) = _readVarint(buf, pos, end);
        return (next >= 0 && next + len <= end) ? next + len : -1;
      case 5:
        return pos + 4 <= end ? pos + 4 : -1;
      default:
        return -1;
    }
  }

  static (String?, List<RecorderTranscriptLine>) _buildTranscriptLines(
    List<_DecodedSegment> segments,
  ) {
    String? lang;
    final allWords = <_DecodedWord>[];
    for (final s in segments) {
      lang ??= s.language;
      allWords.addAll(s.words);
    }
    if (allWords.isEmpty) return (lang, const []);

    final lines = <RecorderTranscriptLine>[];
    final currentTokens = <String>[];
    var lineStartMs = allWords.first.startMs;
    var lineEndMs = allWords.first.endMs;
    var lineSpeaker = allWords.first.speakerId;

    void flush() {
      if (currentTokens.isEmpty) return;
      lines.add(RecorderTranscriptLine(
        startMs: lineStartMs,
        endMs: lineEndMs,
        text: currentTokens.join(' '),
        speakerId: lineSpeaker,
      ));
      currentTokens.clear();
    }

    for (var i = 0; i < allWords.length; i++) {
      final w = allWords[i];
      final gapBreak =
          currentTokens.isNotEmpty && (w.startMs - lineEndMs) > 6000;
      final speakerChanged =
          currentTokens.isNotEmpty && w.speakerId != lineSpeaker;
      final paraBreak = currentTokens.isNotEmpty && w.startsParagraph;
      if (paraBreak || speakerChanged || gapBreak) {
        flush();
        lineStartMs = w.startMs;
        lineSpeaker = w.speakerId;
      }
      if (currentTokens.isEmpty) {
        lineStartMs = w.startMs;
        lineSpeaker = w.speakerId;
      }
      currentTokens.add(w.text);
      if (w.endMs > lineEndMs) lineEndMs = w.endMs;
    }
    flush();

    return (lang, lines);
  }
}

class _DecodedSegment {
  final List<_DecodedWord> words;
  final String? language;
  const _DecodedSegment({required this.words, this.language});
}

class _DecodedWord {
  final String text;
  final int startMs;
  final int endMs;
  final int speakerId;
  final bool startsParagraph;

  const _DecodedWord({
    required this.text,
    required this.startMs,
    required this.endMs,
    required this.speakerId,
    required this.startsParagraph,
  });
}
