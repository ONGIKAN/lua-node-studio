import 'package:flutter_test/flutter_test.dart';
import 'package:lua_node_studio/codegen/lua_generator.dart';
import 'package:lua_node_studio/engine/lua_engine.dart';
import 'package:lua_node_studio/models/graph.dart';
import 'package:lua_node_studio/models/node_spec.dart';
import 'package:lua_node_studio/samples/sample_algorithms.dart';
import 'package:lua_node_studio/samples/sample_catalog.dart';
import 'package:lua_node_studio/samples/sample_graph.dart';

void main() {
  test('示例图生成 Lua 并执行', () async {
    final g = buildSampleGraph();
    final result = LuaGenerator(g).generate();
    // ignore: avoid_print
    print('--- generated ---\n${result.code}\n--- warnings: ${result.warnings}');

    final run = await const DartLuaEngine().run(result.code);
    // ignore: avoid_print
    print('--- stdout ---\n${run.output}\n--- error: ${run.error}');

    expect(run.success, isTrue, reason: run.error ?? '');
    expect(run.output.trim(), 'sum =\t55');
  });

  test('条件分支 + 汇合点', () async {
    final g = NodeGraph(name: 'if 测试');
    g.nodes.addAll([
      GraphNode(id: 's', type: 'start', pos: Offset.zero),
      GraphNode(id: 'a', type: 'assign', pos: Offset.zero, fields: {'name': 'x'}),
      GraphNode(id: 'i', type: 'if', pos: Offset.zero),
      GraphNode(id: 't', type: 'print', pos: Offset.zero, literals: {'value': '"big"'}),
      GraphNode(id: 'e', type: 'print', pos: Offset.zero, literals: {'value': '"small"'}),
      GraphNode(id: 'm', type: 'print', pos: Offset.zero, literals: {'value': '"done"'}),
    ]);
    g.links.addAll([
      GraphLink(fromNode: 's', fromPort: 'out', toNode: 'a', toPort: 'in', isExec: true),
      GraphLink(fromNode: 'a', fromPort: 'out', toNode: 'i', toPort: 'in', isExec: true),
      GraphLink(fromNode: 'i', fromPort: 'then', toNode: 't', toPort: 'in', isExec: true),
      GraphLink(fromNode: 'i', fromPort: 'else', toNode: 'e', toPort: 'in', isExec: true),
      GraphLink(fromNode: 't', fromPort: 'out', toNode: 'm', toPort: 'in', isExec: true),
      GraphLink(fromNode: 'e', fromPort: 'out', toNode: 'm', toPort: 'in', isExec: true),
    ]);
    g.byId('a')!.literals['value'] = '7';
    g.byId('i')!.literals['cond'] = '(x > 5)';

    final result = LuaGenerator(g).generate();
    // ignore: avoid_print
    print('--- if graph ---\n${result.code}');

    final run = await const DartLuaEngine().run(result.code);
    // ignore: avoid_print
    print('--- stdout ---\n${run.output}');

    expect(run.success, isTrue, reason: run.error ?? '');
    expect(run.output.trim().split('\n'), ['big', 'done']);
  });

  test('语法错误能被捕获', () async {
    final run = await const DartLuaEngine().run('print(');
    expect(run.success, isFalse);
    expect(run.error, isNotNull);
  });

  test('内置示例清单：生成代码、执行并匹配预期输出', () async {
    final engine = const DartLuaEngine();
    for (final sample in kSamples) {
      final g = sample.build();
      final result = LuaGenerator(g).generate();
      // ignore: avoid_print
      print('=== ${sample.title} ===\n${result.code}');
      expect(result.warnings, isEmpty,
          reason: '${sample.title} 生成代码时有警告：${result.warnings}');

      final run = await engine.run(result.code);
      expect(run.success, isTrue,
          reason: '${sample.title} 执行失败：${run.error ?? ''}');
      expect(run.output.trim(), sample.expectOutput,
          reason: '${sample.title} 输出与预期不符');
    }
  });

  test('函数定义支持参数与返回值', () {
    final code = LuaGenerator(buildFactorialSample()).generate().code;
    expect(code, contains('local function factorial(n)'));
    expect(code, contains('local r = 1'));
    expect(code, contains('for i = 1, n do'));
    expect(code, contains('r = (r * i)'));
    expect(code, contains('return r'));
    expect(code, contains('local __ret_0 = factorial(5)'));
  });

  test('函数节点参数端口随参数列表变化', () {
    final g = NodeGraph(name: 'params');
    g.nodes.add(GraphNode(
      id: 'f',
      type: 'func',
      pos: Offset.zero,
      fields: {'name': 'add', 'params': 'a, b'},
    ));
    final spec = g.byId('f')!.spec;
    expect(spec.outputById('body')?.type, PortType.exec);
    expect(spec.outputById('p0')?.label, 'a');
    expect(spec.outputById('p1')?.label, 'b');
    expect(spec.outputById('p2'), isNull);

    g.byId('f')!.fields['params'] = 'x';
    expect(g.byId('f')!.spec.outputById('p0')?.label, 'x');
    expect(g.byId('f')!.spec.outputById('p1'), isNull);
  });

  test('非法参数列表会被忽略并给出警告', () {
    final g = NodeGraph(name: 'bad params');
    g.nodes.addAll([
      GraphNode(id: 's', type: 'start', pos: Offset.zero),
      GraphNode(
        id: 'f',
        type: 'func',
        pos: Offset.zero,
        fields: {'name': 'f', 'params': '1bad, end'},
      ),
    ]);
    g.links.add(GraphLink(
        fromNode: 's', fromPort: 'out', toNode: 'f', toPort: 'in', isExec: true));
    final result = LuaGenerator(g).generate();
    expect(result.code, contains('local function f()'));
    expect(result.warnings.join(), contains('不是合法的参数列表'));
  });

  test('内置示例图的节点互不重叠', () {
    for (final sample in kSamples) {
      final g = sample.build();
      final rects =
          g.nodes.map((n) => (n.id, n.pos & n.size)).toList(growable: false);
      for (var i = 0; i < rects.length; i++) {
        for (var j = i + 1; j < rects.length; j++) {
          final (idA, rectA) = rects[i];
          final (idB, rectB) = rects[j];
          expect(rectA.overlaps(rectB), isFalse,
              reason: '${sample.title}：节点 $idA 与 $idB 重叠');
        }
      }
    }
  });

  test('数学函数节点生成 math.* 调用并可执行', () async {
    final b = SampleBuilder('数学函数测试');
    b.node('start', 'start', 0, 0);
    b.node('num9', 'number', 0, 200, fields: {'value': '9'});
    b.node('sqrt', 'mathfn', 0, 400, fields: {'fn': 'sqrt'});
    b.node('concat', 'math', 0, 600,
        fields: {'op': '..'}, literals: {'a': '"sqrt(9) = "'});
    b.node('p', 'print', 0, 800);
    b.exec('start', 'out', 'p', 'in');
    b.data('num9', 'value', 'sqrt', 'a');
    b.data('sqrt', 'result', 'concat', 'b');
    b.data('concat', 'result', 'p', 'value');

    final result = LuaGenerator(b.graph).generate();
    expect(result.warnings, isEmpty);
    expect(result.code, contains('math.sqrt('));
    final run = await const DartLuaEngine().run(result.code);
    expect(run.success, isTrue, reason: run.error ?? '');
    expect(run.output.trim(), 'sqrt(9) = 3.0');
  });

  test('表达式节点替换 a/b/c 占位符', () async {    final b = SampleBuilder('表达式测试');
    b.node('start', 'start', 0, 0);
    b.node('num2', 'number', 0, 200, fields: {'value': '2'});
    b.node('num3', 'number', 0, 350, fields: {'value': '3'});
    b.node('expr', 'expr', 0, 500,
        fields: {'expression': 'a * b + 10'});
    b.node('p', 'print', 0, 800);
    b.exec('start', 'out', 'p', 'in');
    b.data('num2', 'value', 'expr', 'a');
    b.data('num3', 'value', 'expr', 'b');
    b.data('expr', 'result', 'p', 'value');

    final result = LuaGenerator(b.graph).generate();
    expect(result.warnings, isEmpty);
    final run = await const DartLuaEngine().run(result.code);
    expect(run.success, isTrue, reason: run.error ?? '');
    expect(run.output.trim(), '16');
  });

  // ------------------------------------------------------------- P3-03

  NodeGraph numberPrintGraph(String nodeId, String value) {
    final g = NodeGraph(name: 'number node');
    g.nodes.add(GraphNode(id: 's', type: 'start', pos: Offset.zero));
    g.nodes.add(GraphNode(
        id: nodeId, type: 'number', pos: Offset.zero, fields: {'value': value}));
    g.nodes.add(GraphNode(id: 'p', type: 'print', pos: Offset.zero));
    g.links.add(GraphLink(
        fromNode: 's', fromPort: 'out', toNode: 'p', toPort: 'in', isExec: true));
    g.links.add(GraphLink(
        fromNode: nodeId, fromPort: 'value', toNode: 'p', toPort: 'value'));
    return g;
  }

  test('数字节点拦截 NaN / Infinity，有限值原样保留', () {
    for (final v in ['nan', 'inf', '1e999']) {
      final result = LuaGenerator(numberPrintGraph('n', v)).generate();
      expect(result.code, contains('0'), reason: '值 $v 应回退为 0');
      expect(result.warnings, isNotEmpty, reason: '值 $v 应记警告');
    }
    for (final v in ['-3.5', '0', '42']) {
      final result = LuaGenerator(numberPrintGraph('n', v)).generate();
      expect(result.code, contains(v), reason: '有限值 $v 应原样保留');
      expect(result.warnings, isEmpty, reason: '有限值 $v 不应有警告');
    }
  });

  // ------------------------------------------------------------- P5-05

  test('调用未定义函数记录双语警告', () {
    final g = NodeGraph(name: 'undef call');
    g.nodes.addAll([
      GraphNode(id: 's', type: 'start', pos: Offset.zero),
      GraphNode(
          id: 'c', type: 'call', pos: Offset.zero, fields: {'name': 'undef'}),
    ]);
    g.links.add(GraphLink(
        fromNode: 's', fromPort: 'out', toNode: 'c', toPort: 'in', isExec: true));
    final result = LuaGenerator(g).generate();
    expect(result.warnings, isNotEmpty);
    expect(
      result.warnings.any((w) =>
          w.contains('调用的函数未定义') || w.contains('Undefined function')),
      isTrue,
    );
    expect(result.code, contains('undef()'));
  });

  test('图内已定义函数的调用不记警告', () {
    final b = SampleBuilder('已定义');
    b.node('start', 'start', 0, 0);
    b.node('f', 'func', 300, 0, fields: {'name': 'fact', 'params': 'n'});
    b.node('c', 'call', 600, 0, fields: {'name': 'fact'});
    b.exec('start', 'out', 'f', 'in');
    b.exec('f', 'done', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.warnings, isEmpty);
  });

  // ------------------------------------------------------------- P6-01

  test('内置全局函数调用不记未定义警告', () {
    final b = SampleBuilder('内置全局调用');
    b.node('start', 'start', 0, 0);
    b.node('c', 'call', 300, 0, fields: {'name': 'print'});
    b.exec('start', 'out', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.warnings, isEmpty,
        reason: '内置全局不应误报未定义：${result.warnings}');
    expect(result.code, contains('print()'));
  });

  test('库表点号调用原样保留且不记警告', () {
    final b = SampleBuilder('库表点号调用');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '3'});
    b.node('c', 'call', 300, 0, fields: {'name': 'math.floor'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('math.floor('),
        reason: '点号名不应被改写成 myFunc：${result.code}');
    expect(result.warnings, isEmpty,
        reason: '库表调用不应有未定义或非法标识符警告：${result.warnings}');
  });

  test('图内自定义同名函数优先于白名单，调用不记警告', () {
    final b = SampleBuilder('自定义同名函数');
    b.node('start', 'start', 0, 0);
    b.node('f', 'func', 300, 0, fields: {'name': 'print', 'params': 'n'});
    b.node('c', 'call', 600, 0, fields: {'name': 'print'});
    b.exec('start', 'out', 'f', 'in');
    b.exec('f', 'done', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.warnings, isEmpty,
        reason: '图内已定义的同名函数不应被白名单压掉告警判断：${result.warnings}');
    expect(result.code, contains('print()'));
  });

  test('未打开的库表 io.write 走 _ident 回退并记两条警告', () {
    final b = SampleBuilder('io 回退');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '3'});
    b.node('c', 'call', 300, 0, fields: {'name': 'io.write'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('myFunc(3)'),
        reason: 'io.write 应回退为 myFunc：${result.code}');
    expect(result.code, isNot(contains('io.write')));
    expect(result.warnings, hasLength(2), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不是合法 Lua 标识符') ||
          w.contains('not a valid Lua identifier')),
      isTrue,
    );
    expect(
      result.warnings.any((w) =>
          w.contains('调用的函数未定义') ||
          w.contains('Undefined function')),
      isTrue,
    );
  });

  test('未打开的库表 debug.traceback 走 _ident 回退并记两条警告', () {
    final b = SampleBuilder('debug 回退');
    b.node('start', 'start', 0, 0);
    b.node('c', 'call', 300, 0, fields: {'name': 'debug.traceback'});
    b.exec('start', 'out', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('myFunc()'),
        reason: 'debug.traceback 应回退为 myFunc：${result.code}');
    expect(result.code, isNot(contains('debug.traceback')));
    expect(result.warnings, hasLength(2), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不是合法 Lua 标识符') ||
          w.contains('not a valid Lua identifier')),
      isTrue,
    );
    expect(
      result.warnings.any((w) =>
          w.contains('调用的函数未定义') ||
          w.contains('Undefined function')),
      isTrue,
    );
  });

  // ------------------------------------------------------------- P5-04

  test('math 未注册成员原名直出并记一条笔误警告', () {
    final b = SampleBuilder('math 未知成员');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '1'});
    b.node('c', 'call', 300, 0, fields: {'name': 'math.foo'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('math.foo(1)'),
        reason: '未注册成员不应被改写成 myFunc：${result.code}');
    expect(result.warnings, hasLength(1), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不在引擎 math 库的注册成员中') ||
          w.contains('is not a registered member of the engine\'s math library')),
      isTrue,
    );
    expect(
      result.warnings.every((w) =>
          !w.contains('不是合法 Lua 标识符') &&
          !w.contains('not a valid Lua identifier')),
      isTrue,
      reason: '不应记非法标识符警告：${result.warnings}');
    expect(
      result.warnings.every((w) =>
          !w.contains('调用的函数未定义') &&
          !w.contains('Undefined function')),
      isTrue,
      reason: '不应记未定义警告：${result.warnings}');
  });

  test('math 已注册成员静默无警告', () {
    final b = SampleBuilder('math 已注册成员');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '3'});
    b.node('c', 'call', 300, 0, fields: {'name': 'math.floor'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('math.floor(3)'));
    expect(result.warnings, isEmpty,
        reason: '已注册成员不应有警告：${result.warnings}');
  });

  test('string 已注册成员静默无警告', () {
    final b = SampleBuilder('string 已注册成员');
    b.node('start', 'start', 0, 0);
    b.node('c', 'call', 300, 0, fields: {'name': 'string.rep'});
    b.exec('start', 'out', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('string.rep('));
    expect(result.warnings, isEmpty,
        reason: '已注册成员不应有警告：${result.warnings}');
  });

  test('os 已注册成员静默无警告', () {
    final b = SampleBuilder('os 已注册成员');
    b.node('start', 'start', 0, 0);
    b.node('c', 'call', 300, 0, fields: {'name': 'os.execute'});
    b.exec('start', 'out', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('os.execute('));
    expect(result.warnings, isEmpty,
        reason: 'os.execute 是引擎 os 库注册成员，不应有警告：${result.warnings}');
  });

  test('table 未注册成员原名直出并记一条笔误警告', () {
    final b = SampleBuilder('table 未知成员');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '1'});
    b.node('c', 'call', 300, 0, fields: {'name': 'table.fooo'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('table.fooo(1)'),
        reason: '未注册成员不应被改写成 myFunc：${result.code}');
    expect(result.code, isNot(contains('myFunc')),
        reason: '未注册成员不应出现 myFunc 回退：${result.code}');
    expect(result.warnings, hasLength(1), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不在引擎 table 库的注册成员中') ||
          w.contains('is not a registered member of the engine\'s table library')),
      isTrue,
    );
    expect(
      result.warnings.every((w) =>
          !w.contains('不是合法 Lua 标识符') &&
          !w.contains('not a valid Lua identifier')),
      isTrue,
      reason: '不应记非法标识符警告：${result.warnings}');
    expect(
      result.warnings.every((w) =>
          !w.contains('调用的函数未定义') &&
          !w.contains('Undefined function')),
      isTrue,
      reason: '不应记未定义警告：${result.warnings}');
  });

  test('os 未注册成员原名直出并记一条笔误警告', () {
    final b = SampleBuilder('os 未知成员');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '1'});
    b.node('c', 'call', 300, 0, fields: {'name': 'os.execut'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('os.execut(1)'),
        reason: '未注册成员不应被改写成 myFunc：${result.code}');
    expect(result.code, isNot(contains('myFunc')),
        reason: '未注册成员不应出现 myFunc 回退：${result.code}');
    expect(result.warnings, hasLength(1), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不在引擎 os 库的注册成员中') ||
          w.contains('is not a registered member of the engine\'s os library')),
      isTrue,
    );
    expect(
      result.warnings.every((w) =>
          !w.contains('不是合法 Lua 标识符') &&
          !w.contains('not a valid Lua identifier')),
      isTrue,
      reason: '不应记非法标识符警告：${result.warnings}');
    expect(
      result.warnings.every((w) =>
          !w.contains('调用的函数未定义') &&
          !w.contains('Undefined function')),
      isTrue,
      reason: '不应记未定义警告：${result.warnings}');
  });

  test('coroutine 未注册成员原名直出并记一条笔误警告', () {
    final b = SampleBuilder('coroutine 未知成员');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '1'});
    b.node('c', 'call', 300, 0, fields: {'name': 'coroutine.creat'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('coroutine.creat(1)'),
        reason: '未注册成员不应被改写成 myFunc：${result.code}');
    expect(result.code, isNot(contains('myFunc')),
        reason: '未注册成员不应出现 myFunc 回退：${result.code}');
    expect(result.warnings, hasLength(1), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不在引擎 coroutine 库的注册成员中') ||
          w.contains('is not a registered member of the engine\'s coroutine library')),
      isTrue,
    );
    expect(
      result.warnings.every((w) =>
          !w.contains('不是合法 Lua 标识符') &&
          !w.contains('not a valid Lua identifier')),
      isTrue,
      reason: '不应记非法标识符警告：${result.warnings}');
    expect(
      result.warnings.every((w) =>
          !w.contains('调用的函数未定义') &&
          !w.contains('Undefined function')),
      isTrue,
      reason: '不应记未定义警告：${result.warnings}');
  });

  test('package 已注册成员静默无警告', () {
    final b = SampleBuilder('package 已注册成员');
    b.node('start', 'start', 0, 0);
    b.node('c', 'call', 300, 0, fields: {'name': 'package.searchpath'});
    b.exec('start', 'out', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('package.searchpath('));
    expect(result.warnings, isEmpty,
        reason: 'package.searchpath 是引擎 package 库注册成员，不应有警告：${result.warnings}');
  });

  test('package.path 已注册成员静默无警告', () {
    final b = SampleBuilder('package.path 已注册成员');
    b.node('start', 'start', 0, 0);
    b.node('c', 'call', 300, 0, fields: {'name': 'package.path'});
    b.exec('start', 'out', 'c', 'in');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('package.path('));
    expect(result.warnings, isEmpty,
        reason: 'package.path 是引擎 package 库注册成员，不应有警告：${result.warnings}');
  });

  // cpath 在引擎中自始为 null 占位、再无赋值（package_lib.dart:26），不属于在册成员；
  // 这里钉死它会按未注册成员给 1 条笔误警告，且原名直出、不回退 myFunc。
  test('package.cpath 按未注册成员记一条笔误警告', () {
    final b = SampleBuilder('package.cpath 口径');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '1'});
    b.node('c', 'call', 300, 0, fields: {'name': 'package.cpath'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('package.cpath(1)'),
        reason: '未注册成员不应被改写成 myFunc：${result.code}');
    expect(result.code, isNot(contains('myFunc')),
        reason: '未注册成员不应出现 myFunc 回退：${result.code}');
    expect(result.warnings, hasLength(1), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不在引擎 package 库的注册成员中') ||
          w.contains('is not a registered member of the engine\'s package library')),
      isTrue,
    );
    expect(
      result.warnings.every((w) =>
          !w.contains('不是合法 Lua 标识符') &&
          !w.contains('not a valid Lua identifier')),
      isTrue,
      reason: '不应记非法标识符警告：${result.warnings}');
    expect(
      result.warnings.every((w) =>
          !w.contains('调用的函数未定义') &&
          !w.contains('Undefined function')),
      isTrue,
      reason: '不应记未定义警告：${result.warnings}');
  });

  // 口径说明：引擎把 `require` 注册在**全局表**（package_lib.dart:32，经 :50-52
  // 用 setFuncs 写入全局表），引擎里并不存在 `package.require` 这个成员。
  // 因此 `package.require` 被判为未注册成员并给 1 条笔误警告是正确行为，
  // 不应为了消警告把 require 塞进 package 成员表。
  test('package.require 按未注册成员记一条笔误警告', () {
    final b = SampleBuilder('package.require 口径');
    b.node('start', 'start', 0, 0);
    b.node('num', 'number', 0, 200, fields: {'value': '1'});
    b.node('c', 'call', 300, 0, fields: {'name': 'package.require'});
    b.exec('start', 'out', 'c', 'in');
    b.data('num', 'value', 'c', 'arg1');
    final result = LuaGenerator(b.graph).generate();
    expect(result.code, contains('package.require(1)'),
        reason: '未注册成员不应被改写成 myFunc：${result.code}');
    expect(result.code, isNot(contains('myFunc')),
        reason: '未注册成员不应出现 myFunc 回退：${result.code}');
    expect(result.warnings, hasLength(1), reason: '${result.warnings}');
    expect(
      result.warnings.any((w) =>
          w.contains('不在引擎 package 库的注册成员中') ||
          w.contains('is not a registered member of the engine\'s package library')),
      isTrue,
    );
    expect(
      result.warnings.every((w) =>
          !w.contains('不是合法 Lua 标识符') &&
          !w.contains('not a valid Lua identifier')),
      isTrue,
      reason: '不应记非法标识符警告：${result.warnings}');
    expect(
      result.warnings.every((w) =>
          !w.contains('调用的函数未定义') &&
          !w.contains('Undefined function')),
      isTrue,
      reason: '不应记未定义警告：${result.warnings}');
  });

  test('表达式字符串内的转义引号不被当作闭合', () async {
    final b = SampleBuilder('转义引号');
    b.node('start', 'start', 0, 0);
    b.node('num2', 'number', 0, 200, fields: {'value': '2'});
    b.node('expr', 'expr', 0, 400,
        fields: {'expression': '"x\\"y" .. b'});
    b.node('p', 'print', 0, 600);
    b.exec('start', 'out', 'p', 'in');
    b.data('num2', 'value', 'expr', 'b');
    b.data('expr', 'result', 'p', 'value');

    final result = LuaGenerator(b.graph).generate();
    expect(result.warnings, isEmpty);
    // 字符串字面量保持完整，占位符 b 的表达式（2）没有被插进字符串内部。
    expect(result.code, contains('"x\\"y" .. 2'));
    expect(result.code, isNot(contains('y" .. b')));
    final run = await const DartLuaEngine().run(result.code);
    expect(run.success, isTrue, reason: run.error ?? '');
    expect(run.output.trim(), 'x"y2');
  });

  // ------------------------------------------------------------- P10-B

  group('P10-B 值位置内置表成员笔误提示（收窄到字面量透传路径）', () {
    bool isMemberTypo(String w) =>
        w.contains('注册成员中') || w.contains('registered member');

    test('赋值节点未连线值端口填未注册成员：记一条笔误警告', () {
      final b = SampleBuilder('赋值值位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('a', 'assign', 0, 200, fields: {'name': 'x'},
          literals: {'value': 'math.fooo'});
      b.exec('start', 'out', 'a', 'in');
      final result = LuaGenerator(b.graph).generate();

      expect(result.code, contains('math.fooo'),
          reason: '值位置原名应直出：${result.code}');
      expect(result.code, isNot(contains('myFunc')),
          reason: '值位置不应回退 myFunc：${result.code}');
      expect(result.warnings, hasLength(1), reason: '${result.warnings}');
      expect(result.warnings.any(isMemberTypo), isTrue,
          reason: '应命中成员笔误文案：${result.warnings}');
      expect(
        result.warnings.every((w) =>
            !w.contains('调用的函数未定义') && !w.contains('Undefined function')),
        isTrue,
        reason: '不应记未定义警告：${result.warnings}');
    });

    test('调用节点实参字面量填未注册成员：记一条笔误警告', () {
      final b = SampleBuilder('实参字面量笔误');
      b.node('start', 'start', 0, 0);
      b.node('c', 'call', 300, 0, fields: {'name': 'print'},
          literals: {'arg1': 'os.execut'});
      b.exec('start', 'out', 'c', 'in');
      final result = LuaGenerator(b.graph).generate();

      expect(result.code, contains('os.execut'),
          reason: '实参原名应直出：${result.code}');
      expect(result.code, isNot(contains('myFunc')),
          reason: '实参不应回退 myFunc：${result.code}');
      expect(result.warnings, hasLength(1), reason: '${result.warnings}');
      expect(result.warnings.any(isMemberTypo), isTrue,
          reason: '应命中成员笔误文案：${result.warnings}');
    });

    test('反例·合法成员字面量 math.max 不报警', () {
      final b = SampleBuilder('合法成员值位置');
      b.node('start', 'start', 0, 0);
      b.node('a', 'assign', 0, 200, fields: {'name': 'x'},
          literals: {'value': 'math.max'});
      b.exec('start', 'out', 'a', 'in');
      final result = LuaGenerator(b.graph).generate();

      expect(result.code, contains('math.max'));
      expect(result.warnings, isEmpty,
          reason: '在册成员不应记笔误警告：${result.warnings}');
    });

    test('反例·非内置前缀 foo.bar 不报警', () {
      final b = SampleBuilder('非内置前缀');
      b.node('start', 'start', 0, 0);
      b.node('a', 'assign', 0, 200, fields: {'name': 'x'},
          literals: {'value': 'foo.bar'});
      b.exec('start', 'out', 'a', 'in');
      final result = LuaGenerator(b.graph).generate();

      expect(result.warnings, isEmpty,
          reason: '非内置前缀不应记成员警告：${result.warnings}');
    });

    test('反例·带引号字符串 "math.fooo" 不误报', () {
      final b = SampleBuilder('引号字符串');
      b.node('start', 'start', 0, 0);
      b.node('a', 'assign', 0, 200, fields: {'name': 'x'},
          literals: {'value': '"math.fooo"'});
      b.exec('start', 'out', 'a', 'in');
      final result = LuaGenerator(b.graph).generate();

      expect(result.warnings, isEmpty,
          reason: '引号内文本不应被扫描成成员笔误：${result.warnings}');
    });

    test('边界快照·expr 文本与 var 名不新增成员警告', () {
      // expr 路径：表达式原文本轮不扫描，不新增成员警告。
      final b1 = SampleBuilder('expr 快照');
      b1.node('start', 'start', 0, 0);
      b1.node('e', 'expr', 0, 200, fields: {'expression': 'math.fooo + 1'});
      b1.node('p', 'print', 0, 400);
      b1.exec('start', 'out', 'p', 'in');
      b1.data('e', 'result', 'p', 'value');
      final r1 = LuaGenerator(b1.graph).generate();
      expect(r1.warnings.any(isMemberTypo), isFalse,
          reason: 'expr 文本本轮不扫成员：${r1.warnings}');

      // var 路径：名填 math.fooo 仍走既有 _ident 回退，不新增成员警告。
      final b2 = SampleBuilder('var 快照');
      b2.node('start', 'start', 0, 0);
      b2.node('v', 'var', 0, 200, fields: {'name': 'math.fooo'});
      b2.node('p', 'print', 0, 400);
      b2.exec('start', 'out', 'p', 'in');
      b2.data('v', 'value', 'p', 'value');
      final r2 = LuaGenerator(b2.graph).generate();
      expect(r2.warnings.any(isMemberTypo), isFalse,
          reason: 'var 名本轮走既有回退，不新增成员警告：${r2.warnings}');
    });
  });

  // ------------------------------------------------------------- P11-A

  group('P11-A _expr 未连线分支共用端口回归', () {
    bool isMemberTypo(String w) =>
        w.contains('注册成员中') || w.contains('registered member');

    void expectTypo(LuaGenResult r, String fragment) {
      expect(r.code, contains(fragment), reason: '输出串：${r.code}');
      expect(r.code, isNot(contains('myFunc')),
          reason: '不应回退 myFunc：${r.code}');
      expect(r.warnings, hasLength(1), reason: '${r.warnings}');
      expect(r.warnings.any(isMemberTypo), isTrue,
          reason: '应命中成员笔误文案：${r.warnings}');
      expect(
        r.warnings.every((w) =>
            !w.contains('调用的函数未定义') && !w.contains('Undefined function')),
        isTrue,
        reason: '不应记未定义警告：${r.warnings}');
    }

    void expectClean(LuaGenResult r, String fragment) {
      expect(r.code, contains(fragment), reason: '输出串：${r.code}');
      expect(r.warnings, isEmpty, reason: '在册成员不应有警告：${r.warnings}');
    }

    // ---- 语句级端口 ----

    test('print/value 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('print 值位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('p', 'print', 0, 200, literals: {'value': 'math.fooo'});
      b.exec('start', 'out', 'p', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'print(math.fooo)');
    });

    test('print/value 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('print 值位置在册');
      b.node('start', 'start', 0, 0);
      b.node('p', 'print', 0, 200, literals: {'value': 'math.max'});
      b.exec('start', 'out', 'p', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'print(math.max)');
    });

    test('stop/value 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('stop 值位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('s', 'stop', 0, 200, literals: {'value': 'math.fooo'});
      b.exec('start', 'out', 's', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'return math.fooo');
    });

    test('stop/value 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('stop 值位置在册');
      b.node('start', 'start', 0, 0);
      b.node('s', 'stop', 0, 200, literals: {'value': 'math.max'});
      b.exec('start', 'out', 's', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'return math.max');
    });

    test('if/cond 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('if 条件位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('i', 'if', 0, 200, literals: {'cond': 'math.fooo'});
      b.exec('start', 'out', 'i', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'if math.fooo then');
    });

    test('if/cond 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('if 条件位置在册');
      b.node('start', 'start', 0, 0);
      b.node('i', 'if', 0, 200, literals: {'cond': 'math.max'});
      b.exec('start', 'out', 'i', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'if math.max then');
    });

    test('for/from 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('for 起始位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('f', 'for', 0, 200, literals: {'from': 'math.fooo'});
      b.exec('start', 'out', 'f', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'for i = math.fooo, 10 do');
    });

    test('for/from 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('for 起始位置在册');
      b.node('start', 'start', 0, 0);
      b.node('f', 'for', 0, 200, literals: {'from': 'math.max'});
      b.exec('start', 'out', 'f', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'for i = math.max, 10 do');
    });

    test('for/to 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('for 终止位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('f', 'for', 0, 200, literals: {'to': 'math.fooo'});
      b.exec('start', 'out', 'f', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'for i = 1, math.fooo do');
    });

    test('for/to 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('for 终止位置在册');
      b.node('start', 'start', 0, 0);
      b.node('f', 'for', 0, 200, literals: {'to': 'math.max'});
      b.exec('start', 'out', 'f', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'for i = 1, math.max do');
    });

    test('for/step 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('for 步长位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('f', 'for', 0, 200, literals: {'step': 'math.fooo'});
      b.exec('start', 'out', 'f', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'for i = 1, 10, math.fooo do');
    });

    test('for/step 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('for 步长位置在册');
      b.node('start', 'start', 0, 0);
      b.node('f', 'for', 0, 200, literals: {'step': 'math.max'});
      b.exec('start', 'out', 'f', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'for i = 1, 10, math.max do');
    });

    test('while/cond 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('while 条件位置笔误');
      b.node('start', 'start', 0, 0);
      b.node('w', 'while', 0, 200, literals: {'cond': 'math.fooo'});
      b.exec('start', 'out', 'w', 'in');
      expectTypo(LuaGenerator(b.graph).generate(), 'while math.fooo do');
    });

    test('while/cond 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('while 条件位置在册');
      b.node('start', 'start', 0, 0);
      b.node('w', 'while', 0, 200, literals: {'cond': 'math.max'});
      b.exec('start', 'out', 'w', 'in');
      expectClean(LuaGenerator(b.graph).generate(), 'while math.max do');
    });

    // ---- 嵌套数据节点代表例 ----

    test('math/a 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('math a 端口笔误');
      b.node('start', 'start', 0, 0);
      b.node('m', 'math', 0, 200, fields: {'op': '+'},
          literals: {'a': 'math.fooo'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('m', 'result', 'p', 'value');
      expectTypo(LuaGenerator(b.graph).generate(), '(math.fooo + 0)');
    });

    test('math/a 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('math a 端口在册');
      b.node('start', 'start', 0, 0);
      b.node('m', 'math', 0, 200, fields: {'op': '+'},
          literals: {'a': 'math.max'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('m', 'result', 'p', 'value');
      expectClean(LuaGenerator(b.graph).generate(), '(math.max + 0)');
    });

    test('logic/a 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('logic a 端口笔误');
      b.node('start', 'start', 0, 0);
      b.node('m', 'logic', 0, 200, fields: {'op': 'and'},
          literals: {'a': 'math.fooo'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('m', 'result', 'p', 'value');
      expectTypo(LuaGenerator(b.graph).generate(), '(math.fooo and false)');
    });

    test('logic/a 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('logic a 端口在册');
      b.node('start', 'start', 0, 0);
      b.node('m', 'logic', 0, 200, fields: {'op': 'and'},
          literals: {'a': 'math.max'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('m', 'result', 'p', 'value');
      expectClean(LuaGenerator(b.graph).generate(), '(math.max and false)');
    });

    test('m_sum/n 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('m_sum n 端口笔误');
      b.node('start', 'start', 0, 0);
      b.node('m', 'm_sum', 0, 200, literals: {'n': 'math.fooo'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('m', 'result', 'p', 'value');
      expectTypo(LuaGenerator(b.graph).generate(), '__mod_sum(math.fooo)');
    });

    test('m_sum/n 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('m_sum n 端口在册');
      b.node('start', 'start', 0, 0);
      b.node('m', 'm_sum', 0, 200, literals: {'n': 'math.max'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('m', 'result', 'p', 'value');
      expectClean(LuaGenerator(b.graph).generate(), '__mod_sum(math.max)');
    });

    test('expr/a 笔误 math.fooo：原名直出并记一条提示', () {
      final b = SampleBuilder('expr a 端口笔误');
      b.node('start', 'start', 0, 0);
      b.node('e', 'expr', 0, 200, fields: {'expression': 'a + 1'},
          literals: {'a': 'math.fooo'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('e', 'result', 'p', 'value');
      expectTypo(LuaGenerator(b.graph).generate(), '(math.fooo + 1)');
    });

    test('expr/a 在册成员 math.max：0 条提示', () {
      final b = SampleBuilder('expr a 端口在册');
      b.node('start', 'start', 0, 0);
      b.node('e', 'expr', 0, 200, fields: {'expression': 'a + 1'},
          literals: {'a': 'math.max'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('e', 'result', 'p', 'value');
      expectClean(LuaGenerator(b.graph).generate(), '(math.max + 1)');
    });
  });

  // ------------------------------------------------------------- P12-A

  group('P12-A var/expr 值位置设计决策锁定', () {
    bool isMemberTypo(String w) =>
        w.contains('注册成员中') || w.contains('registered member');

    bool isIllegalIdent(String w) =>
        w.contains('不是合法 Lua 标识符') ||
        w.contains('not a valid Lua identifier');

    test('var 点号名回退 x，只记 1 条非法标识符警告、不叠成员笔误', () {
      final b = SampleBuilder('var 点号名');
      b.node('start', 'start', 0, 0);
      b.node('v', 'var', 0, 200, fields: {'name': 'math.fooo'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('v', 'value', 'p', 'value');
      final r = LuaGenerator(b.graph).generate();

      // 锁：点号名过不了 _ident 正则，输出回退成 x，不保留 math.fooo。
      expect(r.code, contains('print(x)'), reason: '输出串：${r.code}');
      expect(r.code, isNot(contains('math.fooo')),
          reason: '输出不应保留点号名：${r.code}');
      expect(r.warnings, hasLength(1), reason: '${r.warnings}');
      expect(r.warnings.any(isIllegalIdent), isTrue,
          reason: '应命中非法标识符文案：${r.warnings}');
      expect(r.warnings.any(isMemberTypo), isFalse,
          reason: 'var 路径不应叠加成员笔误提示：${r.warnings}');
      expect(
        r.warnings.every((w) =>
            !w.contains('调用的函数未定义') && !w.contains('Undefined function')),
        isTrue,
        reason: '不应记未定义函数警告：${r.warnings}');
    });

    test('var 合法名 total 原样出码，0 条警告', () {
      final b = SampleBuilder('var 合法名');
      b.node('start', 'start', 0, 0);
      b.node('v', 'var', 0, 200, fields: {'name': 'total'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('v', 'value', 'p', 'value');
      final r = LuaGenerator(b.graph).generate();

      expect(r.code, contains('print(total)'), reason: '输出串：${r.code}');
      expect(r.warnings, isEmpty, reason: '合法名不应有警告：${r.warnings}');
    });

    test('expr 字符串字面量内的点号名不误扫描', () {
      final b = SampleBuilder('expr 引号内点号');
      b.node('start', 'start', 0, 0);
      b.node('e', 'expr', 0, 200,
          fields: {'expression': '"math.fooo"'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('e', 'result', 'p', 'value');
      final r = LuaGenerator(b.graph).generate();

      // 锁：表达式文本不做点号名扫描，字符串内容原样保留、不误报笔误。
      expect(r.code, contains('math.fooo'), reason: '字符串内容应保留：${r.code}');
      expect(r.warnings, isEmpty,
          reason: '引号内点号不应记成员笔误：${r.warnings}');
    });

    test('expr 占位符仍走值位置检查：math.fooo 记 1 条成员笔误', () {
      final b = SampleBuilder('expr 占位符笔误');
      b.node('start', 'start', 0, 0);
      b.node('e', 'expr', 0, 200, fields: {'expression': 'a + 1'},
          literals: {'a': 'math.fooo'});
      b.node('p', 'print', 0, 400);
      b.exec('start', 'out', 'p', 'in');
      b.data('e', 'result', 'p', 'value');
      final r = LuaGenerator(b.graph).generate();

      expect(r.code, contains('(math.fooo + 1)'), reason: '输出串：${r.code}');
      expect(r.code, isNot(contains('myFunc')),
          reason: '占位符值不应回退 myFunc：${r.code}');
      expect(r.warnings, hasLength(1), reason: '${r.warnings}');
      expect(r.warnings.any(isMemberTypo), isTrue,
          reason: '占位符值应命中成员笔误文案：${r.warnings}');
      expect(
        r.warnings.every((w) =>
            !w.contains('调用的函数未定义') && !w.contains('Undefined function')),
        isTrue,
        reason: '不应记未定义函数警告：${r.warnings}');
    });
  });
}
