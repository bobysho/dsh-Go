// The ChatGPT account pool against a fake Host: the account cards (plan, state,
// quota bars, re-auth reason), the per-account menu, the pool-channel form and
// what it saves, and the page laid out without overflow on a 375 phone and a
// 1280 window, light and dark.

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/codex_accounts_state.dart';
import 'package:dsh_app/state/model_channels_state.dart';
import 'package:dsh_app/ui/remote/accounts/codex_accounts_page.dart';
import 'package:dsh_app/ui/remote/accounts/codex_pool_form_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../shell/golden_harness.dart' show goldenApp, loadGoldenFonts;

final _later = DateTime.now().add(const Duration(days: 20));

final _free = CodexAccount(
  id: 'acct-0000000001',
  email: 'regimen@example.com',
  planType: 'free',
  windows: [CodexQuotaWindow(kind: 'primary', usedPercent: 2, windowMinutes: 43200, resetAt: _later)],
  usedPercent: 2,
);

final _plus = CodexAccount(
  id: 'acct-0000000002',
  email: 'hosanna@example.com',
  planType: 'plus',
  note: '主力',
  windows: [
    CodexQuotaWindow(kind: 'primary', usedPercent: 65, windowMinutes: 300, resetAt: _later),
    CodexQuotaWindow(kind: 'secondary', usedPercent: 92, windowMinutes: 10080, resetAt: _later),
  ],
  usedPercent: 92,
);

const _spent = CodexAccount(
  id: 'acct-0000000003',
  email: 'spent@example.com',
  requiresReauth: true,
  reauthReason: 'refresh-token-reused',
  disabled: true,
);

const _poolChannel = ModelChannel(
  id: 'chatgpt-pool',
  name: 'ChatGPT 号池',
  endpoints: {'responses': 'https://chatgpt.com/backend-api/codex'},
  models: ['gpt-5.6-luna'],
  keyTail: 'abcd',
  fits: {'codex'},
  uses: {'codex'},
  pool: ModelChannelPool(accountIds: ['acct-0000000001'], strategy: 'round-robin'),
);

const _channels = ModelChannels(
  channels: [_poolChannel],
  targets: [ModelChannelTarget(backend: 'codex', label: 'Codex', installed: true)],
  gateway: AgentGatewayStatus(running: true),
);

/// What the fake Host was asked.
class _Host {
  final calls = <String>[];
  final pools = <(String? id, String name, List<String> models, ModelChannelPool pool)>[];
}

class _FakeActions extends CodexAccountActions {
  _FakeActions(super.ref, this.host);

  final _Host host;

  @override
  Future<CodexAccount> setDisabled(String id, {required bool disabled}) async {
    host.calls.add('disable $id $disabled');
    return _free;
  }

  @override
  Future<List<CodexAccount>> refresh({String? id}) async {
    host.calls.add('refresh ${id ?? 'all'}');
    return [_free];
  }

  @override
  Future<ModelChannel> savePool({
    String? id,
    required String name,
    required List<String> models,
    required ModelChannelPool pool,
    String note = '',
  }) async {
    host.pools.add((id, name, models, pool));
    return _poolChannel;
  }
}

