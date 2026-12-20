import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:url_launcher/url_launcher.dart';
import 'system_media.dart';
import 'song_lookup.dart';
import 'shared_song.dart';
import 'volume_control.dart';

final systemMedia = SystemMedia();
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await systemMedia.init();
  runApp(MaterialApp(
  title: 'Playify', debugShowCheckedModeBanner: false,
  theme: ThemeData(useMaterial3: true, brightness: Brightness.dark,
    colorSchemeSeed: const Color(0xffa49aff), scaffoldBackgroundColor: const Color(0xff10121b)),
  home: const Deck(),
  ));
}

class Deck extends StatefulWidget {
  const Deck({super.key});
  @override
  State<Deck> createState() => _DeckState();
}
class _DeckState extends State<Deck> {
  final secure = const FlutterSecureStorage();
  final host = TextEditingController(), code = TextEditingController(), query = TextEditingController();
  late final SongLookup lookup = SongLookup((path) => api(path));
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  String base = '', token = '', guild = '', status = 'Connecting…';
  List<dynamic> sessions = [], voiceTargets = [];
  List<dynamic>? dragItems;
  String? dragRevision;
  bool moving = false, opening = false, joining = false;
  double? seekPreview;
  bool get shared => sessions.any((s) => s["guild_id"] == guild);
  bool get canJoin => voiceTargets.any((s) => s["guild_id"] == guild && s["can_join"] == true);
  List<dynamic> get choices => [...sessions, ...voiceTargets.where((t) => !sessions.any((s) => s["guild_id"] == t["guild_id"]))];
  Map<String, dynamic>? snapshot;
  WebSocket? presence, player;
  Timer? retry;
  int generation = 0, playerGeneration = 0;
  bool busy = false, sharedDraft = false;
  static const shareChannel = MethodChannel('playify/share');

  @override
  void initState() {
    super.initState();
    systemMedia.command = (name, data) async { await sendAction(name, data, quiet: true); };
    if (Platform.isAndroid) {
      shareChannel.setMethodCallHandler((call) async {
        if (call.method == 'shareAvailable') await receiveSharedSong();
      });
      unawaited(receiveSharedSong());
    }
    restore();
  }

