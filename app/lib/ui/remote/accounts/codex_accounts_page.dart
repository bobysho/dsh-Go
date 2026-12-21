// 「ChatGPT 账号池」: the ChatGPT-plan accounts the Host keeps for Codex, each
// with its plan, state and quota windows, and the pool channels built on them.
// Accounts come in by import (cockpit / CLIProxyAPI export, Codex auth.json);
// tapping one opens its actions.
//
// ```
//   ChatGPT 账号池                                   ⟳
//     号池渠道
//   ╭ P  ChatGPT 号池  [号池]                       › ╮
//   ╰ +  新建号池渠道                                  ╯
//     账号 · 2 个账号
//   ╭ user@example.com              [FREE]  ● 可用   ╮
//   │ 30 天  ███░░░░░░░  已用 2% · 1月15日 重置       │
//   ╰─────────────────────────────────────────────────╯
//   ╭ +  从文件导入 / 粘贴 JSON 导入                  ╮
// ```

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/agent_backend_state.dart' show agentBackendsConnectionProvider;
import '../../../state/codex_accounts_state.dart';
import '../../../state/model_channels_state.dart';
import '../../../state/providers_state.dart' show customProvidersProvider;
import '../../bots/bot_sheets.dart' show confirmDelete, showTextEditSheet;
import '../../chat/widgets/message_menu.dart' show MenuItem, MenuSheet;
import '../../common/app_sheet.dart';
import '../../common/list_page_row.dart';
import '../../common/status_chip.dart';
import '../../features/feature_widgets.dart';
import '../../providers/provider_widgets.dart' show Monogram;
import '../../shell/page_frame.dart';
import '../../theme/app_icons.dart';
import '../channels/channel_bits.dart' show ChannelTag, ChannelTags;
import 'codex_pool_form_page.dart';

class CodexAccountsPage extends ConsumerStatefulWidget {
  const CodexAccountsPage({super.key});

  static Route<void> route() => MaterialPageRoute<void>(builder: (_) => const CodexAccountsPage());

  @override
  ConsumerState<CodexAccountsPage> createState() => _CodexAccountsPageState();
}

class _CodexAccountsPageState extends ConsumerState<CodexAccountsPage> {
  /// A whole-list refresh is running (it asks the upstream once per account, one after another).
  bool _refreshing = false;

  /// Pools given to DSH were checked against the engine once this visit.
  bool _dshSynced = false;

  @override
  void initState() {
    super.initState();
    // Both lists must be in: the pools (channels) and the engine's providers they were given as.
    ref.listenManual(modelChannelsProvider, (_, _) => _syncDsh(), fireImmediately: true);
    ref.listenManual(customProvidersProvider, (_, _) => _syncDsh(), fireImmediately: true);
  }

