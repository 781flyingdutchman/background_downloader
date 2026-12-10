/// ISO/IEC 23009-1 MPEG-DASH (`.mpd`) manifest parser, track selector, and
/// local manifest generator.
library;

import 'dart:math' as math;

/// Strategy used by [MpdParser.selectRepresentation] when picking a
/// [DashRepresentation] from a [DashAdaptationSet].
enum DashRepresentationSelection {
  /// Selects the representation with the highest declared `bandwidth`.
  highestBandwidth,

  /// Selects the representation with the lowest declared `bandwidth`.
  lowestBandwidth,

  /// Selects the representation whose `bandwidth` is closest to
  /// `targetBandwidth`.
  closestBandwidth,
}

/// Strategy used by [MpdParser.selectTracks] when choosing which media
/// adaptation sets to download from a [DashManifest].
enum DashTrackSelection {
  /// Downloads both the primary video track and the primary audio track (or
  /// whichever track is present if the manifest only has one).
  videoAndAudio,

  /// Downloads only the primary video track.
  videoOnly,

  /// Downloads only the primary audio track.
  audioOnly,
}

/// Inclusive HTTP byte range (`start-end`) from a DASH `range` / `mediaRange`
/// attribute.
final class const DashByteRange(final int start, final int end) {
  /// Number of bytes covered by this inclusive range.
  int get length => end - start + 1;

  /// HTTP `Range` request header value for this byte range.
  String get rangeHeader => 'bytes=$start-$end';

  /// Parses `"<start>-<end>"`.
  factory DashByteRange.parse(String value) {
    final trimmed = value.trim();
    final dashIndex = trimmed.indexOf('-');
    if (dashIndex <= 0 || dashIndex >= trimmed.length - 1) {
      throw FormatException('Invalid DASH byte range: "$value"');
    }
    final start = int.tryParse(trimmed.substring(0, dashIndex));
    final end = int.tryParse(trimmed.substring(dashIndex + 1));
    if (start == null || end == null || start < 0 || end < start) {
      throw FormatException('Invalid DASH byte range: "$value"');
    }
    return DashByteRange(start, end);
  }
}

/// DRM / content protection metadata from `<ContentProtection>`.
final class const DashContentProtection({
  required final String schemeIdUri,
  final String? value,
  final String? defaultKid,
});

/// Initialization segment metadata resolved for a [DashRepresentation].
final class const DashInitSegment({
  required final Uri uri,
  final DashByteRange? byteRange,
});

/// Single media segment resolved for a [DashRepresentation].
final class const DashSegment({
  required final Uri uri,
  required final double duration,
  final int? number,
  final int? time,
  final DashByteRange? byteRange,
});

/// Single bitrate representation inside a [DashAdaptationSet].
final class const DashRepresentation({
  required final String id,
  required final int bandwidth,
  final String? mimeType,
  final String? codecs,
  final int? width,
  final int? height,
  final String? frameRate,
  final String? audioSamplingRate,
  final DashInitSegment? initialization,
  required final List<DashSegment> segments,
  final List<DashContentProtection> contentProtections = const [],
}) {
  /// Whether this representation declares content protection (other than
  /// explicit unencrypted markers).
  bool get isEncrypted => contentProtections.any(
    (cp) => cp.schemeIdUri.isNotEmpty && cp.value?.toLowerCase() != 'none',
  );

  /// Sum of declared segment durations in seconds.
  double get totalDuration =>
      segments.fold<double>(0.0, (sum, seg) => sum + seg.duration);
}

/// Adaptation set grouping representations for one media component (video,
/// audio, etc.).
final class const DashAdaptationSet({
  final String? id,
  final String? contentType,
  final String? mimeType,
  final String? lang,
  final List<DashRepresentation> representations = const [],
  final List<DashContentProtection> contentProtections = const [],
}) {
  /// Whether this adaptation set represents video.
  bool get isVideo =>
      contentType?.toLowerCase() == 'video' ||
      (mimeType?.toLowerCase().startsWith('video/') ?? false) ||
      representations.any(
        (r) =>
            (r.mimeType?.toLowerCase().startsWith('video/') ?? false) ||
            r.width != null ||
            r.height != null,
      );

  /// Whether this adaptation set represents audio.
  bool get isAudio =>
      contentType?.toLowerCase() == 'audio' ||
      (mimeType?.toLowerCase().startsWith('audio/') ?? false) ||
      representations.any(
        (r) =>
            (r.mimeType?.toLowerCase().startsWith('audio/') ?? false) ||
            r.audioSamplingRate != null,
      );

  /// Whether this adaptation set (or any of its representations) is encrypted.
  bool get isEncrypted =>
      contentProtections.any(
        (cp) => cp.schemeIdUri.isNotEmpty && cp.value?.toLowerCase() != 'none',
      ) ||
      representations.any((r) => r.isEncrypted);
}

/// Single period within a [DashManifest].
final class const DashPeriod({
  final String? id,
  final double? startSeconds,
  final double? durationSeconds,
  required final List<DashAdaptationSet> adaptationSets,
});

