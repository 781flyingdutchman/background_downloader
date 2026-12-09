/// RFC 8216 HLS (`.m3u8`) master and media playlist parser, variant selector,
/// and local manifest rewriter.
library;

/// Strategy used by [M3u8Parser.selectVariant] when picking a media playlist
/// from a [M3u8MasterPlaylist].
enum HlsVariantSelection {
  /// Selects the variant with the highest declared `BANDWIDTH`.
  highestBandwidth,

  /// Selects the variant with the lowest declared `BANDWIDTH`.
  lowestBandwidth,

  /// Selects the variant whose `BANDWIDTH` is closest to `targetBandwidth`.
  closestBandwidth,
}

/// Strategy used by [M3u8Parser.selectSubtitleRenditions] when picking
/// `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions from a [M3u8MasterPlaylist].
enum HlsSubtitleSelection {
  /// Downloads no separate subtitle renditions.
  none,

  /// Downloads `DEFAULT=YES` subtitle renditions in the selected variant's
  /// `SUBTITLES` group, plus `FORCED=YES` renditions matching the active audio
  /// language.
  defaultOnly,

  /// Downloads subtitle renditions matching the caller-supplied
  /// `subtitleLanguages` list.
  selectedLanguages,

  /// Downloads all subtitle renditions with a `URI` in the selected variant's
  /// `SUBTITLES` group.
  all,
}

/// Byte range specification parsed from `#EXT-X-BYTERANGE` or `BYTERANGE="..."`.
final class const HlsByteRange(final int length, [final int? offset]) {
  /// Returns the concrete starting byte offset, falling back to [previousEnd]
  /// when [offset] was omitted in the playlist.
  int resolveStart(int previousEnd) => offset ?? previousEnd;

  /// Returns the HTTP `Range` header value for [startOffset].
  String toRangeHeader(int startOffset) =>
      'bytes=$startOffset-${startOffset + length - 1}';

  /// Parses `<length>[@<offset>]`.
  factory HlsByteRange.parse(String value) {
    final trimmed = value.trim();
    final atIndex = trimmed.indexOf('@');
    if (atIndex == -1) {
      return HlsByteRange(int.parse(trimmed));
    }
    final len = int.parse(trimmed.substring(0, atIndex));
    final off = int.parse(trimmed.substring(atIndex + 1));
    return HlsByteRange(len, off);
  }
}

/// Segment encryption parameters from `#EXT-X-KEY`.
final class const HlsKey({
  required final String method,
  final Uri? uri,
  final String? iv,
  final String? keyFormat,
  final String? keyFormatVersions,
});

/// Media initialization section from `#EXT-X-MAP`.
final class const HlsMap({
  required final Uri uri,
  final HlsByteRange? byteRange,
});

/// Variant stream entry from `#EXT-X-STREAM-INF` in a [M3u8MasterPlaylist].
final class const HlsVariant({
  required final Uri uri,
  required final int bandwidth,
  final int? averageBandwidth,
  final String? codecs,
  final String? resolution,
  final double? frameRate,
  final String? audioGroupId,
  final String? subtitlesGroupId,
  final String? closedCaptionsGroupId,
});

/// Alternative rendition entry from `#EXT-X-MEDIA` in a [M3u8MasterPlaylist].
final class const HlsMediaRendition({
  required final String type,
  required final String groupId,
  required final String name,
  final Uri? uri,
  final String? language,
  final String? assocLanguage,
  final bool isDefault = false,
  final bool autoSelect = false,
  final bool isForced = false,
  final String? instreamId,
  final String? characteristics,
  final String? channels,
});

/// Single media segment parsed from a [M3u8MediaPlaylist].
final class const HlsSegment({
  required final Uri uri,
  required final double duration,
  final String? title,
  final int sequence = 0,
  final HlsByteRange? byteRange,
  final HlsKey? key,
  final HlsMap? initMap,
  final bool discontinuity = false,
});

