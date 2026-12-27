import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lua_node_studio/l10n/l10n.dart';
import 'package:lua_node_studio/state/graph_controller.dart';
import 'package:lua_node_studio/storage/project_store.dart';

void main() {
  setUp(() => L10n.setLanguage(AppLanguage.zh));
  tearDown(() => L10n.setLanguage(AppLanguage.zh));

  group('P13-A 自动保存坏输入容错', () {
    Future<void> writeAutosave(Directory dir, String body) =>
        File('${dir.path}/__autosave.json').writeAsString(body);

    test('空文件（0 字节）：不抛异常，当前图原样保留，无可撤销记录', () async {
      final dir = Directory.systemTemp.createTempSync('p13_empty_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      final beforeIds = c.graph.nodes.map((n) => n.id).toList();
      final beforeLinks = c.graph.links.length;

      await writeAutosave(dir, '');
      final ok = await c.restoreAutosave();

      expect(ok, isFalse, reason: '解析失败未换图应返回 false');
      expect(c.graph.nodes.map((n) => n.id).toList(), equals(beforeIds),
          reason: '解析失败应回退保留当前图：${c.graph.nodes.map((n) => n.id).toList()}');
      expect(c.graph.links.length, equals(beforeLinks),
          reason: '解析失败不应改动既有连线');
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);
      dir.deleteSync(recursive: true);
    });

    test('半截 JSON：不抛异常，当前图原样保留，无可撤销记录', () async {
      final dir = Directory.systemTemp.createTempSync('p13_half_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      final beforeIds = c.graph.nodes.map((n) => n.id).toList();
      final beforeLinks = c.graph.links.length;

      await writeAutosave(dir, '{"nodes": [{"id":');
      final ok = await c.restoreAutosave();

      expect(ok, isFalse, reason: '解析失败未换图应返回 false');
      expect(c.graph.nodes.map((n) => n.id).toList(), equals(beforeIds));
      expect(c.graph.links.length, equals(beforeLinks));
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);
      dir.deleteSync(recursive: true);
    });

    test('非对象 JSON（数组 / 字符串）：不抛异常，当前图原样保留', () async {
      final dir = Directory.systemTemp.createTempSync('p13_nonobj_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      final beforeIds = c.graph.nodes.map((n) => n.id).toList();
      final beforeLinks = c.graph.links.length;

      for (final body in ['[1,2,3]', '"hello"']) {
        await writeAutosave(dir, body);
        final ok = await c.restoreAutosave();

        expect(ok, isFalse, reason: '$body 解析失败未换图应返回 false');
        expect(c.graph.nodes.map((n) => n.id).toList(), equals(beforeIds),
            reason: '$body 解析失败应保留当前图');
        expect(c.graph.links.length, equals(beforeLinks));
        expect(c.canUndo, isFalse);
        expect(c.canRedo, isFalse);
      }
      dir.deleteSync(recursive: true);
    });

    test('结构错乱对象：坏空图被守护拒绝，当前图保留、栈脏不动、状态栏提示', () async {
      final dir = Directory.systemTemp.createTempSync('p13_malformed_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      final beforeIds = c.graph.nodes.map((n) => n.id).toList();
      final beforeLinks = c.graph.links.length;
      // 节点 1：id 为 null → 跳过；节点 2：空对象 → id/type 为空 → 跳过。
      // links 里的 a->b 两端均不存在 → pruneDanglingLinks 剔除；
      // edges 键不被 fromJson 读取（模型用 links 键），不产生连线。
      await writeAutosave(
        dir,
        '{"nodes": [{"id": null}, {}], '
        '"links": [{"from": "a", "to": "b", "fromPort": "o", "toPort": "i"}], '
        '"edges": [{"from": "a", "to": "b"}]}',
      );
      final ok = await c.restoreAutosave();

      expect(ok, isFalse, reason: '坏空图被拒绝应返回 false');
      // 拒绝路径：当前图原样保留，不被空图替换。
      expect(c.graph.nodes.map((n) => n.id).toList(), equals(beforeIds),
          reason: '被守护拒绝时应保留当前画布：'
              '${c.graph.nodes.map((n) => n.id).toList()}');
      expect(c.graph.links.length, equals(beforeLinks),
          reason: '被拒绝时不应改动既有连线');
      // 拒绝路径不清栈：不压栈也不清栈。
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);
      // 状态栏给出损坏提示；脏标记不动。
      expect(c.statusMessage,
          L10n.t('自动保存损坏，已保留当前内容',
              'Auto-save is corrupted; current work kept'));
      expect(c.dirty, isFalse, reason: '拒绝路径不应改动未保存标记');
      dir.deleteSync(recursive: true);
    });

    test('部分合法节点：降级恢复照常被接受（1 个合法节点 + 2 个坏节点 + 悬空连线）', () async {
      final dir = Directory.systemTemp.createTempSync('p13_partial_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      await writeAutosave(
        dir,
        '{"nodes": [{"id": "r1", "type": "start", "x": 40, "y": 280}, '
        '{"id": null}, {}], '
        '"links": [{"from": "a", "to": "b", "fromPort": "o", "toPort": "i"}]}',
      );
      final ok = await c.restoreAutosave();

      expect(ok, isTrue, reason: '含合法节点的降级图应被接受并换图');
      expect(c.graph.nodes.length, greaterThanOrEqualTo(1),
          reason: '合法节点应留在图里：${c.graph.nodes.map((n) => n.id).toList()}');
      expect(c.graph.nodes.any((n) => n.id == 'r1'), isTrue,
          reason: '合法节点 r1 应保留在图里');
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);
      final ids = c.graph.nodes.map((n) => n.id).toSet();
      for (final l in c.graph.links) {
        expect(ids.contains(l.fromNode), isTrue, reason: '连线起点应存在');
        expect(ids.contains(l.toNode), isTrue, reason: '连线终点应存在');
      }
      dir.deleteSync(recursive: true);
    });
  });
}