/// Parsed representation of an ISO/IEC 23009-1 MPEG-DASH `.mpd` manifest.
final class const DashManifest({
  required final String type,
  final double? mediaPresentationDurationSeconds,
  required final List<DashPeriod> periods,
}) {
  /// Whether this is a static VOD presentation.
  bool get isStatic => type.toLowerCase() == 'static';

  /// Whether this is a dynamic live presentation.
  bool get isDynamic => type.toLowerCase() == 'dynamic';
}

/// Concrete track choice returned by [MpdParser.selectTracks].
final class const DashSelectedTrack({
  required final DashAdaptationSet adaptationSet,
  required final DashRepresentation representation,
  required final String trackRole,
}) {
  /// Stable key uniquely identifying this selected track within a period.
  String get key => '$trackRole:${representation.id}';
}

/// Parser, track/representation selector, and local manifest generator for
/// MPEG-DASH (`.mpd`) manifests.
abstract final class MpdParser {
  static const _maxGeneratedSegments = 100000;
  static final _isoDurationRegExp = RegExp(
    r'^P(?:(\d+(?:\.\d+)?)Y)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)W)?(?:(\d+(?:\.\d+)?)D)?'
    r'(?:T(?:(\d+(?:\.\d+)?)H)?(?:(\d+(?:\.\d+)?)M)?(?:(\d+(?:\.\d+)?)S)?)?$',
  );
  static final _templateTokenRegExp = RegExp(
    r'\$\$|\$(RepresentationID|Bandwidth|Number|Time)(?:%0(\d+)d)?\$',
  );

  /// Parses an ISO 8601 duration string (such as `PT1H2M3.5S`) into seconds.
  static double parseDuration(String isoDuration) {
    final trimmed = isoDuration.trim();
    if (trimmed.isEmpty || trimmed == 'P' || trimmed == 'PT') {
      throw FormatException('Invalid ISO 8601 duration: "$isoDuration"');
    }
    final match = _isoDurationRegExp.firstMatch(trimmed);
    if (match == null) {
      throw FormatException('Invalid ISO 8601 duration: "$isoDuration"');
    }
    final years = double.tryParse(match.group(1) ?? '') ?? 0.0;
    final months = double.tryParse(match.group(2) ?? '') ?? 0.0;
    final weeks = double.tryParse(match.group(3) ?? '') ?? 0.0;
    final days = double.tryParse(match.group(4) ?? '') ?? 0.0;
    final hours = double.tryParse(match.group(5) ?? '') ?? 0.0;
    final minutes = double.tryParse(match.group(6) ?? '') ?? 0.0;
    final seconds = double.tryParse(match.group(7) ?? '') ?? 0.0;
    return years * 31536000.0 +
        months * 2592000.0 +
        weeks * 604800.0 +
        days * 86400.0 +
        hours * 3600.0 +
        minutes * 60.0 +
        seconds;
  }

  /// Formats [seconds] as a compact ISO 8601 `PT...S` duration string.
  static String formatDuration(double seconds) {
    final clamped = math.max(0.0, seconds);
    var formatted = clamped.toStringAsFixed(3);
    if (formatted.contains('.')) {
      formatted = formatted.replaceFirst(RegExp(r'0+$'), '');
      formatted = formatted.replaceFirst(RegExp(r'\.$'), '');
    }
    return 'PT${formatted}S';
  }

