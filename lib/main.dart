import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:audio_metadata_reader/audio_metadata_reader.dart' as amr;
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:just_audio_background/just_audio_background.dart';
import 'package:palette_generator/palette_generator.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ───────────────────────── Tema ─────────────────────────

const Color kBase = Color(0xFF111114);
const Color kText = Color(0xFFEDEAE4);

TextStyle serif(double size, {FontWeight w = FontWeight.w600, Color? c, double? ls}) =>
    GoogleFonts.cormorantGaramond(
        fontSize: size, fontWeight: w, color: c ?? kText, letterSpacing: ls, height: 1.1);

TextStyle sans(double size, {FontWeight w = FontWeight.w400, Color? c, double? ls}) =>
    GoogleFonts.inter(fontSize: size, fontWeight: w, color: c ?? kText, letterSpacing: ls);

Color muted([double a = 0.55]) => kText.withValues(alpha: a);

String fmt(Duration d) {
  final s = d.inSeconds % 60;
  return '${d.inMinutes}:${s.toString().padLeft(2, '0')}';
}

String fmtMs(int ms) => fmt(Duration(milliseconds: ms));

Route<T> softRoute<T>(Widget page) => PageRouteBuilder<T>(
      transitionDuration: const Duration(milliseconds: 450),
      reverseTransitionDuration: const Duration(milliseconds: 350),
      pageBuilder: (_, __, ___) => page,
      transitionsBuilder: (_, anim, __, child) {
        final curved = CurvedAnimation(
            parent: anim, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(begin: const Offset(0, 0.05), end: Offset.zero).animate(curved),
            child: child,
          ),
        );
      },
    );

// ───────────────────────── Model ─────────────────────────

class Track {
  final String id, path;
  final int ms;
  String title, artist, albumId;
  int no;
  Track({
    required this.id,
    required this.path,
    required this.title,
    required this.artist,
    required this.albumId,
    this.no = 0,
    this.ms = 0,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'path': path,
        'title': title,
        'artist': artist,
        'albumId': albumId,
        'no': no,
        'ms': ms,
      };

  factory Track.fromJson(Map<String, dynamic> j) => Track(
        id: j['id'] as String,
        path: j['path'] as String,
        title: j['title'] as String,
        artist: j['artist'] as String,
        albumId: j['albumId'] as String,
        no: (j['no'] as int?) ?? 0,
        ms: (j['ms'] as int?) ?? 0,
      );
}

class AlbumInfo {
  final String id;
  String title, artist, label;
  int year;
  String? art;
  List<String> personnel;

  AlbumInfo({
    required this.id,
    required this.title,
    required this.artist,
    this.year = 0,
    this.label = '',
    this.art,
    List<String>? personnel,
  }) : personnel = personnel ?? [];

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'artist': artist,
        'year': year,
        'label': label,
        'art': art,
        'personnel': personnel,
      };

  factory AlbumInfo.fromJson(Map<String, dynamic> j) => AlbumInfo(
        id: j['id'] as String,
        title: j['title'] as String,
        artist: j['artist'] as String,
        year: (j['year'] as int?) ?? 0,
        label: (j['label'] as String?) ?? '',
        art: j['art'] as String?,
        personnel: List<String>.from((j['personnel'] as List?) ?? []),
      );
}

// ───────────────────────── Diagnostik ─────────────────────────

const String kVersion = '1.0.1+2';
final List<String> _diag = [];
final ValueNotifier<List<String>> diagLog = ValueNotifier<List<String>>([]);

void logDiag(String msg) {
  final n = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  _diag.add('${two(n.hour)}:${two(n.minute)}:${two(n.second)}  $msg');
  if (_diag.length > 80) _diag.removeRange(0, _diag.length - 80);
  Future.microtask(() => diagLog.value = List<String>.of(_diag));
}

// ───────────────────────── Store ─────────────────────────

class Store extends ChangeNotifier {
  final AudioPlayer player = AudioPlayer();
  late Directory dir;
  late SharedPreferences prefs;

  List<Track> tracks = [];
  Map<String, AlbumInfo> albums = {};
  List<Track> queue = [];
  int index = 0;
  bool busy = false;

  String? bgPath;
  double bgOpacity = 0.15;
  double bgX = 0.0;
  double bgY = 0.0;
  bool songGridView = false;
  String libraryTitle = 'Song List';
  Color accent = const Color(0xFF8E8A82);
  final Map<String, Color> _accents = {};

  Track? get current => (index >= 0 && index < queue.length) ? queue[index] : null;

  Color get light {
    final h = HSLColor.fromColor(accent);
    return h.withLightness(0.74).withSaturation(math.min(h.saturation, 0.65)).toColor();
  }

  Color get tint {
    final h = HSLColor.fromColor(accent);
    return h.withLightness(0.2).withSaturation(math.min(h.saturation, 0.5)).toColor();
  }

  Future<void> init() async {
    dir = await getApplicationDocumentsDirectory();
    prefs = await SharedPreferences.getInstance();
    final tj = prefs.getString('tracks');
    if (tj != null) {
      tracks = (jsonDecode(tj) as List)
          .map((e) => Track.fromJson(e as Map<String, dynamic>))
          .where((t) => File(t.path).existsSync())
          .toList();
    }
    final aj = prefs.getString('albums');
    if (aj != null) {
      for (final e in jsonDecode(aj) as List) {
        final a = AlbumInfo.fromJson(e as Map<String, dynamic>);
        albums[a.id] = a;
      }
    }
    bgPath = prefs.getString('bg');
    bgOpacity = prefs.getDouble('bgOpacity') ?? 0.15;
    bgX = prefs.getDouble('bgX') ?? 0.0;
    bgY = prefs.getDouble('bgY') ?? 0.0;
    songGridView = prefs.getBool('songGridView') ?? false;
    libraryTitle = prefs.getString('libraryTitle') ?? 'Song List';
    player.playbackEventStream.listen((_) {}, onError: (Object e, StackTrace st) {
      logDiag('playbackEvent error: $e');
    });
    player.playerStateStream.listen((s) {
      logDiag('state: ${s.processingState.name}, playing=${s.playing}');
    });
    player.currentIndexStream.listen((i) {
      if (i != null && i < queue.length) {
        index = i;
        _updateAccent();
        notifyListeners();
      }
    });
  }

