import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lua_node_studio/ai/ai_client.dart';
import 'package:lua_node_studio/ai/ai_config.dart';
import 'package:lua_node_studio/ai/graph_blueprint.dart';
import 'package:lua_node_studio/engine/lua_engine.dart';
import 'package:lua_node_studio/l10n/l10n.dart';
import 'package:lua_node_studio/models/graph.dart';
import 'package:lua_node_studio/state/graph_controller.dart';
import 'package:lua_node_studio/storage/project_store.dart';
import 'package:lua_node_studio/ui/project_manager_page.dart';

class _ThrowingEngine implements LuaEngine {
  int runs = 0;

  @override
  String get name => 'throwing';

  @override
  String get version => '0';

  @override
  Future<LuaRunResult> run(String code,
      {Duration timeout = const Duration(seconds: 8)}) async {
    runs++;
    throw Exception('boom');
  }
}

class _FailingStore extends ProjectStore {
  @override
  Future<void> save(String name, NodeGraph graph) =>
      throw const FileSystemException('disk full');
}

/// 可在临时文件写入 seam 上模拟写入中断的 store。
class _InterruptibleTempStore extends ProjectStore {
  _InterruptibleTempStore(Directory dir) : super(directory: dir);

  bool throwOnTempWrite = false;

  @override
  Future<void> writeTempForAtomic(File tmp, String content) async {
    if (throwOnTempWrite) {
      throw const FileSystemException('simulated write interruption');
    }
    await super.writeTempForAtomic(tmp, content);
  }
}

/// 兜底覆盖写 seam 抛错的 store，用于模拟「rename 失败且兜底写也失败」。
class _FailingFallbackStore extends ProjectStore {
  _FailingFallbackStore(Directory dir) : super(directory: dir);

  @override
  Future<void> writeFallbackForAtomic(File target, String content) =>
      throw const FileSystemException('simulated fallback write failure');
}

