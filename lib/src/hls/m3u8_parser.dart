/// RFC 8216 HLS (`.m3u8`) master and media playlist parser, variant selector,
/// and local manifest rewriter.
library;

/// Strategy used by [M3u8Parser.selectVariant] when picking a media playlist
/// from a [MasterPlaylist].
enum HlsVariantSelection {
  /// Selects the variant with the highest declared `BANDWIDTH`.
  highestBandwidth,

  /// Selects the variant with the lowest declared `BANDWIDTH`.
  lowestBandwidth,

  /// Selects the variant whose `BANDWIDTH` is closest to `targetBandwidth`.
  closestBandwidth,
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

/// Variant stream entry from `#EXT-X-STREAM-INF` in a [MasterPlaylist].
final class const HlsVariant({
  required final Uri uri,
  required final int bandwidth,
  final int? averageBandwidth,
  final String? codecs,
  final String? resolution,
  final double? frameRate,
  final String? audioGroupId,
  final String? subtitlesGroupId,
});

/// Alternative rendition entry from `#EXT-X-MEDIA` in a [MasterPlaylist].
final class const HlsMediaRendition({
  required final String type,
  required final String groupId,
  required final String name,
  final Uri? uri,
  final String? language,
  final bool isDefault = false,
  final bool autoSelect = false,
});

/// Single media segment parsed from a [MediaPlaylist].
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
    Map<String, String>? pendingStreamAttrs;

    for (final line in lines) {
      if (line.startsWith('#EXT-X-MEDIA:')) {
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
            isDefault: attrs['DEFAULT'] == 'YES',
            autoSelect: attrs['AUTOSELECT'] == 'YES',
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
            ),
          );
        }
        pendingStreamAttrs = null;
      }
    }

    return M3u8MasterPlaylist(variants, renditions);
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