  /// Parses [xmlContent] as an MPEG-DASH `.mpd` manifest, resolving relative
  /// URLs against [manifestUri].
  static DashManifest parse(String xmlContent, Uri manifestUri) {
    final root = _XmlParser.parseDocument(xmlContent);
    if (root.localName != 'MPD') {
      throw FormatException(
        'Expected root <MPD> element, found <${root.localName}>',
      );
    }

    final type = root.attributes['type']?.trim().isNotEmpty == true
        ? root.attributes['type']!.trim()
        : 'static';
    final mediaDuration = _parseOptionalDuration(
      root.attributes['mediaPresentationDuration'],
    );
    final mpdBaseUri = _resolveBaseUri(root, manifestUri);

    final periodElements = root.childrenNamed('Period');
    if (periodElements.isEmpty) {
      throw const FormatException('MPD manifest contains no <Period> elements');
    }

    final periods = <DashPeriod>[];
    for (final periodElem in periodElements) {
      final periodDuration =
          _parseOptionalDuration(periodElem.attributes['duration']) ??
          mediaDuration;
      final periodStart = _parseOptionalDuration(
        periodElem.attributes['start'],
      );
      final periodBaseUri = _resolveBaseUri(periodElem, mpdBaseUri);
      final periodTemplate = periodElem.firstChildNamed('SegmentTemplate');
      final periodList = periodElem.firstChildNamed('SegmentList');
      final periodBase = periodElem.firstChildNamed('SegmentBase');

      final adaptationSets = <DashAdaptationSet>[];
      for (final asElem in periodElem.childrenNamed('AdaptationSet')) {
        final asBaseUri = _resolveBaseUri(asElem, periodBaseUri);
        final asProtections = _parseContentProtections(asElem);
        final asContentType = asElem.attributes['contentType'];
        final asMimeType = asElem.attributes['mimeType'];
        final asLang = asElem.attributes['lang'];
        final asCodecs = asElem.attributes['codecs'];
        final asWidth = _parseOptionalInt(asElem.attributes['width']);
        final asHeight = _parseOptionalInt(asElem.attributes['height']);
        final asFrameRate = asElem.attributes['frameRate'];
        final asSampleRate = asElem.attributes['audioSamplingRate'];
        final asTemplate = _mergeXmlElements(
          periodTemplate,
          asElem.firstChildNamed('SegmentTemplate'),
        );
        final asList = _mergeSegmentListElements(
          periodList,
          asElem.firstChildNamed('SegmentList'),
        );
        final asSegBase = _mergeXmlElements(
          periodBase,
          asElem.firstChildNamed('SegmentBase'),
        );

        final reps = <DashRepresentation>[];
        for (final repElem in asElem.childrenNamed('Representation')) {
          final id = repElem.attributes['id']?.trim();
          final bandwidth = _parseOptionalInt(repElem.attributes['bandwidth']);
          if (id == null || id.isEmpty || bandwidth == null || bandwidth <= 0) {
            continue;
          }
          final repBaseUri = _resolveBaseUri(repElem, asBaseUri);
          final hasOwnBaseUrl = repElem.childrenNamed('BaseURL').isNotEmpty;
          final repProtections = <DashContentProtection>[
            ...asProtections,
            ..._parseContentProtections(repElem),
          ];
          final repMimeType = repElem.attributes['mimeType'] ?? asMimeType;
          final repCodecs = repElem.attributes['codecs'] ?? asCodecs;
          final repWidth =
              _parseOptionalInt(repElem.attributes['width']) ?? asWidth;
          final repHeight =
              _parseOptionalInt(repElem.attributes['height']) ?? asHeight;
          final repFrameRate = repElem.attributes['frameRate'] ?? asFrameRate;
          final repSampleRate =
              repElem.attributes['audioSamplingRate'] ?? asSampleRate;

          final repTemplate = _mergeXmlElements(
            asTemplate,
            repElem.firstChildNamed('SegmentTemplate'),
          );
          final repList = _mergeSegmentListElements(
            asList,
            repElem.firstChildNamed('SegmentList'),
          );
          final repSegBase = _mergeXmlElements(
            asSegBase,
            repElem.firstChildNamed('SegmentBase'),
          );

          final (initSeg, segments) = _resolveRepresentationMedia(
            repId: id,
            bandwidth: bandwidth,
            baseUri: repBaseUri,
            hasExplicitBaseUrl:
                hasOwnBaseUrl ||
                repBaseUri.toString() != manifestUri.toString(),
            periodDurationSeconds: periodDuration,
            segmentTemplate: repTemplate,
            segmentList: repList,
            segmentBase: repSegBase,
          );

          reps.add(
            DashRepresentation(
              id: id,
              bandwidth: bandwidth,
              mimeType: repMimeType,
              codecs: repCodecs,
              width: repWidth,
              height: repHeight,
              frameRate: repFrameRate,
              audioSamplingRate: repSampleRate,
              initialization: initSeg,
              segments: List<DashSegment>.unmodifiable(segments),
              contentProtections: List<DashContentProtection>.unmodifiable(
                repProtections,
              ),
            ),
          );
        }

        adaptationSets.add(
          DashAdaptationSet(
            id: asElem.attributes['id'],
            contentType: asContentType,
            mimeType: asMimeType,
            lang: asLang,
            representations: List<DashRepresentation>.unmodifiable(reps),
            contentProtections: List<DashContentProtection>.unmodifiable(
              asProtections,
            ),
          ),
        );
      }

      periods.add(
        DashPeriod(
          id: periodElem.attributes['id'],
          startSeconds: periodStart,
          durationSeconds: periodDuration,
          adaptationSets: List<DashAdaptationSet>.unmodifiable(adaptationSets),
        ),
      );
    }

    return DashManifest(
      type: type,
      mediaPresentationDurationSeconds: mediaDuration,
      periods: List<DashPeriod>.unmodifiable(periods),
    );
  }

  /// Selects a [DashRepresentation] from [adaptationSet] according to [selection].
  static DashRepresentation selectRepresentation(
    DashAdaptationSet adaptationSet, {
    DashRepresentationSelection selection =
        DashRepresentationSelection.highestBandwidth,
    int? targetBandwidth,
  }) {
    final reps = adaptationSet.representations;
    if (reps.isEmpty) {
      throw const FormatException(
        'DASH AdaptationSet does not contain any representations',
      );
    }
    final sorted = List<DashRepresentation>.of(reps)
      ..sort((a, b) => a.bandwidth.compareTo(b.bandwidth));

    return switch (selection) {
      .lowestBandwidth => sorted.first,
      .highestBandwidth => sorted.last,
      .closestBandwidth => () {
        if (targetBandwidth == null) {
          return sorted.last;
        }
        var best = sorted.first;
        var bestDiff = (best.bandwidth - targetBandwidth).abs();
        for (final candidate in sorted.skip(1)) {
          final diff = (candidate.bandwidth - targetBandwidth).abs();
          if (diff < bestDiff) {
            best = candidate;
            bestDiff = diff;
          }
        }
        return best;
      }(),
    };
  }