List<Override> _overrides(_Host host, {List<CodexAccount>? accounts}) => [
  codexAccountsProvider.overrideWith((ref) async => accounts ?? [_free, _plus, _spent]),
  modelChannelsProvider.overrideWith((ref) async => _channels),
  codexAccountActionsProvider.overrideWith((ref) => _FakeActions(ref, host)),
];

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _pump(
  WidgetTester tester,
  Widget home,
  List<Override> overrides, {
  Size size = const Size(375, 1600),
  Brightness brightness = Brightness.light,
}) async {
  await tester.runAsync(loadGoldenFonts);
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = size * 2;
  tester.view.padding = const FakeViewPadding(top: 64, bottom: 48);
  tester.view.viewPadding = const FakeViewPadding(top: 64, bottom: 48);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(goldenApp(home: home, brightness: brightness, overrides: overrides));
  await _settle(tester);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('account cards show plan, state, quota windows and why one must sign in again', (tester) async {
    await _pump(tester, const CodexAccountsPage(), _overrides(_Host()));
    final l10n = appL10n;
    expect(find.text('regimen@example.com'), findsOneWidget);
    expect(find.text('FREE'), findsOneWidget);
    expect(find.text('PLUS'), findsOneWidget);
    expect(find.text(l10n.codexPoolWindowDays(30)), findsOneWidget);
    expect(find.text(l10n.codexPoolWindowHours(5)), findsOneWidget);
    expect(find.text(l10n.codexPoolWindowWeek), findsOneWidget);
    expect(find.text(l10n.codexPoolUsed(92)), findsOneWidget);
    expect(find.text(l10n.codexPoolStateReauth), findsOneWidget);
    expect(find.text(l10n.codexPoolReauthReason('refresh-token-reused')), findsOneWidget);
    expect(find.text('主力'), findsOneWidget);
    // The pool channel, tagged, with its strategy and who runs on it.
    expect(find.text('ChatGPT 号池'), findsOneWidget);
    expect(find.textContaining(l10n.codexPoolStrategyRoundRobin), findsOneWidget);
    expect(find.text(l10n.codexPoolTag), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an account menu disables it; the toolbar refreshes every quota', (tester) async {
    final host = _Host();
    await _pump(tester, const CodexAccountsPage(), _overrides(host));
    final l10n = appL10n;
    await tester.tap(find.text('regimen@example.com'));
    await _settle(tester);
    await tester.tap(find.text(l10n.codexPoolDisable));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('codex-pool-refresh-all')));
    await _settle(tester);
    expect(host.calls, ['disable acct-0000000001 true', 'refresh all']);
  });

  testWidgets('the pool form saves name, models, strategy and the chosen accounts', (tester) async {
    final host = _Host();
    await _pump(tester, const CodexPoolFormPage(), _overrides(host));
    final l10n = appL10n;
    await tester.enterText(find.byKey(const ValueKey('codex-pool-name')), 'My pool');
    await tester.enterText(find.byKey(const ValueKey('codex-pool-models')), 'gpt-5.6-luna, gpt-6-luna');
    await tester.tap(find.text(l10n.codexPoolStrategyOrdered));
    await tester.tap(find.byKey(const ValueKey('codex-pool-member-acct-0000000002')));
    await _settle(tester);
    await tester.tap(find.byKey(const ValueKey('codex-pool-save')));
    await _settle(tester);
    final (id, name, models, pool) = host.pools.single;
    // Records compare lists by identity, so lists are checked on their own.
    expect((id, name, pool.strategy), (null, 'My pool', 'ordered'));
    expect(models, ['gpt-5.6-luna', 'gpt-6-luna']);
    expect(pool.accountIds, ['acct-0000000002']);
  });

  testWidgets('the pool form will not save without a model', (tester) async {
    final host = _Host();
    await _pump(tester, const CodexPoolFormPage(), _overrides(host));
    final l10n = appL10n;
    await tester.enterText(find.byKey(const ValueKey('codex-pool-models')), ' , ');
    await tester.tap(find.byKey(const ValueKey('codex-pool-save')));
    await _settle(tester);
    expect(find.text(l10n.codexPoolNeedModel), findsOneWidget);
    expect(host.pools, isEmpty);
  });

  for (final size in const [Size(375, 1600), Size(1280, 1000)]) {
    for (final brightness in Brightness.values) {
      testWidgets('lays out without overflow at ${size.width.toInt()} ${brightness.name}', (tester) async {
        await _pump(tester, const CodexAccountsPage(), _overrides(_Host()), size: size, brightness: brightness);
        expect(tester.takeException(), isNull);
        await _pump(tester, const CodexPoolFormPage(existing: _poolChannel), _overrides(_Host()), size: size, brightness: brightness);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('no accounts: the page says how to add some', (tester) async {
    await _pump(tester, const CodexAccountsPage(), _overrides(_Host(), accounts: const []));
    final l10n = appL10n;
    expect(find.text(l10n.codexPoolEmpty), findsOneWidget);
  });
}
