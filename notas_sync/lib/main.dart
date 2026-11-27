import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Store.init();
  runApp(const NotasApp());
}

class NotasApp extends StatelessWidget {
  const NotasApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([Store.palette, Store.dark]),
      builder: (context, _) => MaterialApp(
        title: 'Notas',
        debugShowCheckedModeBanner: false,
        theme: ThemeData(
          colorSchemeSeed: paletteColors[Store.palette.value],
          brightness: Store.dark.value ? Brightness.dark : Brightness.light,
          useMaterial3: true,
        ),
        home: const HomePage(),
      ),
    );
  }
}

const paletteColors = <Color>[
  Color(0xFF5C6BC0), // indigo
  Color(0xFF2E9E6B), // esmeralda
  Color(0xFFE5675B), // coral
  Color(0xFF8E5FD0), // violeta
  Color(0xFFE0A030), // ambar
];

// ---------------------------------------------------------------- datos

class Note {
  final String name;
  final int mtime; // milisegundos desde epoch
  final String text; // contenido en minusculas, para buscar
  Note(this.name, this.mtime, [this.text = '']);
}

class Store {
  static late Directory dir;
  static late File _cfg;
  static String _host = '';

  static Future<void> init() async {
    final base = await getApplicationDocumentsDirectory();
    dir = Directory('${base.path}/notas');
    if (!await dir.exists()) await dir.create(recursive: true);
    // la IP se guarda en un archivo aparte, fuera de la carpeta de notas
    _cfg = File('${base.path}/config.txt');
    if (await _cfg.exists()) _host = (await _cfg.readAsString()).trim();
    _tokenFile = File('${base.path}/token.txt');
    if (await _tokenFile.exists()) {
      token = (await _tokenFile.readAsString()).trim();
    }
    _delFile = File('${base.path}/deleted.json');
    if (await _delFile.exists()) {
      try {
        final m = jsonDecode(await _delFile.readAsString())
            as Map<String, dynamic>;
        deleted = m.map((k, v) => MapEntry(k, (v as num).toInt()));
      } catch (_) {}
    }
    _themeFile = File('${base.path}/theme.txt');
    if (await _themeFile.exists()) {
      final p = (await _themeFile.readAsString()).split('|');
      final i = int.tryParse(p[0]) ?? 0;
      palette.value = (i >= 0 && i < paletteColors.length) ? i : 0;
      dark.value = p.length > 1 ? p[1] == '1' : true;
    }
  }

  static late File _themeFile;
  static final palette = ValueNotifier<int>(0);
  static final dark = ValueNotifier<bool>(true);
  static void saveTheme() {
    _themeFile.writeAsStringSync('${palette.value}|${dark.value ? 1 : 0}');
  }

  static late File _tokenFile;
  static late File _delFile;
  static String token = '';
  // notas borradas: nombre -> momento del borrado (para sincronizar borrados)
  static Map<String, int> deleted = {};

  static void setToken(String v) {
    token = v.trim();
    _tokenFile.writeAsStringSync(token);
  }

  static void _saveDeleted() {
    _delFile.writeAsStringSync(jsonEncode(deleted));
  }

  static void undelete(String name) {
    if (deleted.remove(name) != null) _saveDeleted();
  }

  static Future<void> remove(String name, {bool record = true}) async {
    final f = file(name);
    if (await f.exists()) await f.delete();
    if (record) {
      deleted[name] = DateTime.now().millisecondsSinceEpoch;
      _saveDeleted();
    }
  }

  static Future<void> rename(String from, String to) async {
    final content = await file(from).readAsString();
    undelete(to);
    await file(to).writeAsString(content, flush: true);
    await remove(from);
  }

  static String get host => _host;
  static void setHost(String v) {
    _host = v.trim();
    _cfg.writeAsStringSync(_host);
  }

  static File file(String name) => File('${dir.path}/$name');