  /// Selects the matching track(s) from [manifest] according to [trackSelection],
  /// [representationSelection], and optional [preferredAudioLanguage].
  static List<DashSelectedTrack> selectTracks(
    DashManifest manifest, {
    DashTrackSelection trackSelection = DashTrackSelection.videoAndAudio,
    DashRepresentationSelection representationSelection =
        DashRepresentationSelection.highestBandwidth,
    int? targetBandwidth,
    String? preferredAudioLanguage,
    int periodIndex = 0,
  }) {
    if (periodIndex < 0 || periodIndex >= manifest.periods.length) {
      throw FormatException(
        'Requested DASH period index $periodIndex out of range '
        '(${manifest.periods.length} available)',
      );
    }
    final period = manifest.periods[periodIndex];
    final nonEmptySets = period.adaptationSets
        .where((s) => s.representations.isNotEmpty)
        .toList(growable: false);
    if (nonEmptySets.isEmpty) {
      throw const FormatException(
        'Selected DASH period contains no AdaptationSets with representations',
      );
    }

    final videoSet = _firstWhereOrNull(nonEmptySets, (s) => s.isVideo);
    final audioSets = nonEmptySets
        .where((s) => s.isAudio)
        .toList(growable: false);
    final audioSet = _pickAudioSet(audioSets, preferredAudioLanguage);

    DashSelectedTrack makeTrack(DashAdaptationSet set, String role) =>
        DashSelectedTrack(
          adaptationSet: set,
          representation: selectRepresentation(
            set,
            selection: representationSelection,
            targetBandwidth: targetBandwidth,
          ),
          trackRole: role,
        );

    final selected = switch (trackSelection) {
      .videoOnly =>
        videoSet != null
            ? [makeTrack(videoSet, 'video')]
            : throw const FormatException(
                'MPD manifest does not contain a video AdaptationSet',
              ),
      .audioOnly =>
        audioSet != null
            ? [makeTrack(audioSet, 'audio')]
            : throw const FormatException(
                'MPD manifest does not contain an audio AdaptationSet',
              ),
      .videoAndAudio => () {
        final tracks = <DashSelectedTrack>[
          if (videoSet != null) makeTrack(videoSet, 'video'),
          if (audioSet != null && !identical(audioSet, videoSet))
            makeTrack(audioSet, 'audio'),
        ];
        return tracks.isNotEmpty
            ? tracks
            : [makeTrack(nonEmptySets.first, 'media')];
      }(),
    };
    return List<DashSelectedTrack>.unmodifiable(selected);
  }

