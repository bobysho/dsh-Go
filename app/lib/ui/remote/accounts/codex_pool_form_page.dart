// 「号池渠道」 form: name, models, how requests are spread, and which accounts
// take part. The models come from the upstream catalog of the pool's accounts
// (asked on open and on demand), not typed: each account only serves what its
// ChatGPT plan lists. The Host fixes everything else of a pool channel (the
// ChatGPT Codex upstream, gateway transport, the pool key), so the API-key
// channel form does not apply; handing the pool to an agent stays on 「模型渠道」.
//
// ```
//   号池渠道                                         保存
//   名称   [ ChatGPT 号池                          ]
//     模型                                     ⟳ 重新获取
//   ╭ GPT-6-Luna                                   ☑ ╮
//   │ gpt-6-luna · 2/2 个账号可用 · 272K 上下文       │
//   │ GPT-5.6-Luna                                 ☐ │
//   ╰ 显示隐藏模型（3）                               ╯
//     分配方式
//   ╭ 剩余配额多的优先                              ✓ ╮
//   │ 轮流使用                                        │
//   ╰ 按顺序，前面的用不了再用后面的                  ╯
//     参与的账号
//   ╭ 全部启用的账号                                ✓ ╮
//   ╰ a@example.com  /  b@example.com …                ╯
//   ╭ 交给 DSH 主聊天                              (●) ╮
//   ╰ 主聊天的模型选择里会出现这个号池的模型…          ╯
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/codex_accounts_state.dart';
import '../../../state/providers_state.dart' show customProvidersProvider;
import '../../common/list_page_row.dart';
import '../../features/feature_widgets.dart' show FeatureNote;
import '../../providers/provider_widgets.dart' show FormFieldBlock;
import '../../shell/page_frame.dart';
import '../../theme/app_icons.dart';
import '../channels/channel_ops.dart' show removeChannelWithConfirm;
import 'codex_accounts_page.dart' show codexPoolStrategyLabel;

/// Strategies the Host knows (codex-pool.js POOL_STRATEGIES), in the order shown.
const _strategies = ['auto', 'round-robin', 'ordered'];

class CodexPoolFormPage extends ConsumerStatefulWidget {
  const CodexPoolFormPage({super.key, this.existing});

  static Route<void> route({ModelChannel? existing}) =>
      MaterialPageRoute<void>(builder: (_) => CodexPoolFormPage(existing: existing));

  /// The pool channel to edit; null makes a new one.
  final ModelChannel? existing;

  @override
  ConsumerState<CodexPoolFormPage> createState() => _CodexPoolFormPageState();
}

class _CodexPoolFormPageState extends ConsumerState<CodexPoolFormPage> {
  late final _name = TextEditingController(text: widget.existing?.name);
  late String _strategy = widget.existing?.pool?.strategy ?? 'auto';

  /// Chosen account ids; empty means every enabled account (the Host's reading of an empty list).
  late final Set<String> _members = {...?widget.existing?.pool?.accountIds};

  /// Ticked model ids, in the order they were ticked; an edited pool starts with its saved ones.
  late final List<String> _models = [...?widget.existing?.models];

  /// The last upstream catalog of the pool's accounts; null until one arrived.
  CodexModelCatalog? _catalog;

  /// Why the last catalog request failed, when it did.
  String? _catalogError;
  bool _fetching = false;

  /// Hidden (non-listed) catalog models are folded away until asked for.
  bool _showHidden = false;
  bool _saving = false;
  String? _modelsError;

  /// The pool is (to be) given to the DSH engine, so the main chat can pick its models.
  late bool _giveDsh = widget.existing?.dsh != null;

