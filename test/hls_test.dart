import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:background_downloader/background_downloader.dart';
import 'package:background_downloader/hls.dart';
import 'package:background_downloader/src/logical_task/logical_task_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  group('M3u8Parser', () {
    test('parses master playlist and selects variants', () {
      const content = '''
\uFEFF#EXTM3U
#EXT-X-VERSION:4
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio/en.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=800000,AVERAGE-BANDWIDTH=750000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2",FRAME-RATE=30.000,AUDIO="aac"
low/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2"
/cdn/high/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1500000,RESOLUTION=854x480
https://other.cdn.example/mid.m3u8
''';
      final parsed = M3u8Parser.parse(
        content,
        Uri.parse('https://example.com/live/master.m3u8'),
      );
      expect(parsed, isA<M3u8MasterPlaylist>());
      final master = parsed as M3u8MasterPlaylist;
      expect(master.mediaRenditions, hasLength(1));
      expect(
        master.mediaRenditions.first.uri,
        Uri.parse('https://example.com/live/audio/en.m3u8'),
      );
      expect(master.variants, hasLength(3));
      expect(master.variants[0].codecs, 'avc1.4d401e,mp4a.40.2');
      expect(
        master.variants[0].uri,
        Uri.parse('https://example.com/live/low/index.m3u8'),
      );
      expect(
        master.variants[1].uri,
        Uri.parse('https://example.com/cdn/high/index.m3u8'),
      );
      expect(
        master.variants[2].uri,
        Uri.parse('https://other.cdn.example/mid.m3u8'),
      );

      expect(M3u8Parser.selectVariant(master).bandwidth, 2400000);
      expect(
        M3u8Parser.selectVariant(
          master,
          selection: HlsVariantSelection.lowestBandwidth,
        ).bandwidth,
        800000,
      );
      expect(
        M3u8Parser.selectVariant(
          master,
          selection: HlsVariantSelection.closestBandwidth,
          targetBandwidth: 1400000,
        ).bandwidth,
        1500000,
      );
    });

    test(
      'parses media playlist with key, map, byteranges, and rewrites locally',
      () {
        const content = '''
#EXTM3U
#EXT-X-VERSION:7
#EXT-X-TARGETDURATION:4
#EXT-X-MEDIA-SEQUENCE:10
#EXT-X-PLAYLIST-TYPE:VOD
#EXT-X-MAP:URI="init.mp4",BYTERANGE="100@0"
#EXT-X-KEY:METHOD=AES-128,URI="keys/k1.bin",IV=0x00000001
#EXTINF:2.5,seg zero
#EXT-X-BYTERANGE:500@100
packed.ts
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=NONE
#EXTINF:3.5,seg one
#EXT-X-BYTERANGE:400
packed.ts
#EXT-X-ENDLIST
''';
        final base = Uri.parse('https://example.com/vod/media.m3u8');
        final parsed = M3u8Parser.parse(content, base) as M3u8MediaPlaylist;
        expect(parsed.isVod, isTrue);
        expect(parsed.mediaSequence, 10);
        expect(parsed.segments, hasLength(2));

        final s0 = parsed.segments[0];
        expect(s0.sequence, 10);
        expect(s0.duration, 2.5);
        expect(s0.initMap?.uri, Uri.parse('https://example.com/vod/init.mp4'));
        expect(s0.initMap?.byteRange?.length, 100);
        expect(s0.key?.method, 'AES-128');
        expect(s0.key?.uri, Uri.parse('https://example.com/vod/keys/k1.bin'));
        expect(s0.byteRange?.length, 500);
        expect(s0.byteRange?.offset, 100);

        final s1 = parsed.segments[1];
        expect(s1.discontinuity, isTrue);
        expect(s1.key, isNull);
        expect(s1.byteRange?.length, 400);
        expect(s1.byteRange?.offset, 600);

        final rewritten = M3u8Parser.rewriteMediaPlaylist(
          content,
          base,
          segmentLocalUris: ['out_seg_0.ts', 'out_seg_1.ts'],
          keyUriMap: {'https://example.com/vod/keys/k1.bin': 'out_key_0.bin'},
          mapUriMap: {'https://example.com/vod/init.mp4': 'out_init_0.mp4'},
        );
        expect(rewritten, contains('#EXT-X-MAP:URI="out_init_0.mp4"'));
        expect(
          rewritten,
          contains(
            '#EXT-X-KEY:METHOD=AES-128,URI="out_key_0.bin",IV=0x00000001',
          ),
        );
        expect(rewritten, isNot(contains('#EXT-X-BYTERANGE')));
        expect(rewritten, contains('out_seg_0.ts'));
        expect(rewritten, contains('out_seg_1.ts'));

        final reparsedLocal = M3u8Parser.parse(
          rewritten,
          Uri.file('/tmp/local/out.m3u8'),
        ) as M3u8MediaPlaylist;
        expect(reparsedLocal.segments, hasLength(2));
        expect(reparsedLocal.segments[0].uri.path, endsWith('out_seg_0.ts'));
      },
    );

    test('distinguishes live playlist without #EXT-X-ENDLIST', () {
      const liveContent = '''
#EXTM3U
#EXT-X-TARGETDURATION:6
#EXTINF:6.0,
chunk0.ts
''';
      final parsed = M3u8Parser.parse(
        liveContent,
        Uri.parse('https://example.com/live.m3u8'),
      ) as M3u8MediaPlaylist;
      expect(parsed.isVod, isFalse);
      expect(parsed.isEndList, isFalse);
    });

    test('parses extended #EXT-X-MEDIA attributes, CLOSED-CAPTIONS, version, and independent segments', () {
      const content = '''
#EXTM3U
#EXT-X-VERSION:6
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en-US",ASSOC-LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,CHANNELS="2",URI="audio/en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English SDH",LANGUAGE="en-US",DEFAULT=YES,AUTOSELECT=YES,FORCED=NO,CHARACTERISTICS="public.accessibility.describes-music-and-sound,public.accessibility.transcribes-spoken-dialog",URI="subs/en_sdh.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en",AUTOSELECT=YES,FORCED=YES,URI="subs/en_forced.m3u8"
#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="cc",NAME="CC1",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,INSTREAM-ID="CC1"
#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,AUDIO="aac",SUBTITLES="subs",CLOSED-CAPTIONS="cc"
high/index.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,AUDIO="aac",CLOSED-CAPTIONS=NONE
low/index.m3u8
''';
      final master = M3u8Parser.parse(
        content,
        Uri.parse('https://example.com/vod/master.m3u8'),
      ) as M3u8MasterPlaylist;

      expect(master.version, 6);
      expect(master.independentSegments, isTrue);
      expect(master.variants, hasLength(2));
      expect(master.variants[0].closedCaptionsGroupId, 'cc');
      expect(master.variants[1].closedCaptionsGroupId, 'NONE');
      expect(master.mediaRenditions, hasLength(4));

      final audio = master.mediaRenditions[0];
      expect(audio.type, 'AUDIO');
      expect(audio.language, 'en-US');
      expect(audio.assocLanguage, 'en');
      expect(audio.channels, '2');
      expect(audio.isDefault, isTrue);
      expect(audio.autoSelect, isTrue);
      expect(audio.isForced, isFalse);

      final sdh = master.mediaRenditions[1];
      expect(sdh.type, 'SUBTITLES');
      expect(sdh.isDefault, isTrue);
      expect(sdh.isForced, isFalse);
      expect(
        sdh.characteristics,
        'public.accessibility.describes-music-and-sound,public.accessibility.transcribes-spoken-dialog',
      );

      final forced = master.mediaRenditions[2];
      expect(forced.type, 'SUBTITLES');
      expect(forced.isForced, isTrue);
      expect(forced.isDefault, isFalse);

      final cc = master.mediaRenditions[3];
      expect(cc.type, 'CLOSED-CAPTIONS');
      expect(cc.uri, isNull);
      expect(cc.instreamId, 'CC1');
    });

    test('selectAudioRendition handles exact, primary subtag, default, autoselect, muxed, and missing group', () {
      const content = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g1",NAME="Spanish (Spain)",LANGUAGE="es-ES",AUTOSELECT=YES,URI="a/es_es.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g1",NAME="Spanish (Mexico)",LANGUAGE="es-MX",AUTOSELECT=YES,URI="a/es_mx.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g1",NAME="English",LANGUAGE="en-US",DEFAULT=YES,AUTOSELECT=YES,URI="a/en_us.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g2",NAME="French",LANGUAGE="fr",AUTOSELECT=YES,URI="a/fr.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="g2",NAME="German",LANGUAGE="de",URI="a/de.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="muxed",NAME="English Muxed",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES
#EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="g1"
v1.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1500000,AUDIO="g2"
v2.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,AUDIO="muxed"
v3.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=500000
v4.m3u8
''';
      final master = M3u8Parser.parse(
        content,
        Uri.parse('https://example.com/m.m3u8'),
      ) as M3u8MasterPlaylist;
      final v1 = master.variants[0];
      final v2 = master.variants[1];
      final v3 = master.variants[2];
      final v4 = master.variants[3];

      // Exact match
      expect(
        M3u8Parser.selectAudioRendition(
          master,
          v1,
          preferredLanguage: 'es_MX',
        )?.name,
        'Spanish (Mexico)',
      );
      // Primary subtag match (en -> en-US; es -> first AUTOSELECT es-ES)
      expect(
        M3u8Parser.selectAudioRendition(
          master,
          v1,
          preferredLanguage: 'en',
        )?.name,
        'English',
      );
      expect(
        M3u8Parser.selectAudioRendition(
          master,
          v1,
          preferredLanguage: 'es',
        )?.name,
        'Spanish (Spain)',
      );
      // Fallback to DEFAULT=YES when preferred is null or unmatched
      expect(M3u8Parser.selectAudioRendition(master, v1)?.name, 'English');
      expect(
        M3u8Parser.selectAudioRendition(
          master,
          v1,
          preferredLanguage: 'ja',
        )?.name,
        'English',
      );
      // Fallback to AUTOSELECT=YES when no DEFAULT=YES
      expect(M3u8Parser.selectAudioRendition(master, v2)?.name, 'French');
      // Muxed audio (uri == null)
      final muxed = M3u8Parser.selectAudioRendition(master, v3);
      expect(muxed?.name, 'English Muxed');
      expect(muxed?.uri, isNull);
      // Missing audioGroupId
      expect(M3u8Parser.selectAudioRendition(master, v4), isNull);
    });

    test('selectSubtitleRenditions handles none, defaultOnly, selectedLanguages, and all', () {
      const content = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="s/en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en",AUTOSELECT=YES,FORCED=YES,URI="s/en_forced.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Spanish LatAm",LANGUAGE="es-419",AUTOSELECT=YES,URI="s/es_419.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Spanish Forced",LANGUAGE="es",AUTOSELECT=YES,FORCED=YES,URI="s/es_forced.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Spanish SDH",LANGUAGE="es",CHARACTERISTICS="public.accessibility.transcribes-spoken-dialog",URI="s/es_sdh.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="French Forced",LANGUAGE="fr",AUTOSELECT=YES,FORCED=YES,URI="s/fr_forced.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="German",LANGUAGE="de-DE",URI="s/de.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=2000000,SUBTITLES="subs"
v1.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000
v2.m3u8
''';
      final master = M3u8Parser.parse(
        content,
        Uri.parse('https://example.com/m.m3u8'),
      ) as M3u8MasterPlaylist;
      final v1 = master.variants[0];
      final v2 = master.variants[1];

      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.none,
        ),
        isEmpty,
      );
      expect(M3u8Parser.selectSubtitleRenditions(master, v2), isEmpty);

      // defaultOnly scopes FORCED=YES to audio/default language
      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.defaultOnly,
          preferredAudioLanguage: 'en',
        ).map((r) => r.name),
        ['English', 'English Forced'],
      );
      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.defaultOnly,
          preferredAudioLanguage: 'es-MX',
        ).map((r) => r.name),
        ['English', 'Spanish Forced'],
      );

      // selectedLanguages: bare primary tag matches all regional variants,
      // regional tag prefers exact match and falls back to primary subtag
      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.selectedLanguages,
          languages: const ['de', 'es'],
        ).map((r) => r.name),
        ['Spanish LatAm', 'Spanish Forced', 'Spanish SDH', 'German'],
      );
      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.selectedLanguages,
          languages: const ['es-419', 'fr'],
        ).map((r) => r.name),
        ['Spanish LatAm', 'French Forced'],
      );
      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.selectedLanguages,
          languages: const ['es-MX'],
        ).map((r) => r.name),
        ['Spanish LatAm', 'Spanish Forced', 'Spanish SDH'],
      );

      // all
      expect(
        M3u8Parser.selectSubtitleRenditions(
          master,
          v1,
          selection: HlsSubtitleSelection.all,
        ),
        hasLength(7),
      );

      // defaultOnly without DEFAULT=YES: single-language FORCED=YES is kept,
      // multi-language FORCED=YES without preferred audio is skipped
      const forcedOnlySingleContent = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en-US",AUTOSELECT=YES,FORCED=YES,URI="s/en_forced.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced Alt",LANGUAGE="en-GB",AUTOSELECT=YES,FORCED=YES,URI="s/en_gb_forced.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=2000000,SUBTITLES="subs"
