import 'package:flutter/material.dart';

import '../l10n.dart';
import '../updater.dart';

/// Size in MB for the update bar ("25 MB").
String fmtSize(int? bytes) =>
    bytes == null || bytes <= 0 ? '' : '${(bytes / (1024 * 1024)).round()} MB';

/// The list of changes, newest version first.
class ReleaseNotesList extends StatelessWidget {
  const ReleaseNotesList({super.key, required this.info});
  final UpdateInfo info;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (info.notes.isEmpty) {
      return Text(tr('No release notes for this version.'),
          style: TextStyle(color: cs.onSurfaceVariant));
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final n in info.notes) ...[
          Padding(
            padding: const EdgeInsets.only(top: 12, bottom: 6),
            child: Text(n.version,
                style: TextStyle(fontWeight: FontWeight.w700, color: cs.onSurface, fontSize: 14)),
          ),
          for (final l in n.lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('•  ', style: TextStyle(color: cs.onSurfaceVariant)),
                Expanded(
                  child: Text(l, style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5, height: 1.35)),
                ),
              ]),
            ),
        ],
      ],
    );
  }
}

/// Release notes popup (the ⓘ in the update bar).
void showReleaseNotes(BuildContext context, UpdateInfo info) {
  showDialog<void>(
    context: context,
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      return Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560, maxHeight: 560),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 18, 12, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(children: [
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(tr('Release notes'),
                          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
                      const SizedBox(height: 2),
                      Text(info.version,
                          style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13)),
                    ]),
                  ),
                  IconButton(
                    tooltip: tr('Close'),
                    autofocus: true,
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ]),
                const Divider(height: 20),
                Flexible(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.only(right: 12),
                    child: ReleaseNotesList(info: info),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