  /// Builds a self-contained static `.mpd` manifest XML string referencing
  /// local relative filenames for offline playback.
  static String buildLocalManifest({
    required DashManifest sourceManifest,
    required List<DashSelectedTrack> selectedTracks,
    required Map<String, String?> localInitFilenames,
    required Map<String, List<String>> localSegmentFilenames,
  }) {
    final totalDuration =
        sourceManifest.mediaPresentationDurationSeconds ??
        (selectedTracks.isNotEmpty
            ? selectedTracks.first.representation.totalDuration
            : 0.0);
    final durationAttr = formatDuration(totalDuration);

    final buffer = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="UTF-8"?>')
      ..writeln(
        '<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" '
        'mediaPresentationDuration="$durationAttr" minBufferTime="PT2S" '
        'profiles="urn:mpeg:dash:profile:isoff-live:2011">',
      )
      ..writeln('  <Period id="0" duration="$durationAttr">');

    for (final track in selectedTracks) {
      final asSet = track.adaptationSet;
      final rep = track.representation;
      final initName =
          localInitFilenames[track.key] ??
          localInitFilenames[rep.id] ??
          localInitFilenames[track.trackRole];
      final segNames =
          localSegmentFilenames[track.key] ??
          localSegmentFilenames[rep.id] ??
          localSegmentFilenames[track.trackRole] ??
          const <String>[];

      final asAttrs = <String>[
        if (asSet.id != null) 'id="${_escapeXmlAttr(asSet.id!)}"',
        'contentType="${_escapeXmlAttr(asSet.contentType ?? (track.trackRole == 'audio'
                ? 'audio'
                : track.trackRole == 'video'
                ? 'video'
                : 'application'))}"',
        if (asSet.mimeType != null)
          'mimeType="${_escapeXmlAttr(asSet.mimeType!)}"',
        if (asSet.lang != null) 'lang="${_escapeXmlAttr(asSet.lang!)}"',
      ].join(' ');
      buffer.writeln('    <AdaptationSet $asAttrs>');

      for (final cp in asSet.contentProtections) {
        _writeContentProtection(buffer, '      ', cp);
      }

      final repAttrs = <String>[
        'id="${_escapeXmlAttr(rep.id)}"',
        'bandwidth="${rep.bandwidth}"',
        if (rep.mimeType != null) 'mimeType="${_escapeXmlAttr(rep.mimeType!)}"',
        if (rep.codecs != null) 'codecs="${_escapeXmlAttr(rep.codecs!)}"',
        if (rep.width != null) 'width="${rep.width}"',
        if (rep.height != null) 'height="${rep.height}"',
        if (rep.frameRate != null)
          'frameRate="${_escapeXmlAttr(rep.frameRate!)}"',
        if (rep.audioSamplingRate != null)
          'audioSamplingRate="${_escapeXmlAttr(rep.audioSamplingRate!)}"',
      ].join(' ');
      buffer.writeln('      <Representation $repAttrs>');

      for (final cp in rep.contentProtections) {
        if (!asSet.contentProtections.any(
          (existing) =>
              existing.schemeIdUri == cp.schemeIdUri &&
              existing.defaultKid == cp.defaultKid,
        )) {
          _writeContentProtection(buffer, '        ', cp);
        }
      }

      buffer.writeln('        <SegmentList timescale="1000">');
      if (initName != null) {
        buffer.writeln(
          '          <Initialization sourceURL="${_escapeXmlAttr(initName)}"/>',
        );
      }
      buffer.writeln('          <SegmentTimeline>');
      for (var i = 0; i < rep.segments.length; i++) {
        final durationMs = math.max(
          1,
          (rep.segments[i].duration * 1000).round(),
        );
        buffer.writeln(
          i == 0
              ? '            <S t="0" d="$durationMs"/>'
              : '            <S d="$durationMs"/>',
        );
      }
      buffer.writeln('          </SegmentTimeline>');
      for (final segName in segNames) {
        buffer.writeln(
          '          <SegmentURL media="${_escapeXmlAttr(segName)}"/>',
        );
      }
      buffer
        ..writeln('        </SegmentList>')
        ..writeln('      </Representation>')
        ..writeln('    </AdaptationSet>');
    }

    buffer
      ..writeln('  </Period>')
      ..writeln('</MPD>');
    return buffer.toString();
  }

  static void _writeContentProtection(
    StringBuffer buffer,
    String indent,
    DashContentProtection cp,
  ) {
    final attrs = <String>[
      'schemeIdUri="${_escapeXmlAttr(cp.schemeIdUri)}"',
      if (cp.value != null) 'value="${_escapeXmlAttr(cp.value!)}"',
      if (cp.defaultKid != null)
        'default_KID="${_escapeXmlAttr(cp.defaultKid!)}"',
    ].join(' ');
    buffer.writeln('$indent<ContentProtection $attrs/>');
  }

  static DashAdaptationSet? _pickAudioSet(
    List<DashAdaptationSet> audioSets,
    String? preferredLang,
  ) {
    if (audioSets.isEmpty) {
      return null;
    }
    final normalized = preferredLang?.trim().toLowerCase();
    if (normalized == null || normalized.isEmpty) {
      return audioSets.first;
    }
    final exact = _firstWhereOrNull(
      audioSets,
      (s) => s.lang?.trim().toLowerCase() == normalized,
    );
    if (exact != null) {
      return exact;
    }
    final primary = normalized.split(RegExp(r'[-_]')).first;
    return _firstWhereOrNull(audioSets, (s) {
          final lang = s.lang?.trim().toLowerCase();
          if (lang == null || lang.isEmpty) {
            return false;
          }
          return lang.split(RegExp(r'[-_]')).first == primary;
        }) ??
        audioSets.first;
  }

  static (DashInitSegment?, List<DashSegment>) _resolveRepresentationMedia({
    required String repId,
    required int bandwidth,
    required Uri baseUri,
    required bool hasExplicitBaseUrl,
    required double? periodDurationSeconds,
    required _XmlElement? segmentTemplate,
    required _XmlElement? segmentList,
    required _XmlElement? segmentBase,
  }) {
    if (segmentTemplate != null) {
      return _resolveFromSegmentTemplate(
        segmentTemplate,
        repId: repId,
        bandwidth: bandwidth,
        baseUri: baseUri,
        periodDurationSeconds: periodDurationSeconds,
      );
    }
    if (segmentList != null) {
      return _resolveFromSegmentList(segmentList, baseUri: baseUri);
    }
    if (segmentBase != null || hasExplicitBaseUrl) {
      final initElem = segmentBase?.firstChildNamed('Initialization');
      final initUri = switch (initElem?.attributes['sourceURL']) {
        final String sourceUrl => baseUri.resolve(sourceUrl),
        null when initElem?.attributes['range'] != null => baseUri,
        null => null,
      };
      final initRange = switch (initElem?.attributes['range']) {
        final String r => DashByteRange.parse(r),
        null => null,
      };
      final initSeg = initUri != null
          ? DashInitSegment(uri: initUri, byteRange: initRange)
          : null;
      return (
        initSeg,
        [
          DashSegment(
            uri: baseUri,
            duration: periodDurationSeconds ?? 0.0,
            number: 1,
          ),
        ],
      );
    }
    return (null, const []);
  }

  static (DashInitSegment?, List<DashSegment>) _resolveFromSegmentTemplate(
    _XmlElement templateElem, {
    required String repId,
    required int bandwidth,
    required Uri baseUri,
    required double? periodDurationSeconds,
  }) {
    final timescale = math.max(
      1,
      _parseOptionalInt(templateElem.attributes['timescale']) ?? 1,
    );
    final startNumber =
        _parseOptionalInt(templateElem.attributes['startNumber']) ?? 1;
    final initTemplate = templateElem.attributes['initialization'];
    final initSeg = initTemplate != null && initTemplate.isNotEmpty
        ? DashInitSegment(
            uri: baseUri.resolve(
              _expandTemplate(initTemplate, repId: repId, bandwidth: bandwidth),
            ),
          )
        : null;

    final mediaTemplate = templateElem.attributes['media'];
    if (mediaTemplate == null || mediaTemplate.isEmpty) {
      return (initSeg, const []);
    }

    final timeline = templateElem.firstChildNamed('SegmentTimeline');
    if (timeline != null) {
      final entries = _expandSegmentTimeline(
        timeline,
        timescale: timescale,
        periodDurationSeconds: periodDurationSeconds,
      );
      final segments = <DashSegment>[];
      var number = startNumber;
      for (final entry in entries) {
        final path = _expandTemplate(
          mediaTemplate,
          repId: repId,
          bandwidth: bandwidth,
          number: number,
          time: entry.time,
        );
        segments.add(
          DashSegment(
            uri: baseUri.resolve(path),
            duration: entry.durationTicks / timescale,
            number: number,
            time: entry.time,
          ),
        );
        number++;
      }
      return (initSeg, segments);
    }

    final segDurationTicks = _parseOptionalInt(
      templateElem.attributes['duration'],
    );
    if (segDurationTicks == null ||
        segDurationTicks <= 0 ||
        periodDurationSeconds == null ||
        periodDurationSeconds <= 0) {
      return (initSeg, const []);
    }

    final segDurationSeconds = segDurationTicks / timescale;
    final count = math.min(
      _maxGeneratedSegments,
      (periodDurationSeconds / segDurationSeconds).ceil(),
    );
    final segments = <DashSegment>[];
    for (var i = 0; i < count; i++) {
      final number = startNumber + i;
      final time = i * segDurationTicks;
      final remaining = periodDurationSeconds - (i * segDurationSeconds);
      final duration = remaining < segDurationSeconds
          ? math.max(0.001, remaining)
          : segDurationSeconds;
      final path = _expandTemplate(
        mediaTemplate,
        repId: repId,
        bandwidth: bandwidth,
        number: number,
        time: time,
      );
      segments.add(
        DashSegment(
          uri: baseUri.resolve(path),
          duration: duration,
          number: number,
          time: time,
        ),
      );
    }
    return (initSeg, segments);
  }

  static (DashInitSegment?, List<DashSegment>) _resolveFromSegmentList(
    _XmlElement listElem, {
    required Uri baseUri,
  }) {
    final initElem = listElem.firstChildNamed('Initialization');
    final initSeg = switch ((
      initElem?.attributes['sourceURL'],
      initElem?.attributes['range'],
    )) {
      (final String sourceUrl, final String? range) => DashInitSegment(
        uri: baseUri.resolve(sourceUrl),
        byteRange: range != null ? DashByteRange.parse(range) : null,
      ),
      (null, final String range) => DashInitSegment(
        uri: baseUri,
        byteRange: DashByteRange.parse(range),
      ),
      (null, null) => null,
    };

    final timescale = math.max(
      1,
      _parseOptionalInt(listElem.attributes['timescale']) ?? 1,
    );
    final defaultDurationTicks =
        _parseOptionalInt(listElem.attributes['duration']) ?? 0;
    final startNumber =
        _parseOptionalInt(listElem.attributes['startNumber']) ?? 1;
    final timeline = listElem.firstChildNamed('SegmentTimeline');
    final timelineEntries = timeline != null
        ? _expandSegmentTimeline(timeline, timescale: timescale)
        : const <_TimelineEntry>[];

    final segmentUrls = listElem.childrenNamed('SegmentURL');
    final segments = <DashSegment>[];
    for (var i = 0; i < segmentUrls.length; i++) {
      final segElem = segmentUrls[i];
      final media = segElem.attributes['media'];
      final mediaRange = segElem.attributes['mediaRange'];
      final uri = media != null && media.isNotEmpty
          ? baseUri.resolve(media)
          : baseUri;
      final timelineEntry = i < timelineEntries.length
          ? timelineEntries[i]
          : null;
      final duration = timelineEntry != null
          ? timelineEntry.durationTicks / timescale
          : defaultDurationTicks / timescale;
      segments.add(
        DashSegment(
          uri: uri,
          duration: duration,
          number: startNumber + i,
          time: timelineEntry?.time,
          byteRange: mediaRange != null
              ? DashByteRange.parse(mediaRange)
              : null,
        ),
      );
    }
    return (initSeg, segments);
  }

  static List<_TimelineEntry> _expandSegmentTimeline(
    _XmlElement timelineElem, {
    required int timescale,
    double? periodDurationSeconds,
  }) {
    final entries = <_TimelineEntry>[];
    var currentTime = 0;
    final periodEndTicks = periodDurationSeconds != null
        ? (periodDurationSeconds * timescale).round()
        : null;

    for (final sElem in timelineElem.childrenNamed('S')) {
      final explicitT = _parseOptionalInt(sElem.attributes['t']);
      if (explicitT != null) {
        currentTime = explicitT;
      }
      final durationTicks = _parseOptionalInt(sElem.attributes['d']);
      if (durationTicks == null || durationTicks <= 0) {
        continue;
      }
      final repeat = _parseOptionalInt(sElem.attributes['r']) ?? 0;
      if (repeat < 0) {
        if (periodEndTicks == null || currentTime >= periodEndTicks) {
          entries.add(_TimelineEntry(currentTime, durationTicks));
          currentTime += durationTicks;
        } else {
          while (currentTime < periodEndTicks &&
              entries.length < _maxGeneratedSegments) {
            entries.add(_TimelineEntry(currentTime, durationTicks));
            currentTime += durationTicks;
          }
        }
      } else {
        for (var i = 0; i <= repeat; i++) {
          if (entries.length >= _maxGeneratedSegments) {
            break;
          }
          entries.add(_TimelineEntry(currentTime, durationTicks));
          currentTime += durationTicks;
        }
      }
    }
    return entries;
  }

  static String _expandTemplate(
    String template, {
    required String repId,
    required int bandwidth,
    int? number,
    int? time,
  }) => template.replaceAllMapped(_templateTokenRegExp, (match) {
    final full = match.group(0)!;
    if (full == r'$$') {
      return r'$';
    }
    final width = int.tryParse(match.group(2) ?? '');
    String formatInt(int? value) {
      if (value == null) {
        return '';
      }
      final str = value.toString();
      return width != null ? str.padLeft(width, '0') : str;
    }

    return switch (match.group(1)) {
      'RepresentationID' => repId,
      'Bandwidth' => formatInt(bandwidth),
      'Number' => formatInt(number),
      'Time' => formatInt(time),
      _ => full,
    };
  });

  static Uri _resolveBaseUri(_XmlElement element, Uri parentBase) {
    final baseElems = element.childrenNamed('BaseURL');
    if (baseElems.isEmpty) {
      return parentBase;
    }
    final raw = baseElems.first.text.trim();
    if (raw.isEmpty) {
      return parentBase;
    }
    return parentBase.resolve(raw);
  }

  static List<DashContentProtection> _parseContentProtections(
    _XmlElement parent,
  ) => parent
      .childrenNamed('ContentProtection')
      .map(
        (el) => DashContentProtection(
          schemeIdUri: el.attributes['schemeIdUri'] ?? '',
          value: el.attributes['value'],
          defaultKid:
              el.attributes['default_KID'] ?? el.attributes['defaultKid'],
        ),
      )
      .toList(growable: false);

  static _XmlElement? _mergeXmlElements(_XmlElement? base, _XmlElement? over) {
    if (base == null) return over;
    if (over == null) return base;
    return _XmlElement(
      over.localName,
      {...base.attributes, ...over.attributes},
      over.children.isNotEmpty ? over.children : base.children,
      over.text.isNotEmpty ? over.text : base.text,
    );
  }

  static _XmlElement? _mergeSegmentListElements(
    _XmlElement? base,
    _XmlElement? over,
  ) {
    if (base == null) return over;
    if (over == null) return base;
    final hasInit = over.firstChildNamed('Initialization') != null;
    final hasUrls = over.childrenNamed('SegmentURL').isNotEmpty;
    final hasTimeline = over.firstChildNamed('SegmentTimeline') != null;
    final mergedChildren = <_XmlElement>[
      ...over.children,
      if (!hasInit) ...base.childrenNamed('Initialization'),
      if (!hasTimeline) ...base.childrenNamed('SegmentTimeline'),
      if (!hasUrls) ...base.childrenNamed('SegmentURL'),
    ];
    return _XmlElement(
      over.localName,
      {...base.attributes, ...over.attributes},
      mergedChildren,
      over.text,
    );
  }

  static double? _parseOptionalDuration(String? value) =>
      value != null && value.trim().isNotEmpty ? parseDuration(value) : null;

  static int? _parseOptionalInt(String? value) =>
      value != null ? int.tryParse(value.trim()) : null;

  static T? _firstWhereOrNull<T>(Iterable<T> items, bool Function(T) test) {
    for (final item in items) {
      if (test(item)) {
        return item;
      }
    }
    return null;
  }

  static String _escapeXmlAttr(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');
}