  @override
  void initState() {
    super.initState();
    // Ask the upstream right away: the form is useless without knowing what the accounts can serve.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_fetchModels());
    });
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  /// Reads the catalog of the chosen accounts. A new pool with nothing ticked yet gets the listed
  /// models every asked account can use; an edited pool keeps its own choice.
  Future<void> _fetchModels() async {
    setState(() {
      _fetching = true;
      _catalogError = null;
    });
    try {
      final catalog = await ref.read(codexAccountActionsProvider).models(_members.toList());
      if (!mounted) return;
      setState(() {
        _catalog = catalog;
        if (_models.isEmpty) {
          _models.addAll([
            for (final model in catalog.models)
              if (model.listed && model.accounts == catalog.asked) model.id,
          ]);
        }
        _modelsError = null;
      });
    } on Object catch (error) {
      if (mounted) setState(() => _catalogError = error is DshException ? error.message : '$error');
    } finally {
      if (mounted) setState(() => _fetching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final accounts = ref.watch(codexAccountsProvider).value ?? const <CodexAccount>[];
    // Kept loaded: giving the pool to DSH edits the engine's provider list.
    ref.watch(customProvidersProvider);
    final existing = widget.existing;
    return AppPage.list(
      title: existing == null ? l10n.codexPoolCreate : l10n.codexPoolEdit,
      actions: [
        TextButton(
          key: const ValueKey('codex-pool-save'),
          onPressed: _saving ? null : _save,
          child: Text(l10n.commonSave),
        ),
      ],
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: FormFieldBlock(
            label: l10n.codexPoolName,
            child: TextField(
              key: const ValueKey('codex-pool-name'),
              controller: _name,
              decoration: InputDecoration(hintText: l10n.codexPoolDefaultName),
            ),
          ),
        ),
        _ModelPicker(
          catalog: _catalog,
          error: _catalogError,
          fetching: _fetching,
          noAccounts: accounts.isEmpty,
          selected: _models,
          showHidden: _showHidden,
          missingError: _modelsError,
          onFetch: _fetchModels,
          onToggle: (id) => setState(() {
            if (!_models.remove(id)) _models.add(id);
            _modelsError = null;
          }),
          onShowHidden: () => setState(() => _showHidden = !_showHidden),
        ),
        const SizedBox(height: 24),
        ListPageCard(
          title: l10n.codexPoolStrategy,
          children: [
            for (final strategy in _strategies)
              ListPageRow(
                key: ValueKey('codex-pool-strategy-$strategy'),
                title: codexPoolStrategyLabel(l10n, strategy),
                trailing: _strategy == strategy ? const Icon(AppIcons.selected) : null,
                // A choice in place, not a page to open.
                chevron: false,
                onTap: () => setState(() => _strategy = strategy),
              ),
          ],
        ),
        const SizedBox(height: 24),
        ListPageCard(
          title: l10n.codexPoolMembers,
          children: [
            ListPageRow(
              key: const ValueKey('codex-pool-members-all'),
              title: l10n.codexPoolUseAll,
              trailing: _members.isEmpty ? const Icon(AppIcons.selected) : null,
              chevron: false,
              onTap: () => _changeMembers(_members.clear),
            ),
            for (final account in accounts)
              ListPageRow(
                key: ValueKey('codex-pool-member-${account.id}'),
                title: account.email,
                subtitle: account.planType?.toUpperCase(),
                trailing: Checkbox(
                  value: _members.contains(account.id),
                  onChanged: (_) => _changeMembers(() => _toggle(account.id)),
                ),
                onTap: () => _changeMembers(() => _toggle(account.id)),
              ),
          ],
        ),
        const SizedBox(height: 24),
        ListPageCard(
          children: [
            ListPageRow(
              key: const ValueKey('codex-pool-give-dsh'),
              title: l10n.codexPoolGiveDsh,
              subtitle: l10n.codexPoolGiveDshHint,
              subtitleMaxLines: 3,
              trailing: Switch(value: _giveDsh, onChanged: (on) => setState(() => _giveDsh = on)),
              onTap: () => setState(() => _giveDsh = !_giveDsh),
            ),
          ],
        ),
        if (existing != null) ...[
          const SizedBox(height: 24),
          ListPageCard(
            children: [
              ListPageRow(
                key: const ValueKey('codex-pool-remove'),
                icon: AppIcons.delete,
                title: l10n.modelChannelRemove,
                danger: true,
                chevron: false,
                onTap: () async {
                  if (await removeChannelWithConfirm(context, ref, existing) && context.mounted) {
                    Navigator.of(context).pop();
                  }
                },
              ),
            ],
          ),
        ],
      ],
    );
  }

  void _toggle(String id) {
    if (!_members.remove(id)) _members.add(id);
  }

  /// Other accounts can serve other models, so the catalog is read again for the new set.
  void _changeMembers(VoidCallback change) {
    setState(change);
    unawaited(_fetchModels());
  }

  Future<void> _save() async {
    final l10n = context.l10n;
    if (_models.isEmpty) {
      setState(() => _modelsError = l10n.codexPoolNeedModel);
      return;
    }
    final name = _name.text.trim().isEmpty ? l10n.codexPoolDefaultName : _name.text.trim();
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _saving = true);
    final actions = ref.read(codexAccountActionsProvider);
    // The catalog's context windows go to the engine with the models (the engine sizes prompts by them).
    final contextWindows = {
      for (final model in _catalog?.models ?? const <CodexCatalogModel>[]) model.id: ?model.contextWindow,
    };
    ModelChannel saved;
    try {
      saved = await actions.savePool(
        id: widget.existing?.id,
        name: name,
        models: List.of(_models),
        note: widget.existing?.note ?? '',
        pool: ModelChannelPool(
          accountIds: _members.toList(),
          strategy: _strategy,
          floorPercent: widget.existing?.pool?.floorPercent ?? 0,
          affinity: widget.existing?.pool?.affinity ?? true,
        ),
      );
    } on Object catch (error) {
      messenger?.showSnackBar(
        SnackBar(content: Text(l10n.codexPoolActionFailed(error is DshException ? error.message : '$error'))),
      );
      if (mounted) setState(() => _saving = false);
      return;
    }
    try {
      // The pool is saved either way; the DSH side follows the switch (and the new models).
      if (_giveDsh && saved.dsh == null) {
        await actions.givePoolToDsh(saved, contextWindows: contextWindows);
      } else if (!_giveDsh && saved.dsh != null) {
        await actions.takePoolFromDsh(saved);
      } else if (_giveDsh) {
        await actions.syncPoolDsh(saved, contextWindows: contextWindows);
      }
      Feel.tick();
      if (mounted) Navigator.of(context).pop();
    } on Object catch (error) {
      messenger?.showSnackBar(
        SnackBar(content: Text(l10n.codexPoolDshFailed(error is DshException ? error.message : '$error'))),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

/// The models card: the upstream catalog with a tick per model, listed ones first and hidden ones
/// folded; ticked models the catalog no longer has stay visible so they can be unticked.
class _ModelPicker extends StatelessWidget {
  const _ModelPicker({
    required this.catalog,
    required this.error,
    required this.fetching,
    required this.noAccounts,
    required this.selected,
    required this.showHidden,
    required this.missingError,
    required this.onFetch,
    required this.onToggle,
    required this.onShowHidden,
  });

  final CodexModelCatalog? catalog;
  final String? error;
  final bool fetching;

  /// No account on the Host: nothing to ask.
  final bool noAccounts;
  final List<String> selected;
  final bool showHidden;

  /// 「至少选一个模型」 after a save without one.
  final String? missingError;
  final VoidCallback onFetch;
  final ValueChanged<String> onToggle;
  final VoidCallback onShowHidden;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final catalog = this.catalog;
    final models = catalog?.models ?? const <CodexCatalogModel>[];
    final listed = models.where((model) => model.listed).toList();
    final hidden = models.where((model) => !model.listed).toList();
    final known = models.map((model) => model.id).toSet();
    final missing = selected.where((id) => !known.contains(id)).toList();

    ListPageRow modelRow(CodexCatalogModel model) => ListPageRow(
      key: ValueKey('codex-pool-model-${model.id}'),
      title: model.name,
      subtitle: [
        model.id,
        l10n.codexPoolModelAccounts(model.accounts, catalog!.asked),
        if (model.contextWindow case final window?) l10n.codexPoolContext(window ~/ 1000),
      ].join(' · '),
      // A model only some accounts serve is flagged: requests on the others would fail.
      subtitleColor: model.accounts < catalog.asked ? theme.colorScheme.error : null,
      trailing: Checkbox(value: selected.contains(model.id), onChanged: (_) => onToggle(model.id)),
      onTap: () => onToggle(model.id),
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListPageCard(
          key: const ValueKey('codex-pool-models'),
          title: l10n.codexPoolModels,
          children: [
            ListPageRow(
              key: const ValueKey('codex-pool-fetch-models'),
              icon: AppIcons.refresh,
              title: fetching
                  ? l10n.codexPoolFetchingModels
                  : (catalog == null ? l10n.codexPoolFetchModels : l10n.codexPoolRefetchModels),
              subtitle: noAccounts ? l10n.codexPoolNoAccountsForModels : null,
              trailing: fetching
                  ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : null,
              chevron: false,
              onTap: fetching || noAccounts ? null : onFetch,
            ),
            for (final model in listed) modelRow(model),
            for (final id in missing)
              ListPageRow(
                key: ValueKey('codex-pool-model-$id'),
                title: id,
                subtitle: l10n.codexPoolModelMissing,
                subtitleColor: theme.colorScheme.error,
                trailing: Checkbox(value: true, onChanged: (_) => onToggle(id)),
                onTap: () => onToggle(id),
              ),
            if (hidden.isNotEmpty)
              ListPageRow(
                key: const ValueKey('codex-pool-show-hidden'),
                title: showHidden ? l10n.codexPoolHideHidden : l10n.codexPoolShowHidden(hidden.length),
                chevron: false,
                onTap: onShowHidden,
              ),
            if (showHidden) for (final model in hidden) modelRow(model),
          ],
        ),
        if (missingError != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
            child: Text(missingError!, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.error)),
          ),
        if (error != null)
          FeatureNote(l10n.codexPoolModelsFailed(error!))
        else if (catalog != null && catalog.failed.isNotEmpty)
          FeatureNote(l10n.codexPoolModelsSomeFailed(catalog.failed.join('、')))
        else
          FeatureNote(l10n.codexPoolModelsFromUpstream),
      ],
    );
  }
}