  static Future<List<Note>> list() async {
    final out = <Note>[];
    await for (final e in dir.list()) {
      if (e is File && e.path.endsWith('.md')) {
        final stat = await e.stat();
        var text = '';
        try {
          text = (await e.readAsString()).toLowerCase();
        } catch (_) {}
        out.add(Note(
          e.path.split(Platform.pathSeparator).last,
          stat.modified.millisecondsSinceEpoch,
          text,
        ));
      }
    }
    out.sort((a, b) => b.mtime.compareTo(a.mtime));
    return out;
  }
}

// ---------------------------------------------------------- sincronizacion

class Sync {
  static const _timeout = Duration(seconds: 3);

  static Uri _u(String base, String path, [Map<String, String>? q]) =>
      Uri.parse(base).replace(path: path, queryParameters: q);

  static Map<String, String> get _h =>
      {'Content-Type': 'application/json', 'X-Token': Store.token};

  static Future<String> run() async {
    final host = Store.host
        .replaceAll(RegExp(r'^https?://'), '')
        .replaceAll(RegExp(r'/+$'), '')
        .trim();
    if (host.isEmpty) return 'Configura la IP del PC (icono de ajustes)';
    final base = host.contains(':') ? 'http://$host' : 'http://$host:8000';

    try {
      final r = await http
          .get(_u(base, '/api/files'), headers: _h)
          .timeout(_timeout);
      if (r.statusCode == 401) return 'Clave incorrecta (revisa los ajustes)';
      if (r.statusCode != 200) return 'El servidor respondio ${r.statusCode}';

      final data =
          jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
      final remote = <String, int>{
        for (final f in data['files'] as List)
          f['name'] as String: (f['mtime'] as num).toInt(),
      };
      final rdel = <String, int>{
        for (final e in (data['deleted'] as Map<String, dynamic>).entries)
          e.key: (e.value as num).toInt(),
      };
      final local = {for (final n in await Store.list()) n.name: n.mtime};
      final ldel = Map<String, int>.from(Store.deleted);

      var up = 0, down = 0, del = 0;
      final names = {...remote.keys, ...local.keys, ...rdel.keys, ...ldel.keys};
      for (final name in names) {
        final rm = remote[name], lm = local[name];
        final rd = rdel[name], ld = ldel[name];
        if (lm == null && rm == null) {
          continue; // borrada en ambos lados
        } else if (lm == null && ld != null) {
          // la borre aqui: si el PC la edito despues, gana la edicion
          if (rm! > ld + 1500) {
            await _download(base, name);
            down++;
          } else {
            await _delete(base, name, ld);
            del++;
          }
        } else if (rm == null && rd != null) {
          // la borraron en el PC: si la edite aqui despues, gana la edicion
          if (lm! > rd + 1500) {
            await _upload(base, name, lm);
            up++;
          } else {
            await Store.remove(name, record: false);
            del++;
          }
        } else if (lm == null) {
          await _download(base, name);
          down++;
        } else if (rm == null) {
          await _upload(base, name, lm);
          up++;
        } else if ((lm - rm).abs() <= 1500) {
          continue; // ya estan iguales
        } else if (lm > rm) {
          if (await _upload(base, name, lm)) {
            up++;
          } else {
            await _download(base, name);
            down++;
          }
        } else {
          await _download(base, name);
          down++;
        }
      }
      if (up == 0 && down == 0 && del == 0) return 'Todo al dia';
      return 'Sincronizado: $up subidas, $down bajadas, $del borradas';
    } on TimeoutException {
      return 'Sin respuesta de $base (timeout de 3 s)';
    } catch (e) {
      return 'No pude conectar a $base\n$e';
    }
  }

  static Future<void> _download(String base, String name) async {
    final r = await http
        .get(_u(base, '/api/file', {'name': name}), headers: _h)
        .timeout(_timeout);
    if (r.statusCode != 200) throw 'No pude bajar $name';
    final data = jsonDecode(utf8.decode(r.bodyBytes));
    Store.undelete(name);
    final f = Store.file(name);
    await f.writeAsString(data['content'] as String, flush: true);
    await f.setLastModified(
      DateTime.fromMillisecondsSinceEpoch((data['mtime'] as num).toInt()),
    );
  }