  Future<void> save() async {
    await prefs.setString('tracks', jsonEncode(tracks.map((t) => t.toJson()).toList()));
    await prefs.setString('albums', jsonEncode(albums.values.map((a) => a.toJson()).toList()));
  }

  AlbumInfo? albumOf(Track t) => albums[t.albumId];
  String? artOf(Track t) => albums[t.albumId]?.art;

  List<Track> get sortedTracks {
    final l = [...tracks];
    l.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return l;
  }

  List<AlbumInfo> get sortedAlbums {
    final l = albums.values.where((a) => tracks.any((t) => t.albumId == a.id)).toList();
    l.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return l;
  }

  List<Track> albumTracks(String albumId) {
    final l = tracks.where((t) => t.albumId == albumId).toList();
    l.sort((a, b) {
      final na = a.no == 0 ? 9999 : a.no;
      final nb = b.no == 0 ? 9999 : b.no;
      if (na != nb) return na.compareTo(nb);
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
    return l;
  }

  AudioSource _src(Track t) {
    final art = artOf(t);
    return AudioSource.file(
      t.path,
      tag: MediaItem(
        id: t.id,
        title: t.title,
        artist: t.artist,
        album: albumOf(t)?.title,
        artUri: art != null ? Uri.file(art) : null,
      ),
    );
  }

  Future<void> playQueue(List<Track> list, int i) async {
    if (list.isEmpty) return;
    queue = list;
    index = i;
    logDiag('playQueue: ${list.length} lagu, mulai #$i');
    try {
      await player.setAudioSource(
        ConcatenatingAudioSource(children: list.map(_src).toList()),
        initialIndex: i,
      );
      logDiag('setAudioSource OK');
    } catch (e) {
      logDiag('setAudioSource GAGAL: $e');
      return;
    }
    player.play().catchError((Object e) {
      logDiag('play GAGAL: $e');
    });
    _updateAccent();
    notifyListeners();
  }

  Future<void> _updateAccent() async {
    final t = current;
    final art = t == null ? null : artOf(t);
    if (art == null || !File(art).existsSync()) {
      accent = const Color(0xFF8E8A82);
      notifyListeners();
      return;
    }
    if (_accents.containsKey(art)) {
      accent = _accents[art]!;
      notifyListeners();
      return;
    }
    try {
      final p = await PaletteGenerator.fromImageProvider(
        ResizeImage(FileImage(File(art)), width: 120),
        maximumColorCount: 10,
      );
      final c = p.vibrantColor?.color ?? p.dominantColor?.color ?? p.darkMutedColor?.color;
      if (c != null) {
        accent = c;
        _accents[art] = c;
      }
    } catch (_) {}
    notifyListeners();
  }

  Future<String> importFiles() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.audio, allowMultiple: true);
    if (r == null || r.files.isEmpty) return '';
    busy = true;
    notifyListeners();
    final md = Directory('${dir.path}/music');
    final ad = Directory('${dir.path}/art');
    await md.create(recursive: true);
    await ad.create(recursive: true);
    var n = 0;
    for (final f in r.files) {
      if (f.path == null) continue;
      try {
        final id = '${DateTime.now().microsecondsSinceEpoch}$n';
        final ext = f.name.contains('.') ? f.name.substring(f.name.lastIndexOf('.')) : '.mp3';
        final dest = File('${md.path}/$id$ext');
        await File(f.path!).copy(dest.path);

        var title = f.name.replaceAll(RegExp(r'\.[^.]+$'), '');
        var artist = 'Artis tidak diketahui';
        var album = 'Tanpa album';
        var year = 0, no = 0, ms = 0;
        List<int>? pic;
        try {
          final m = amr.readMetadata(dest, getImage: true);
          if ((m.title ?? '').trim().isNotEmpty) title = m.title!.trim();
          if ((m.artist ?? '').trim().isNotEmpty) artist = m.artist!.trim();
          if ((m.album ?? '').trim().isNotEmpty) album = m.album!.trim();
          year = m.year?.year ?? 0;
          no = m.trackNumber ?? 0;
          ms = m.duration?.inMilliseconds ?? 0;
          if (m.pictures.isNotEmpty) pic = m.pictures.first.bytes;
        } catch (_) {}

        final aid = '${album.toLowerCase()}|${artist.toLowerCase()}';
        var a = albums[aid];
        if (a == null) {
          a = AlbumInfo(id: aid, title: album, artist: artist, year: year);
          albums[aid] = a;
        }
        if (a.year == 0 && year != 0) a.year = year;
        if (a.art == null && pic != null) {
          final af = File('${ad.path}/${DateTime.now().microsecondsSinceEpoch}.jpg');
          await af.writeAsBytes(pic);
          a.art = af.path;
        }
        tracks.add(Track(id: id, path: dest.path, title: title, artist: artist, albumId: aid, no: no, ms: ms));
        n++;
      } catch (_) {}
    }
    await save();
    busy = false;
    notifyListeners();
    return n == 0 ? 'Tidak ada lagu yang berhasil ditambahkan.' : '$n lagu ditambahkan.';
  }

  Future<void> deleteTrack(Track t) async {
    if (current?.id == t.id) {
      await player.stop();
      queue = [];
      index = 0;
    }
    try {
      await File(t.path).delete();
    } catch (_) {}
    tracks.removeWhere((x) => x.id == t.id);
    if (!tracks.any((x) => x.albumId == t.albumId)) albums.remove(t.albumId);
    await save();
    notifyListeners();
  }

  Future<void> editTrack(Track t,
      {required String title, required String artist, required String album, required int no}) async {
    t.title = title.trim().isEmpty ? t.title : title.trim();
    t.artist = artist.trim().isEmpty ? t.artist : artist.trim();
    t.no = no;
    final old = albums[t.albumId];
    final newTitle = album.trim();
    if (old != null && newTitle.isNotEmpty && newTitle.toLowerCase() != old.title.toLowerCase()) {
      AlbumInfo? target;
      for (final a in albums.values) {
        if (a.id != old.id && a.title.toLowerCase() == newTitle.toLowerCase()) {
          target = a;
          break;
        }
      }
      final oldCount = tracks.where((x) => x.albumId == old.id).length;
      if (target != null) {
        t.albumId = target.id;
        if (oldCount <= 1) albums.remove(old.id);
      } else if (oldCount <= 1) {
        old.title = newTitle;
      } else {
        var id = '${newTitle.toLowerCase()}|${t.artist.toLowerCase()}';
        if (albums.containsKey(id)) id = '$id|${DateTime.now().microsecondsSinceEpoch}';
        albums[id] = AlbumInfo(id: id, title: newTitle, artist: t.artist);
        t.albumId = id;
      }
    }
    await save();
    notifyListeners();
  }

