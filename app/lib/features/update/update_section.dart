import 'package:chordia_api/chordia_api.dart' show ApiException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_icons/phosphor_icons.dart';

import '../../i18n/keys.g.dart';
import '../../i18n/translations_provider.dart';
import '../catalog/widgets/list_row.dart';
import '../settings/data/settings_messages.dart';
import '../settings/widgets/settings_list.dart';
import 'update_check.dart';

/// The version this phone runs, and a way to ask for a newer one now.
///
/// The prompt comes up by itself at most once a day, which is right for somebody who did not ask.
/// This is for somebody who did: they have heard there is a new version and want it.
///
/// The words are the desktop app's own, from the same section of its settings.
class UpdateSection extends ConsumerStatefulWidget {
  const UpdateSection({super.key});

  @override
  ConsumerState<UpdateSection> createState() => _UpdateSectionState();
}

class _UpdateSectionState extends ConsumerState<UpdateSection> {
  bool _checking = false;

  /// How the last check ended, in words. Null until there has been one.
  String? _outcome;

  Future<void> _check() async {
    final t = ref.read(translationsProvider).call;
    setState(() => _checking = true);
    String outcome;
    try {
      // The prompt itself is the gate's to draw; this row only says what was found.
      final release = await ref.read(updateProvider.notifier).checkNow();
      outcome = release == null
          ? t(SettingsKeys.desktopUpdatesCurrent)
          : t(CommonKeys.updateTitle, {'version': release.version});
    } on Object catch (error) {
      outcome = t(SettingsKeys.desktopUpdatesFailed, {
        'error': switch (error) {
          ApiException() => describeSettingsError(error, t),
          NoReleaseException() => t(ErrorsKeys.httpUnavailable),
          _ => t(ErrorsKeys.httpUnknown),
        },
      });
    }
    if (!mounted) return;
    setState(() {
      _checking = false;
      _outcome = outcome;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = ref.t;
    final version = ref.watch(appVersionProvider).value;
    final status = _checking
        ? t(SettingsKeys.desktopUpdatesChecking)
        : _outcome;
    return SettingsSection(
      title: t(SettingsKeys.desktopUpdatesTitle),
      children: [
        ListRow(
          gutter: 0,
          // Neither line may be cut short, on a small phone with large text least of all: the end
          // of the first is the version, and the end of a failure is what to do about it.
          subtitleMaxLines: 12,
          leading: Icon(
            PhosphorIconsRegular.arrowsClockwise,
            color: Theme.of(context).colorScheme.primary,
            size: 20,
          ),
          title: Text(
            version == null
                ? t(SettingsKeys.desktopUpdatesLabel)
                : t(SettingsKeys.desktopUpdatesVersion, {'version': version}),
            maxLines: 3,
          ),
          subtitle: status == null ? null : Text(status),
          // A button rather than the chevron the rows above carry: those lead somewhere, and this
          // does something here.
          trailing: OutlinedButton(
            onPressed: _checking ? null : _check,
            child: Text(t(SettingsKeys.desktopUpdatesCheck)),
          ),
        ),
      ],
    );
  }
}