  /// Once per visit: a pool given to DSH whose gateway address moved (its preferred port was taken)
  /// or whose models changed elsewhere gets its engine provider updated. Quiet: a failure here only
  /// means the next visit tries again.
  void _syncDsh() {
    final all = ref.read(modelChannelsProvider).value;
    if (_dshSynced || all == null || ref.read(customProvidersProvider).value == null) return;
    _dshSynced = true;
    final actions = ref.read(codexAccountActionsProvider);
    for (final channel in all.channels) {
      if (channel.pool != null && channel.dsh != null) unawaited(actions.syncPoolDsh(channel).catchError((_) {}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final async = ref.watch(codexAccountsProvider);
    final channels = ref.watch(modelChannelsProvider).value;
    final connected = ref.watch(agentBackendsConnectionProvider.select((c) => c != null));
    return AppPage.list(
      title: l10n.codexPoolTitle,
      subtitle: Text(l10n.codexPoolSubtitle),
      actions: [
        GlassIconButton(
          key: const ValueKey('codex-pool-refresh-all'),
          icon: AppIcons.refresh,
          tooltip: l10n.codexPoolRefreshAll,
          glyph: _refreshing
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Theme.of(context).colorScheme.onSurfaceVariant),
                )
              : null,
          onPressed: _refreshing || (async.value?.isEmpty ?? true) ? null : _refreshAll,
        ),
      ],
      children: [
        switch (async) {
          AsyncValue(value: final accounts?) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PoolChannels(all: channels, accounts: accounts),
              const SizedBox(height: 24),
              ListPageCard(
                key: const ValueKey('codex-pool-accounts'),
                title: accounts.isEmpty ? l10n.codexPoolAccounts : '${l10n.codexPoolAccounts} · ${l10n.codexPoolCount(accounts.length)}',
                children: [
                  for (final account in accounts)
                    _AccountTile(key: ValueKey('codex-account-${account.id}'), account: account, onTap: () => _openActions(account)),
                  if (accounts.isEmpty) ListPageRow(icon: AppIcons.account, title: l10n.codexPoolEmpty, titleMaxLines: 3),
                ],
              ),
              const SizedBox(height: 16),
              ListPageCard(
                children: [
                  ListPageRow(
                    key: const ValueKey('codex-pool-import-file'),
                    icon: AppIcons.file,
                    title: l10n.codexPoolImportFile,
                    onTap: _importFile,
                  ),
                  ListPageRow(
                    key: const ValueKey('codex-pool-import-paste'),
                    icon: AppIcons.paste,
                    title: l10n.codexPoolImportPaste,
                    onTap: _importPaste,
                  ),
                ],
              ),
            ],
          ),
          AsyncError(:final error) => FeatureMessage.error(
            title: l10n.codexPoolTitle,
            error: error,
            onRetry: () => ref.invalidate(codexAccountsProvider),
          ),
          AsyncData() when !connected => const FeatureOffline(),
          AsyncData() => FeatureMessage(icon: AppIcons.unsupported, title: l10n.modelChannelsUnsupported),
          _ => const FeatureLoading(),
        },
      ],
    );
  }

  /// Runs [action] and shows its failure (or [done], when given) at the bottom.
  Future<void> _run(Future<void> Function() action, {String Function()? done}) async {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await action();
      if (done != null) messenger?.showSnackBar(SnackBar(content: Text(done())));
    } on Object catch (error) {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.codexPoolActionFailed(_reason(error)))));
    }
  }

  Future<void> _refreshAll() async {
    setState(() => _refreshing = true);
    await _run(() => ref.read(codexAccountActionsProvider).refresh());
    if (mounted) setState(() => _refreshing = false);
  }

  Future<void> _import(String data) async {
    final l10n = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final result = await ref.read(codexAccountActionsProvider).import(data);
      Feel.tick();
      messenger?.showSnackBar(SnackBar(content: Text(l10n.codexPoolImported(result.added, result.updated))));
      // Fresh accounts have no quota yet: read it right away, in the background.
      if (result.added > 0) unawaited(ref.read(codexAccountActionsProvider).refresh().then((_) {}, onError: (_) {}));
    } on Object catch (error) {
      messenger?.showSnackBar(SnackBar(content: Text(l10n.codexPoolImportFailed(_reason(error)))));
    }
  }

  Future<void> _importFile() async {
    final PlatformFile? picked;
    try {
      picked = await FilePicker.pickFile(type: FileType.custom, allowedExtensions: const ['json']);
    } on Object {
      return;
    }
    if (picked == null) return;
    // The export is small JSON (tens of KB for a dozen accounts); read it whole.
    final text = await utf8.decodeStream(picked.readAsByteStream());
    if (mounted) await _import(text);
  }

  Future<void> _importPaste() async {
    final l10n = context.l10n;
    final text = await showTextEditSheet(
      context,
      title: l10n.codexPoolImportPaste,
      hint: l10n.codexPoolImportHint,
      multiline: true,
      action: l10n.codexPoolImportPaste,
    );
    if (text == null || text.trim().isEmpty || !mounted) return;
    await _import(text);
  }

  Future<void> _openActions(CodexAccount account) async {
    final l10n = context.l10n;
    final actions = ref.read(codexAccountActionsProvider);
    final picked = await showAppSheet<String>(
      context,
      isScrollControlled: true,
      builder: (sheet) => MenuSheet(
        preview: Text(account.email, style: Theme.of(context).textTheme.titleMedium),
        groups: [
          [
            MenuItem(icon: AppIcons.refresh, label: l10n.codexPoolRefresh, onTap: () => Navigator.pop(sheet, 'refresh')),
            MenuItem(
              icon: account.disabled ? AppIcons.power : AppIcons.pause,
              label: account.disabled ? l10n.codexPoolEnable : l10n.codexPoolDisable,
              onTap: () => Navigator.pop(sheet, 'toggle'),
            ),
            MenuItem(icon: AppIcons.edit, label: l10n.codexPoolNote, onTap: () => Navigator.pop(sheet, 'note')),
          ],
          [MenuItem(icon: AppIcons.delete, label: l10n.codexPoolRemove, onTap: () => Navigator.pop(sheet, 'remove'))],
        ],
      ),
    );
    if (!mounted) return;
    switch (picked) {
      case 'refresh':
        await _run(() => actions.refresh(id: account.id));
      case 'toggle':
        await _run(() => actions.setDisabled(account.id, disabled: !account.disabled));
      case 'note':
        final note = await showTextEditSheet(
          context,
          title: l10n.codexPoolNote,
          initial: account.note,
          maxLength: 512,
          allowEmpty: true,
        );
        if (note != null && mounted) await _run(() => actions.setNote(account.id, note.trim()));
      case 'remove':
        final sure = await confirmDelete(
          context,
          title: l10n.codexPoolRemoveTitle(account.email),
          body: l10n.codexPoolRemoveBody,
        );
        if (sure && mounted) {
          await _run(() => actions.remove(account.id));
          Feel.thud();
        }
    }
  }
}

