import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:url_launcher/url_launcher.dart';

void main() => runApp(MaterialApp(
  title: 'Playify Deck', debugShowCheckedModeBanner: false,
  theme: ThemeData(useMaterial3: true, brightness: Brightness.dark,
    colorSchemeSeed: const Color(0xffa49aff), scaffoldBackgroundColor: const Color(0xff10121b)),
  home: const Deck(),
));

class Deck extends StatefulWidget {
  const Deck({super.key});
  @override
  State<Deck> createState() => _DeckState();
}
class _DeckState extends State<Deck> {
  final secure = const FlutterSecureStorage();
  final host = TextEditingController(), code = TextEditingController(), query = TextEditingController();
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  String base = '', token = '', guild = '', status = 'Connecting…';
  List<dynamic> sessions = [];
  Map<String, dynamic>? snapshot;
  WebSocket? presence, player;
  Timer? retry;
  int generation = 0, playerGeneration = 0;
  bool busy = false;

  @override
  void initState() {super.initState(); restore();}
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
    final res = await req.close().timeout(const Duration(seconds: 15));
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
    ++playerGeneration; retry?.cancel();
    await presence?.close(); presence = null;
    await player?.close(); player = null;
    if (mounted) setState(() {snapshot = null; status = 'Connecting…';});
    try {
      final me = await api('/api/me');
      if (!mounted || id != generation) return;
      updateSessions(me['sessions'] as List);
      final ws = await socket('/ws/presence');
      if (!mounted || id != generation) {await ws.close(); return;}
      presence = ws;
      ws.listen((event) {
        if (id != generation || !mounted) return;
        final msg = jsonDecode(event as String);
        if (msg['type'] == 'presence') updateSessions(msg['sessions'] as List);
      }, onError: (_) => reconnect(id), onDone: () {
        if (id != generation) return;
        if (ws.closeCode == 4001) clearLocal(); else reconnect(id);
      });
    } on AuthFailure {if (id == generation) await clearLocal();}
    catch (_) {reconnect(id);}
  }
  void reconnect(int id) {
    if (!mounted || id != generation || token.isEmpty) return;
    setState(() {snapshot = null; status = 'Reconnecting…';});
    retry?.cancel(); retry = Timer(const Duration(seconds: 2), connect);
  }
  void updateSessions(List<dynamic> next) {
    if (!mounted) return;
    final selected = next.any((s) => s['guild_id'] == guild)
        ? guild : (next.isEmpty ? '' : next.first['guild_id'] as String);
    setState(() {sessions = next;});
    if (selected != guild || player == null) selectGuild(selected);
  }
  Future<void> selectGuild(String selected) async {
    final id = ++playerGeneration, connection = generation;
    guild = selected;
    final old = player; player = null; await old?.close();
    if (!mounted || id != playerGeneration) return;
    setState(() {snapshot = null; status = guild.isEmpty ? 'Join Playify’s voice channel' : 'Connecting to voice…';});
    if (guild.isEmpty) return;
    try {
      final ws = await socket('/ws?guild_id=' + Uri.encodeQueryComponent(guild));
      if (!mounted || id != playerGeneration || generation != connection) {await ws.close(); return;}
      player = ws;
      ws.listen((event) {
        if (!mounted || id != playerGeneration || generation != connection) return;
        final msg = jsonDecode(event as String);
        if (msg['type'] == 'state') {
          setState(() {snapshot = Map<String, dynamic>.from(msg['data']); status = 'Live · ' + (snapshot!['session']['channel_name'] as String);});
        } else if (msg['type'] == 'revoked') {
          setState(() {snapshot = null; status = 'Join Playify’s voice channel';});
        }
      }, onError: (_) {if(id == playerGeneration) reconnect(connection);}, onDone: () {
        if (id != playerGeneration || generation != connection) return;
        player = null;
        if (ws.closeCode == 4001) clearLocal(); else reconnect(connection);
      });
    } catch (_) {if(id == playerGeneration) reconnect(connection);}
  }
  Future<void> clearLocal() async {
    ++generation; ++playerGeneration; retry?.cancel();
    final a = presence, b = player;
    presence = null; player = null;
    token = ''; guild = ''; sessions = []; snapshot = null;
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
  Future<void> action(String name, [Map<String, dynamic> data = const {}]) async {
    if (snapshot == null || guild.isEmpty) return;
    try {final result = await api('/api/action', {'guild_id': guild, 'action': name, 'data': data});
      if (result['message'] != null) show(result['message'].toString());
    } on AuthFailure {await clearLocal();} catch (e) {show(e.toString());}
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
    client.close(force: true); host.dispose(); code.dispose(); query.dispose(); super.dispose();
  }
  Widget key(IconData icon, String label, VoidCallback run, {bool active = false}) {
    return FilledButton.tonal(
      style: FilledButton.styleFrom(backgroundColor: active ? const Color(0xff524482) : const Color(0xff25293a),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)), padding: const EdgeInsets.all(8)),
      onPressed: snapshot == null ? null : run,
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        Icon(icon, size: 30), const SizedBox(height: 8), Text(label, textAlign: TextAlign.center, maxLines: 2),
      ]));
  }
  @override
  Widget build(BuildContext context) {
    final playback = snapshot?['playback'] ?? {}, settings = snapshot?['settings'] ?? {};
    final volume = (settings['volume'] ?? 0) as num;
    return Scaffold(
      appBar: AppBar(title: const Text('Playify Deck'), actions: [
        if (token.isNotEmpty) IconButton(onPressed: logout, icon: const Icon(Icons.logout), tooltip: 'Unlink this app')]),
      body: SafeArea(child: Center(child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 840),
        child: ListView(padding: const EdgeInsets.all(20), children: [
          Text(status, style: TextStyle(color: Theme.of(context).colorScheme.primary)),
          const SizedBox(height: 18),
          if (token.isEmpty) ...[
            const Text('Connect to your Playify server', style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
            const SizedBox(height: 16),
            TextField(controller: host, decoration: const InputDecoration(labelText: 'HTTPS server address', hintText: 'https://music.example.com'), keyboardType: TextInputType.url),
            const SizedBox(height: 12),
            OutlinedButton(onPressed: browser, child: const Text('Open browser and generate pairing code')),
            TextField(controller: code, decoration: const InputDecoration(labelText: 'Pairing code'), obscureText: true, autocorrect: false),
            const SizedBox(height: 16),
            FilledButton(onPressed: busy ? null : pair, child: Text(busy ? 'Linking…' : 'Link device')),
          ] else ...[
            if (sessions.isNotEmpty) DropdownButton<String>(isExpanded: true,
              value: sessions.any((s) => s['guild_id'] == guild) ? guild : null,
              items: sessions.map((s) => DropdownMenuItem<String>(value: s['guild_id'], child: Text(s['guild_name'] + ' · ' + s['channel_name'], overflow: TextOverflow.ellipsis))).toList(),
              onChanged: (id) {if (id != null) selectGuild(id);}),
            Card(child: Padding(padding: const EdgeInsets.all(20), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('NOW PLAYING', style: TextStyle(fontSize: 12, letterSpacing: 1.1)),
              const SizedBox(height: 8),
              Text(playback['current']?['title'] ?? 'Nothing playing', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
              Text(playback['current']?['artist'] ?? ''),
              const SizedBox(height: 10), Text(snapshot == null ? '—' : 'Volume ' + volume.round().toString() + '%'),
            ]))),
            const SizedBox(height: 14),
            GridView.count(crossAxisCount: MediaQuery.sizeOf(context).width >= 650 ? 5 : 3, childAspectRatio: 1.15,
              crossAxisSpacing: 10, mainAxisSpacing: 10, shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), children: [
                key(Icons.skip_previous, 'Previous', () => action('previous')),
                key(playback['state'] == 'playing' ? Icons.pause : Icons.play_arrow, 'Play / pause', () => action('toggle'), active: playback['state'] == 'playing'),
                key(Icons.skip_next, 'Skip', () => action('skip')),
                key(Icons.volume_down, 'Volume down', () => action('volume', {'volume': (volume - 10).clamp(0, 200)})),
                key(Icons.volume_up, 'Volume up', () => action('volume', {'volume': (volume + 10).clamp(0, 200)})),
                key(Icons.shuffle, 'Shuffle', () => action('shuffle')),
                key(Icons.repeat, 'Loop', () => action('loop'), active: settings['loop'] == true),
                key(Icons.all_inclusive, 'Autoplay', () => action('autoplay'), active: settings['autoplay'] == true),
                key(Icons.stop, 'Stop', stop),
              ]),
            const SizedBox(height: 20),
            TextField(controller: query, decoration: const InputDecoration(labelText: 'Song title or link'), onSubmitted: (value) => action('play', {'query': value})),
            const SizedBox(height: 8),
            FilledButton(onPressed: snapshot == null ? null : () => action('play', {'query': query.text}), child: const Text('Add to queue')),
          ],
        ])))));
  }
}
class AuthFailure implements Exception { const AuthFailure(); }