  Future<void> saveAlbum() async {
    await save();
    _accents.clear();
    _updateAccent();
    notifyListeners();
  }

  Future<void> pickAlbumArt(AlbumInfo a) async {
    final r = await FilePicker.platform.pickFiles(type: FileType.image);
    if (r == null || r.files.single.path == null) return;
    final ad = Directory('${dir.path}/art');
    await ad.create(recursive: true);
    final f = await File(r.files.single.path!)
        .copy('${ad.path}/${DateTime.now().microsecondsSinceEpoch}.jpg');
    a.art = f.path;
    await saveAlbum();
  }

  Future<void> pickBackground() async {
    final r = await FilePicker.platform.pickFiles(type: FileType.image);
    if (r == null || r.files.single.path == null) return;
    final f = await File(r.files.single.path!)
        .copy('${dir.path}/bg_${DateTime.now().millisecondsSinceEpoch}.jpg');
    bgPath = f.path;
    bgX = 0.0;
    bgY = 0.0;
    await prefs.setString('bg', f.path);
    await prefs.setDouble('bgX', bgX);
    await prefs.setDouble('bgY', bgY);
    notifyListeners();
  }

  Future<void> clearBackground() async {
    bgPath = null;
    await prefs.remove('bg');
    notifyListeners();
  }

  Future<void> setOpacity(double v) async {
    bgOpacity = v.clamp(0.02, 0.5);
    await prefs.setDouble('bgOpacity', bgOpacity);
    notifyListeners();
  }

  Future<void> setBackgroundPosition({double? x, double? y}) async {
    if (x != null) bgX = x.clamp(-1.0, 1.0);
    if (y != null) bgY = y.clamp(-1.0, 1.0);
    await prefs.setDouble('bgX', bgX);
    await prefs.setDouble('bgY', bgY);
    notifyListeners();
  }

  Future<void> resetBackgroundPosition() => setBackgroundPosition(x: 0, y: 0);

  Future<void> setSongGridView(bool value) async {
    songGridView = value;
    await prefs.setBool('songGridView', value);
    notifyListeners();
  }

  Future<void> setLibraryTitle(String value) async {
    libraryTitle = value.trim().isEmpty ? 'Song List' : value.trim();
    await prefs.setString('libraryTitle', libraryTitle);
    notifyListeners();
  }

  /// Ambil tahun, label, personel (dan artwork bila kosong) dari MusicBrainz.
  Future<String> fetchOnline(AlbumInfo a) async {
    const h = {'User-Agent': 'LokalMusik/1.0 (personal use)', 'Accept': 'application/json'};
    String clean(String s) => s.replaceAll('"', ' ');
    try {
      var q = 'release:"${clean(a.title)}"';
      if (a.artist != 'Artis tidak diketahui') q += ' AND artist:"${clean(a.artist)}"';
      final r1 = await http
          .get(Uri.https('musicbrainz.org', '/ws/2/release/', {'query': q, 'fmt': 'json', 'limit': '1'}), headers: h)
          .timeout(const Duration(seconds: 20));
      if (r1.statusCode != 200) return 'MusicBrainz menolak permintaan (kode ${r1.statusCode}). Coba lagi nanti.';
      final rel = (jsonDecode(r1.body)['releases'] as List?) ?? [];
      if (rel.isEmpty) return 'Album tidak ditemukan di internet. Isi manual lewat Edit.';
      final id = rel.first['id'] as String;

      await Future.delayed(const Duration(milliseconds: 1100));
      final r2 = await http
          .get(
              Uri.https('musicbrainz.org', '/ws/2/release/$id',
                  {'inc': 'artist-rels labels recordings recording-level-rels', 'fmt': 'json'}),
              headers: h)
          .timeout(const Duration(seconds: 25));
      if (r2.statusCode != 200) return 'Gagal mengambil detail album (kode ${r2.statusCode}).';
      final d = jsonDecode(r2.body) as Map<String, dynamic>;

      final people = <String, Set<String>>{};
      void addRels(List? rels) {
        for (final x in rels ?? []) {
          final art = x['artist'];
          if (art == null) continue;
          final name = art['name'] as String;
          final attrs = ((x['attributes'] as List?) ?? []).map((e) => e.toString()).toList();
          final role = [(x['type'] ?? '').toString(), ...attrs].where((e) => e.isNotEmpty).join(' - ');
          if (role.isNotEmpty) people.putIfAbsent(name, () => {}).add(role);
        }
      }

      addRels(d['relations'] as List?);
      for (final m in (d['media'] as List? ?? [])) {
        for (final t in (m['tracks'] as List? ?? [])) {
          addRels(t['recording']?['relations'] as List?);
        }
      }

      final lines = people.entries
          .take(24)
          .map((e) => '${e.key} — ${e.value.take(3).join(', ')}')
          .toList();
      if (lines.isNotEmpty) a.personnel = lines;

      final li = d['label-info'] as List?;
      if (li != null && li.isNotEmpty) {
        final ln = li.first['label']?['name'];
        if (ln != null) a.label = ln.toString();
      }
      final date = d['date'] as String?;
      if (date != null && date.length >= 4) {
        final y = int.tryParse(date.substring(0, 4));
        if (y != null) a.year = y;
      }

      var gotArt = false;
      if (a.art == null) {
        try {
          final c = await http
              .get(Uri.parse('https://coverartarchive.org/release/$id/front-500'), headers: h)
              .timeout(const Duration(seconds: 25));
          if (c.statusCode == 200) {
            final ad = Directory('${dir.path}/art');
            await ad.create(recursive: true);
            final f = File('${ad.path}/${DateTime.now().microsecondsSinceEpoch}.jpg');
            await f.writeAsBytes(c.bodyBytes);
            a.art = f.path;
            gotArt = true;
          }
        } catch (_) {}
      }

      await saveAlbum();
      final parts = <String>[
        if (lines.isNotEmpty) '${lines.length} personel' else 'personel tidak tersedia',
        if (gotArt) 'artwork',
        if (a.year > 0) 'tahun ${a.year}',
      ];
      return 'Terisi: ${parts.join(', ')}.';
    } catch (e) {
      return 'Gagal terhubung ke internet.';
    }
  }
}