  /// Devuelve false si el servidor tenia algo mas nuevo (no sube nada).
  static Future<bool> _upload(String base, String name, int mtime) async {
    final content = await Store.file(name).readAsString();
    final r = await http
        .put(
          _u(base, '/api/file', {'name': name}),
          headers: _h,
          body: jsonEncode({'content': content, 'mtime': mtime}),
        )
        .timeout(_timeout);
    if (r.statusCode == 409) return false;
    if (r.statusCode != 200) throw 'No pude subir $name';
    return true;
  }

  static Future<void> _delete(String base, String name, int ts) async {
    final r = await http
        .delete(
          _u(base, '/api/file', {'name': name, 'ts': '$ts'}),
          headers: _h,
        )
        .timeout(_timeout);
    if (r.statusCode != 200) throw 'No pude borrar $name en el PC';
  }
}

// ------------------------------------------------------------- pantalla lista

MarkdownStyleSheet mdStyle(BuildContext context) {
  final t = Theme.of(context);
  final c = t.colorScheme;
  return MarkdownStyleSheet.fromTheme(t).copyWith(
    p: t.textTheme.bodyLarge?.copyWith(height: 1.6),
    h1: t.textTheme.headlineMedium
        ?.copyWith(color: c.primary, fontWeight: FontWeight.w700),
    h2: t.textTheme.titleLarge
        ?.copyWith(color: c.primary, fontWeight: FontWeight.w700),
    h3: t.textTheme.titleMedium
        ?.copyWith(color: c.secondary, fontWeight: FontWeight.w600),
    blockquote:
        TextStyle(color: c.onSurfaceVariant, fontStyle: FontStyle.italic),
    blockquotePadding: const EdgeInsets.all(12),
    blockquoteDecoration: BoxDecoration(
      color: c.primaryContainer.withValues(alpha: 0.25),
      border: Border(left: BorderSide(color: c.primary, width: 4)),
      borderRadius: BorderRadius.circular(4),
    ),
    code: TextStyle(
      fontFamily: 'monospace',
      backgroundColor: c.surfaceContainerHighest,
      color: c.tertiary,
    ),
    codeblockPadding: const EdgeInsets.all(12),
    codeblockDecoration: BoxDecoration(
      color: c.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(10),
    ),
    horizontalRuleDecoration: BoxDecoration(
      border: Border(top: BorderSide(color: c.outlineVariant, width: 2)),
    ),
    tableBorder: TableBorder.all(color: c.outlineVariant),
    tableHead: const TextStyle(fontWeight: FontWeight.w700),
    tableCellsPadding: const EdgeInsets.all(8),
    listBullet: TextStyle(color: c.primary),
  );
}

