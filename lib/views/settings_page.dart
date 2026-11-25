import 'package:even_companion/ble_manager.dart';
import 'package:even_companion/models/notification_package_preference.dart';
import 'package:even_companion/services/app_log.dart';
import 'package:even_companion/services/app_settings_store.dart';
import 'package:even_companion/services/companion_controller.dart';
import 'package:even_companion/services/device_status_service.dart';
import 'package:even_companion/services/notification_settings_store.dart';
import 'package:even_companion/services/office_hub_client.dart';
import 'package:even_companion/services/office_hub_config.dart';
import 'package:even_companion/services/phone_assistant_service.dart';
import 'package:flutter/material.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _hubUrlController;

  bool _initialized = false;
  bool _saving = false;
  String _selectedVoice = '';
  bool _t3NotifyEnabled = false;

  bool _probingHub = false;
  HubHealth? _hubHealth;
  HubIdentity? _hubIdentity;
  HubVoices? _hubVoices;
  String? _hubProbeError;

  @override
  void initState() {
    super.initState();
    _hubUrlController = TextEditingController();
    AppSettingsStore.get.addListener(_handleStoreChanged);
    NotificationSettingsStore.get.addListener(_handleStoreChanged);
    CompanionController.get.addListener(_handleStoreChanged);
    DeviceStatusService.get.addListener(_handleStoreChanged);
    _loadInitialValues();
  }

  Future<void> _loadInitialValues() async {
    await AppSettingsStore.get.init();
    await NotificationSettingsStore.get.init();
    await CompanionController.get.refreshCompanionState();
    final t3Status = await BleManager.invokeMethod<Map>('t3NotifyStatus');
    if (!mounted) {
      return;
    }
    _t3NotifyEnabled = t3Status?['enabled'] == true;
    _applyStoreValues();
    setState(() {
      _initialized = true;
    });
    _probeHub();
  }

  void _handleStoreChanged() {
    if (!mounted) {
      return;
    }
    setState(() {});
  }

  void _applyStoreValues() {
    final settings = AppSettingsStore.get;
    _hubUrlController.text = settings.officeHubBaseUrl;
    _selectedVoice = settings.officeHubVoice;
  }

  Future<void> _probeHub() async {
    setState(() {
      _probingHub = true;
      _hubProbeError = null;
    });
    try {
      final health = await OfficeHubClient.get.healthz();
      final identity = await OfficeHubClient.get.whoami();
      HubVoices? voices;
      if (identity.canConverse) {
        try {
          voices = await OfficeHubClient.get.voices();
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _hubHealth = health;
        _hubIdentity = identity;
        _hubVoices = voices;
        if (voices != null &&
            _selectedVoice.isNotEmpty &&
            !voices.voices.contains(_selectedVoice)) {
          _selectedVoice = '';
        }
      });
    } on HubException catch (e) {
      if (!mounted) return;
      setState(() {
        _hubProbeError = e.message;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _hubProbeError = 'Could not reach the Office hub.';
      });
    } finally {
      if (mounted) {
        setState(() {
          _probingHub = false;
        });
      }
    }
  }

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
    });
    try {
      await AppSettingsStore.get.saveOfficeHubSettings(
        baseUrl: _hubUrlController.text,
        speakReplies: AppSettingsStore.get.officeHubSpeakReplies,
        voice: _selectedVoice,
      );
      if (!mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Office hub settings saved')),
      );
      await _probeHub();
    } finally {
      if (mounted) {
        setState(() {
          _saving = false;
        });
      }
    }
  }

  Widget _buildSectionCard({
    required Widget child,
    EdgeInsetsGeometry padding = const EdgeInsets.all(16),
  }) {
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: const Color(0xFF10161C),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFF1D262E)),
      ),
      child: child,
    );
  }

  Widget _buildOfficeHubSection() {
    final config = OfficeHubConfig.resolve();
    final voices = _hubVoices?.voices ?? const <String>[];
    final defaultVoice = _hubVoices?.defaultVoice ?? '';
    final dropdownValue =
        voices.contains(_selectedVoice) ? _selectedVoice : '';

    return _buildSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Office Companion Hub',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'Chat, Quick Ask, QuickNote speech-to-text, and the phone Assistant '
            'all use the shared Office hub on DeepThought with Tailscale device '
            'authorisation and Mac speech routing. Leave the URL blank for the '
            'default tailnet endpoint.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: const Color(0xFF9AB7C8),
                ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _hubUrlController,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Hub URL override',
              hintText: OfficeHubConfig.defaultBaseUrl,
            ),
          ),
          const SizedBox(height: 12),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Spoken responses'),
            subtitle: Text(
              AppSettingsStore.get.officeHubSpeakReplies
                  ? 'On — speak replies aloud via Mac voice (WAV) across Chat, Quick Ask and Phone Assistant.'
                  : 'Off — text only on glasses and phone (skip talkback unless headphones are in).',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: const Color(0xFF9AB7C8),
                  ),
            ),
            value: AppSettingsStore.get.officeHubSpeakReplies,
            onChanged: (value) {
              PhoneAssistantService.get.setSpokenResponsesEnabled(value);
            },
          ),
          const SizedBox(height: 8),
          InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Spoken voice (from hub)',
              isDense: true,
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: dropdownValue,
                isExpanded: true,
                onChanged: (value) {
                  setState(() => _selectedVoice = value ?? '');
                },
                items: <DropdownMenuItem<String>>[
                  DropdownMenuItem<String>(
                    value: '',
                    child: Text(
                      defaultVoice.isNotEmpty
                          ? 'Hub default ($defaultVoice)'
                          : 'Hub default',
                    ),
                  ),
                  ...voices.map(
                    (v) => DropdownMenuItem<String>(
                      value: v,
                      child: Text(v),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _buildConfigChip(
                label: config.usingRuntimeBaseUrl
                    ? 'URL: override'
                    : 'URL: default tailnet',
              ),
              if (_hubHealth != null)
                _buildConfigChip(
                  label: _hubHealth!.ready ? 'Hub: ready' : 'Hub: starting',
                ),
              if (_hubIdentity != null)
                _buildConfigChip(
                  label: _hubIdentity!.authenticated
                      ? 'Auth: ${_hubIdentity!.device ?? 'ok'} (${_hubIdentity!.scopes.join('/')})'
                      : 'Auth: refused (${_hubIdentity!.reason ?? 'none'})',
                ),
              if (_hubVoices != null && _hubVoices!.defaultVoice.isNotEmpty)
                _buildConfigChip(
                  label: 'Mac voice: ${_hubVoices!.defaultVoice}',
                ),
            ],
          ),
          if (_hubProbeError != null) ...[
            const SizedBox(height: 10),
            Text(
              _hubProbeError!,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: const Color(0xFFE5988B),
                  ),
            ),
          ],
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              FilledButton(
                onPressed: _saving ? null : _save,
                child: Text(_saving ? 'Saving...' : 'Save settings'),
              ),
              FilledButton.tonal(
                onPressed: _probingHub ? null : _probeHub,
                child: Text(_probingHub ? 'Checking...' : 'Check hub'),
              ),
              TextButton(
                onPressed: _saving
                    ? null
                    : () {
                        _applyStoreValues();
                        setState(() {});
                      },
                child: const Text('Reset form'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildConfigChip({required String label}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF141A20),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0xFF28313A)),
      ),
      child: Text(label),
    );
  }

  // Fixed widths so the header labels sit directly above the switches in every row.
  static const double _switchColumnWidth = 56.0;
  static const double _switchColumnGap = 8.0;

  Widget _buildNotificationFiltersSection() {
    final packages = NotificationSettingsStore.get.recentPackages;
    return _buildSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Notification Filters',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'Suppress noisy packages or mark media apps for the Now Playing line.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: const Color(0xFF9AB7C8),
                ),
          ),
          const SizedBox(height: 12),
          if (packages.isEmpty)
            Text(
              'Recently seen apps will appear here.',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: const Color(0xFF9AB7C8),
                  ),
            )
          else ...[
            _buildSwitchColumnHeaders(),
            ...packages.take(20).map(_buildPackageRow),
          ],
        ],
      ),
    );
  }

  Widget _buildSwitchColumnHeaders() {
    const headerStyle = TextStyle(
      fontSize: 11,
      color: Color(0xFF7C8C99),
    );
    return const Row(
      children: [
        Spacer(),
        SizedBox(
          width: _switchColumnWidth,
          child: Text(
            'Playing',
            style: headerStyle,
            textAlign: TextAlign.center,
          ),
        ),
        SizedBox(width: _switchColumnGap),
        SizedBox(
          width: _switchColumnWidth,
          child: Text(
            'Mute',
            style: headerStyle,
            textAlign: TextAlign.center,
          ),
        ),
      ],
    );
  }

  Widget _buildPackageRow(NotificationPackagePreference entry) {
    final subtitleStyle = Theme.of(context).textTheme.bodySmall?.copyWith(
          color: const Color(0xFF7C8C99),
        );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (entry.isBuiltInCandidate)
            const Padding(
              padding: EdgeInsets.only(right: 8),
              child: Icon(Icons.tune, size: 18),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  entry.displayName.isNotEmpty
                      ? entry.displayName
                      : entry.packageName,
                ),
                Text(entry.packageName, style: subtitleStyle),
              ],
            ),
          ),
          SizedBox(
            width: _switchColumnWidth,
            child: Switch(
              value: entry.mediaOverride == true,
              onChanged: (value) async {
                await NotificationSettingsStore.get.setPackageMedia(
                  entry.packageName,
                  value ? true : null,
                );
                await CompanionController.get.refreshCompanionState();
              },
            ),
          ),
          const SizedBox(width: _switchColumnGap),
          SizedBox(
            width: _switchColumnWidth,
            child: Switch(
              value: entry.suppressed,
              onChanged: (value) async {
                await NotificationSettingsStore.get.setPackageSuppressed(
                  entry.packageName,
                  value,
                );
                await CompanionController.get.refreshCompanionState();
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFirmwareSettingsSection() {
    final connected = BleManager.get().isConnected;
    final settings = AppSettingsStore.get;
    final theme = Theme.of(context);
    return _buildSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Firmware Settings',
            style: theme.textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            'These choices are stored on the glasses themselves and survive '
            'an app uninstall. The companion app does not re-send them on '
            'reconnect — pick again here if you want to push the same '
            'value back to the firmware.',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: const Color(0xFF9AB7C8),
            ),
          ),
          const SizedBox(height: 16),
          _buildSettingDropdown<HeadUpMode>(
            label: 'Tilt-up behaviour',
            description:
                'What the glasses show when you tilt your head up.',
            value: settings.headUpMode == HeadUpMode.unknown
                ? null
                : settings.headUpMode,
            unsetLabel: HeadUpMode.unknown.displayLabel,
            connected: connected,
            options: const [
              HeadUpMode.companionApp,
              HeadUpMode.evenDashboard,
            ],
            optionLabel: (mode) => mode.displayLabel,
            onChanged: (mode) {
              if (mode == null) {
                return;
              }
              DeviceStatusService.get.setHeadUpMode(mode);
            },
          ),
          const SizedBox(height: 16),
          _buildSettingDropdown<DoubleTapAction>(
            label: 'Double-tap behaviour',
            description:
                'Action when you double-tap either temple. '
                '"Companion app mode switch" cycles app modes via the '
                'firmware\'s host-handled F5 20 event.',
            value: settings.doubleTapAction == DoubleTapAction.unknown
                ? null
                : settings.doubleTapAction,
            unsetLabel: DoubleTapAction.unknown.displayLabel,
            connected: connected,
            options: const [
              DoubleTapAction.companionAppModeSwitch,
              DoubleTapAction.evenDashboard,
              DoubleTapAction.doNothing,
            ],
            optionLabel: (action) => action.displayLabel,
            onChanged: (action) {
              if (action == null) {
                return;
              }
              DeviceStatusService.get.setDoubleTapAction(action);
            },
          ),
          if (!connected) ...[
            const SizedBox(height: 12),
            Text(
              'Connect the glasses to change these.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: const Color(0xFF7C8C99),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSettingDropdown<T>({
    required String label,
    required String description,
    required T? value,
    required String unsetLabel,
    required bool connected,
    required List<T> options,
    required String Function(T) optionLabel,
    required ValueChanged<T?> onChanged,
  }) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: theme.textTheme.bodyLarge),
        const SizedBox(height: 4),
        Text(
          description,
          style: theme.textTheme.bodySmall?.copyWith(
            color: const Color(0xFF9AB7C8),
          ),
        ),
        const SizedBox(height: 8),
        InputDecorator(
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
            contentPadding:
                EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<T>(
              value: value,
              hint: Text(unsetLabel),
              isExpanded: true,
              onChanged: connected ? onChanged : null,
              items: options
                  .map(
                    (option) => DropdownMenuItem<T>(
                      value: option,
                      child: Text(optionLabel(option)),
                    ),
                  )
                  .toList(growable: false),
            ),
          ),
        ),
      ],
    );
  }

  /// T3 Code thread notifications (docs/plans/t3-notifications.md). The
  /// listener is native and keeps running after the app is closed.
  Widget _buildT3NotificationsSection() {
    return _buildSectionCard(
      child: SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('T3 thread alerts'),
        subtitle: Text(
          'Notify when a T3 Code thread needs input, has finished its turn, or failed. '
          'Works without the glasses and keeps running when the app is closed.',
          style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: const Color(0xFF9AB7C8),
              ),
        ),
        value: _t3NotifyEnabled,
        onChanged: (enabled) async {
          setState(() => _t3NotifyEnabled = enabled);
          await BleManager.invokeMethod('t3NotifySetEnabled', {'enabled': enabled});
          AppLog.info('T3 thread alerts ${enabled ? 'enabled' : 'disabled'}', tag: 'T3Notify');
        },
      ),
    );
  }

  Widget _buildPermissionsSection() {
    final controller = CompanionController.get;
    return _buildSectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Permissions',
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            controller.notificationAccessEnabled
                ? 'Notification access is enabled.'
                : 'Notification access is required for Glance and Navigate.',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                  color: const Color(0xFF9AB7C8),
                ),
          ),
          const SizedBox(height: 12),
          FilledButton.tonal(
            onPressed: controller.openNotificationAccessSettings,
            child: Text(
              controller.notificationAccessEnabled
                  ? 'Open notification access'
                  : 'Enable notification access',
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Settings'),
      ),
      body: !_initialized
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                _buildOfficeHubSection(),
                const SizedBox(height: 16),
                _buildNotificationFiltersSection(),
                const SizedBox(height: 16),
                _buildFirmwareSettingsSection(),
                const SizedBox(height: 16),
                _buildT3NotificationsSection(),
                const SizedBox(height: 16),
                _buildPermissionsSection(),
              ],
            ),
    );
  }

  @override
  void dispose() {
    AppSettingsStore.get.removeListener(_handleStoreChanged);
    NotificationSettingsStore.get.removeListener(_handleStoreChanged);
    CompanionController.get.removeListener(_handleStoreChanged);
    DeviceStatusService.get.removeListener(_handleStoreChanged);
    _hubUrlController.dispose();
    super.dispose();
  }
}
