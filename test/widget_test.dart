// 纯 Dart 冒烟测试(不经 Flutter 引擎,`dart test` 可直接跑):
// 配置默认值(默认端口 8001、固定 Key 形态)、Switch 自愈。
import 'package:commandcode_server/core/config_store.dart';
import 'package:test/test.dart';

void main() {
  test('默认配置:端口 8001 / 固定 Key 形态 / 重试参数', () {
    final c = AppConfig();
    expect(c.port, 8001, reason: '用户指定默认端口 8001');
    expect(c.host, '127.0.0.1');
    expect(c.apiKey, startsWith('sk-cc-'));
    expect(c.apiKey.length, greaterThan(20));
    expect(c.maxAttempts, 10);
    expect(c.switchKeyOnRetry, true);
    expect(c.streamIdleSeconds, 30);
    expect(c.nonStreamIdleSeconds, 90);
    expect(c.emptySystemPlaceholder, true);
    expect(c.cliMode, 'agent');
  });

  test('Switch 别名自愈:虚拟表必含别名指向', () {
    final c = AppConfig();
    expect(c.virtualModels.containsKey(c.switchAlias), true);
    expect(c.switchTarget, isNotEmpty);
    c.flipSwitch();
    expect(c.switchTarget, c.switchOptions[c.switchActiveIndex]);
  });

  test('Switch 选项字段可直改并同步虚拟表', () {
    final c = AppConfig();
    c.switchOptions = ['model-a', 'model-b', 'model-c'];
    c.switchActiveIndex = 2;
    c.virtualModels[c.switchAlias] = c.switchOptions[c.switchActiveIndex];
    expect(c.virtualModels[c.switchAlias], 'model-c');
    expect(c.switchTarget, 'model-c');
  });

  test('任意虚拟模型别名都可登记切换候选并翻转', () {
    final c = AppConfig();
    c.virtualModels['fast-model'] = 'gpt-5.4';
    c.switchOptionsByAlias['fast-model'] = ['gpt-5.4', 'gpt-5.4-mini'];
    c.switchActiveByAlias['fast-model'] = 0;

    expect(c.isSwitchable('fast-model'), true);
    expect(c.isSwitchable(c.switchAlias), true); // 默认 Switch 别名仍可切换
    expect(c.isSwitchable('unknown-alias'), false);

    c.flipSwitch('fast-model');
    expect(c.virtualModels['fast-model'], 'gpt-5.4-mini');
    c.flipSwitch('fast-model');
    expect(c.virtualModels['fast-model'], 'gpt-5.4');

    // 无参翻转仍作用于 Switch 别名
    c.flipSwitch();
    expect(
      c.switchTarget,
      c.optionsOf(c.switchAlias)[c.activeIndexOf(c.switchAlias)],
    );

    // 只有 1 个候选的别名不算可切换,翻转无副作用
    c.switchOptionsByAlias['solo-alias'] = ['only/model'];
    c.virtualModels['solo-alias'] = 'only/model';
    expect(c.isSwitchable('solo-alias'), false);
    c.flipSwitch('solo-alias');
    expect(c.virtualModels['solo-alias'], 'only/model');
  });
}