  Future<void> receiveSharedSong() async {
    try {
      final text = await shareChannel.invokeMethod<String>('takeSharedText');
      final value = sharedSongQuery(text);
      if (!mounted || value == null) return;
      lookup.clear();
      setState(() {
        query.text = value;
        query.selection = TextSelection.collapsed(offset: value.length);
        sharedDraft = true;
      });
      // Queueing still requires a deliberate tap in Playify. Other apps can
      // share arbitrary text but cannot control an authenticated bot.
    } on PlatformException {
      // The share bridge is optional on builds without native support.
    } on MissingPluginException {
      // Not available on desktop or older Android runners.
    }
  }
  Future<void> restore() async {
    try {
      final saved = await secure.read(key: 'server');
      final credential = await secure.read(key: 'token');
      if (!mounted) return;
      if (saved != null && credential != null) {
        base = validate(saved); token = credential; host.text = base;
        setState(() {}); await connect();
      } else {setState(() => status = 'Link your Discord account');}
    } catch (e) {show(e.toString());}
  }
  String validate(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null || uri.scheme != 'https' || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery || uri.hasFragment) {
      throw Exception('Enter the HTTPS address of your Playify server.');
    }
    return uri.origin;
  }
  Future<Map<String, dynamic>> api(String path, [Map<String, dynamic>? body]) async {
    final req = await client.openUrl(body == null ? 'GET' : 'POST', Uri.parse('$base$path'));
    req.followRedirects = false;
    if (token.isNotEmpty) req.headers.set('Authorization', 'Bearer $token');
    if (body != null) {req.headers.contentType = ContentType.json; req.write(jsonEncode(body));}
    final wait = body?['action'] == 'play' || body?['action'] == 'join' ? const Duration(seconds: 60) : const Duration(seconds: 15);
    final res = await req.close().timeout(wait);
    final content = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
    if (res.statusCode == 401) throw const AuthFailure();
    final result = jsonDecode(content) as Map<String, dynamic>;
    if (res.statusCode >= 300) throw Exception(result['message'] ?? 'Request failed');
    return result;
  }
  Future<void> browser() async {
    try {
      if (!await launchUrl(Uri.parse(validate(host.text) + '/deck'), mode: LaunchMode.externalApplication)) {
        throw Exception('Could not open browser');
      }
    } catch (e) {show(e.toString());}
  }
  Future<void> pair() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      base = validate(host.text);
      final result = await api('/api/device/redeem', {'code': code.text.trim()});
      token = result['token'] as String;
      await secure.write(key: 'server', value: base);
      await secure.write(key: 'token', value: token);
      code.clear(); if (mounted) setState(() {}); await connect();
    } on AuthFailure {show('Invalid or expired pairing code');}
    catch (e) {show(e.toString());}
    finally {if (mounted) setState(() => busy = false);}
  }
  Future<WebSocket> socket(String path) => WebSocket.connect(
    base.replaceFirst('https:', 'wss:') + path,
    headers: {'Authorization': 'Bearer $token'},
  ).timeout(const Duration(seconds: 10));
  Future<void> connect() async {
    if (!mounted || token.isEmpty) return;
    final id = ++generation;
    lookup.clear();
    ++playerGeneration; retry?.cancel();
    await presence?.close(); presence = null;
    await player?.close(); player = null;
    if (mounted) setState(() {snapshot = null; opening = false; status = 'Connecting…';});
    systemMedia.publish(null);
    try {
      final me = await api('/api/me');
      if (!mounted || id != generation) return;
      updateSessions(me['sessions'] as List, (me['voice_targets'] as List?) ?? []);
      final ws = await socket('/ws/presence');
      if (!mounted || id != generation) {await ws.close(); return;}
      presence = ws;
      ws.listen((event) {
        if (id != generation || !mounted) return;
        final msg = jsonDecode(event as String);
        if (msg['type'] == 'presence') updateSessions(msg['sessions'] as List, (msg['voice_targets'] as List?) ?? []);
      }, onError: (_) => reconnect(id), onDone: () {
        if (id != generation) return;
        if (ws.closeCode == 4001) clearLocal(); else reconnect(id);
      });
    } on AuthFailure {if (id == generation) await clearLocal();}
    catch (_) {reconnect(id);}
  }
  void reconnect(int id) {
    if (!mounted || id != generation || token.isEmpty) return;
    lookup.clear();
    setState(() {snapshot = null; opening = false; status = 'Reconnecting…';});
    systemMedia.publish(null);
    retry?.cancel(); retry = Timer(const Duration(seconds: 2), connect);
  }
  void updateSessions(List<dynamic> next, List<dynamic> targets) {
    if (!mounted) return;
    final wasShared = shared;
    setState(() {sessions = next; voiceTargets = targets;});
    if (!shared && !canJoin) lookup.clear();
    final available = choices;
    final selected = available.any((s) => s['guild_id'] == guild)
        ? guild : (available.isEmpty ? '' : available.first['guild_id'] as String);
    if (selected != guild || wasShared != shared || (shared && player == null && !opening)) {
      selectGuild(selected);
    } else if (!shared && selected.isEmpty) {
      setState(() => status = 'Join a Discord voice channel');
    }
  }
  Future<void> selectGuild(String selected) async {
    final id = ++playerGeneration, connection = generation;
    lookup.clear();
    guild = selected; opening = true; dragItems = null; dragRevision = null; seekPreview = null;
    final old = player; player = null; await old?.close();
    if (!mounted || id != playerGeneration) return;
    systemMedia.publish(null);
    setState(() {snapshot = null; status = guild.isEmpty ? 'Join a Discord voice channel' : shared ? 'Connecting to voice…' : canJoin ? 'Ready to join your channel' : 'Playify is in another channel';});
    if (guild.isEmpty || !shared) { opening = false; return; }
    try {
      final ws = await socket('/ws?guild_id=' + Uri.encodeQueryComponent(guild));
      if (!mounted || id != playerGeneration || generation != connection) {await ws.close(); return;}
      player = ws; opening = false;
      ws.listen((event) {
        if (!mounted || id != playerGeneration || generation != connection) return;
        final msg = jsonDecode(event as String);
        if (msg['type'] == 'state') {
          setState(() {snapshot = Map<String, dynamic>.from(msg['data']); status = 'Live · ' + (snapshot!['session']['channel_name'] as String);});
          systemMedia.publish(snapshot);
        } else if (msg['type'] == 'revoked') {
          setState(() {snapshot = null; status = 'Join a Discord voice channel';});
          systemMedia.publish(null);
        }
      }, onError: (_) {if(id == playerGeneration) reconnect(connection);}, onDone: () {
        if (id != playerGeneration || generation != connection) return;
        player = null; opening = false;
        if (ws.closeCode == 4001) clearLocal(); else reconnect(connection);
      });
    } catch (_) {if(id == playerGeneration) reconnect(connection);}
  }
  Future<void> clearLocal() async {
    ++generation; ++playerGeneration; retry?.cancel();
    final a = presence, b = player;
    presence = null; player = null;
    lookup.clear(forgetCache: true); query.clear(); sharedDraft = false;
    token = ''; guild = ''; sessions = []; voiceTargets = []; snapshot = null;
    systemMedia.publish(null);
    await a?.close(); await b?.close(); await secure.delete(key: 'token');
    if (mounted) setState(() => status = 'Link your Discord account');
  }
  Future<void> logout() async {
    try {await api('/api/device/revoke', {}); await clearLocal();}
    on AuthFailure {await clearLocal();}
    catch (e) {show('Could not unlink: $e');}
  }
  void show(String text) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }
  Future<bool> action(String name, [Map<String, dynamic> data = const {}]) => sendAction(name, data);
  Future<bool> sendAction(String name, Map<String, dynamic> data, {bool quiet = false}) async {
    if (guild.isEmpty || (snapshot == null && !((name == 'join' || name == 'play') && canJoin))) return false;
    final selected = guild;
    if ((name == 'join' || name == 'play') && joining) return false;
    if (name == 'join' || name == 'play') setState(() => joining = true);
    try {
      final result = await api('/api/action', {'guild_id': selected, 'action': name, 'data': data});
      if (!quiet && result['message'] != null) show(result['message'].toString());
      if (mounted && guild == selected && (name == 'join' || name == 'play')) {
        final me = await api('/api/me');
        if (mounted && guild == selected) updateSessions(me['sessions'] as List, (me['voice_targets'] as List?) ?? []);
      }
      return true;
    } on AuthFailure {await clearLocal();} catch (e) {show(e.toString());}
    finally {if (mounted && (name == 'join' || name == 'play')) setState(() => joining = false);}
    return false;
  }
  Future<void> addSong([String? selectedUrl, String position = 'end']) async {
    final text = query.text.trim();
    final selected = guild;
    final value = selectedUrl ?? text;
    if (value.isEmpty || joining) return;
    if (await action('play', {'query': value, 'position': position})) {
      if (mounted && query.text.trim() == text && guild == selected) {
        query.clear();
        lookup.clear();
        setState(() => sharedDraft = false);
      }
    }
  }

  void lookupChanged(String text) {
    if (sharedDraft) setState(() => sharedDraft = false);
    lookup.update(text, (shared || canJoin) ? guild : '');
  }

  Widget searchPanel(bool playable) {
    return ListenableBuilder(
      listenable: lookup,
      builder: (context, child) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (sharedDraft) Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(playable ? 'Shared song — tap Add to queue to send it to Discord.' : 'Shared song — join a voice channel to add it.'),
          ),
          TextField(
            controller: query,
            enabled: playable && !joining,
            decoration: InputDecoration(
              labelText: 'Song title or link',
              prefixIcon: const Icon(Icons.search),
              suffixIcon: query.text.isEmpty ? null : IconButton(
                tooltip: 'Clear search',
                icon: const Icon(Icons.close),
                onPressed: () { query.clear(); lookup.clear(); setState(() => sharedDraft = false); },
              ),
            ),
            textInputAction: TextInputAction.search,
            onChanged: lookupChanged,
            onSubmitted: (_) { if (playable) addSong(); },
          ),
          if (playable && lookup.visible) ...[
            const SizedBox(height: 8),
            if (lookup.suggestions.isNotEmpty)
              Wrap(spacing: 6, runSpacing: 4, children: lookup.suggestions.map((suggestion) =>
                ActionChip(
                  label: Text(suggestion),
                  onPressed: joining ? null : () {
                    query.text = suggestion;
                    query.selection = TextSelection.collapsed(offset: suggestion.length);
                    lookupChanged(suggestion);
                  },
                ),
              ).toList()),
            if (lookup.loading) const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: LinearProgressIndicator(),
            ),
            if (lookup.failed) const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text('Search unavailable. You can still add a song by title or link.'),
            ),
            if (!lookup.loading && !lookup.failed && lookup.results.isEmpty)
              const Padding(padding: EdgeInsets.symmetric(vertical: 8), child: Text('No matching songs.')),
            if (lookup.results.isNotEmpty)
              Card(
                clipBehavior: Clip.antiAlias,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 340),
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: EdgeInsets.zero,
                    itemCount: lookup.results.length,
                    separatorBuilder: (context, index) => const Divider(height: 1),
                    itemBuilder: (context, index) {
                      final track = lookup.results[index];
                      final url = track['url'] as String;
                      final meta = [
                        track['artist']?.toString(),
                        track['platform']?.toString(),
                        if ((track['duration'] as num? ?? 0) > 0) timeLabel(track['duration'] as num),
                      ].whereType<String>().where((s) => s.isNotEmpty).join(' · ');
                      return ListTile(
                        enabled: !joining,
                        leading: SizedBox(width: 48, height: 48, child: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: track['thumbnail'] == null ? const Icon(Icons.music_note) : Image.network(
                            '$base/thumb?u=${Uri.encodeQueryComponent(track['thumbnail'].toString())}',
                            headers: {'Authorization': 'Bearer $token'},
                            fit: BoxFit.cover,
                            errorBuilder: (context, error, stackTrace) => const Icon(Icons.music_note),
                          ),
                        )),
                        title: Text(track['title']?.toString() ?? 'Unknown track',
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                        subtitle: Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis),
                        onTap: joining ? null : () => addSong(url),
                        trailing: PopupMenuButton<String>(
                          enabled: !joining,
                          tooltip: 'Queue position',
                          onSelected: (position) => addSong(url, position),
                          itemBuilder: (context) => const [
                            PopupMenuItem(value: 'end', child: Text('Add to queue')),
                            PopupMenuItem(value: 'next', child: Text('Play next')),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
          ],
          const SizedBox(height: 8),
          FilledButton.icon(
            onPressed: playable && !joining ? addSong : null,
            icon: const Icon(Icons.playlist_add),
            label: Text(joining ? 'Loading…' : 'Add to queue'),
          ),
        ],
      ),
    );
  }
  Future<void> reorder(int oldIndex, int newIndex) async {
    final items = List<dynamic>.from(dragItems ?? (snapshot?['queue']?['items'] as List? ?? []));
    final revision = dragRevision ?? snapshot?['queue']?['revision'] as String?;
    if (newIndex > oldIndex) newIndex--;
    if (oldIndex == newIndex || oldIndex < 0 || newIndex < 0 || newIndex >= items.length || revision == null) {
      setState(() {dragItems = null; dragRevision = null;}); return;
    }
    final source = items[oldIndex]['index'];
    final target = items[newIndex]['index'];
    final moved = items.removeAt(oldIndex); items.insert(newIndex, moved);
    setState(() {moving = true; dragItems = items;});
    final selected = guild;
    await action('move', {'from': source, 'to': target, 'revision': revision});
    try {
      final latest = await api('/api/state?guild_id=' + Uri.encodeQueryComponent(selected));
      if (mounted && guild == selected && latest['state'] != null) {
        setState(() => snapshot = Map<String, dynamic>.from(latest['state']));
      }
    } catch (_) {}
    if (mounted) setState(() {moving = false; dragItems = null; dragRevision = null;});
  }
  Future<void> stop() async {
    final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: const Text('Stop playback?'), content: const Text('Playify will disconnect from voice.'),
      actions: [TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Stop'))]));
    if (confirmed == true) await action('stop');
  }
  @override
  void dispose() {
    ++generation; ++playerGeneration; retry?.cancel(); presence?.close(); player?.close();
    unawaited(systemMedia.dispose());
    if (Platform.isAndroid) shareChannel.setMethodCallHandler(null);
    lookup.dispose(); client.close(force: true); host.dispose(); code.dispose(); query.dispose(); super.dispose();
  }
  String timeLabel(num seconds) {
    final value = seconds.round().clamp(0, 999999);
    return '${value ~/ 60}:${(value % 60).toString().padLeft(2, '0')}';
  }
  Widget queuePanel() {
    final items = dragItems ?? (snapshot?['queue']?['items'] as List? ?? []);
    final revision = dragRevision ?? snapshot?['queue']?['revision'];
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [const Expanded(child: Text('Up next', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold))),
        Text('${snapshot?['queue']?['count'] ?? 0} songs')]),
      const SizedBox(height: 8),
      if (items.isEmpty) const Padding(padding: EdgeInsets.symmetric(vertical: 20), child: Text('The queue is empty. Add a song above.')),
      ReorderableListView.builder(
        shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), buildDefaultDragHandles: false,
        itemCount: items.length,
        onReorderStart: (_) {setState(() {dragItems = List<dynamic>.from(items); dragRevision = revision as String?;});},
        onReorderEnd: (_) {Future.delayed(const Duration(milliseconds: 600), () {if (mounted && !moving) setState(() {dragItems = null; dragRevision = null;});});},
        onReorder: reorder,
        itemBuilder: (context, index) {
          final track = items[index];
          return Card(
            key: ValueKey('$revision:${track['index']}'),
            child: ListTile(
              leading: Text('${index + 1}', style: const TextStyle(fontSize: 14)),
              title: Text(track['title']?.toString() ?? 'Unknown track', maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text('${track['artist'] ?? ''} · ${timeLabel(track['duration'] as num? ?? 0)}', maxLines: 1, overflow: TextOverflow.ellipsis),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                PopupMenuButton<String>(enabled: !moving, onSelected: (choice) => action(choice, {'index': track['index'], 'revision': revision}),
                  itemBuilder: (_) => const [PopupMenuItem(value: 'jump', child: Text('Play now')), PopupMenuItem(value: 'remove', child: Text('Remove'))]),
                if (!moving) ReorderableDragStartListener(index: index, child: const Padding(padding: EdgeInsets.all(10), child: Icon(Icons.drag_handle))),
              ]),
            ),
          );
        },
      ),
    ]);
  }
  @override
  Widget build(BuildContext context) {
    final p = snapshot?['playback'] ?? {}, settings = snapshot?['settings'] ?? {};
    final volume = (settings['volume'] ?? 0) as num;
    final current = p['current'] as Map?;
    final length = (current?['duration'] as num? ?? 0).toDouble();
    final position = (seekPreview ?? (p['position'] as num? ?? 0).toDouble()).clamp(0.0, length > 0 ? length : 1.0);
    final connected = snapshot != null;
    final playable = connected || canJoin;
    return Scaffold(
      appBar: AppBar(title: const Text('Playify'), actions: [
        if (token.isNotEmpty) IconButton(onPressed: () {setState(() => systemMedia.enabled = !systemMedia.enabled); systemMedia.publish(snapshot);}, icon: Icon(systemMedia.enabled ? Icons.speaker_group : Icons.speaker_notes_off), tooltip: 'Toggle system media controls'),
        if (token.isNotEmpty) IconButton(onPressed: logout, icon: const Icon(Icons.logout), tooltip: 'Unlink this app')]),
      body: SafeArea(child: Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 850),
        child: ListView(padding: const EdgeInsets.all(20), children: [
          Text(status, style: TextStyle(color: Theme.of(context).colorScheme.primary)),
          const SizedBox(height: 18),
          if (token.isEmpty) ...[
            const Text('Connect to your Playify server', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
            if (sharedDraft) const Text('A shared song is ready. Link your account to add it.'),
            const SizedBox(height: 16),
            TextField(controller: host, decoration: const InputDecoration(labelText: 'HTTPS server address', hintText: 'https://music.example.com'), keyboardType: TextInputType.url),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: browser, child: const Text('Open browser and generate pairing code')),
            TextField(controller: code, decoration: const InputDecoration(labelText: 'Pairing code'), obscureText: true, autocorrect: false),
            const SizedBox(height: 16),
            FilledButton(onPressed: busy ? null : pair, child: Text(busy ? 'Linking…' : 'Link device')),
          ] else ...[
            if (choices.isNotEmpty) DropdownButton<String>(isExpanded: true,
              value: choices.any((s) => s['guild_id'] == guild) ? guild : null,
              items: choices.map((s) => DropdownMenuItem<String>(value: s['guild_id'], child: Text(s['guild_name'] + ' · ' + s['channel_name'], overflow: TextOverflow.ellipsis))).toList(),
              onChanged: (id) {if (id != null) selectGuild(id);}),
            if (!shared && canJoin) FilledButton.icon(onPressed: joining ? null : () => action('join'), icon: const Icon(Icons.call), label: Text(joining ? 'Connecting…' : 'Join my voice channel')),
            if (shared && snapshot?['session']?['connected'] == false)
              OutlinedButton(onPressed: () => action('reconnect'), child: const Text('Reconnect')),
            Card(child: Padding(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Container(width: 74, height: 74, decoration: BoxDecoration(color: const Color(0xff35334b), borderRadius: BorderRadius.circular(14)),
                  clipBehavior: Clip.antiAlias, child: current?['thumbnail'] != null ? Image.network(
                    '$base/thumb?u=${Uri.encodeQueryComponent(current!['thumbnail'].toString())}',
                    headers: {'Authorization': 'Bearer $token'}, fit: BoxFit.cover,
                    errorBuilder: (context, error, stackTrace) => const Icon(Icons.music_note, size: 32)) : const Icon(Icons.music_note, size: 32)),
                const SizedBox(width: 16),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(current?['title'] ?? 'Nothing playing', style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold), maxLines: 2, overflow: TextOverflow.ellipsis),
                  Text(current?['artist'] ?? '', maxLines: 1, overflow: TextOverflow.ellipsis),
                  const Text('Discord voice output', style: TextStyle(fontSize: 12, color: Colors.white60)),
                ])),
              ]),
              const SizedBox(height: 12),
              Slider(value: position.toDouble(), max: length > 0 ? length : 1.0,
                onChanged: snapshot?['capabilities']?['can_seek'] == true ? (value) => previewSeek(value) : null,
                onChangeEnd: (value) {setState(() => seekPreview = null); action('seek', {'position': value});}),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(timeLabel(position)), Text(timeLabel(length))]),
              Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                IconButton(icon: const Icon(Icons.skip_previous), iconSize: 36, onPressed: connected ? () => action('previous') : null, tooltip: 'Previous'),
                const SizedBox(width: 12),
                FilledButton(onPressed: connected ? () => action('toggle') : null, child: Padding(padding: const EdgeInsets.all(8), child: Icon(p['state'] == 'playing' ? Icons.pause : Icons.play_arrow, size: 36))),
                const SizedBox(width: 12),
                IconButton(icon: const Icon(Icons.skip_next), iconSize: 36, onPressed: connected ? () => action('skip') : null, tooltip: 'Next'),
              ]),
              VolumeControl(volume: volume.round(), onChange: connected ?
                (value) => action('volume', {'volume': value}) : null),
              Wrap(alignment: WrapAlignment.center, children: [
                IconButton(icon: const Icon(Icons.shuffle), onPressed: connected ? () => action('shuffle') : null, tooltip: 'Shuffle'),
                IconButton(icon: const Icon(Icons.repeat), color: settings['loop'] == true ? Colors.deepPurpleAccent : null, onPressed: connected ? () => action('loop') : null, tooltip: 'Repeat'),
                IconButton(icon: const Icon(Icons.all_inclusive), color: settings['autoplay'] == true ? Colors.deepPurpleAccent : null, onPressed: connected ? () => action('autoplay') : null, tooltip: 'Autoplay'),
                IconButton(icon: const Icon(Icons.stop), onPressed: connected ? stop : null, tooltip: 'Stop'),
              ]),
            ]))),
            const SizedBox(height: 12),
            searchPanel(playable),
            const SizedBox(height: 24),
            if (connected) queuePanel(),
          ],
        ])))));
  }
  void previewSeek(double value) {
    if (snapshot == null) return;
    setState(() => seekPreview = value);
  }
}
class AuthFailure implements Exception { const AuthFailure(); }