v1.m3u8
''';
      final forcedOnlySingle = M3u8Parser.parse(
        forcedOnlySingleContent,
        Uri.parse('https://example.com/m.m3u8'),
      ) as M3u8MasterPlaylist;
      expect(
        M3u8Parser.selectSubtitleRenditions(
          forcedOnlySingle,
          forcedOnlySingle.variants.single,
          selection: HlsSubtitleSelection.defaultOnly,
        ).map((r) => r.name),
        ['English Forced', 'English Forced Alt'],
      );

      const forcedOnlyMultiContent = '''
#EXTM3U
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en",AUTOSELECT=YES,FORCED=YES,URI="s/en_forced.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Spanish Forced",LANGUAGE="es",AUTOSELECT=YES,FORCED=YES,URI="s/es_forced.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=2000000,SUBTITLES="subs"
v1.m3u8
''';
      final forcedOnlyMulti = M3u8Parser.parse(
        forcedOnlyMultiContent,
        Uri.parse('https://example.com/m.m3u8'),
      ) as M3u8MasterPlaylist;
      expect(
        M3u8Parser.selectSubtitleRenditions(
          forcedOnlyMulti,
          forcedOnlyMulti.variants.single,
          selection: HlsSubtitleSelection.defaultOnly,
        ),
        isEmpty,
      );
      expect(
        M3u8Parser.selectSubtitleRenditions(
          forcedOnlyMulti,
          forcedOnlyMulti.variants.single,
          selection: HlsSubtitleSelection.defaultOnly,
          preferredAudioLanguage: 'es',
        ).map((r) => r.name),
        ['Spanish Forced'],
      );
    });

    test('buildLocalMasterPlaylist round-trips audio, subtitles, closed-captions, and NONE', () {
      const content = '''
