// 「号池渠道」 form: name, models, how requests are spread, and which accounts
// take part. The Host fixes everything else of a pool channel (the ChatGPT
// Codex upstream, gateway transport, the pool key), so the API-key channel
// form does not apply; handing the pool to Codex stays on 「模型渠道」.
//
// ```
//   号池渠道                                         保存
//   名称   [ ChatGPT 号池                          ]
//   模型   [ gpt-5.6-luna                          ]
//     分配方式
//   ╭ 剩余配额多的优先                              ✓ ╮
//   │ 轮流使用                                        │
//   ╰ 按顺序，前面的用不了再用后面的                  ╯
//     参与的账号
//   ╭ 全部启用的账号                                ✓ ╮
//   ╰ a@example.com  /  b@example.com …                ╯
// ```

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../../state/codex_accounts_state.dart';
import '../../common/list_page_row.dart';
import '../../providers/provider_widgets.dart' show FormFieldBlock;
import '../../shell/page_frame.dart';
import '../../theme/app_icons.dart';
import '../channels/channel_ops.dart' show removeChannelWithConfirm;
import 'codex_accounts_page.dart' show codexPoolStrategyLabel;

/// Models a ChatGPT Free account can use today; a new pool starts with the first.
const _defaultPoolModels = ['gpt-5.6-luna'];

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
  late final _models = TextEditingController(text: (widget.existing?.models ?? _defaultPoolModels).join(', '));
  late String _strategy = widget.existing?.pool?.strategy ?? 'auto';

  /// Chosen account ids; empty means every enabled account (the Host's reading of an empty list).
  late final Set<String> _members = {...?widget.existing?.pool?.accountIds};
  bool _saving = false;
  String? _modelsError;

  @override
  void dispose() {
    _name.dispose();
    _models.dispose();
    super.dispose();
  }

  List<String> get _modelList =>
      _models.text.split(RegExp(r'[,，\s]+')).map((model) => model.trim()).where((model) => model.isNotEmpty).toList();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final accounts = ref.watch(codexAccountsProvider).value ?? const <CodexAccount>[];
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
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              FormFieldBlock(
                label: l10n.codexPoolName,
                child: TextField(
                  key: const ValueKey('codex-pool-name'),
                  controller: _name,
                  decoration: InputDecoration(hintText: l10n.codexPoolDefaultName),
                ),
              ),
              FormFieldBlock(
                label: l10n.codexPoolModels,
                helper: l10n.codexPoolModelsHint,
                error: _modelsError,
                child: TextField(
                  key: const ValueKey('codex-pool-models'),
                  controller: _models,
                  onChanged: (_) => setState(() => _modelsError = null),
                ),
              ),
            ],
          ),
        ),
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
              onTap: () => setState(_members.clear),
            ),
            for (final account in accounts)
              ListPageRow(
                key: ValueKey('codex-pool-member-${account.id}'),
                title: account.email,
                subtitle: account.planType?.toUpperCase(),
                trailing: Checkbox(
                  value: _members.contains(account.id),
                  onChanged: (_) => setState(() => _toggle(account.id)),
                ),
                onTap: () => setState(() => _toggle(account.id)),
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

  Future<void> _save() async {
    final l10n = context.l10n;
    final models = _modelList;
    if (models.isEmpty) {
      setState(() => _modelsError = l10n.codexPoolNeedModel);
      return;
    }
    final name = _name.text.trim().isEmpty ? l10n.codexPoolDefaultName : _name.text.trim();
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _saving = true);
    try {
      await ref.read(codexAccountActionsProvider).savePool(
        id: widget.existing?.id,
        name: name,
        models: models,
        note: widget.existing?.note ?? '',
        pool: ModelChannelPool(
          accountIds: _members.toList(),
          strategy: _strategy,
          floorPercent: widget.existing?.pool?.floorPercent ?? 0,
          affinity: widget.existing?.pool?.affinity ?? true,
        ),
      );
      Feel.tick();
      if (mounted) Navigator.of(context).pop();
    } on Object catch (error) {
      messenger?.showSnackBar(
        SnackBar(content: Text(l10n.codexPoolActionFailed(error is DshException ? error.message : '$error'))),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}