void main() {
  setUp(() => L10n.setLanguage(AppLanguage.zh));
  tearDown(() => L10n.setLanguage(AppLanguage.zh));

  group('C-03 坏数据容错', () {
    test('NodeGraph.fromJson 缺字段/类型错乱不抛异常并兜底', () {
      final g = NodeGraph.fromJson({
        'name': 12345,
        'nodes': [
          {'id': 'n1', 'type': 'start', 'x': '60', 'y': 120},
          'not-a-map',
          {'type': 'assign', 'fields': 'oops'},
        ],
        'links': 'not-a-list',
      });
      // 非 Map 条目、缺 id 的坏节点被跳过；合法节点保留。
      expect(g.nodes.length, 1);
      expect(g.nodes.first.id, 'n1');
      expect(g.nodes.first.pos, const Offset(60, 120));
      expect(g.links, isEmpty);
      // 数字 name 安全转成字符串。
      expect(g.name, '12345');
    });

    test('GraphNode/GraphLink 遇到坏类型给默认值', () {
      final n = GraphNode.fromJson(
          {'id': 'x', 'type': 7, 'x': null, 'y': null});
      expect(n.type, '7');
      expect(n.pos, Offset.zero);

      final l = GraphLink.fromJson({
        'from': 1,
        'fromPort': true,
        'to': null,
        'exec': 'yes',
      });
      expect(l.fromNode, '1');
      expect(l.fromPort, 'true');
      expect(l.isExecFlow, isFalse);
    });

    test('蓝图 name 为数字/布尔时不崩', () {
      const raw = '{"name": 42, "nodes": ['
          '{"id": "n1", "type": "start", "x": 10, "y": 20}'
          '], "links": []}';
      final r = GraphBlueprint.parse(raw);
      expect(r.ok, isTrue);
      expect(r.graph!.name, '42');
    });

    test('AiConfig.fromJson 非字符串兜底', () {
      final c = AiConfig.fromJson(
          {'baseUrl': 9, 'apiKey': true, 'model': null});
      expect(c.baseUrl, '9');
      expect(c.apiKey, 'true');
      expect(c.model, AiConfig.empty.model);
    });

    test('工程存储：不存在返回 null，损坏 JSON 抛 FormatException', () async {
      final dir = Directory.systemTemp.createTempSync('robust_store_');
      final store = ProjectStore(directory: dir);
      expect(await store.load('missing'), isNull);

      final f = File('${dir.path}/broken.json');
      await f.writeAsString('{这不是合法 JSON');
      await expectLater(
          store.load('broken'), throwsA(isA<FormatException>()));
      dir.deleteSync(recursive: true);
    });

    test('原子写：正常保存往返一致，目录无临时残留', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_roundtrip_');
      final store = ProjectStore(directory: dir);
      final g = NodeGraph(name: '往返')
        ..nodes.add(GraphNode(id: 'start', type: 'start', pos: Offset.zero));
      await store.save('p1', g);

      final back = await store.load('p1');
      expect(back?.name, '往返');
      expect(back?.nodes.map((n) => n.id), ['start']);

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('原子写：临时写入中断后旧档完整可读，无临时残留', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_interrupt_');
      final store = _InterruptibleTempStore(dir);
      final oldG = NodeGraph(name: '旧档')
        ..nodes.add(GraphNode(id: 'old', type: 'start', pos: Offset.zero));
      await store.save('p1', oldG);

      final newG = NodeGraph(name: '新档')
        ..nodes.add(GraphNode(id: 'new', type: 'start', pos: Offset.zero));
      store.throwOnTempWrite = true;
      await expectLater(
          store.save('p1', newG), throwsA(isA<FileSystemException>()));

      final back = await store.load('p1');
      expect(back?.name, '旧档');
      expect(back?.nodes.map((n) => n.id), ['old']);

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('原子写：首次访问懒清理只删自家临时文件，保留用户文件', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_cleanup_');
      await File('${dir.path}/._p1.json.tmp').writeAsString('stale');
      await File('${dir.path}/other.json').writeAsString('{}');
      await File('${dir.path}/p1.json').writeAsString('{}');

      final store = ProjectStore(directory: dir);
      await store.directoryPath(); // 触发 _dir() 懒清理

      expect(File('${dir.path}/._p1.json.tmp').existsSync(), isFalse);
      expect(File('${dir.path}/other.json').existsSync(), isTrue);
      expect(File('${dir.path}/p1.json').existsSync(), isTrue);
      dir.deleteSync(recursive: true);
    });

    test('原子写：并发保存串行排队不叠写，最终为后写者内容', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_concurrent_');
      final store = ProjectStore(directory: dir);
      final a = NodeGraph(name: 'A')
        ..nodes.add(GraphNode(id: 'a', type: 'start', pos: Offset.zero));
      final b = NodeGraph(name: 'B')
        ..nodes.add(GraphNode(id: 'b', type: 'start', pos: Offset.zero));

      await Future.wait([store.save('p1', a), store.save('p1', b)]);

      final back = await store.load('p1');
      expect(back?.name, 'B');
      expect(back?.nodes.map((n) => n.id), ['b']);

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('原子写：元数据与设置往返一致，无临时残留', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_meta_');
      final store = ProjectStore(directory: dir);
      await store.save('p1', NodeGraph(name: '工程一'));
      await store.registerProject('p1', name: '展示名');
      final infos = await store.listProjects();
      expect(infos.single.name, '展示名');

      await store.saveSetting('language', 'zh');
      expect(await store.loadSetting('language'), 'zh');

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('原子写：rename 失败退化为兜底覆盖写成功，不抛异常且新档可读', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_fallback_ok_');
      final store = ProjectStore(directory: dir);
      final oldG = NodeGraph(name: '旧档')
        ..nodes.add(GraphNode(id: 'old', type: 'start', pos: Offset.zero));
      await store.save('p1', oldG);

      final newG = NodeGraph(name: '新档')
        ..nodes.add(GraphNode(id: 'new', type: 'start', pos: Offset.zero));
      store.debugForceRenameFailure = true;

      // 兜底写成功：不抛异常，正常返回。
      await store.save('p1', newG);

      final back = await store.load('p1');
      expect(back?.name, '新档');
      expect(back?.nodes.map((n) => n.id), ['new']);

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('原子写：rename 失败且兜底写也失败，上抛兜底异常', () async {
      final dir = Directory.systemTemp.createTempSync('p17_atomic_fallback_fail_');
      final store = _FailingFallbackStore(dir);
      store.debugForceRenameFailure = true;
      final g = NodeGraph(name: 'x')
        ..nodes.add(GraphNode(id: 'n', type: 'start', pos: Offset.zero));

      await expectLater(
          store.save('p1', g), throwsA(isA<FileSystemException>()));

      // 兜底失败：目标旧档未被破坏，临时文件已清理。
      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('并发：register + forget 串行临界区不丢条目', () async {
      final dir =
          Directory.systemTemp.createTempSync('p18_meta_race_register_forget_');
      final store = ProjectStore(directory: dir);
      final oldG = NodeGraph(name: 'X')
        ..nodes.add(GraphNode(id: 'x1', type: 'start', pos: Offset.zero));
      await store.save('X', oldG);
      await store.registerProject('X', name: 'X展示名');

      // 屏障固定交错：第一个 op 读完 meta 后停住，再放开第二个 op 入队。
      final barrier = Completer<void>();
      store.metaBarrier = barrier;

      final forgetF = store.forgetProject('X');
      final registerF = store.registerProject('Y', name: 'Y展示名');
      barrier.complete();
      await Future.wait([forgetF, registerF]);

      final meta = jsonDecode(
              await File('${dir.path}/__projects.json').readAsString())
          as Map<String, dynamic>;
      expect(meta.keys, ['Y']);
      expect((meta['Y'] as Map<String, dynamic>)['name'], 'Y展示名');

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('并发：rename(X→Y) + forget(X) 交错不丢 Y', () async {
      final dir =
          Directory.systemTemp.createTempSync('p18_meta_race_rename_forget_');
      final store = ProjectStore(directory: dir);
      final oldG = NodeGraph(name: 'X')
        ..nodes.add(GraphNode(id: 'x1', type: 'start', pos: Offset.zero));
      await store.save('X', oldG);
      await store.registerProject('X', name: 'X展示名');

      final barrier = Completer<void>();
      store.metaBarrier = barrier;

      // rename 先入队，在串行临界区内完成存图/删旧/改 meta；forget 随后串行执行。
      final renameF = store.renameProject('X', 'Y');
      final forgetF = store.forgetProject('X');
      barrier.complete();
      final renamed = await renameF;
      await forgetF;

      expect(renamed, 'Y');
      final infos = await store.listProjects();
      expect(infos.map((i) => i.fileName), ['Y']);
      expect(await File('${dir.path}/Y.json').exists(), isTrue);
      expect(await File('${dir.path}/X.json').exists(), isFalse);

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('并发：元数据落盘失败不堵后续写入，且不向调用方抛错', () async {
      final dir = Directory.systemTemp.createTempSync('p18_meta_fail_isolate_');
      final store = _InterruptibleTempStore(dir);

      // 第一个 op 持久化抛错：按旧口径静默吞掉，register 不向调用方抛错。
      store.throwOnTempWrite = true;
      await store.registerProject('X', name: 'X展示名');

      // 链上失败不堵后续写入：第二个 op 正常落盘可读。
      store.throwOnTempWrite = false;
      await store.registerProject('Y', name: 'Y展示名');
      await store.flushPendingWrites();

      final meta = jsonDecode(
              await File('${dir.path}/__projects.json').readAsString())
          as Map<String, dynamic>;
      expect(meta.keys, ['Y']);
      expect((meta['Y'] as Map<String, dynamic>)['name'], 'Y展示名');

      final leftover = await dir
          .list()
          .where((e) => e is File && e.path.endsWith('.tmp'))
          .toList();
      expect(leftover, isEmpty);
      dir.deleteSync(recursive: true);
    });

    test('autosaveStatus：无存档返回 missing', () async {
      final dir = Directory.systemTemp.createTempSync('robust_autosave_missing_');
      final store = ProjectStore(directory: dir);
      expect(await store.autosaveStatus(), AutosaveStatus.missing);
      dir.deleteSync(recursive: true);
    });

    test('autosaveStatus：含合法节点的存档返回 usable', () async {
      final dir = Directory.systemTemp.createTempSync('robust_autosave_usable_');
      final store = ProjectStore(directory: dir);
      final g = NodeGraph(name: '存档')
        ..nodes.add(GraphNode(id: 'start', type: 'start', pos: Offset.zero))
        ..nodes.add(GraphNode(
            id: 'print1', type: 'print', pos: const Offset(360, 60)));
      await store.save('__autosave', g);
      expect(await store.autosaveStatus(), AutosaveStatus.usable);
      dir.deleteSync(recursive: true);
    });

    test('autosaveStatus：半截 JSON / 0 节点 / 非对象均返回 corrupted', () async {
      final dir = Directory.systemTemp.createTempSync('robust_autosave_corrupt_');
      final store = ProjectStore(directory: dir);
      Future<void> writeRaw(String body) =>
          File('${dir.path}/__autosave.json').writeAsString(body);

      await writeRaw('{"nodes": [{"id":');
      expect(await store.autosaveStatus(), AutosaveStatus.corrupted);

      await writeRaw('{"nodes": [], "links": []}');
      expect(await store.autosaveStatus(), AutosaveStatus.corrupted);

      await writeRaw('[1,2,3]');
      expect(await store.autosaveStatus(), AutosaveStatus.corrupted);
      dir.deleteSync(recursive: true);
    });
  });

  group('C-01 撤销栈补齐', () {
    test('重命名进撤销栈，undo 能改回原名', () {
      final c = GraphController();
      final original = c.graph.name;
      c.renameGraph('新名字');
      expect(c.graph.name, '新名字');
      expect(c.canUndo, isTrue);

      c.undo();
      expect(c.graph.name, original);
      c.dispose();
    });

    test('无位移拖拽不压入空快照', () {
      final c = GraphController();
      final nodeCount = c.graph.nodes.length;
      c.beginNodeDrag();
      c.endNodeDrag();
      expect(c.canUndo, isFalse);
      expect(c.graph.nodes.length, nodeCount);
      c.dispose();
    });

    test('真实位移拖拽压一条快照，undo 回到原位置', () {
      final c = GraphController();
      final node = c.graph.nodes.first;
      final origin = node.pos;

      c.beginNodeDrag();
      c.moveNode(node.id, const Offset(50, 30));
      c.endNodeDrag();
      expect(c.canUndo, isTrue);

      c.undo();
      expect(c.graph.byId(node.id)!.pos, origin);
      c.dispose();
    });
  });

  group('C-08 AI 异常文案双语', () {
    test('英文环境兜底串取英文', () {
      L10n.setLanguage(AppLanguage.en);
      expect(L10n.t('解析失败', 'Parsing failed'), 'Parsing failed');
    });

    test('AiException 保留消息文本与状态码', () {
      final e = AiException(
        L10n.t('请求失败：x', 'Request failed: x'),
        statusCode: 500,
      );
      expect(e.statusCode, 500);
      expect(e.message, contains('x'));
      expect(e.toString(), e.message);
    });
  });

  // ------------------------------------------------------------- P3-01

  group('P3-01 运行入口兜底引擎异常', () {
    test('引擎抛异常后 running 复位、失败写入结果且状态可见', () async {
      final engine = _ThrowingEngine();
      final c = GraphController(engine: engine);

      await c.run();

      expect(engine.runs, 1);
      expect(c.running, isFalse);
      expect(c.lastRun, isNotNull);
      expect(c.lastRun!.success, isFalse);
      expect(c.lastRun!.error, isNotNull);
      expect(c.lastRun!.error, contains('boom'));
      expect(c.statusMessage, L10n.t('运行出错', 'Runtime error'));
      c.dispose();
    });
  });

  // ------------------------------------------------------------- P3-02

  group('P3-02 另存失败提示与重名避让', () {
    test('另存重名自动避让，不覆盖已有工程文件', () async {
      final dir = Directory.systemTemp.createTempSync('saveas_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      final firstOk = await c.saveAs('demo');
      expect(firstOk, isTrue);
      expect(c.currentFileName, 'demo');
      expect(c.lastSavedFileName, 'demo');
      final first = await store.load('demo');
      expect(first, isNotNull);

      // 同名再次另存：落到 demo-2，原 demo 内容保持不变。
      final secondOk = await c.saveAs('demo');
      expect(secondOk, isTrue);
      expect(c.currentFileName, 'demo-2');
      expect(c.lastSavedFileName, 'demo-2');
      final second = await store.load('demo-2');
      expect(second, isNotNull);
      final unchanged = await store.load('demo');
      expect(unchanged!.toJson(), first!.toJson());

      dir.deleteSync(recursive: true);
      c.dispose();
    });

    test('落盘失败时不清 dirty、不记文件名并给出失败提示', () async {
      final c = GraphController(store: _FailingStore());
      c.dirty = true;

      final ok = await c.saveAs('demo');

      expect(ok, isFalse);
      expect(c.dirty, isTrue);
      expect(c.currentFileName, isNull);
      expect(c.lastSavedFileName, isNull);
      expect(c.statusMessage,
          L10n.t('保存失败，请重试', 'Save failed; please retry'));
      c.dispose();
    });
  });

  // ------------------------------------------------------------- P4-02

  group('P4-02 导入失败携带异常原因', () {
    test('importJson 非法 JSON / 非对象抛 FormatException', () async {
      final dir = Directory.systemTemp.createTempSync('robust_import_');
      final store = ProjectStore(directory: dir);

      await expectLater(
          store.importJson('{'), throwsA(isA<FormatException>()));
      await expectLater(
          store.importJson('[1,2]'), throwsA(isA<FormatException>()));

      dir.deleteSync(recursive: true);
    });

    test('clipImportReason 去换行、截 120 单元', () {
      final long = List.filled(200, 'x').join();
      final reason =
          clipImportReason(FormatException('line1\nline2 $long'));
      expect(reason.contains('\n'), isFalse);
      expect(reason.length, lessThanOrEqualTo(120));
      expect(reason.startsWith('FormatException: line1 line2 '), isTrue);
    });

    test('clipImportReason 不在代理对中间截断', () {
      // 119 个 ASCII + 一个 emoji（2 个 UTF-16 单元）：按 120 截会留下孤立高代理。
      final flat = '${List.filled(119, 'x').join()}😀';
      final reason = clipImportReason(StateError(flat));
      final tail = reason.codeUnitAt(reason.length - 1);
      expect(tail >= 0xD800 && tail <= 0xDBFF, isFalse,
          reason: '尾部不应是孤立高代理');
    });
  });

  // ------------------------------------------------------------- P5-01

  group('P5-01 整图替换清空撤销重做栈', () {
    test('loadGraph/newGraph/replaceGraph/loadFile/restoreAutosave 后栈为空',
        () async {
      final dir = Directory.systemTemp.createTempSync('p5_stack_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      // 先压一条单步编辑快照，保证替换前 canUndo 为真。
      c.renameGraph('甲');
      expect(c.canUndo, isTrue);

      c.loadGraph(NodeGraph(name: '乙'));
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);
      expect(c.graph.name, '乙');

      c.newGraph();
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);

      c.replaceGraph(NodeGraph(name: '丙'));
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);

      // 落盘一张图后经 loadFile 载入，栈同样清空。
      await store.save('工程A', NodeGraph(name: '载入A'));
      await store.registerProject('工程A', name: '载入A');
      await c.loadFile('工程A');
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);

      // 恢复自动保存也清空栈。存档含合法节点，确保真的走到「换图成功」分支
      // （空图会被 P14 守护拒绝，栈不会动，就测不到清栈）。
      await store.save(
          '__autosave',
          NodeGraph(name: '自动保存', nodes: [
            GraphNode(id: 's', type: 'start', pos: Offset.zero),
          ]));
      final restored = await c.restoreAutosave();
      expect(restored, isTrue, reason: '含合法节点的存档应被接受');
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isFalse);

      dir.deleteSync(recursive: true);
      c.dispose();
    });
  });

  // ------------------------------------------------------------- P9-D

  group('P9-D 整图替换归位未保存标记', () {
    test('replaceGraph 后 dirty 归位 false', () async {
      final dir = Directory.systemTemp.createTempSync('p9d_replace_');
      final store = ProjectStore(directory: dir);
      final c = GraphController(store: store);

      c.dirty = true;
      c.replaceGraph(NodeGraph(name: '丙'));

      expect(c.dirty, isFalse,
          reason: '整图替换为外部来源后，未保存标记应随替换归位：${c.dirty}');
      dir.deleteSync(recursive: true);
      c.dispose();
    });

    test('restoreAutosave 后 dirty 归位 false', () async {
      final dir = Directory.systemTemp.createTempSync('p9d_restore_');
      final store = ProjectStore(directory: dir);
      // 存档含合法节点，属于被接受的降级恢复（空图会被守护拒绝，不换图）。
      await store.save(
          '__autosave',
          NodeGraph(name: '自动保存', nodes: [
            GraphNode(id: 's', type: 'start', pos: Offset.zero),
          ]));
      final c = GraphController(store: store);

      c.dirty = true;
      await c.restoreAutosave();

      expect(c.dirty, isFalse,
          reason: '恢复自动保存后，未保存标记应归位：${c.dirty}');
      dir.deleteSync(recursive: true);
      c.dispose();
    });

    // 回归快照（旧代码下即为绿）：替换落盘后再走编辑入口，置真路径不能被清脏逻辑压制。
    test('替换后再编辑仍能置脏 true', () async {
      final dir = Directory.systemTemp.createTempSync('p9d_edit_');
      final store = ProjectStore(directory: dir);
      await store.save('工程A', NodeGraph(name: '载入A'));
      await store.registerProject('工程A', name: '载入A');
      final c = GraphController(store: store);

      await c.loadFile('工程A');
      expect(c.dirty, isFalse);

      c.renameGraph('甲');
      expect(c.dirty, isTrue,
          reason: '整图替换后的编辑仍应正常置未保存标记：${c.dirty}');
      dir.deleteSync(recursive: true);
      c.dispose();
    });

    // 回归快照（旧代码下即为绿）：loadFile 既有调用点手工清脏路径不回退。
    test('loadFile 后 dirty 归位 false', () async {
      final dir = Directory.systemTemp.createTempSync('p9d_load_');
      final store = ProjectStore(directory: dir);
      await store.save('工程A', NodeGraph(name: '载入A'));
      await store.registerProject('工程A', name: '载入A');
      final c = GraphController(store: store);

      c.dirty = true;
      await c.loadFile('工程A');

      expect(c.dirty, isFalse,
          reason: '载入工程后未保存标记应归位：${c.dirty}');
      dir.deleteSync(recursive: true);
      c.dispose();
    });
  });

  // ------------------------------------------------------------- P5-02

  group('P5-02 零位移拖拽不置脏不写盘', () {
    test('按下后未拖动松开：dirty 为 false，不进撤销栈', () {
      final c = GraphController();
      c.beginNodeDrag();
      c.endNodeDrag();
      expect(c.dirty, isFalse);
      expect(c.canUndo, isFalse);
      c.dispose();
    });
  });

  // ------------------------------------------------------------- P5-03

  group('P5-03 损坏工程重命名返回 null', () {
    test('renameProject 损坏文件返回 null', () async {
      final dir = Directory.systemTemp.createTempSync('p5_rename_');
      final store = ProjectStore(directory: dir);
      final f = File('${dir.path}/broken.json');
      await f.writeAsString('{损坏');
      expect(await store.renameProject('broken', '新名'), isNull);
      dir.deleteSync(recursive: true);
    });
  });
}