final class const _TimelineEntry(final int time, final int durationTicks);

final class _XmlElement {
  final String localName;
  final Map<String, String> attributes;
  final List<_XmlElement> children;
  final String text;

  const _XmlElement(this.localName, this.attributes, this.children, this.text);

  List<_XmlElement> childrenNamed(String name) =>
      children.where((c) => c.localName == name).toList(growable: false);

  _XmlElement? firstChildNamed(String name) {
    for (final child in children) {
      if (child.localName == name) {
        return child;
      }
    }
    return null;
  }
}

final class _XmlParser {
  final String _input;
  int _pos = 0;

  _XmlParser(this._input) {
    if (_input.startsWith('\uFEFF')) {
      _pos = 1;
    }
  }

  static _XmlElement parseDocument(String input) =>
      _XmlParser(input)._parseRoot();

  _XmlElement _parseRoot() {
    _skipPrologAndWhitespace();
    if (_pos >= _input.length || _input[_pos] != '<') {
      throw const FormatException('Invalid XML: missing root element');
    }
    final root = _parseElement();
    _skipPrologAndWhitespace();
    if (_pos < _input.length) {
      throw FormatException(
        'Unexpected trailing content after </${root.localName}>',
      );
    }
    return root;
  }

  void _skipPrologAndWhitespace() {
    while (_pos < _input.length) {
      _skipWhitespace();
      if (_startsWith('<!--')) {
        _skipUntil('-->', 'Unterminated XML comment');
      } else if (_startsWith('<?')) {
        _skipUntil('?>', 'Unterminated XML processing instruction');
      } else if (_startsWith('<!DOCTYPE')) {
        _skipDoctype();
      } else {
        break;
      }
    }
  }