String fmt(int ms) {
  final d = DateTime.fromMillisecondsSinceEpoch(ms);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(d.day)}/${two(d.month)} ${two(d.hour)}:${two(d.minute)}';
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  List<Note> notes = [];
  bool syncing = false;
  bool searching = false;
  String query = '';

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _refresh();
    _sync(silent: true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _sync(silent: true);
  }

  Future<void> _refresh() async {
    final l = await Store.list();
    if (mounted) setState(() => notes = l);
  }

  Future<void> _sync({bool silent = false}) async {
    if (syncing) return;
    setState(() => syncing = true);
    final msg = await Sync.run();
    await _refresh();
    if (!mounted) return;
    setState(() => syncing = false);
    // en modo silencioso solo avisamos si hubo cambios reales
    if (!silent || msg.startsWith('Sincronizado')) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Future<void> _open(String name) async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => EditorPage(name: name)),
    );
    await _refresh();
    _sync(silent: true);
  }

  Future<void> _newNote() async {
    final c = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('Nueva nota'),
        content: TextField(
          controller: c,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'nombre'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(context, c.text),
              child: const Text('Crear')),
        ],
      ),
    );
    if (name == null) return;
    var n = name.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '');
    if (n.isEmpty || n.startsWith('.')) return;
    if (!n.endsWith('.md')) n += '.md';
    Store.undelete(n);
    final f = Store.file(n);
    if (!await f.exists()) await f.writeAsString('');
    if (mounted) _open(n);
  }

  void _themeSheet() {
    showModalBottomSheet(
      context: context,
      builder: (_) => ListenableBuilder(
        listenable: Listenable.merge([Store.palette, Store.dark]),
        builder: (context, _) => Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Tema', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 16),
              Wrap(
                spacing: 14,
                children: [
                  for (var i = 0; i < paletteColors.length; i++)
                    GestureDetector(
                      onTap: () {
                        Store.palette.value = i;
                        Store.saveTheme();
                      },
                      child: CircleAvatar(
                        radius: 22,
                        backgroundColor: paletteColors[i],
                        child: Store.palette.value == i
                            ? const Icon(Icons.check, color: Colors.white)
                            : null,
                      ),
                    ),
                ],
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Modo oscuro'),
                value: Store.dark.value,
                onChanged: (v) {
                  Store.dark.value = v;
                  Store.saveTheme();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _settings() async {
    final ip = TextEditingController(text: Store.host);
    final key = TextEditingController(text: Store.token);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Conexion al PC'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: ip,
              keyboardType: TextInputType.url,
              decoration: const InputDecoration(
                labelText: 'IP del PC',
                hintText: '192.168.1.15',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: key,
              decoration: const InputDecoration(
                labelText: 'Clave',
                helperText: 'La que muestra el programa del PC',
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Guardar')),
        ],
      ),
    );
    if (ok == true) {
      Store.setHost(ip.text);
      Store.setToken(key.text);
      _sync();
    }
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _menu(Note n) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: const Text('Renombrar'),
              onTap: () => Navigator.pop(ctx, 'rename'),
            ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Eliminar'),
              onTap: () => Navigator.pop(ctx, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (action == 'rename') await _rename(n);
    if (action == 'delete') await _delete(n);
  }

  Future<void> _rename(Note n) async {
    final c =
        TextEditingController(text: n.name.replaceAll(RegExp(r'\.md$'), ''));
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Renombrar'),
        content: TextField(controller: c, autofocus: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, c.text),
              child: const Text('Guardar')),
        ],
      ),
    );
    if (name == null) return;
    var t = name.trim().replaceAll(RegExp(r'[\\/:*?"<>|]'), '');
    if (t.isEmpty || t.startsWith('.')) return;
    if (!t.endsWith('.md')) t += '.md';
    if (t == n.name) return;
    if (await Store.file(t).exists()) {
      _snack('Ya existe una nota con ese nombre');
      return;
    }
    await Store.rename(n.name, t);
    await _refresh();
    _sync(silent: true);
  }

  Future<void> _delete(Note n) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Eliminar nota'),
        content: Text('Se borrara "${n.name}" aqui y en el PC al sincronizar.'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancelar')),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Eliminar')),
        ],
      ),
    );
    if (ok != true) return;
    await Store.remove(n.name);
    await _refresh();
    _sync(silent: true);
  }

  List<Note> get _visible {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) return notes;
    return notes
        .where((n) => n.name.toLowerCase().contains(q) || n.text.contains(q))
        .toList();
  }

  @override
  Widget build(BuildContext context) {
    final list = _visible;
    final c = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: searching
            ? TextField(
                autofocus: true,
                decoration: const InputDecoration(
                  hintText: 'Buscar en nombres y contenido',
                  border: InputBorder.none,
                ),
                onChanged: (v) => setState(() => query = v),
              )
            : const Text('Notas'),
        actions: [
          IconButton(
            onPressed: () => setState(() {
              searching = !searching;
              if (!searching) query = '';
            }),
            icon: Icon(searching ? Icons.close : Icons.search),
            tooltip: 'Buscar',
          ),
          if (!searching) ...[
            IconButton(
              onPressed: syncing ? null : () => _sync(),
              icon: syncing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync),
              tooltip: 'Sincronizar',
            ),
            IconButton(
              onPressed: _themeSheet,
              icon: const Icon(Icons.palette_outlined),
              tooltip: 'Tema',
            ),
            IconButton(
              onPressed: _settings,
              icon: const Icon(Icons.settings),
              tooltip: 'Ajustes',
            ),
          ],
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () => _sync(),
        child: list.isEmpty
            ? ListView(children: [
                Padding(
                  padding: const EdgeInsets.all(32),
                  child: Center(
                    child: Text(notes.isEmpty
                        ? 'Sin notas. Crea una o sincroniza.'
                        : 'Sin resultados'),
                  ),
                )
              ])
            : ListView.builder(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
                itemCount: list.length,
                itemBuilder: (_, i) {
                  final n = list[i];
                  return Card(
                    elevation: 0,
                    color: c.surfaceContainerHigh,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: ListTile(
                      leading:
                          Icon(Icons.description_outlined, color: c.primary),
                      title: Text(n.name.replaceAll(RegExp(r'\.md$'), '')),
                      subtitle: Text(fmt(n.mtime)),
                      onTap: () => _open(n.name),
                      onLongPress: () => _menu(n),
                    ),
                  );
                },
              ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _newNote,
        child: const Icon(Icons.add),
      ),
    );
  }
}

