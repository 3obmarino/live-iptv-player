import 'dart:async';

import 'package:flutter/material.dart';

import '../diag.dart';
import '../l10n.dart';
import '../storage.dart';
import '../ui/common.dart';
import '../voice.dart';

/// TV search page (like Nuvio): a microphone button left of the search
/// field, and recent searches below. Speaking uses the TV's speech
/// recognizer inside the app, with the words appearing as you speak.
/// Returns the search text (pops with it), or null.
class TvSearchPage extends StatefulWidget {
  const TvSearchPage({super.key});
  @override
  State<TvSearchPage> createState() => _TvSearchPageState();
}

class _TvSearchPageState extends State<TvSearchPage> {
  static const _file = 'search-history.json';
  List<String> _recent = [];
  bool _listening = false;
  String _status = '';

  @override
  void initState() {
    super.initState();
    _load();
    Voice.partial.addListener(_onPartial);
  }

  @override
  void dispose() {
    Voice.partial.removeListener(_onPartial);
    if (_listening) Voice.cancel();
    super.dispose();
  }

  void _onPartial() {
    if (mounted && _listening) setState(() {});
  }

  Future<void> _load() async {
    final j = await Store.readJson(_file);
    if (j is List && mounted) setState(() => _recent = [for (final x in j) '$x']);
  }

  Future<void> _saveRecent(String q) async {
    _recent.removeWhere((x) => x.toLowerCase() == q.toLowerCase());
    _recent.insert(0, q);
    if (_recent.length > 10) _recent = _recent.sublist(0, 10);
    await Store.writeJson(_file, _recent);
  }

  Future<void> _done(String q) async {
    final t = q.trim();
    if (t.isEmpty) return;
    await _saveRecent(t);
    if (mounted) Navigator.pop(context, t);
  }

  Future<void> _speak() async {
    if (_listening) {
      Voice.stop(); // pressing again: finish now
      return;
    }
    setState(() {
      _listening = true;
      _status = tr('Listening… say a channel or programme');
    });
    final r = await Voice.listenFull();
    Diag.log('[tv] voice: ${r.text == null ? 'error ${r.error}' : '"${r.text}"'}');
    if (!mounted) return;
    setState(() {
      _listening = false;
      _status = r.text == null ? Voice.message(r.error ?? '') : '';
    });
    if (r.text != null) _done(r.text!);
  }

  Future<void> _type() async {
    final t = await Voice.type(tr('Search channels or programmes'), '');
    Diag.log('[tv] typed search: ${t == null ? 'cancelled' : '"$t"'}');
    if (t != null) _done(t);
  }

  @override
  Widget build(BuildContext context) {
    final heard = Voice.partial.value;
    final fieldText = _listening && heard.isNotEmpty ? heard : '';
    return Scaffold(
      backgroundColor: const Color(0xFF101114),
      body: Padding(
        padding: const EdgeInsets.fromLTRB(48, 36, 48, 24),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            _MicButton(listening: _listening, onPressed: _speak),
            const SizedBox(width: 20),
            Expanded(
              child: _FocusTile(
                onPressed: _type,
                height: 64,
                child: Row(children: [
                  const Icon(Icons.search_rounded, color: Colors.white70, size: 26),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      fieldText.isNotEmpty ? fieldText : tr('Search for channels and programmes'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 20,
                          color: fieldText.isNotEmpty ? Colors.white : Colors.white60),
                    ),
                  ),
                ]),
              ),
            ),
          ]),
          SizedBox(
            height: 40,
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(_status,
                  style: TextStyle(color: _listening ? kAccent : Colors.white70, fontSize: 16)),
            ),
          ),
          Row(children: [
            Text(tr('Recent searches'),
                style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w700)),
            const Spacer(),
            if (_recent.isNotEmpty)
              _FocusTile(
                onPressed: () async {
                  setState(() => _recent = []);
                  await Store.writeJson(_file, _recent);
                },
                height: 44,
                child: Text(tr('Clear history'), style: const TextStyle(fontSize: 16, color: Colors.white)),
              ),
          ]),
          const SizedBox(height: 12),
          Expanded(
            child: _recent.isEmpty
                ? Text(tr('No recent searches'), style: const TextStyle(color: Colors.white38, fontSize: 16))
                : ListView.builder(
                    itemCount: _recent.length,
                    itemBuilder: (_, i) {
                      final q = _recent[i];
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Row(children: [
                          Expanded(
                            child: _FocusTile(
                              onPressed: () => _done(q),
                              height: 54,
                              child: Text(q,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 18, color: Colors.white)),
                            ),
                          ),
                          const SizedBox(width: 10),
                          _FocusTile(
                            onPressed: () async {
                              setState(() => _recent.removeAt(i));
                              await Store.writeJson(_file, _recent);
                            },
                            height: 54,
                            width: 54,
                            semantic: tr('Remove'),
                            child: const Icon(Icons.close_rounded, color: Colors.white70),
                          ),
                        ]),
                      );
                    },
                  ),
          ),
        ]),
      ),
    );
  }
}

/// Big round microphone button; pulses while listening.
class _MicButton extends StatelessWidget {
  const _MicButton({required this.listening, required this.onPressed});
  final bool listening;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return _FocusTile(
      autofocus: true,
      onPressed: onPressed,
      height: 72,
      width: 72,
      round: true,
      semantic: tr('Speak'),
      activeColor: listening ? kAccent : null,
      child: Icon(listening ? Icons.mic_rounded : Icons.mic_none_rounded,
          size: 34, color: listening ? kOnAccent : Colors.white),
    );
  }
}

/// A remote-friendly button: clear green ring when focused, OK presses it.
class _FocusTile extends StatefulWidget {
  const _FocusTile({
    required this.child,
    required this.onPressed,
    this.height = 56,
    this.width,
    this.round = false,
    this.autofocus = false,
    this.semantic,
    this.activeColor,
  });
  final Widget child;
  final VoidCallback onPressed;
  final double height;
  final double? width;
  final bool round;
  final bool autofocus;
  final String? semantic;
  final Color? activeColor;
  @override
  State<_FocusTile> createState() => _FocusTileState();
}

class _FocusTileState extends State<_FocusTile> {
  bool _focus = false;
  @override
  Widget build(BuildContext context) {
    final bg = widget.activeColor ?? (_focus ? const Color(0xFF3A3E4A) : const Color(0xFF24262E));
    return Semantics(
      button: true,
      label: widget.semantic,
      child: InkWell(
        autofocus: widget.autofocus,
        onFocusChange: (f) => setState(() => _focus = f),
        onTap: widget.onPressed,
        borderRadius: BorderRadius.circular(widget.round ? 100 : 12),
        focusColor: Colors.transparent,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          height: widget.height,
          width: widget.width,
          padding: widget.width == null ? const EdgeInsets.symmetric(horizontal: 20) : null,
          alignment: widget.width == null ? Alignment.centerLeft : Alignment.center,
          decoration: BoxDecoration(
            color: bg,
            shape: widget.round ? BoxShape.circle : BoxShape.rectangle,
            borderRadius: widget.round ? null : BorderRadius.circular(12),
            border: Border.all(color: _focus ? kAccent : Colors.transparent, width: 3),
          ),
          child: widget.child,
        ),
      ),
    );
  }
}