/// Parsed representation of an `.m3u8` playlist.
sealed class const M3u8Playlist();

/// Parsed HLS master playlist listing bitrate variants and alternate renditions.
final class const M3u8MasterPlaylist(
  final List<HlsVariant> variants, [
  final List<HlsMediaRendition> mediaRenditions = const [],
  final int? version,
  final bool independentSegments = false,
]) extends M3u8Playlist;

/// Parsed HLS media playlist containing ordered media segments.
final class const M3u8MediaPlaylist({
  required final List<HlsSegment> segments,
  final double? targetDuration,
  final int mediaSequence = 0,
  final bool isEndList = false,
  final String? playlistType,
  final int? version,
}) extends M3u8Playlist {
  /// Whether this playlist is finite VOD (`#EXT-X-ENDLIST` present or
  /// `#EXT-X-PLAYLIST-TYPE:VOD`).
  bool get isVod => isEndList || playlistType?.toUpperCase() == 'VOD';
}

/// Parser and utilities for RFC 8216 HLS `.m3u8` playlists.
abstract final class M3u8Parser {
  /// Parses [content] resolved against [baseUri] into either a
  /// [M3u8MasterPlaylist] or a [M3u8MediaPlaylist].
  static M3u8Playlist parse(String content, Uri baseUri) {
    final cleaned = content.startsWith('\uFEFF')
        ? content.substring(1)
        : content;
    final lines = cleaned.split(RegExp(r'\r?\n'));

    final nonEmpty = <String>[];
    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isNotEmpty) {
        nonEmpty.add(line);
      }
    }
    if (nonEmpty.isEmpty || nonEmpty.first != '#EXTM3U') {
      throw const FormatException('Invalid M3U8 playlist: missing #EXTM3U');
    }

    final isMaster = nonEmpty.any(
      (line) =>
          line.startsWith('#EXT-X-STREAM-INF:') ||
          line.startsWith('#EXT-X-MEDIA:'),
    );

    return isMaster
        ? _parseMaster(nonEmpty, baseUri)
        : _parseMedia(nonEmpty, baseUri);
  }

  static M3u8MasterPlaylist _parseMaster(List<String> lines, Uri baseUri) {
    final variants = <HlsVariant>[];
    final renditions = <HlsMediaRendition>[];
    int? version;
    var independentSegments = false;
    Map<String, String>? pendingStreamAttrs;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-VERSION:')) {
        version = int.tryParse(line.substring('#EXT-X-VERSION:'.length).trim());
      } else if (line == '#EXT-X-INDEPENDENT-SEGMENTS') {
        independentSegments = true;
      } else if (line.startsWith('#EXT-X-MEDIA:')) {
        final attrs = parseAttributes(line.substring('#EXT-X-MEDIA:'.length));
        final uriStr = attrs['URI'];
        renditions.add(
          HlsMediaRendition(
            type: attrs['TYPE'] ?? '',
            groupId: attrs['GROUP-ID'] ?? '',
            name: attrs['NAME'] ?? '',
            uri: uriStr != null && uriStr.isNotEmpty
                ? baseUri.resolve(uriStr)
                : null,
            language: attrs['LANGUAGE'],
            assocLanguage: attrs['ASSOC-LANGUAGE'],
            isDefault: attrs['DEFAULT'] == 'YES',
            autoSelect: attrs['AUTOSELECT'] == 'YES',
            isForced: attrs['FORCED'] == 'YES',
            instreamId: attrs['INSTREAM-ID'],
            characteristics: attrs['CHARACTERISTICS'],
            channels: attrs['CHANNELS'],
          ),
        );
      } else if (line.startsWith('#EXT-X-STREAM-INF:')) {
        pendingStreamAttrs = parseAttributes(
          line.substring('#EXT-X-STREAM-INF:'.length),
        );
      } else if (line.startsWith('#')) {
        continue;
      } else if (pendingStreamAttrs != null) {
        final bandwidth = int.tryParse(pendingStreamAttrs['BANDWIDTH'] ?? '');
        if (bandwidth != null) {
          variants.add(
            HlsVariant(
              uri: baseUri.resolve(line),
              bandwidth: bandwidth,
              averageBandwidth: int.tryParse(
                pendingStreamAttrs['AVERAGE-BANDWIDTH'] ?? '',
              ),
              codecs: pendingStreamAttrs['CODECS'],
              resolution: pendingStreamAttrs['RESOLUTION'],
              frameRate: double.tryParse(
                pendingStreamAttrs['FRAME-RATE'] ?? '',
              ),
              audioGroupId: pendingStreamAttrs['AUDIO'],
              subtitlesGroupId: pendingStreamAttrs['SUBTITLES'],
              closedCaptionsGroupId: pendingStreamAttrs['CLOSED-CAPTIONS'],
            ),
          );
        }
        pendingStreamAttrs = null;
      }
    }

    return M3u8MasterPlaylist(
      variants,
      renditions,
      version,
      independentSegments,
    );
  }

  static M3u8MediaPlaylist _parseMedia(List<String> lines, Uri baseUri) {
    final segments = <HlsSegment>[];
    double? targetDuration;
    var mediaSequence = 0;
    var isEndList = false;
    String? playlistType;
    int? version;

    HlsKey? currentKey;
    HlsMap? currentMap;
    double? pendingDuration;
    String? pendingTitle;
    HlsByteRange? pendingByteRange;
    var nextByteRangeOffset = 0;
    var pendingDiscontinuity = false;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-VERSION:')) {
        version = int.tryParse(line.substring('#EXT-X-VERSION:'.length).trim());
      } else if (line.startsWith('#EXT-X-TARGETDURATION:')) {
        targetDuration = double.tryParse(
          line.substring('#EXT-X-TARGETDURATION:'.length).trim(),
        );
      } else if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        mediaSequence =
            int.tryParse(
              line.substring('#EXT-X-MEDIA-SEQUENCE:'.length).trim(),
            ) ??
            0;
      } else if (line.startsWith('#EXT-X-PLAYLIST-TYPE:')) {
        playlistType = line.substring('#EXT-X-PLAYLIST-TYPE:'.length).trim();
      } else if (line == '#EXT-X-ENDLIST') {
        isEndList = true;
      } else if (line == '#EXT-X-DISCONTINUITY') {
        pendingDiscontinuity = true;
      } else if (line.startsWith('#EXT-X-KEY:')) {
        final attrs = parseAttributes(line.substring('#EXT-X-KEY:'.length));
        final method = attrs['METHOD'] ?? 'NONE';
        if (method.toUpperCase() == 'NONE') {
          currentKey = null;
        } else {
          final uriStr = attrs['URI'];
          currentKey = HlsKey(
            method: method,
            uri: uriStr != null && uriStr.isNotEmpty
                ? baseUri.resolve(uriStr)
                : null,
            iv: attrs['IV'],
            keyFormat: attrs['KEYFORMAT'],
            keyFormatVersions: attrs['KEYFORMATVERSIONS'],
          );
        }
      } else if (line.startsWith('#EXT-X-MAP:')) {
        final attrs = parseAttributes(line.substring('#EXT-X-MAP:'.length));
        final uriStr = attrs['URI'];
        if (uriStr != null && uriStr.isNotEmpty) {
          final byteRangeStr = attrs['BYTERANGE'];
          currentMap = HlsMap(
            uri: baseUri.resolve(uriStr),
            byteRange: byteRangeStr != null
                ? HlsByteRange.parse(byteRangeStr)
                : null,
          );
        }
      } else if (line.startsWith('#EXT-X-BYTERANGE:')) {
        final parsed = HlsByteRange.parse(
          line.substring('#EXT-X-BYTERANGE:'.length),
        );
        final resolvedOffset = parsed.resolveStart(nextByteRangeOffset);
        pendingByteRange = HlsByteRange(parsed.length, resolvedOffset);
        nextByteRangeOffset = resolvedOffset + parsed.length;
      } else if (line.startsWith('#EXTINF:')) {
        final payload = line.substring('#EXTINF:'.length);
        final commaIdx = payload.indexOf(',');
        final durStr = commaIdx == -1
            ? payload
            : payload.substring(0, commaIdx);
        pendingDuration = double.tryParse(durStr.trim()) ?? 0.0;
        final title = commaIdx == -1
            ? null
            : payload.substring(commaIdx + 1).trim();
        pendingTitle = (title == null || title.isEmpty) ? null : title;
      } else if (line.startsWith('#')) {
        continue;
      } else {
        final seq = mediaSequence + segments.length;
        segments.add(
          HlsSegment(
            uri: baseUri.resolve(line),
            duration: pendingDuration ?? 0.0,
            title: pendingTitle,
            sequence: seq,
            byteRange: pendingByteRange,
            key: currentKey,
            initMap: currentMap,
            discontinuity: pendingDiscontinuity,
          ),
        );
        pendingDuration = null;
        pendingTitle = null;
        pendingByteRange = null;
        pendingDiscontinuity = false;
      }
    }

    return M3u8MediaPlaylist(
      segments: segments,
      targetDuration: targetDuration,
      mediaSequence: mediaSequence,
      isEndList: isEndList,
      playlistType: playlistType,
      version: version,
    );
  }

  /// Selects a [HlsVariant] from [master] according to [selection].
  static HlsVariant selectVariant(
    M3u8MasterPlaylist master, {
    HlsVariantSelection selection = HlsVariantSelection.highestBandwidth,
    int? targetBandwidth,
  }) {
    if (master.variants.isEmpty) {
      throw const FormatException('Master playlist contains no variants');
    }
    return switch (selection) {
      HlsVariantSelection.highestBandwidth => master.variants.reduce(
        (a, b) => b.bandwidth > a.bandwidth ? b : a,
      ),
      HlsVariantSelection.lowestBandwidth => master.variants.reduce(
        (a, b) => b.bandwidth < a.bandwidth ? b : a,
      ),
      HlsVariantSelection.closestBandwidth => () {
        final target = targetBandwidth;
        if (target == null) {
          return master.variants.reduce(
            (a, b) => b.bandwidth > a.bandwidth ? b : a,
          );
        }
        return master.variants.reduce((a, b) {
          final diffA = (a.bandwidth - target).abs();
          final diffB = (b.bandwidth - target).abs();
          return diffB < diffA ? b : a;
        });
      }(),
    };
  }

  /// Selects the `#EXT-X-MEDIA:TYPE=AUDIO` rendition from [master] matching
  /// [variant.audioGroupId] and optional [preferredLanguage].
  ///
  /// Includes renditions without a `URI` (representing audio muxed into the
  /// variant media segments) so callers can check `rendition?.uri != null`
  /// before scheduling a separate audio playlist download.
  static HlsMediaRendition? selectAudioRendition(
    M3u8MasterPlaylist master,
    HlsVariant variant, {
    String? preferredLanguage,
  }) {
    final groupId = variant.audioGroupId;
    if (groupId == null || groupId.isEmpty) {
      return null;
    }
    final candidates = master.mediaRenditions
        .where((r) => r.type.toUpperCase() == 'AUDIO' && r.groupId == groupId)
        .toList(growable: false);
    if (candidates.isEmpty) {
      return null;
    }

    HlsMediaRendition pickBestAudio(List<HlsMediaRendition> pool) =>
        _firstWhereOrNull(pool, (r) => r.isDefault) ??
        _firstWhereOrNull(pool, (r) => r.autoSelect) ??
        pool.first;

    final normalizedPref = _normalizeLanguage(preferredLanguage);
    if (normalizedPref != null) {
      final exact = candidates
          .where((r) => _languageMatchesExact(r, normalizedPref))
          .toList(growable: false);
      if (exact.isNotEmpty) {
        return pickBestAudio(exact);
      }
      final primaryPref = _primaryLanguageSubtag(normalizedPref);
      final primary = candidates
          .where((r) => _languageMatchesPrimary(r, primaryPref))
          .toList(growable: false);
      if (primary.isNotEmpty) {
        return pickBestAudio(primary);
      }
    }
    return pickBestAudio(candidates);
  }

  /// Selects `#EXT-X-MEDIA:TYPE=SUBTITLES` renditions with non-null `URI`s
  /// from [master] in [variant.subtitlesGroupId] according to [selection].
  static List<HlsMediaRendition> selectSubtitleRenditions(
    M3u8MasterPlaylist master,
    HlsVariant variant, {
    HlsSubtitleSelection selection = HlsSubtitleSelection.defaultOnly,
    List<String>? languages,
    String? preferredAudioLanguage,
  }) {
    final groupId = variant.subtitlesGroupId;
    if (selection == .none || groupId == null || groupId.isEmpty) {
      return const [];
    }
    final candidates = master.mediaRenditions
        .where(
          (r) =>
              r.type.toUpperCase() == 'SUBTITLES' &&
              r.groupId == groupId &&
              r.uri != null,
        )
        .toList(growable: false);
    if (candidates.isEmpty) {
      return const [];
    }

    switch (selection) {
      case .none:
        return const [];
      case .all:
        return List<HlsMediaRendition>.unmodifiable(candidates);
      case .defaultOnly:
        final normalizedAudio = _normalizeLanguage(preferredAudioLanguage);
        final targets = <String>[];
        if (normalizedAudio != null) {
          targets.add(normalizedAudio);
        } else {
          for (final c in candidates) {
            if (c.isDefault) {
              final lang = _renditionNormalizedLanguage(c);
              if (lang != null) {
                targets.add(lang);
              }
            }
          }
        }

        final allForcedShareSinglePrimary = () {
          if (targets.isNotEmpty) {
            return false;
          }
          String? singlePrimary;
          var sawLang = false;
          for (final c in candidates) {
            if (!c.isForced) {
              continue;
            }
            final lang = _renditionNormalizedLanguage(c);
            if (lang == null) {
              continue;
            }
            final primary = _primaryLanguageSubtag(lang);
            if (!sawLang) {
              singlePrimary = primary;
              sawLang = true;
            } else if (singlePrimary != primary) {
              return false;
            }
          }
          return sawLang;
        }();

        final selected = <HlsMediaRendition>[];
        for (final c in candidates) {
          if (c.isDefault) {
            selected.add(c);
            continue;
          }
          if (!c.isForced) {
            continue;
          }
          final lang = _renditionNormalizedLanguage(c);
          if (lang == null || allForcedShareSinglePrimary) {
            selected.add(c);
            continue;
          }
          final cPrimary = _primaryLanguageSubtag(lang);
          final matchesTarget = targets.any(
            (t) => t == lang || _primaryLanguageSubtag(t) == cPrimary,
          );
          if (matchesTarget) {
            selected.add(c);
          }
        }
        return List<HlsMediaRendition>.unmodifiable(selected);
      case .selectedLanguages:
        final normalizedReqs = (languages ?? const <String>[])
            .map(_normalizeLanguage)
            .whereType<String>()
            .toList(growable: false);
        if (normalizedReqs.isEmpty) {
          return const [];
        }
        final matchedIndices = <int>{};
        for (final req in normalizedReqs) {
          if (req.contains('-')) {
            var foundExact = false;
            for (var i = 0; i < candidates.length; i++) {
              if (_languageMatchesExact(candidates[i], req)) {
                matchedIndices.add(i);
                foundExact = true;
              }
            }
            if (!foundExact) {
              final reqPrimary = _primaryLanguageSubtag(req);
              for (var i = 0; i < candidates.length; i++) {
                if (_languageMatchesPrimary(candidates[i], reqPrimary)) {
                  matchedIndices.add(i);
                }
              }
            }
          } else {
            for (var i = 0; i < candidates.length; i++) {
              if (_languageMatchesPrimary(candidates[i], req)) {
                matchedIndices.add(i);
              }
            }
          }
        }
        return List<HlsMediaRendition>.unmodifiable([
          for (var i = 0; i < candidates.length; i++)
            if (matchedIndices.contains(i)) candidates[i],
        ]);
    }
  }

  /// Selects `#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS` renditions from [master]
  /// matching [variant.closedCaptionsGroupId].
  static List<HlsMediaRendition> selectClosedCaptionsRenditions(
    M3u8MasterPlaylist master,
    HlsVariant variant,
  ) {
    final groupId = variant.closedCaptionsGroupId;
    if (groupId == null || groupId.isEmpty || groupId.toUpperCase() == 'NONE') {
      return const [];
    }
    return List<HlsMediaRendition>.unmodifiable(
      master.mediaRenditions.where(
        (r) =>
            r.type.toUpperCase() == 'CLOSED-CAPTIONS' && r.groupId == groupId,
      ),
    );
  }

  /// Builds a local `.m3u8` master playlist referencing [localVariantPlaylistUri]
  /// and any downloaded [audioRendition], [subtitleRenditions], or in-band
  /// [closedCaptionsRenditions].
  static String buildLocalMasterPlaylist({
    required HlsVariant variant,
    required String localVariantPlaylistUri,
    HlsMediaRendition? audioRendition,
    String? localAudioPlaylistUri,
    List<(HlsMediaRendition rendition, String localPlaylistUri)>
        subtitleRenditions =
        const [],
    List<HlsMediaRendition> closedCaptionsRenditions = const [],
    int? version,
    bool independentSegments = false,
  }) {
    final out = StringBuffer()..writeln('#EXTM3U');
    if (version != null) {
      out.writeln('#EXT-X-VERSION:$version');
    }
    if (independentSegments) {
      out.writeln('#EXT-X-INDEPENDENT-SEGMENTS');
    }

    final hasAudio = audioRendition != null && localAudioPlaylistUri != null;
    if (hasAudio) {
      final attrs = <String>[
        'TYPE=AUDIO',
        'GROUP-ID=${_quoteAttr(audioRendition.groupId)}',
        'NAME=${_quoteAttr(audioRendition.name)}',
        if (audioRendition.language != null)
          'LANGUAGE=${_quoteAttr(audioRendition.language!)}',
        if (audioRendition.assocLanguage != null)
          'ASSOC-LANGUAGE=${_quoteAttr(audioRendition.assocLanguage!)}',
        'DEFAULT=YES',
        'AUTOSELECT=YES',
        if (audioRendition.channels != null)
          'CHANNELS=${_quoteAttr(audioRendition.channels!)}',
        'URI=${_quoteAttr(localAudioPlaylistUri)}',
      ];
      out.writeln('#EXT-X-MEDIA:${attrs.join(',')}');
    }

    for (final (sub, localSubUri) in subtitleRenditions) {
      final attrs = <String>[
        'TYPE=SUBTITLES',
        'GROUP-ID=${_quoteAttr(sub.groupId)}',
        'NAME=${_quoteAttr(sub.name)}',
        if (sub.language != null) 'LANGUAGE=${_quoteAttr(sub.language!)}',
        if (sub.assocLanguage != null)
          'ASSOC-LANGUAGE=${_quoteAttr(sub.assocLanguage!)}',
        'DEFAULT=${sub.isDefault ? 'YES' : 'NO'}',
        'AUTOSELECT=${sub.autoSelect ? 'YES' : 'NO'}',
        if (sub.isForced) 'FORCED=YES',
        if (sub.characteristics != null)
          'CHARACTERISTICS=${_quoteAttr(sub.characteristics!)}',
        'URI=${_quoteAttr(localSubUri)}',
      ];
      out.writeln('#EXT-X-MEDIA:${attrs.join(',')}');
    }

    for (final cc in closedCaptionsRenditions) {
      final attrs = <String>[
        'TYPE=CLOSED-CAPTIONS',
        'GROUP-ID=${_quoteAttr(cc.groupId)}',
        'NAME=${_quoteAttr(cc.name)}',
        if (cc.language != null) 'LANGUAGE=${_quoteAttr(cc.language!)}',
        'DEFAULT=${cc.isDefault ? 'YES' : 'NO'}',
        'AUTOSELECT=${cc.autoSelect ? 'YES' : 'NO'}',
        if (cc.instreamId != null) 'INSTREAM-ID=${_quoteAttr(cc.instreamId!)}',
      ];
      out.writeln('#EXT-X-MEDIA:${attrs.join(',')}');
    }

    final streamAttrs = <String>[
      'BANDWIDTH=${variant.bandwidth}',
      if (variant.averageBandwidth != null)
        'AVERAGE-BANDWIDTH=${variant.averageBandwidth}',
      if (variant.codecs != null) 'CODECS=${_quoteAttr(variant.codecs!)}',
      if (variant.resolution != null) 'RESOLUTION=${variant.resolution}',
      if (variant.frameRate != null) 'FRAME-RATE=${variant.frameRate}',
      if (hasAudio) 'AUDIO=${_quoteAttr(audioRendition.groupId)}',
      if (subtitleRenditions.isNotEmpty)
        'SUBTITLES=${_quoteAttr(variant.subtitlesGroupId ?? subtitleRenditions.first.$1.groupId)}',
      if (closedCaptionsRenditions.isNotEmpty)
        'CLOSED-CAPTIONS=${_quoteAttr(variant.closedCaptionsGroupId ?? closedCaptionsRenditions.first.groupId)}'
      else if (variant.closedCaptionsGroupId?.toUpperCase() == 'NONE')
        'CLOSED-CAPTIONS=NONE',
    ];
    out
      ..writeln('#EXT-X-STREAM-INF:${streamAttrs.join(',')}')
      ..writeln(localVariantPlaylistUri);

    return out.toString();
  }

  static String? _normalizeLanguage(String? language) {
    if (language == null) {
      return null;
    }
    final normalized = language.trim().toLowerCase().replaceAll('_', '-');
    return normalized.isEmpty ? null : normalized;
  }

  static String _primaryLanguageSubtag(String normalizedLanguage) {
    final dashIdx = normalizedLanguage.indexOf('-');
    return dashIdx == -1
        ? normalizedLanguage
        : normalizedLanguage.substring(0, dashIdx);
  }

  static String? _renditionNormalizedLanguage(HlsMediaRendition rendition) =>
      _normalizeLanguage(rendition.language) ??
      _normalizeLanguage(rendition.assocLanguage);

  static bool _languageMatchesExact(
    HlsMediaRendition rendition,
    String normalizedTarget,
  ) => _renditionNormalizedLanguage(rendition) == normalizedTarget;

  static bool _languageMatchesPrimary(
    HlsMediaRendition rendition,
    String targetPrimary,
  ) {
    final lang = _renditionNormalizedLanguage(rendition);
    return lang != null && _primaryLanguageSubtag(lang) == targetPrimary;
  }

  static String _quoteAttr(String value) {
    final cleaned = value.replaceAll('\r', '').replaceAll('\n', '');
    final escaped = cleaned.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
    return '"$escaped"';
  }

  static T? _firstWhereOrNull<T>(Iterable<T> items, bool Function(T) test) {
    for (final item in items) {
      if (test(item)) {
        return item;
      }
    }
    return null;
  }

  /// Rewrites a media playlist's segment, encryption key, and init map URIs to
  /// local filenames while preserving all other HLS tags.
  ///
  /// [segmentLocalUris] must have the same length and order as the media
  /// segments in [content]. Any `#EXT-X-BYTERANGE` lines are omitted because
  /// byte-range segments are saved into individual local segment files.
  static String rewriteMediaPlaylist(
    String content,
    Uri baseUri, {
    required List<String> segmentLocalUris,
    Map<String, String> keyUriMap = const {},
    Map<String, String> mapUriMap = const {},
  }) {
    final cleaned = content.startsWith('\uFEFF')
        ? content.substring(1)
        : content;
    final lines = cleaned.split(RegExp(r'\r?\n'));
    final out = StringBuffer();
    var segIndex = 0;

    for (final rawLine in lines) {
      final line = rawLine.trim();
      if (line.isEmpty) {
        continue;
      }
      if (line.startsWith('#EXT-X-BYTERANGE:')) {
        continue;
      }
      if (line.startsWith('#EXT-X-KEY:')) {
        out.writeln(
          _rewriteTagUri(line, baseUri, keyUriMap, clearByteRange: false),
        );
      } else if (line.startsWith('#EXT-X-MAP:')) {
        out.writeln(
          _rewriteTagUri(line, baseUri, mapUriMap, clearByteRange: true),
        );
      } else if (line.startsWith('#')) {
        out.writeln(line);
      } else {
        if (segIndex < segmentLocalUris.length) {
          out.writeln(segmentLocalUris[segIndex]);
        } else {
          out.writeln(baseUri.resolve(line).toString());
        }
        segIndex++;
      }
    }
    return out.toString();
  }

  static String _rewriteTagUri(
    String line,
    Uri baseUri,
    Map<String, String> uriMap, {
    required bool clearByteRange,
  }) {
    final uriMatch = RegExp(r'URI="([^"]*)"').firstMatch(line);
    var updated = line;
    if (uriMatch != null) {
      final originalUri = baseUri.resolve(uriMatch.group(1)!).toString();
      final replacement = uriMap[originalUri];
      if (replacement != null) {
        updated = updated.replaceRange(
          uriMatch.start,
          uriMatch.end,
          'URI="$replacement"',
        );
      }
    }
    if (clearByteRange) {
      updated = updated.replaceAll(RegExp(r',?BYTERANGE="[^"]*"'), '');
    }
    return updated;
  }

  /// Parses an HLS attribute list like `BANDWIDTH=800000,CODECS="a,b"`.
  static Map<String, String> parseAttributes(String raw) {
    final result = <String, String>{};
    var i = 0;
    final len = raw.length;
    while (i < len) {
      while (i < len && (raw[i] == ',' || raw[i] == ' ')) {
        i++;
      }
      if (i >= len) {
        break;
      }
      final eqIdx = raw.indexOf('=', i);
      if (eqIdx == -1) {
        break;
      }
      final key = raw.substring(i, eqIdx).trim();
      i = eqIdx + 1;
      String value;
      if (i < len && raw[i] == '"') {
        i++;
        final buf = StringBuffer();
        while (i < len && raw[i] != '"') {
          if (raw[i] == '\\' && i + 1 < len) {
            i++;
          }
          buf.write(raw[i]);
          i++;
        }
        if (i < len && raw[i] == '"') {
          i++;
        }
        value = buf.toString();
      } else {
        final commaIdx = raw.indexOf(',', i);
        if (commaIdx == -1) {
          value = raw.substring(i).trim();
          i = len;
        } else {
          value = raw.substring(i, commaIdx).trim();
          i = commaIdx + 1;
        }
      }
      result[key] = value;
    }
    return result;
  }
}