  _XmlElement _parseElement() {
    _expect('<');
    final rawTag = _readName();
    if (rawTag.isEmpty) {
      throw FormatException('Empty XML element name at offset $_pos');
    }
    final localTag = _stripPrefix(rawTag);
    final attrs = <String, String>{};

    while (true) {
      _skipWhitespace();
      if (_pos >= _input.length) {
        throw FormatException('Unterminated start tag <$rawTag>');
      }
      if (_startsWith('/>')) {
        _pos += 2;
        return _XmlElement(localTag, attrs, const [], '');
      }
      if (_input[_pos] == '>') {
        _pos++;
        break;
      }
      final rawAttr = _readName();
      if (rawAttr.isEmpty) {
        throw FormatException('Invalid attribute in <$rawTag> at offset $_pos');
      }
      _skipWhitespace();
      _expect('=');
      _skipWhitespace();
      final value = _readQuotedValue();
      attrs[_stripPrefix(rawAttr)] = _unescapeEntities(value);
    }

    final children = <_XmlElement>[];
    final textBuffer = StringBuffer();

    while (_pos < _input.length) {
      if (_startsWith('<!--')) {
        _skipUntil('-->', 'Unterminated XML comment');
      } else if (_startsWith('<?')) {
        _skipUntil('?>', 'Unterminated XML processing instruction');
      } else if (_startsWith('<![CDATA[')) {
        _pos += 9;
        final end = _input.indexOf(']]>', _pos);
        if (end == -1) {
          throw const FormatException('Unterminated CDATA section');
        }
        textBuffer.write(_input.substring(_pos, end));
        _pos = end + 3;
      } else if (_startsWith('</')) {
        _pos += 2;
        final closeName = _readName();
        _skipWhitespace();
        _expect('>');
        if (_stripPrefix(closeName) != localTag) {
          throw FormatException(
            'Mismatched XML closing tag </$closeName> for <$rawTag>',
          );
        }
        return _XmlElement(
          localTag,
          attrs,
          children,
          _unescapeEntities(textBuffer.toString()),
        );
      } else if (_input[_pos] == '<') {
        children.add(_parseElement());
      } else {
        final nextTag = _input.indexOf('<', _pos);
        if (nextTag == -1) {
          throw FormatException('Unclosed XML element <$rawTag>');
        }
        textBuffer.write(_input.substring(_pos, nextTag));
        _pos = nextTag;
      }
    }

    throw FormatException('Unclosed XML element <$rawTag>');
  }