// ----------------------------------------------------------------- editor

class EditorPage extends StatefulWidget {
  final String name;
  const EditorPage({super.key, required this.name});

  @override
  State<EditorPage> createState() => _EditorPageState();
}

class _EditorPageState extends State<EditorPage> with WidgetsBindingObserver {
  final ctrl = TextEditingController();
  Timer? _timer;
  bool loaded = false;
  bool dirty = false;
  bool preview = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  Future<void> _load() async {
    final f = Store.file(widget.name);
    ctrl.text = await f.exists() ? await f.readAsString() : '';
    preview = ctrl.text.trim().isNotEmpty;
    if (mounted) setState(() => loaded = true);
  }

  void _changed(String _) {
    dirty = true;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 600), _save);
  }

  // solo escribe si hubo cambios: asi abrir una nota no cambia su fecha
  Future<void> _save() async {
    if (!dirty) return;
    dirty = false;
    await Store.file(widget.name).writeAsString(ctrl.text, flush: true);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _timer?.cancel();
      _save();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    if (loaded && dirty) {
      Store.file(widget.name).writeAsStringSync(ctrl.text, flush: true);
    }
    ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.name),
        actions: [
          IconButton(
            tooltip: preview ? 'Editar' : 'Vista previa',
            icon: Icon(preview ? Icons.edit : Icons.visibility),
            onPressed: () {
              _timer?.cancel();
              _save();
              FocusScope.of(context).unfocus();
              setState(() => preview = !preview);
            },
          ),
        ],
      ),
      body: !loaded
          ? const Center(child: CircularProgressIndicator())
          : preview
          ? Markdown(
              data: ctrl.text,
              selectable: true,
              styleSheet: mdStyle(context),
              padding: const EdgeInsets.all(20),
            )
          : Padding(
              padding: const EdgeInsets.all(12),
              child: TextField(
                controller: ctrl,
                onChanged: _changed,
                maxLines: null,
                expands: true,
                textAlignVertical: TextAlignVertical.top,
                keyboardType: TextInputType.multiline,
                style: const TextStyle(
                  fontFamily: 'monospace',
                  fontSize: 15,
                  height: 1.5,
                ),
                decoration: InputDecoration(
                  filled: true,
                  fillColor: Theme.of(context).colorScheme.surfaceContainerHigh,
                  contentPadding: const EdgeInsets.all(16),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                  hintText: 'Escribe en markdown...',
                ),
              ),
            ),
    );
  }
}