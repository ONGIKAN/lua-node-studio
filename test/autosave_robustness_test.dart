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
      await c.restoreAutosave();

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
      await c.restoreAutosave();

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
        await c.restoreAutosave();

        expect(c.graph.nodes.map((n) => n.id).toList(), equals(beforeIds),
            reason: '$body 解析失败应保留当前图');
        expect(c.graph.links.length, equals(beforeLinks));
        expect(c.canUndo, isFalse);
        expect(c.canRedo, isFalse);
      }
      dir.deleteSync(recursive: true);
    });

    test('结构错乱对象：不抛异常，坏节点跳过，悬空连线被剔除', () async {
      final dir = Directory.systemTemp.createTempSync('p13_malformed_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      // 节点 1：id 为 null → 跳过；节点 2：空对象 → id/type 为空 → 跳过。
      // links 里的 a->b 两端均不存在 → pruneDanglingLinks 剔除；
      // edges 键不被 fromJson 读取（模型用 links 键），不产生连线。
      await writeAutosave(
        dir,
        '{"nodes": [{"id": null}, {}], '
        '"links": [{"from": "a", "to": "b", "fromPort": "o", "toPort": "i"}], '
        '"edges": [{"from": "a", "to": "b"}]}',
      );
      await c.restoreAutosave();

      expect(c.graph.nodes, isEmpty,
          reason: '坏节点应被防御式跳过：${c.graph.nodes.map((n) => n.id).toList()}');
      expect(c.graph.links, isEmpty,
          reason: '指向不存在节点的悬空连线应被剔除：'
              '${c.graph.links.map((l) => "${l.fromNode}->${l.toNode}").toList()}');
      final ids = c.graph.nodes.map((n) => n.id).toSet();
      for (final l in c.graph.links) {
        expect(ids.contains(l.fromNode), isTrue, reason: '连线起点应存在');
        expect(ids.contains(l.toNode), isTrue, reason: '连线终点应存在');
      }
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);
      dir.deleteSync(recursive: true);
    });
  });
}