final Store store = Store();

// ───────────────────────── Main ─────────────────────────

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  FlutterError.onError = (details) {
    logDiag('FlutterError: ${details.exceptionAsString()}');
    FlutterError.presentError(details);
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    logDiag('Error: $error');
    return true;
  };
  try {
    await JustAudioBackground.init(
      androidNotificationChannelId: 'com.lokal.musik.channel.audio',
      androidNotificationChannelName: 'Pemutar musik',
      androidNotificationOngoing: true,
    );
    logDiag('JustAudioBackground.init OK');
  } catch (e) {
    logDiag('JustAudioBackground.init GAGAL: $e');
  }
  await store.init();
  logDiag('store.init OK, ${store.tracks.length} lagu');
  SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
    statusBarColor: Colors.transparent,
    statusBarIconBrightness: Brightness.light,
    systemNavigationBarColor: kBase,
    systemNavigationBarIconBrightness: Brightness.light,
  ));
  runApp(const MusicApp());
}

class MusicApp extends StatelessWidget {
  const MusicApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Musik',
      theme: ThemeData(
        brightness: Brightness.dark,
        useMaterial3: true,
        scaffoldBackgroundColor: kBase,
        colorScheme: const ColorScheme.dark(primary: kText),
        textTheme: GoogleFonts.interTextTheme(ThemeData.dark().textTheme),
      ),
      home: const LibraryPage(),
    );
  }
}

// ───────────────────────── Komponen umum ─────────────────────────

class Backdrop extends StatelessWidget {
  const Backdrop({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        return Stack(
          fit: StackFit.expand,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 800),
              curve: Curves.easeOut,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [store.tint, kBase],
                  stops: const [0.0, 0.75],
                ),
              ),
            ),
            if (store.bgPath != null && File(store.bgPath!).existsSync())
              Opacity(
                opacity: store.bgOpacity,
                child: Image.file(
                  File(store.bgPath!),
                  fit: BoxFit.cover,
                  alignment: Alignment(store.bgX, store.bgY),
                ),
              ),
            child,
          ],
        );
      },
    );
  }
}

class Art extends StatelessWidget {
  const Art({super.key, this.path, required this.size, this.radius = 8, this.cache});
  final String? path;
  final double size, radius;
  final int? cache;

  @override
  Widget build(BuildContext context) {
    final ok = path != null && File(path!).existsSync();
    return ClipRRect(
      borderRadius: BorderRadius.circular(radius),
      child: SizedBox(
        width: size,
        height: size,
        child: ok
            ? Image.file(File(path!), fit: BoxFit.cover, cacheWidth: cache, gaplessPlayback: true)
            : Container(
                color: const Color(0xFF26262B),
                child: Icon(Icons.music_note_rounded, size: size * 0.4, color: Colors.white24),
              ),
      ),
    );
  }
}

class SectionLabel extends StatelessWidget {
  const SectionLabel(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 36, 28, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(text, style: sans(11, w: FontWeight.w600, c: muted(0.5), ls: 2.4)),
          const SizedBox(height: 10),
          Container(height: 1, color: Colors.white12),
        ],
      ),
    );
  }
}

// ───────────────────────── Library ─────────────────────────

class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  int tab = 0;
  bool searching = false;
  String searchQuery = '';
  final TextEditingController searchController = TextEditingController();

  @override
  void dispose() {
    searchController.dispose();
    super.dispose();
  }

  Widget _tab(String t, int i) {
    final on = tab == i;
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() => tab = i),
      child: Padding(
        padding: const EdgeInsets.only(right: 26, top: 18, bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(t, style: sans(12, w: FontWeight.w600, ls: 2, c: on ? kText : muted(0.4))),
            const SizedBox(height: 6),
            AnimatedContainer(
              duration: const Duration(milliseconds: 300),
              height: 2,
              width: on ? 20 : 0,
              color: store.light,
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Backdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              return Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 20, 12, 0),
                    child: Row(
                      children: [
                        Expanded(child: Text(store.libraryTitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: serif(42))),
                        if (tab == 0)
                          IconButton(
                            tooltip: 'Cari lagu',
                            icon: Icon(searching ? Icons.close_rounded : Icons.search_rounded),
                            onPressed: () {
                              setState(() {
                                searching = !searching;
                                searchQuery = '';
                                searchController.clear();
                              });
                            },
                          ),
                        IconButton(
                          tooltip: 'Tambah lagu',
                          icon: const Icon(Icons.add_rounded),
                          onPressed: () async {
                            final m = await store.importFiles();
                            if (m.isNotEmpty && context.mounted) {
                              ScaffoldMessenger.of(context)
                                  .showSnackBar(SnackBar(content: Text(m)));
                            }
                          },
                        ),
                        IconButton(
                          tooltip: 'Pengaturan',
                          icon: const Icon(Icons.tune_rounded),
                          onPressed: () => Navigator.push(context, softRoute(const SettingsPage())),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Row(children: [_tab('LAGU', 0), _tab('ALBUM', 1)]),
                  ),
                  if (tab == 0 && searching)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 8, 24, 4),
                      child: TextField(
                        controller: searchController,
                        autofocus: true,
                        onChanged: (v) => setState(() => searchQuery = v.trim().toLowerCase()),
                        style: sans(14),
                        decoration: InputDecoration(
                          hintText: 'Cari judul lagu atau artis...',
                          hintStyle: sans(13, c: muted(0.4)),
                          prefixIcon: const Icon(Icons.search_rounded, size: 20),
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.06),
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                          contentPadding: const EdgeInsets.symmetric(vertical: 10),
                        ),
                      ),
                    ),
                  if (tab == 0)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(24, 4, 16, 0),
                      child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                        IconButton(tooltip: 'Tampilan daftar', visualDensity: VisualDensity.compact,
                          onPressed: () => store.setSongGridView(false),
                          icon: Icon(Icons.view_list_rounded, color: !store.songGridView ? store.light : muted(0.45))),
                        IconButton(tooltip: 'Tampilan kotak', visualDensity: VisualDensity.compact,
                          onPressed: () => store.setSongGridView(true),
                          icon: Icon(Icons.grid_view_rounded, color: store.songGridView ? store.light : muted(0.45))),
                      ]),
                    ),
                  if (store.busy)
                    LinearProgressIndicator(
                        minHeight: 2, color: store.light, backgroundColor: Colors.transparent),
                  Expanded(
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 300),
                      child: tab == 0
                        ? SongList(key: ValueKey(store.songGridView), query: searchQuery, grid: store.songGridView)
                        : const AlbumGrid(key: ValueKey(1)),
                    ),
                  ),
                  if (store.current != null) const MiniPlayer(),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class SongList extends StatelessWidget {
  const SongList({super.key, this.query = '', this.grid = false});
  final String query;
  final bool grid;

  @override
  Widget build(BuildContext context) {
    final ts = store.sortedTracks.where((t) =>
      t.title.toLowerCase().contains(query) || t.artist.toLowerCase().contains(query)).toList();
    if (ts.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(40),
          child: Text(query.isEmpty ? 'Belum ada lagu.\nTekan + untuk menambah.' : 'Lagu tidak ditemukan.',
              textAlign: TextAlign.center, style: serif(24, w: FontWeight.w500, c: muted(0.5))),
        ),
      );
    }
    if (grid) {
      return GridView.builder(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2, crossAxisSpacing: 16, mainAxisSpacing: 18, childAspectRatio: 0.78),
        itemCount: ts.length,
        itemBuilder: (context, i) {
          final t = ts[i];
          final playing = store.current?.id == t.id;
          return GestureDetector(
            onTap: () => store.playQueue(ts, i),
            onLongPress: () => trackMenu(context, t),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: LayoutBuilder(builder: (context, constraints) => Art(path: store.artOf(t), size: constraints.maxWidth, radius: 8, cache: 400))),
              const SizedBox(height: 8),
              Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(14, w: FontWeight.w600, c: playing ? store.light : kText)),
              Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(12, c: muted(0.5))),
            ]),
          );
        },
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 12),
      itemCount: ts.length,
      itemBuilder: (context, i) {
        final t = ts[i];
        final playing = store.current?.id == t.id;
        return ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 2),
          leading: Art(path: store.artOf(t), size: 48, radius: 6, cache: 150),
          title: Text(t.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: sans(15, w: FontWeight.w500, c: playing ? store.light : kText)),
          subtitle: Text(t.artist,
              maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(13, c: muted(0.5))),
          onTap: () => store.playQueue(ts, i),
          onLongPress: () => trackMenu(context, t),
        );
      },
    );
  }
}