  String _readName() {
    final start = _pos;
    while (_pos < _input.length) {
      final code = _input.codeUnitAt(_pos);
      if (code <= 0x20 ||
          code == 0x3D || // =
          code == 0x3E || // >
          code == 0x2F || // /
          code == 0x3C) {
        break;
      }
      _pos++;
    }
    return _input.substring(start, _pos);
  }

  String _readQuotedValue() {
    if (_pos >= _input.length) {
      throw FormatException('Expected quoted attribute value at offset $_pos');
    }
    final quote = _input[_pos];
    if (quote != '"' && quote != "'") {
      throw FormatException('Expected quote at offset $_pos');
    }
    _pos++;
    final end = _input.indexOf(quote, _pos);
    if (end == -1) {
      throw FormatException('Unterminated attribute value at offset $_pos');
    }
    final val = _input.substring(_pos, end);
    _pos = end + 1;
    return val;
  }

  void _skipDoctype() {
    _pos += 9;
    var depth = 1;
    while (_pos < _input.length && depth > 0) {
      final ch = _input[_pos++];
      if (ch == '[') {
        depth++;
      } else if (ch == ']') {
        depth--;
      } else if (ch == '>' && depth == 1) {
        depth = 0;
      }
    }
  }

  void _skipUntil(String terminator, String errorMessage) {
    final idx = _input.indexOf(terminator, _pos);
    if (idx == -1) {
      throw FormatException(errorMessage);
    }
    _pos = idx + terminator.length;
  }

  void _skipWhitespace() {
    while (_pos < _input.length && _input.codeUnitAt(_pos) <= 0x20) {
      _pos++;
    }
  }

  bool _startsWith(String prefix) => _input.startsWith(prefix, _pos);

  void _expect(String ch) {
    if (!_startsWith(ch)) {
      throw FormatException('Expected "$ch" at offset $_pos');
    }
    _pos += ch.length;
  }

  static String _stripPrefix(String name) {
    final idx = name.indexOf(':');
    return idx == -1 ? name : name.substring(idx + 1);
  }

  static String _unescapeEntities(String input) {
    if (!input.contains('&')) {
      return input;
    }
    return input.replaceAllMapped(RegExp(r'&(#x?[0-9a-fA-F]+|[a-zA-Z]+);'), (
      match,
    ) {
      final entity = match.group(1)!;
      return switch (entity) {
        'amp' => '&',
        'lt' => '<',
        'gt' => '>',
        'quot' => '"',
        'apos' => "'",
        _ when entity.startsWith('#x') => String.fromCharCode(
          int.parse(entity.substring(2), radix: 16),
        ),
        _ when entity.startsWith('#') => String.fromCharCode(
          int.parse(entity.substring(1)),
        ),
        _ => match.group(0)!,
      };
    });
  }
}
