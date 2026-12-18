import 'package:flutter_test/flutter_test.dart';
import 'package:lua_node_studio/l10n/l10n.dart';
import 'package:lua_node_studio/models/graph.dart';
import 'package:lua_node_studio/samples/sample_catalog.dart';
import 'package:lua_node_studio/state/graph_controller.dart';

void main() {
  setUp(() => L10n.setLanguage(AppLanguage.zh));
  tearDown(() => L10n.setLanguage(AppLanguage.zh));

  group('L2-01 连线数据类型校验', () {
    late Map<String, String> ids;

    GraphController makeController() {
      final c = GraphController();
      String add(String type) => c.addNode(type, Offset.zero).id;
      ids = {
        'text': add('text'),
        'logic': add('logic'),
        'bool': add('bool'),
        'if': add('if'),
        'number': add('number'),
        'for': add('for'),
        'var': add('var'),
      };
      return c;
    }

    test('字符串输出不能连到布尔输入；布尔→布尔、数字→数字可连', () {
      final c = makeController();
      final g = c.graph;

      // text(string) → logic.a(boolean)：类型不匹配，拒绝。
      expect(c.connect(ids['text']!, 'value', ids['logic']!, 'a'), isFalse);
      expect(g.links.where((l) => l.fromNode == ids['text']), isEmpty);

      // bool(boolean) → if.cond(boolean)：同类型，放行。
      expect(c.connect(ids['bool']!, 'value', ids['if']!, 'cond'), isTrue);

      // number → for.from(number)：同类型，放行。
      expect(c.connect(ids['number']!, 'value', ids['for']!, 'from'), isTrue);

      // text(string) → for.from(number)：类型不匹配，拒绝。
      expect(c.connect(ids['text']!, 'value', ids['for']!, 'from'), isFalse);
    });

    test('any 端口可连到数字端口；自连被拒绝', () {
      final c = makeController();
      // var(any) → for.to(number)：any 通配，放行。
      expect(c.connect(ids['var']!, 'value', ids['for']!, 'to'), isTrue);

      // 自连：与控制器既有规则一致，拒绝。
      expect(c.connect(ids['text']!, 'value', ids['text']!, 'value'), isFalse);
    });
  });

  group('L2-03 撤销栈空快照清理', () {
    test('字段写回原值 / 字面量写回原值都不压栈', () {
      final c = GraphController();
      expect(c.canUndo, isFalse);

      // 原值相同：无变更，不压快照。
      c.setField('assign_sum', 'name', 'sum');
      expect(c.canUndo, isFalse);

      // 真实改值：正常压栈。
      c.setField('assign_sum', 'name', 'total');
      expect(c.canUndo, isTrue);

      c.dispose();
    });

    test('字面量同值回写不压栈；真实改值压栈', () {
      final c = GraphController();
      c.setLiteral('print1', 'value', '"sum =", sum');
      expect(c.canUndo, isFalse);

      c.setLiteral('print1', 'value', '"结果"');
      expect(c.canUndo, isTrue);

      c.dispose();
    });

    test('删除不存在的节点 / 断开不存在节点的连线都不压栈', () {
      final c = GraphController();
      c.deleteNode('nope');
      expect(c.canUndo, isFalse);

      c.unlinkNode('nope');
      expect(c.canUndo, isFalse);

      // 真实删除 / 断开：正常压栈。
      c.deleteNode('print1');
      expect(c.canUndo, isTrue);

      c.dispose();
    });

    test('重复建立完全相同的连线不压空快照', () {
      final c = GraphController();
      // var_i.value → math_add.b 已是既有连线，重复连一次应视为无操作。
      expect(c.connect('var_i', 'value', 'math_add', 'b'), isTrue);
      expect(c.canUndo, isFalse);

      c.dispose();
    });
  });

  group('L2-04 悬空连线清理', () {
    test('func 参数收缩后，指向已消失 pN 端口的旧连线被剔除', () {
      final c = GraphController();
      final f = c.addNode('func', Offset.zero);
      final downstream = c.addNode('for', Offset.zero);

      c.setField(f.id, 'params', 'a, b');
      expect(c.connect(f.id, 'p0', downstream.id, 'from'), isTrue);
      expect(c.connect(f.id, 'p1', downstream.id, 'to'), isTrue);
      outgoing() =>
          c.graph.links.where((l) => l.fromNode == f.id).toList();
      expect(outgoing().length, 2);

      // 参数收缩为只剩 a：指向 p1 的悬空线被清掉，p0 保留。
      c.setField(f.id, 'params', 'a');
      expect(outgoing().where((l) => l.fromPort == 'p1'), isEmpty);
      expect(outgoing().where((l) => l.fromPort == 'p0'), hasLength(1));

      c.dispose();
    });

    test('fromJson 剔除指向未知节点 / 未知端口的悬空连线', () {
      final g = NodeGraph.fromJson({
        'name': '坏图',
        'nodes': [
          {'id': 'a', 'type': 'number', 'x': 0, 'y': 0},
          {'id': 'b', 'type': 'print', 'x': 1, 'y': 1},
        ],
        'links': [
          // 指向不存在的节点 nX
          {'from': 'a', 'fromPort': 'value', 'to': 'nX', 'toPort': 'in'},
          // 指向 b 上不存在的端口 'nope'
          {'from': 'a', 'fromPort': 'value', 'to': 'b', 'toPort': 'nope'},
        ],
      });
      expect(g.nodes.length, 2);
      expect(g.links, isEmpty);
    });

    test('8 个内置示例图裁剪前后连线数量不变，JSON 往返不丢合法线', () {
      for (final sample in kSamples) {
        final g = sample.build();
        final before = g.links.length;
        g.pruneDanglingLinks();
        expect(g.links.length, before,
            reason: '${sample.title} 裁剪后连线数量变化');

        final round = NodeGraph.fromJson(g.toJson());
        expect(round.links.length, before,
            reason: '${sample.title} JSON 往返后连线丢失');
      }
    });
  });
}