class AlbumGrid extends StatelessWidget {
  const AlbumGrid({super.key});

  @override
  Widget build(BuildContext context) {
    final al = store.sortedAlbums;
    if (al.isEmpty) {
      return Center(
        child: Text('Belum ada album.', style: serif(24, w: FontWeight.w500, c: muted(0.5))),
      );
    }
    return LayoutBuilder(builder: (context, box) {
      final side = (box.maxWidth - 24 * 2 - 18) / 2;
      return GridView.builder(
        padding: const EdgeInsets.fromLTRB(24, 12, 24, 12),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          crossAxisSpacing: 18,
          mainAxisSpacing: 22,
          childAspectRatio: side / (side + 54),
        ),
        itemCount: al.length,
        itemBuilder: (context, i) {
          final a = al[i];
          return GestureDetector(
            onTap: () => Navigator.push(context, softRoute(AlbumPage(albumId: a.id))),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Hero(tag: 'album-${a.id}', child: Art(path: a.art, size: side, radius: 6, cache: 400)),
                const SizedBox(height: 10),
                Text(a.title,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(14, w: FontWeight.w500)),
                Text(a.artist,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(12, c: muted(0.5))),
              ],
            ),
          );
        },
      );
    });
  }
}

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(listenable: store, builder: (context, _) => _MiniPlayerBody());
  }
}

class _MiniPlayerBody extends StatelessWidget {
  _MiniPlayerBody();

  @override
  Widget build(BuildContext context) {
    final t = store.current;
    if (t == null) return const SizedBox.shrink();
    return GestureDetector(
      onTap: () => Navigator.push(context, softRoute(const NowPlayingPage())),
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.08),
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            StreamBuilder<Duration?>(stream: store.player.durationStream, builder: (context, ds) {
              final total = ds.data?.inMilliseconds ?? 0;
              return StreamBuilder<Duration>(stream: store.player.positionStream, builder: (context, ps) {
                final current = ps.data?.inMilliseconds ?? 0;
                final progress = total <= 0 ? 0.0 : (current / total).clamp(0.0, 1.0);
                return ClipRRect(borderRadius: BorderRadius.circular(4), child: LinearProgressIndicator(
                  value: progress, minHeight: 2, backgroundColor: Colors.white12, valueColor: AlwaysStoppedAnimation<Color>(store.light)));
              });
            }),
            const SizedBox(height: 6),
            Row(
          children: [
            Art(path: store.artOf(t), size: 44, radius: 8, cache: 150),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(14, w: FontWeight.w500)),
                  Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: sans(12, c: muted(0.5))),
                ],
              ),
            ),
            StreamBuilder<bool>(
              stream: store.player.playingStream,
              builder: (context, snap) {
                final playing = snap.data ?? false;
                return IconButton(
                  icon: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 30),
                  onPressed: () => playing ? store.player.pause() : store.player.play(),
                );
              },
            ),
            IconButton(
              icon: const Icon(Icons.skip_next_rounded, size: 28),
              onPressed: () => store.player.seekToNext(),
            ),
          ],
            ),
          ],
        ),
      ),
    );
  }
}

// ───────────────────────── Now Playing ─────────────────────────