/// The Host's reason from a failed call, or the error itself.
String _reason(Object error) => error is DshException ? error.message : '$error';

/// The pool channels on the Host and a way to make one.
class _PoolChannels extends StatelessWidget {
  const _PoolChannels({required this.all, required this.accounts});

  /// Null while the channel list loads (or on a Host without channels).
  final ModelChannels? all;
  final List<CodexAccount> accounts;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final all = this.all;
    final pools = all?.channels.where((channel) => channel.pool != null).toList() ?? const <ModelChannel>[];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListPageCard(
          key: const ValueKey('codex-pool-channels'),
          title: l10n.codexPoolChannels,
          children: [
            for (final channel in pools)
              ListPageRow(
                key: ValueKey('codex-pool-channel-${channel.id}'),
                leading: Monogram(channel.name),
                title: channel.name,
                badge: ChannelTags([ChannelTag(l10n.codexPoolTag, accent: true)]),
                subtitle: _poolSummary(l10n, channel, all!),
                subtitleMaxLines: 2,
                chevron: true,
                onTap: () => unawaited(Navigator.of(context).push(CodexPoolFormPage.route(existing: channel))),
              ),
            ListPageRow(
              key: const ValueKey('codex-pool-create'),
              icon: AppIcons.add,
              iconColor: Theme.of(context).colorScheme.primary,
              title: l10n.codexPoolCreate,
              chevron: false,
              onTap: all == null ? null : () => unawaited(Navigator.of(context).push(CodexPoolFormPage.route())),
            ),
          ],
        ),
        FeatureNote(l10n.codexPoolChannelsHint),
      ],
    );
  }

  /// 「自动 · 2 个账号 · Codex」: strategy, members, and who runs on it.
  String _poolSummary(L10n l10n, ModelChannel channel, ModelChannels all) {
    final pool = channel.pool!;
    final members = pool.accountIds.isEmpty ? l10n.codexPoolUseAll : l10n.codexPoolCount(pool.accountIds.length);
    final users = [
      for (final target in all.targets)
        if (channel.uses.contains(target.backend)) target.label,
      if (channel.dsh != null) 'DSH',
    ];
    return [
      codexPoolStrategyLabel(l10n, pool.strategy),
      members,
      users.isEmpty ? l10n.modelChannelsUnused : users.join('、'),
    ].join(' · ');
  }
}