#EXTM3U
#EXT-X-VERSION:6
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Spanish",LANGUAGE="es",ASSOC-LANGUAGE="es-419",CHANNELS="2",URI="audio/es.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="subs/en.m3u8"
#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en",AUTOSELECT=YES,FORCED=YES,CHARACTERISTICS="public.subtitles.forced-only",URI="subs/en_forced.m3u8"
#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="cc",NAME="CC1",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,INSTREAM-ID="CC1"
#EXT-X-STREAM-INF:BANDWIDTH=2400000,AVERAGE-BANDWIDTH=2100000,CODECS="avc1.64001f,mp4a.40.2",RESOLUTION=1280x720,FRAME-RATE=29.97,AUDIO="aac",SUBTITLES="subs",CLOSED-CAPTIONS="cc"
video/high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=600000,AUDIO="aac",SUBTITLES="subs",CLOSED-CAPTIONS=NONE
video/low.m3u8
''';
      final master = M3u8Parser.parse(
        content,
        Uri.parse('https://example.com/m.m3u8'),
      ) as M3u8MasterPlaylist;
      final high = master.variants[0];
      final audio = master.mediaRenditions[0];
      final sub0 = master.mediaRenditions[1];
      final sub1 = master.mediaRenditions[2];
      final cc = master.mediaRenditions[3];

      final built = M3u8Parser.buildLocalMasterPlaylist(
        variant: high,
        localVariantPlaylistUri: 'movie_video.m3u8',
        audioRendition: audio,
        localAudioPlaylistUri: 'movie_audio.m3u8',
        subtitleRenditions: [
          (sub0, 'movie_sub_0.m3u8'),
          (sub1, 'movie_sub_1.m3u8'),
        ],
        closedCaptionsRenditions: [cc],
        version: master.version,
        independentSegments: master.independentSegments,
      );

      final reparsed = M3u8Parser.parse(
        built,
        Uri.file('/tmp/local/movie.m3u8'),
      ) as M3u8MasterPlaylist;
      expect(reparsed.version, 6);
      expect(reparsed.independentSegments, isTrue);
      expect(reparsed.variants, hasLength(1));
      final outVariant = reparsed.variants.single;
      expect(outVariant.audioGroupId, 'aac');
      expect(outVariant.subtitlesGroupId, 'subs');
      expect(outVariant.closedCaptionsGroupId, 'cc');
      expect(outVariant.uri.path, endsWith('movie_video.m3u8'));

      expect(reparsed.mediaRenditions, hasLength(4));
      final outAudio = reparsed.mediaRenditions[0];
      expect(outAudio.isDefault, isTrue);
      expect(outAudio.autoSelect, isTrue);
      expect(outAudio.channels, '2');
      expect(outAudio.assocLanguage, 'es-419');
      expect(outAudio.uri?.path, endsWith('movie_audio.m3u8'));

      final outSubForced = reparsed.mediaRenditions[2];
      expect(outSubForced.isForced, isTrue);
      expect(outSubForced.characteristics, 'public.subtitles.forced-only');
      expect(outSubForced.uri?.path, endsWith('movie_sub_1.m3u8'));

      final outCc = reparsed.mediaRenditions[3];
      expect(outCc.type, 'CLOSED-CAPTIONS');
      expect(outCc.instreamId, 'CC1');
      expect(outCc.uri, isNull);

      // Variant with CLOSED-CAPTIONS=NONE and omitted audio/subtitles omits dangling groups
      final builtMinimal = M3u8Parser.buildLocalMasterPlaylist(
        variant: master.variants[1],
        localVariantPlaylistUri: 'low_video.m3u8',
      );
      expect(builtMinimal, contains('CLOSED-CAPTIONS=NONE'));
      expect(builtMinimal, isNot(contains('AUDIO=')));
      expect(builtMinimal, isNot(contains('SUBTITLES=')));
    });
  });

  group('HlsLogicalTaskHandler end-to-end', () {
    late HttpServer server;
    late int port;
    late Directory tempRoot;
    late Map<String, String> baseDirs;
    late List<TaskStatusUpdate> statuses;
    late List<TaskProgressUpdate> progresses;
    late LogicalTaskCoordinator coordinator;
    late Set<String> failOnceSeen;
    late int activeHttpDownloads;
    late int peakHttpDownloads;
    late bool delaySegments;
    late bool delayPlaylists;
    late bool rejectWithPause;
    final completersById = <String, Completer<TaskStatus>>{};
    final inFlightClients = <String, HttpClientRequest>{};

    setUp(() async {
      tempRoot = Directory.systemTemp.createTempSync('hls_unit_');
      baseDirs = {
        for (final bd in BaseDirectory.values)
          bd.index.toString(): Directory(p.join(tempRoot.path, bd.name)).path,
      };
      for (final d in baseDirs.values) {
        Directory(d).createSync(recursive: true);
      }
      statuses = [];
      progresses = [];
      failOnceSeen = {};
      activeHttpDownloads = 0;
      peakHttpDownloads = 0;
      delaySegments = false;
      delayPlaylists = false;
      rejectWithPause = false;
      completersById.clear();
      inFlightClients.clear();

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      port = server.port;
      server.listen((req) async {
        final path = req.uri.path;
        final variant = req.uri.queryParameters['variant'] ?? 'high';
        if (path == '/master.m3u8') {
          final enc = req.uri.queryParameters['encrypted'] ?? 'false';
          final init = req.uri.queryParameters['init'] ?? 'false';
          final count = req.uri.queryParameters['count'] ?? '3';
          final failOnce = req.uri.queryParameters['failOnce'];
          final qHigh =
              'variant=high&encrypted=$enc&init=$init&count=$count'
              '${failOnce != null ? '&failOnce=$failOnce' : ''}';
          final qLow =
              'variant=low&encrypted=$enc&init=$init&count=$count'
              '${failOnce != null ? '&failOnce=$failOnce' : ''}';
          req.response
            ..statusCode = 200
            ..write(
              '#EXTM3U\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=500000\n'
              'playlist.m3u8?$qLow\n'
              '#EXT-X-STREAM-INF:BANDWIDTH=2000000\n'
              'playlist.m3u8?$qHigh\n',
            );
          await req.response.close();
          return;
        }
        if (path == '/multi_master.m3u8') {
          final cc = req.uri.queryParameters['cc'] == 'true';
          final muxedAudio = req.uri.queryParameters['muxedAudio'] == 'true';
          final subs = req.uri.queryParameters['subs'] != 'false';
          final subMode = req.uri.queryParameters['subMode'] ?? 'plain';
          final count = req.uri.queryParameters['count'] ?? '2';
          final buf = StringBuffer()
            ..writeln('#EXTM3U')
            ..writeln('#EXT-X-VERSION:6')
            ..writeln('#EXT-X-INDEPENDENT-SEGMENTS');
          if (muxedAudio) {
            buf.writeln(
              '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English Muxed",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES',
            );
          } else {
            buf
              ..writeln(
                '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,CHANNELS="2",URI="audio/en.m3u8?count=$count"',
              )
              ..writeln(
                '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",NAME="Español",LANGUAGE="es",AUTOSELECT=YES,CHANNELS="2",URI="audio/es.m3u8?count=$count"',
              );
          }
          if (subs) {
            buf
              ..writeln(
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="subs/en.m3u8?subMode=$subMode&count=$count"',
              )
              ..writeln(
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English Forced",LANGUAGE="en",AUTOSELECT=YES,FORCED=YES,URI="subs/en_forced.m3u8?subMode=$subMode&count=$count"',
              )
              ..writeln(
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Español",LANGUAGE="es",AUTOSELECT=YES,URI="subs/es.m3u8?subMode=$subMode&count=$count"',
              )
              ..writeln(
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Español Forced",LANGUAGE="es",AUTOSELECT=YES,FORCED=YES,URI="subs/es_forced.m3u8?subMode=$subMode&count=$count"',
              )
              ..writeln(
                '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Français",LANGUAGE="fr",AUTOSELECT=YES,URI="subs/fr.m3u8?subMode=$subMode&count=$count"',
              );
          }
          if (cc) {
            buf.writeln(
              '#EXT-X-MEDIA:TYPE=CLOSED-CAPTIONS,GROUP-ID="cc",NAME="CC1",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,INSTREAM-ID="CC1"',
            );
          }
          final ccAttr = cc ? ',CLOSED-CAPTIONS="cc"' : ',CLOSED-CAPTIONS=NONE';
          final subsAttr = subs ? ',SUBTITLES="subs"' : '';
          buf
            ..writeln(
              '#EXT-X-STREAM-INF:BANDWIDTH=500000,AUDIO="aac"$subsAttr$ccAttr',
            )
            ..writeln('playlist.m3u8?variant=low&count=$count')
            ..writeln(
              '#EXT-X-STREAM-INF:BANDWIDTH=2000000,AUDIO="aac"$subsAttr$ccAttr',
            )
            ..writeln('playlist.m3u8?variant=high&count=$count');
          req.response
            ..statusCode = 200
            ..write(buf.toString());
          await req.response.close();
          return;
        }
        if (path == '/playlist.m3u8') {
          if (delayPlaylists) {
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          final encrypted = req.uri.queryParameters['encrypted'] == 'true';
          final init = req.uri.queryParameters['init'] == 'true';
          final count = int.parse(req.uri.queryParameters['count'] ?? '3');
          final failOnce = req.uri.queryParameters['failOnce'];
          final buf = StringBuffer()
            ..writeln('#EXTM3U')
            ..writeln('#EXT-X-VERSION:7')
            ..writeln('#EXT-X-TARGETDURATION:4')
            ..writeln('#EXT-X-PLAYLIST-TYPE:VOD');
          if (encrypted) {
            buf.writeln('#EXT-X-KEY:METHOD=AES-128,URI="key.bin"');
          }
          if (init) {
            buf.writeln('#EXT-X-MAP:URI="init.mp4"');
          }
          for (var i = 0; i < count; i++) {
            buf.writeln('#EXTINF:${i + 1}.0,');
            final fq = (i == 0 && failOnce != null)
                ? '&failOnce=$failOnce'
                : '';
            buf.writeln('seg_$i.ts?variant=$variant$fq');
          }
          buf.writeln('#EXT-X-ENDLIST');
          req.response
            ..statusCode = 200
            ..write(buf.toString());
          await req.response.close();
          return;
        }
        if (path.startsWith('/audio/') && path.endsWith('.m3u8')) {
          if (delayPlaylists) {
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          final lang = path.substring('/audio/'.length, path.length - 5);
          final count = int.parse(req.uri.queryParameters['count'] ?? '2');
          final buf = StringBuffer()
            ..writeln('#EXTM3U')
            ..writeln('#EXT-X-VERSION:6')
            ..writeln('#EXT-X-TARGETDURATION:4')
            ..writeln('#EXT-X-PLAYLIST-TYPE:VOD');
          for (var i = 0; i < count; i++) {
            buf
              ..writeln('#EXTINF:2.0,')
              ..writeln('/audio_seg_${lang}_$i.aac');
          }
          buf.writeln('#EXT-X-ENDLIST');
          req.response
            ..statusCode = 200
            ..write(buf.toString());
          await req.response.close();
          return;
        }
        if (path.startsWith('/subs/') && path.endsWith('.m3u8')) {
          if (delayPlaylists) {
            await Future<void>.delayed(const Duration(milliseconds: 60));
          }
          final name = path.substring('/subs/'.length, path.length - 5);
          final subMode = req.uri.queryParameters['subMode'] ?? 'plain';
          final count = int.parse(req.uri.queryParameters['count'] ?? '2');
          final buf = StringBuffer()
            ..writeln('#EXTM3U')
            ..writeln('#EXT-X-VERSION:6')
            ..writeln('#EXT-X-TARGETDURATION:4')
            ..writeln('#EXT-X-PLAYLIST-TYPE:VOD');
          if (subMode == 'encrypted') {
            buf.writeln('#EXT-X-KEY:METHOD=AES-128,URI="/sub_key.bin"');
          } else if (subMode == 'fmp4') {
            buf.writeln('#EXT-X-MAP:URI="/sub_init.mp4"');
          }
          if (subMode != 'empty') {
            final ext = subMode == 'fmp4' ? '.m4s' : '.vtt';
            for (var i = 0; i < count; i++) {
              buf
                ..writeln('#EXTINF:2.0,')
                ..writeln('/sub_${name}_$i$ext');
            }
          }
          buf.writeln('#EXT-X-ENDLIST');
          req.response
            ..statusCode = 200
            ..write(buf.toString());
          await req.response.close();
          return;
        }
        if (path == '/live.m3u8') {
          req.response
            ..statusCode = 200
            ..write(
              '#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:2.0,\nseg_0.ts\n',
            );
          await req.response.close();
          return;
        }
        if (path == '/key.bin' || path == '/sub_key.bin') {
          req.response
            ..statusCode = 200
            ..add(List<int>.generate(16, (i) => i + 10));
          await req.response.close();
          return;
        }
        if (path == '/init.mp4' || path == '/sub_init.mp4') {
          req.response
            ..statusCode = 200
            ..add(
              utf8.encode(
                path == '/sub_init.mp4' ? 'SUB-INIT:' : 'INIT-HEADER:',
              ),
            );
          await req.response.close();
          return;
        }
        if (path.startsWith('/seg_') ||
            path.startsWith('/audio_seg_') ||
            path.startsWith('/sub_')) {
          final failKey = req.uri.queryParameters['failOnce'];
          if (failKey != null && failOnceSeen.add(failKey)) {
            req.response.statusCode = 500;
            await req.response.close();
            return;
          }
          activeHttpDownloads++;
          if (activeHttpDownloads > peakHttpDownloads) {
            peakHttpDownloads = activeHttpDownloads;
          }
          try {
            if (delaySegments) {
              await Future<void>.delayed(const Duration(milliseconds: 60));
            }
            req.response
              ..statusCode = 200
              ..add(
                utf8.encode(
                  path.startsWith('/seg_') ? '[$variant:$path]' : '[$path]',
                ),
              );
            await req.response.close();
          } finally {
            activeHttpDownloads--;
          }
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      coordinator = LogicalTaskCoordinator(
        enqueueSubTask: (subTask, {resumeData}) async {
          final dest = File(
            p.join(
              baseDirs[subTask.baseDirectory.index.toString()]!,
              subTask.directory,
              subTask.filename,
            ),
          );
          await dest.parent.create(recursive: true);
          unawaited(() async {
            final client = HttpClient();
            try {
              final request = await client.getUrl(Uri.parse(subTask.url));
              inFlightClients[subTask.taskId] = request;
              final response = await request.close();
              if (response.statusCode == 200) {
                await response.pipe(dest.openWrite());
                coordinator.handleSubTaskProgressUpdate(
                  TaskProgressUpdate(subTask, 1.0),
                );
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(subTask, TaskStatus.complete),
                );
              } else {
                await response.drain<void>();
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(
                    subTask,
                    TaskStatus.failed,
                    TaskHttpException(
                      'HTTP ${response.statusCode}',
                      response.statusCode,
                    ),
                  ),
                );
              }
            } catch (e) {
              if (rejectWithPause) {
                await coordinator.handleSubTaskStatusUpdate(
                  TaskStatusUpdate(subTask, TaskStatus.paused),
                );
              }
            } finally {
              inFlightClients.remove(subTask.taskId);
              client.close(force: true);
            }
          }());
          return true;
        },
        pauseSubTask: (subTask) async {
          rejectWithPause = true;
          inFlightClients[subTask.taskId]?.abort();
          return true;
        },
        cancelSubTasks: (ids) async {
          for (final id in ids) {
            inFlightClients.remove(id)?.abort();
          }
          return true;
        },
        emitStatusUpdate: (u) {
          statuses.add(u);
          if (u.status.isFinalState) {
            completersById[u.task.taskId]?.complete(u.status);
          }
        },
        emitProgressUpdate: progresses.add,
        emitCanResume: (_, _) {},
        baseDirectoriesProvider: () async => baseDirs,
        retryDelayCalculator: (_, _) => const Duration(milliseconds: 10),
      );
      coordinator.registerHandler(hlsProtocol, hlsLogicalTaskHandlerFactory);
    });

    tearDown(() async {
      coordinator.clear();
      await server.close(force: true);
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    Future<TaskStatus> runHlsTask(HlsDownloadTask task) async {
      final completer = Completer<TaskStatus>();
      completersById[task.taskId] = completer;
      expect(await coordinator.enqueue(task), isTrue);
      return completer.future.timeout(const Duration(seconds: 10));
    }

    test('downloads master playlist (localPlaylist mode with key + init)', () async {
      final task = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/master.m3u8?encrypted=true&init=true&count=3',
        filename: 'movie.m3u8',
        directory: 'hls_out',
      );
      final status = await runHlsTask(task);
      expect(status, TaskStatus.complete);

      final outDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_out',
      );
      final manifestFile = File(p.join(outDir, 'movie.m3u8'));
      expect(await manifestFile.exists(), isTrue);
      final parsed = M3u8Parser.parse(
        await manifestFile.readAsString(),
        manifestFile.uri,
      ) as M3u8MediaPlaylist;
      expect(parsed.segments, hasLength(3));
      for (var i = 0; i < 3; i++) {
        final segFile = File.fromUri(parsed.segments[i].uri);
        expect(await segFile.exists(), isTrue);
        expect(await segFile.readAsString(), '[high:/seg_$i.ts]');
      }
      final keyFile = File.fromUri(parsed.segments.first.key!.uri!);
      expect(
        await keyFile.readAsBytes(),
        List<int>.generate(16, (i) => i + 10),
      );
      final initFile = File.fromUri(parsed.segments.first.initMap!.uri);
      expect(await initFile.readAsString(), 'INIT-HEADER:');
    });

    test('stitchSegments concatenates init and segments with lowestBandwidth variant', () async {
      final task = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/master.m3u8?init=true&count=3',
        filename: 'stitched.ts',
        variantSelection: HlsVariantSelection.lowestBandwidth,
        outputMode: HlsOutputMode.stitchSegments,
      );
      final status = await runHlsTask(task);
      expect(status, TaskStatus.complete);

      final stitchedFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'stitched.ts',
        ),
      );
      expect(
        await stitchedFile.readAsString(),
        'INIT-HEADER:[low:/seg_0.ts][low:/seg_1.ts][low:/seg_2.ts]',
      );
    });

    test(
      'rejects live playlist and encrypted stitchSegments cleanly',
      () async {
        final liveTask = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/live.m3u8',
          filename: 'live.m3u8',
        );
        expect(await runHlsTask(liveTask), TaskStatus.failed);
        expect(
          statuses.last.exception?.description,
          contains('Live HLS playlists'),
        );

        final encStitchTask = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/master.m3u8?encrypted=true',
          filename: 'enc.ts',
          outputMode: HlsOutputMode.stitchSegments,
        );
        expect(await runHlsTask(encStitchTask), TaskStatus.failed);
        expect(
          statuses.last.exception?.description,
          contains('Encrypted HLS streams cannot be concatenated'),
        );
      },
    );

    test(
      'enforces sliding-window concurrency and auto-retries failed segments',
      () async {
        delaySegments = true;
        final task = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/master.m3u8?count=6&failOnce=segRetry',
          filename: 'window.ts',
          maxConcurrentSegments: 2,
          subTaskRetries: 2,
          outputMode: HlsOutputMode.stitchSegments,
        );
        final status = await runHlsTask(task);
        expect(status, TaskStatus.complete);
        expect(peakHttpDownloads, lessThanOrEqualTo(2));
      },
    );

    test('pause, resume, and cancel work cleanly', () async {
      delaySegments = true;
      final pauseTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/master.m3u8?count=4',
        filename: 'paused.ts',
        maxConcurrentSegments: 1,
        outputMode: HlsOutputMode.stitchSegments,
      );
      final doneCompleter = Completer<TaskStatus>();
      completersById[pauseTask.taskId] = doneCompleter;
      await coordinator.enqueue(pauseTask);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await coordinator.pause(pauseTask.taskId), isTrue);
      expect(statuses.last.status, TaskStatus.paused);

      rejectWithPause = false;
      expect(await coordinator.resume(pauseTask), isTrue);
      expect(
        await doneCompleter.future.timeout(const Duration(seconds: 10)),
        TaskStatus.complete,
      );

      final cancelTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/master.m3u8?count=6',
        filename: 'canceled.ts',
        maxConcurrentSegments: 1,
        outputMode: HlsOutputMode.stitchSegments,
      );
      final cancelCompleter = Completer<TaskStatus>();
      completersById[cancelTask.taskId] = cancelCompleter;
      await coordinator.enqueue(cancelTask);
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(await coordinator.cancel(cancelTask.taskId), isTrue);
      expect(
        await cancelCompleter.future.timeout(const Duration(seconds: 5)),
        TaskStatus.canceled,
      );
      expect(coordinator.allTasks(), isEmpty);
    });

    test('downloads default audio and defaultOnly subtitles as local master playlist', () async {
      final task = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?count=2',
        filename: 'movie.m3u8',
        directory: 'hls_multi_default',
      );
      expect(await runHlsTask(task), TaskStatus.complete);

      expect(progresses, isNotEmpty);
      for (final pUpdate in progresses) {
        expect(pUpdate.progress, inInclusiveRange(0.0, 1.0));
      }
      expect(progresses.last.progress, 1.0);

      final outDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_multi_default',
      );
      final masterFile = File(p.join(outDir, 'movie.m3u8'));
      final master = M3u8Parser.parse(
        await masterFile.readAsString(),
        masterFile.uri,
      ) as M3u8MasterPlaylist;

      expect(master.variants, hasLength(1));
      expect(master.variants.single.uri.path, endsWith('movie_video.m3u8'));
      expect(master.mediaRenditions, hasLength(3));

      final audioRendition = master.mediaRenditions.singleWhere(
        (r) => r.type == 'AUDIO',
      );
      expect(audioRendition.language, 'en');
      expect(audioRendition.isDefault, isTrue);
      expect(audioRendition.autoSelect, isTrue);
      expect(audioRendition.uri?.path, endsWith('movie_audio.m3u8'));

      final subRenditions = master.mediaRenditions
          .where((r) => r.type == 'SUBTITLES')
          .toList();
      expect(subRenditions.map((r) => r.name), ['English', 'English Forced']);

      final videoPl = M3u8Parser.parse(
        await File.fromUri(master.variants.single.uri).readAsString(),
        master.variants.single.uri,
      ) as M3u8MediaPlaylist;
      expect(videoPl.segments, hasLength(2));
      expect(
        await File.fromUri(videoPl.segments.first.uri).readAsString(),
        '[high:/seg_0.ts]',
      );

      final audioPl = M3u8Parser.parse(
        await File.fromUri(audioRendition.uri!).readAsString(),
        audioRendition.uri!,
      ) as M3u8MediaPlaylist;
      expect(audioPl.segments, hasLength(2));
      expect(
        await File.fromUri(audioPl.segments.first.uri).readAsString(),
        '[/audio_seg_en_0.aac]',
      );

      final sub0Pl = M3u8Parser.parse(
        await File.fromUri(subRenditions[0].uri!).readAsString(),
        subRenditions[0].uri!,
      ) as M3u8MediaPlaylist;
      expect(
        await File.fromUri(sub0Pl.segments.first.uri).readAsString(),
        '[/sub_en_0.vtt]',
      );
      final sub1Pl = M3u8Parser.parse(
        await File.fromUri(subRenditions[1].uri!).readAsString(),
        subRenditions[1].uri!,
      ) as M3u8MediaPlaylist;
      expect(
        await File.fromUri(sub1Pl.segments.first.uri).readAsString(),
        '[/sub_en_forced_0.vtt]',
      );

      // Unselected languages were not written to outDir
      final outNames = Directory(outDir)
          .listSync()
          .map((e) => p.basename(e.path))
          .toSet();
      expect(outNames, isNot(contains('movie_sub_2.m3u8')));
    });

    test(
      'selects preferredAudioLanguage and subtitleLanguages automatically',
      () async {
        final task = HlsDownloadTask.create(
          url: 'http://127.0.0.1:$port/multi_master.m3u8?count=2',
          filename: 'film.m3u8',
          directory: 'hls_multi_es',
          preferredAudioLanguage: 'es',
          subtitleLanguages: const ['es', 'fr'],
        );
        expect(await runHlsTask(task), TaskStatus.complete);

        final outDir = p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'hls_multi_es',
        );
        final masterFile = File(p.join(outDir, 'film.m3u8'));
        final master = M3u8Parser.parse(
          await masterFile.readAsString(),
          masterFile.uri,
        ) as M3u8MasterPlaylist;

        final audioRendition = master.mediaRenditions.singleWhere(
          (r) => r.type == 'AUDIO',
        );
        expect(audioRendition.language, 'es');
        final audioPl = M3u8Parser.parse(
          await File.fromUri(audioRendition.uri!).readAsString(),
          audioRendition.uri!,
        ) as M3u8MediaPlaylist;
        expect(
          await File.fromUri(audioPl.segments.first.uri).readAsString(),
          '[/audio_seg_es_0.aac]',
        );

        final subs = master.mediaRenditions
            .where((r) => r.type == 'SUBTITLES')
            .toList();
        expect(subs.map((r) => r.name), [
          'Español',
          'Español Forced',
          'Français',
        ]);
        final frPl = M3u8Parser.parse(
          await File.fromUri(subs[2].uri!).readAsString(),
          subs[2].uri!,
        ) as M3u8MediaPlaylist;
        expect(
          await File.fromUri(frPl.segments.first.uri).readAsString(),
          '[/sub_fr_0.vtt]',
        );
      },
    );

    test('supports subtitleSelection.all and subtitleSelection.none', () async {
      final allTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?count=1',
        filename: 'all.m3u8',
        directory: 'hls_subs_all',
        subtitleSelection: HlsSubtitleSelection.all,
      );
      expect(await runHlsTask(allTask), TaskStatus.complete);

      final allMasterFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'hls_subs_all',
          'all.m3u8',
        ),
      );
      final allMaster = M3u8Parser.parse(
        await allMasterFile.readAsString(),
        allMasterFile.uri,
      ) as M3u8MasterPlaylist;
      expect(
        allMaster.mediaRenditions.where((r) => r.type == 'SUBTITLES'),
        hasLength(5),
      );

      final noneTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?count=1',
        filename: 'none.m3u8',
        directory: 'hls_subs_none',
        subtitleSelection: HlsSubtitleSelection.none,
      );
      expect(await runHlsTask(noneTask), TaskStatus.complete);

      final noneMasterFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'hls_subs_none',
          'none.m3u8',
        ),
      );
      final noneMaster = M3u8Parser.parse(
        await noneMasterFile.readAsString(),
        noneMasterFile.uri,
      ) as M3u8MasterPlaylist;
      expect(
        noneMaster.mediaRenditions.where((r) => r.type == 'SUBTITLES'),
        isEmpty,
      );
      expect(noneMaster.variants.single.subtitlesGroupId, isNull);
    });

    test('supports encrypted, fMP4/IMSC1, and empty VOD subtitle playlists', () async {
      final encTask = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?subMode=encrypted&count=2',
        filename: 'enc.m3u8',
        directory: 'hls_sub_enc',
        subtitleLanguages: const ['fr'],
      );
      expect(await runHlsTask(encTask), TaskStatus.complete);

      final encDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_sub_enc',
      );
      final encMasterFile = File(p.join(encDir, 'enc.m3u8'));
      final encMaster = M3u8Parser.parse(
        await encMasterFile.readAsString(),
        encMasterFile.uri,
      ) as M3u8MasterPlaylist;
      final encSubUri = encMaster.mediaRenditions
          .singleWhere((r) => r.type == 'SUBTITLES')
          .uri!;
      final encSubPl = M3u8Parser.parse(
        await File.fromUri(encSubUri).readAsString(),
        encSubUri,
      ) as M3u8MediaPlaylist;
      expect(
        await File.fromUri(encSubPl.segments.first.key!.uri!).readAsBytes(),
        List<int>.generate(16, (i) => i + 10),
      );

      final fmp4Task = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?subMode=fmp4&count=2',
        filename: 'fmp4.m3u8',
        directory: 'hls_sub_fmp4',
        subtitleLanguages: const ['fr'],
      );
      expect(await runHlsTask(fmp4Task), TaskStatus.complete);

      final fmp4Dir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_sub_fmp4',
      );
      final fmp4MasterFile = File(p.join(fmp4Dir, 'fmp4.m3u8'));
      final fmp4Master = M3u8Parser.parse(
        await fmp4MasterFile.readAsString(),
        fmp4MasterFile.uri,
      ) as M3u8MasterPlaylist;
      final fmp4SubUri = fmp4Master.mediaRenditions
          .singleWhere((r) => r.type == 'SUBTITLES')
          .uri!;
      final fmp4SubPl = M3u8Parser.parse(
        await File.fromUri(fmp4SubUri).readAsString(),
        fmp4SubUri,
      ) as M3u8MediaPlaylist;
      expect(
        await File.fromUri(fmp4SubPl.segments.first.initMap!.uri)
            .readAsString(),
        'SUB-INIT:',
      );
      expect(fmp4SubPl.segments.first.uri.path, endsWith('.m4s'));

      final emptyTask = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?subMode=empty',
        filename: 'empty.m3u8',
        directory: 'hls_sub_empty',
        subtitleLanguages: const ['fr'],
      );
      expect(await runHlsTask(emptyTask), TaskStatus.complete);

      final emptyDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_sub_empty',
      );
      final emptyMasterFile = File(p.join(emptyDir, 'empty.m3u8'));
      final emptyMaster = M3u8Parser.parse(
        await emptyMasterFile.readAsString(),
        emptyMasterFile.uri,
      ) as M3u8MasterPlaylist;
      final emptySubUri = emptyMaster.mediaRenditions
          .singleWhere((r) => r.type == 'SUBTITLES')
          .uri!;
      final emptySubPl = M3u8Parser.parse(
        await File.fromUri(emptySubUri).readAsString(),
        emptySubUri,
      ) as M3u8MediaPlaylist;
      expect(emptySubPl.segments, isEmpty);
    });

    test('preserves CLOSED-CAPTIONS and keeps muxed audio without subtitles as single media playlist', () async {
      final ccTask = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?muxedAudio=true&subs=false&cc=true&count=2',
        filename: 'cc_only.m3u8',
        directory: 'hls_cc_only',
      );
      expect(await runHlsTask(ccTask), TaskStatus.complete);

      final ccMasterFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'hls_cc_only',
          'cc_only.m3u8',
        ),
      );
      final ccMaster = M3u8Parser.parse(
        await ccMasterFile.readAsString(),
        ccMasterFile.uri,
      ) as M3u8MasterPlaylist;
      expect(ccMaster.variants.single.closedCaptionsGroupId, 'cc');
      expect(ccMaster.mediaRenditions, hasLength(1));
      expect(ccMaster.mediaRenditions.single.type, 'CLOSED-CAPTIONS');
      expect(ccMaster.mediaRenditions.single.instreamId, 'CC1');
      expect(ccMaster.mediaRenditions.single.uri, isNull);

      // Muxed audio without subtitles and without CC -> single rewritten media playlist
      final muxedTask = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?muxedAudio=true&subs=false&cc=false&count=2',
        filename: 'muxed.m3u8',
        directory: 'hls_muxed',
      );
      expect(await runHlsTask(muxedTask), TaskStatus.complete);

      final muxedFile = File(
        p.join(
          baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
          'hls_muxed',
          'muxed.m3u8',
        ),
      );
      final muxedParsed = M3u8Parser.parse(
        await muxedFile.readAsString(),
        muxedFile.uri,
      );
      expect(muxedParsed, isA<M3u8MediaPlaylist>());
    });

    test('enforces stitchSegments multi-rendition constraints', () async {
      // Muxed audio + subtitles in manifest succeeds when subtitles are not requested
      final muxedStitch = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?muxedAudio=true&subs=true&count=2',
        filename: 'muxed_stitch.ts',
        outputMode: HlsOutputMode.stitchSegments,
      );
      expect(await runHlsTask(muxedStitch), TaskStatus.complete);

      // Explicitly passing subtitleLanguages fails cleanly
      final explicitLangStitch = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?muxedAudio=true&subs=true&count=2',
        filename: 'sub_lang_stitch.ts',
        outputMode: HlsOutputMode.stitchSegments,
        subtitleLanguages: const ['en'],
      );
      expect(await runHlsTask(explicitLangStitch), TaskStatus.failed);
      expect(
        statuses.last.exception?.description,
        contains('HLS subtitle renditions cannot be concatenated'),
      );

      // Explicitly passing subtitleSelection.all fails cleanly
      final explicitAllStitch = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?muxedAudio=true&subs=true&count=2',
        filename: 'sub_all_stitch.ts',
        outputMode: HlsOutputMode.stitchSegments,
        subtitleSelection: HlsSubtitleSelection.all,
      );
      expect(await runHlsTask(explicitAllStitch), TaskStatus.failed);
      expect(
        statuses.last.exception?.description,
        contains('HLS subtitle renditions cannot be concatenated'),
      );

      // Separate demuxed audio fails cleanly
      final sepAudioStitch = HlsDownloadTask.create(
        url:
            'http://127.0.0.1:$port/multi_master.m3u8?muxedAudio=false&subs=false&count=2',
        filename: 'sep_audio_stitch.ts',
        outputMode: HlsOutputMode.stitchSegments,
      );
      expect(await runHlsTask(sepAudioStitch), TaskStatus.failed);
      expect(
        statuses.last.exception?.description,
        contains('separate audio renditions cannot be concatenated'),
      );
    });

    test('pause and resume works during multi-rendition playlists and assets phases', () async {
      // Pause during _phaseMediaPlaylists
      delayPlaylists = true;
      final pauseInPlaylists = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?count=2',
        filename: 'paused_pl.m3u8',
        directory: 'hls_pause_pl',
        maxConcurrentSegments: 1,
      );
      final plCompleter = Completer<TaskStatus>();
      completersById[pauseInPlaylists.taskId] = plCompleter;
      await coordinator.enqueue(pauseInPlaylists);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(await coordinator.pause(pauseInPlaylists.taskId), isTrue);
      expect(statuses.last.status, TaskStatus.paused);

      delayPlaylists = false;
      rejectWithPause = false;
      expect(await coordinator.resume(pauseInPlaylists), isTrue);
      expect(
        await plCompleter.future.timeout(const Duration(seconds: 10)),
        TaskStatus.complete,
      );

      // Pause during _phaseAssets on multi-rendition stream
      delaySegments = true;
      final pauseInAssets = HlsDownloadTask.create(
        url: 'http://127.0.0.1:$port/multi_master.m3u8?count=3',
        filename: 'paused_assets.m3u8',
        directory: 'hls_pause_assets',
        maxConcurrentSegments: 1,
      );
      final assetCompleter = Completer<TaskStatus>();
      completersById[pauseInAssets.taskId] = assetCompleter;
      await coordinator.enqueue(pauseInAssets);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(await coordinator.pause(pauseInAssets.taskId), isTrue);
      expect(statuses.last.status, TaskStatus.paused);

      delaySegments = false;
      rejectWithPause = false;
      expect(await coordinator.resume(pauseInAssets), isTrue);
      expect(
        await assetCompleter.future.timeout(const Duration(seconds: 10)),
        TaskStatus.complete,
      );

      final outDir = p.join(
        baseDirs[BaseDirectory.applicationDocuments.index.toString()]!,
        'hls_pause_assets',
      );
      final masterFile = File(p.join(outDir, 'paused_assets.m3u8'));
      final master = M3u8Parser.parse(
        await masterFile.readAsString(),
        masterFile.uri,
      ) as M3u8MasterPlaylist;
      expect(master.mediaRenditions, hasLength(3));
    });
  });
}