class NowPlayingPage extends StatelessWidget {
  const NowPlayingPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Backdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              final t = store.current;
              if (t == null) {
                return Center(child: Text('Tidak ada lagu', style: serif(26, c: muted(0.5))));
              }
              return LayoutBuilder(builder: (context, box) {
                final side = math.min(box.maxWidth - 56, box.maxHeight * 0.42);
                return Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                      child: Row(
                        children: [
                          IconButton(
                            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 30),
                            onPressed: () => Navigator.pop(context),
                          ),
                          Expanded(
                            child: Text('SEDANG DIPUTAR',
                                textAlign: TextAlign.center,
                                style: sans(11, w: FontWeight.w600, c: muted(0.5), ls: 2.4)),
                          ),
                          IconButton(
                            tooltip: 'Lihat album',
                            icon: const Icon(Icons.album_outlined),
                            onPressed: () =>
                                Navigator.push(context, softRoute(AlbumPage(albumId: t.albumId))),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: Hero(
                          tag: 'np-art',
                          child: Container(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(14),
                              boxShadow: [
                                BoxShadow(
                                  color: store.accent.withValues(alpha: 0.35),
                                  blurRadius: 60,
                                  offset: const Offset(0, 24),
                                ),
                              ],
                            ),
                            child: AnimatedSwitcher(
                              duration: const Duration(milliseconds: 500),
                              child: Art(
                                key: ValueKey(t.id),
                                path: store.artOf(t),
                                size: side,
                                radius: 14,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(28, 12, 28, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(t.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: serif(32)),
                          const SizedBox(height: 6),
                          Text(t.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: sans(15, c: muted(0.6))),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    const SeekBar(),
                    const SizedBox(height: 4),
                    const Controls(),
                    const SizedBox(height: 24),
                  ],
                );
              });
            },
          ),
        ),
      ),
    );
  }
}