/// One account: email, plan, state, then a bar per quota window.
class _AccountTile extends StatelessWidget {
  const _AccountTile({super.key, required this.account, required this.onTap});

  final CodexAccount account;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final (tone, state) = switch (account) {
      CodexAccount(requiresReauth: true) => (StatusTone.error, l10n.codexPoolStateReauth),
      CodexAccount(disabled: true) => (StatusTone.idle, l10n.codexPoolStateDisabled),
      _ => (StatusTone.ok, l10n.codexPoolStateOk),
    };
    final windows = account.windows;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(ListPageRow.horizontal, 12, ListPageRow.horizontal, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: Text(account.email, maxLines: 1, overflow: TextOverflow.ellipsis, style: theme.textTheme.titleSmall),
                ),
                if (account.planType case final plan?) ChannelTag(plan.toUpperCase(), accent: plan != 'free'),
                StatusChip(tone: tone, label: state),
              ],
            ),
            if (account.note.isNotEmpty)
              Text(account.note, style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
            if (account.requiresReauth && account.reauthReason != null)
              Text(
                l10n.codexPoolReauthReason(account.reauthReason!),
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
              ),
            for (final window in windows) _QuotaBar(window: window),
            if (windows.isEmpty)
              Text(
                account.quotaError ?? l10n.codexPoolQuotaUnknown,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
          ],
        ),
      ),
    );
  }
}

/// 「5 小时 ████░░ 已用 40% · 12月21日 08:30 重置」. A window past its reset time shows as unused.
class _QuotaBar extends StatelessWidget {
  const _QuotaBar({required this.window});

  final CodexQuotaWindow window;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final resetAt = window.resetAt;
    final reset = resetAt != null && resetAt.isBefore(DateTime.now());
    final used = reset ? 0 : window.usedPercent;
    // Green while plenty is left, amber past 70%, red past 90%.
    final color = used >= 90 ? scheme.error : (used >= 70 ? Colors.orange : Colors.green);
    final small = theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant);
    final localizations = MaterialLocalizations.of(context);
    final when = resetAt == null || reset
        ? null
        : '${localizations.formatShortMonthDay(resetAt)} ${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(resetAt))}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4,
      children: [
        Row(
          children: [
            Text(codexWindowLabel(l10n, window), style: small),
            const Spacer(),
            Text(l10n.codexPoolUsed(used), style: small),
          ],
        ),
        ClipRRect(
          borderRadius: BorderRadius.circular(2),
          child: LinearProgressIndicator(value: used / 100, minHeight: 4, color: color, backgroundColor: scheme.surfaceContainerHighest),
        ),
        if (when != null) Text(l10n.codexPoolResetAt(when), style: small),
      ],
    );
  }
}

/// A window by its length: 「5 小时」, 「每周」, 「30 天」.
String codexWindowLabel(L10n l10n, CodexQuotaWindow window) {
  final minutes = window.windowMinutes;
  if (minutes == null) return window.kind == 'secondary' ? l10n.codexPoolWindowWeek : l10n.codexPoolWindowHours(5);
  if (minutes == 7 * 24 * 60) return l10n.codexPoolWindowWeek;
  if (minutes % (24 * 60) == 0) return l10n.codexPoolWindowDays(minutes ~/ (24 * 60));
  return l10n.codexPoolWindowHours((minutes / 60).round());
}

/// What the pool's strategy does, in a few words.
String codexPoolStrategyLabel(L10n l10n, String strategy) => switch (strategy) {
  'round-robin' => l10n.codexPoolStrategyRoundRobin,
  'ordered' => l10n.codexPoolStrategyOrdered,
  _ => l10n.codexPoolStrategyAuto,
};