class SeekBar extends StatefulWidget {
  const SeekBar({super.key});

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? drag;

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Duration?>(
      stream: store.player.durationStream,
      builder: (context, ds) {
        final dur = ds.data ?? Duration.zero;
        return StreamBuilder<Duration>(
          stream: store.player.positionStream,
          builder: (context, ps) {
            final pos = ps.data ?? Duration.zero;
            final max = dur.inMilliseconds.toDouble();
            final hi = max <= 0 ? 1.0 : max;
            final val = math.min(math.max(drag ?? pos.inMilliseconds.toDouble(), 0.0), hi);
            return Column(
              children: [
                SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 2,
                    thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
                    overlayShape: SliderComponentShape.noOverlay,
                    activeTrackColor: store.light,
                    inactiveTrackColor: Colors.white24,
                    thumbColor: store.light,
                  ),
                  child: Slider(
                    min: 0,
                    max: hi,
                    value: val,
                    onChanged: max <= 0 ? null : (v) => setState(() => drag = v),
                    onChangeEnd: (v) {
                      store.player.seek(Duration(milliseconds: v.toInt()));
                      setState(() => drag = null);
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 28),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(fmtMs(val.toInt()), style: sans(12, c: muted(0.5))),
                      Text(fmt(dur), style: sans(12, c: muted(0.5))),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class Controls extends StatelessWidget {
  const Controls({super.key});

  @override
  Widget build(BuildContext context) {
    final p = store.player;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        StreamBuilder<bool>(
          stream: p.shuffleModeEnabledStream,
          builder: (context, s) {
            final on = s.data ?? false;
            return IconButton(
              icon: Icon(Icons.shuffle_rounded, color: on ? store.light : muted(0.4)),
              onPressed: () => p.setShuffleModeEnabled(!on),
            );
          },
        ),
        IconButton(
          iconSize: 38,
          icon: const Icon(Icons.skip_previous_rounded),
          onPressed: () => p.seekToPrevious(),
        ),
        StreamBuilder<bool>(
          stream: p.playingStream,
          builder: (context, s) {
            final playing = s.data ?? false;
            return GestureDetector(
              onTap: () => playing ? p.pause() : p.play(),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 500),
                width: 68,
                height: 68,
                decoration: BoxDecoration(color: store.light, shape: BoxShape.circle),
                child: Icon(playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 38, color: kBase),
              ),
            );
          },
        ),
        IconButton(
          iconSize: 38,
          icon: const Icon(Icons.skip_next_rounded),
          onPressed: () => p.seekToNext(),
        ),
        StreamBuilder<LoopMode>(
          stream: p.loopModeStream,
          builder: (context, s) {
            final m = s.data ?? LoopMode.off;
            return IconButton(
              icon: Icon(m == LoopMode.one ? Icons.repeat_one_rounded : Icons.repeat_rounded,
                  color: m == LoopMode.off ? muted(0.4) : store.light),
              onPressed: () => p.setLoopMode(
                  m == LoopMode.off ? LoopMode.all : (m == LoopMode.all ? LoopMode.one : LoopMode.off)),
            );
          },
        ),
      ],
    );
  }
}

// ───────────────────────── Album Experience ─────────────────────────

class AlbumPage extends StatefulWidget {
  const AlbumPage({super.key, required this.albumId});
  final String albumId;

  @override
  State<AlbumPage> createState() => _AlbumPageState();
}

class _AlbumPageState extends State<AlbumPage> {
  bool loading = false;

  Future<void> _fetch(AlbumInfo a) async {
    setState(() => loading = true);
    final m = await store.fetchOnline(a);
    if (!mounted) return;
    setState(() => loading = false);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  @override
  Widget build(BuildContext context) {
    return Backdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              final a = store.albums[widget.albumId];
              if (a == null) {
                return Center(
                  child: TextButton(onPressed: () => Navigator.pop(context), child: const Text('Kembali')),
                );
              }
              final ts = store.albumTracks(a.id);
              final totalMs = ts.fold<int>(0, (s, t) => s + t.ms);
              final side = math.min(MediaQuery.of(context).size.width - 80, 360.0);
              final meta = [
                if (a.year > 0) '${a.year}',
                '${ts.length} lagu',
                if (totalMs > 0) '${(totalMs / 60000).round()} menit',
              ].join('  ·  ');

              return Column(
                children: [
                  Expanded(
                    child: ListView(
                      padding: EdgeInsets.zero,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                          child: Row(
                            children: [
                              IconButton(
                                icon: const Icon(Icons.arrow_back_rounded),
                                onPressed: () => Navigator.pop(context),
                              ),
                              const Spacer(),
                              IconButton(
                                tooltip: 'Edit album',
                                icon: const Icon(Icons.edit_outlined),
                                onPressed: () => editAlbum(context, a),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 8),
                        Center(
                          child: Hero(
                            tag: 'album-${a.id}',
                            child: Container(
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(6),
                                boxShadow: [
                                  BoxShadow(
                                    color: store.accent.withValues(alpha: 0.35),
                                    blurRadius: 50,
                                    offset: const Offset(0, 22),
                                  ),
                                ],
                              ),
                              child: Art(path: a.art, size: side, radius: 6),
                            ),
                          ),
                        ),
                        const SizedBox(height: 32),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 28),
                          child: Column(
                            children: [
                              Text(a.title, textAlign: TextAlign.center, style: serif(36)),
                              const SizedBox(height: 8),
                              Text(a.artist, style: sans(15, c: muted(0.65))),
                              const SizedBox(height: 8),
                              Text(meta, style: sans(12, c: muted(0.45), ls: 1.2)),
                            ],
                          ),
                        ),
                        const SizedBox(height: 22),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            FilledButton.icon(
                              style: FilledButton.styleFrom(
                                backgroundColor: store.light,
                                foregroundColor: kBase,
                                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
                              ),
                              icon: const Icon(Icons.play_arrow_rounded),
                              label: Text('Putar album', style: sans(14, w: FontWeight.w600, c: kBase)),
                              onPressed: () => store.playQueue(ts, 0),
                            ),
                            const SizedBox(width: 12),
                            OutlinedButton.icon(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: kText,
                                side: const BorderSide(color: Colors.white24),
                                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                              ),
                              icon: loading
                                  ? const SizedBox(
                                      width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                  : const Icon(Icons.cloud_download_outlined, size: 18),
                              label: Text('Info online', style: sans(14)),
                              onPressed: loading ? null : () => _fetch(a),
                            ),
                          ],
                        ),
                        const SectionLabel('TRACKLIST'),
                        for (var i = 0; i < ts.length; i++)
                          InkWell(
                            onTap: () => store.playQueue(ts, i),
                            onLongPress: () => trackMenu(context, ts[i]),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 11),
                              child: Row(
                                children: [
                                  SizedBox(
                                    width: 34,
                                    child: Text((i + 1).toString().padLeft(2, '0'),
                                        style: serif(18, c: store.current?.id == ts[i].id ? store.light : muted(0.45))),
                                  ),
                                  Expanded(
                                    child: Text(ts[i].title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: sans(15,
                                            w: FontWeight.w500,
                                            c: store.current?.id == ts[i].id ? store.light : kText)),
                                  ),
                                  if (ts[i].ms > 0)
                                    Text(fmtMs(ts[i].ms), style: sans(12, c: muted(0.45))),
                                ],
                              ),
                            ),
                          ),
                        const SectionLabel('PERSONEL'),
                        if (a.personnel.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 28),
                            child: Text(
                              'Belum ada data personel. Tekan "Info online" atau isi manual lewat Edit.',
                              style: sans(13, c: muted(0.45)),
                            ),
                          )
                        else
                          for (final line in a.personnel)
                            Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 6),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    flex: 5,
                                    child: Text(line.split(' — ').first, style: sans(14, w: FontWeight.w500)),
                                  ),
                                  Expanded(
                                    flex: 5,
                                    child: Text(
                                      line.contains(' — ') ? line.split(' — ').sublist(1).join(' — ') : '',
                                      textAlign: TextAlign.right,
                                      style: sans(13, c: muted(0.5)),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        const SizedBox(height: 36),
                        Center(
                          child: Text(
                            [if (a.year > 0) '℗ ${a.year}', if (a.label.isNotEmpty) a.label].join('  ·  '),
                            style: sans(11, c: muted(0.35), ls: 1.2),
                          ),
                        ),
                        const SizedBox(height: 40),
                      ],
                    ),
                  ),
                  if (store.current != null) const MiniPlayer(),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

Future<void> editAlbum(BuildContext context, AlbumInfo a) async {
  final title = TextEditingController(text: a.title);
  final artist = TextEditingController(text: a.artist);
  final year = TextEditingController(text: a.year > 0 ? '${a.year}' : '');
  final label = TextEditingController(text: a.label);
  final pers = TextEditingController(text: a.personnel.join('\n'));

  Widget field(TextEditingController c, String l, {int lines = 1, TextInputType? type}) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: TextField(
          controller: c,
          maxLines: lines,
          minLines: 1,
          keyboardType: type,
          style: sans(15),
          decoration: InputDecoration(
            labelText: l,
            labelStyle: sans(13, c: muted(0.5)),
            enabledBorder: const UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
            focusedBorder: const UnderlineInputBorder(borderSide: BorderSide(color: Colors.white54)),
          ),
        ),
      );

  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF1A1A1E),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (c) => Padding(
      padding: EdgeInsets.fromLTRB(24, 22, 24, MediaQuery.of(c).viewInsets.bottom + 20),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Edit album', style: serif(28)),
            field(title, 'Judul'),
            field(artist, 'Artis'),
            Row(children: [
              Expanded(child: field(year, 'Tahun', type: TextInputType.number)),
              const SizedBox(width: 16),
              Expanded(flex: 2, child: field(label, 'Label')),
            ]),
            field(pers, 'Personel (satu baris satu orang, contoh: Nama — vokal)', lines: 6),
            const SizedBox(height: 10),
            TextButton.icon(
              icon: const Icon(Icons.image_outlined, size: 18),
              label: const Text('Ganti artwork'),
              onPressed: () => store.pickAlbumArt(a),
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: store.light,
                  foregroundColor: kBase,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: () {
                  a.title = title.text.trim().isEmpty ? a.title : title.text.trim();
                  a.artist = artist.text.trim().isEmpty ? a.artist : artist.text.trim();
                  a.year = int.tryParse(year.text.trim()) ?? 0;
                  a.label = label.text.trim();
                  a.personnel =
                      pers.text.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList();
                  store.saveAlbum();
                  Navigator.pop(c);
                },
                child: Text('Simpan', style: sans(15, w: FontWeight.w600, c: kBase)),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

// ───────────────────────── Pengaturan ─────────────────────────

Widget editField(TextEditingController c, String l, {int lines = 1, TextInputType? type}) => Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TextField(
        controller: c,
        maxLines: lines,
        minLines: 1,
        keyboardType: type,
        style: sans(15),
        decoration: InputDecoration(
          labelText: l,
          labelStyle: sans(13, c: muted(0.5)),
          enabledBorder: const UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
          focusedBorder: const UnderlineInputBorder(borderSide: BorderSide(color: Colors.white54)),
        ),
      ),
    );

Future<void> trackMenu(BuildContext context, Track t) async {
  await showModalBottomSheet(
    context: context,
    backgroundColor: const Color(0xFF1A1A1E),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (c) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 8),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: serif(24)),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text('Edit lagu', style: sans(15)),
            onTap: () {
              Navigator.pop(c);
              editTrackSheet(context, t);
            },
          ),
          ListTile(
            leading: const Icon(Icons.delete_outline_rounded),
            title: Text('Hapus lagu', style: sans(15)),
            onTap: () async {
              Navigator.pop(c);
              final ok = await showDialog<bool>(
                context: context,
                builder: (d) => AlertDialog(
                  backgroundColor: const Color(0xFF1A1A1E),
                  title: Text('Hapus lagu?', style: serif(24)),
                  content: Text('"${t.title}" dihapus dari pustaka dan penyimpanan aplikasi.',
                      style: sans(14, c: muted(0.7))),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Batal')),
                    TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('Hapus')),
                  ],
                ),
              );
              if (ok == true) store.deleteTrack(t);
            },
          ),
        ],
      ),
    ),
  );
}

Future<void> editTrackSheet(BuildContext context, Track t) async {
  final title = TextEditingController(text: t.title);
  final artist = TextEditingController(text: t.artist);
  final album = TextEditingController(text: store.albumOf(t)?.title ?? '');
  final no = TextEditingController(text: t.no > 0 ? '${t.no}' : '');
  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    backgroundColor: const Color(0xFF1A1A1E),
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (c) => Padding(
      padding: EdgeInsets.fromLTRB(24, 22, 24, MediaQuery.of(c).viewInsets.bottom + 20),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Edit lagu', style: serif(28)),
            editField(title, 'Judul lagu'),
            editField(artist, 'Penyanyi / band'),
            editField(album, 'Album'),
            editField(no, 'Nomor track', type: TextInputType.number),
            const SizedBox(height: 10),
            TextButton.icon(
              icon: const Icon(Icons.image_outlined, size: 18),
              label: const Text('Ganti artwork album'),
              onPressed: () {
                final a = store.albumOf(t);
                if (a != null) store.pickAlbumArt(a);
              },
            ),
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: store.light,
                  foregroundColor: kBase,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                onPressed: () {
                  store.editTrack(
                    t,
                    title: title.text,
                    artist: artist.text,
                    album: album.text,
                    no: int.tryParse(no.text.trim()) ?? 0,
                  );
                  Navigator.pop(c);
                },
                child: Text('Simpan', style: sans(15, w: FontWeight.w600, c: kBase)),
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Backdrop(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: SafeArea(
          child: ListenableBuilder(
            listenable: store,
            builder: (context, _) {
              return ListView(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 40),
                children: [
                  Row(children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back_rounded),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ]),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: Text('Pengaturan', style: serif(40)),
                  ),
                  const SizedBox(height: 8),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text('GAMBAR LATAR', style: sans(11, w: FontWeight.w600, c: muted(0.5), ls: 2.4)),
                  ),
                  const SizedBox(height: 14),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      children: [
                        Art(path: store.bgPath, size: 72, radius: 10, cache: 200),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Wrap(
                            spacing: 8,
                            children: [
                              OutlinedButton(
                                style: OutlinedButton.styleFrom(
                                    foregroundColor: kText, side: const BorderSide(color: Colors.white24)),
                                onPressed: store.pickBackground,
                                child: const Text('Pilih gambar'),
                              ),
                              if (store.bgPath != null)
                                TextButton(onPressed: store.clearBackground, child: const Text('Hapus')),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 22),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text('Opasitas', style: sans(14)),
                        Text('${(store.bgOpacity * 100).round()}%', style: sans(14, c: muted(0.6))),
                      ],
                    ),
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 2,
                      activeTrackColor: store.light,
                      inactiveTrackColor: Colors.white24,
                      thumbColor: store.light,
                    ),
                    child: Slider(
                      min: 0.02,
                      max: 0.5,
                      value: store.bgOpacity.clamp(0.02, 0.5),
                      onChanged: store.setOpacity,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                    child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                      Text('Posisi horizontal', style: sans(14)),
                      TextButton(onPressed: store.resetBackgroundPosition, child: const Text('Reset posisi')),
                    ]),
                  ),
                  Slider(min: -1, max: 1, value: store.bgX, onChanged: (v) => store.setBackgroundPosition(x: v)),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text('Posisi vertikal', style: sans(14)),
                  ),
                  Slider(min: -1, max: 1, value: store.bgY, onChanged: (v) => store.setBackgroundPosition(y: v)),
                  const SizedBox(height: 20),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text('JUDUL HALAMAN DEPAN', style: sans(11, w: FontWeight.w600, c: muted(0.5), ls: 2.0)),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                    child: TextFormField(
                      key: ValueKey(store.libraryTitle),
                      initialValue: store.libraryTitle,
                      maxLength: 28,
                      style: sans(14),
                      decoration: InputDecoration(
                        hintText: 'Contoh: Song List', counterStyle: sans(10, c: muted(0.4)),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onFieldSubmitted: store.setLibraryTitle,
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 20, 16, 0),
                    child: Text(
                      'Lagu yang kamu tambahkan disalin ke penyimpanan aplikasi ini. '
                      'Tekan lama sebuah lagu di daftar untuk menghapusnya.',
                      style: sans(13, c: muted(0.45)),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 32, 16, 0),
                    child: Text('DIAGNOSTIK  ·  v$kVersion',
                        style: sans(11, w: FontWeight.w600, c: muted(0.5), ls: 2.4)),
                  ),
                  ValueListenableBuilder<List<String>>(
                    valueListenable: diagLog,
                    builder: (context, lines, _) {
                      final text = lines.isEmpty ? 'Belum ada catatan.' : lines.join('\n');
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SelectableText(text, style: sans(11, c: muted(0.7))),
                            const SizedBox(height: 8),
                            TextButton.icon(
                              icon: const Icon(Icons.copy_rounded, size: 16),
                              label: const Text('Salin catatan'),
                              onPressed: () => Clipboard.setData(ClipboardData(text: text)),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
