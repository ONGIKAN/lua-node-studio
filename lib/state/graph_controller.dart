import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import '../codegen/lua_generator.dart';
import '../engine/lua_engine.dart';
import '../l10n/l10n.dart';
import '../models/auto_layout.dart';
import '../models/graph.dart';
import '../models/node_spec.dart';
import '../samples/sample_graph.dart';
import '../storage/project_store.dart';

/// 画布/代码面板的刷新拆成三条独立的通知通道：
/// - 本类自身的 [notifyListeners]：只用于画布（位置、选中）
/// - [codeNotifier]：只有图结构变化时才重新生成，拖节点不会触发
/// - [runNotifier] / [statusNotifier]：运行结果
///
/// 之前拖动节点时每帧都重算 Lua 代码并重建代码面板，手机上会明显卡顿。
class GraphController extends ChangeNotifier {
  GraphController({LuaEngine? engine, ProjectStore? store})
      : engine = engine ?? const DartLuaEngine(),
        store = store ?? ProjectStore() {
    _graph = buildSampleGraph();
    _regenerate();
    L10n.notifier.addListener(_onLanguageChanged);
  }

  /// 切换语言后重新生成代码（节点标题/警告文案会变），并刷新界面。
  void _onLanguageChanged() {
    _regenerate();
    notifyListeners();
  }

  final LuaEngine engine;
  final ProjectStore store;

  final ValueNotifier<LuaGenResult?> codeNotifier = ValueNotifier(null);
  final ValueNotifier<LuaRunResult?> runNotifier = ValueNotifier(null);
  final ValueNotifier<String?> statusNotifier = ValueNotifier(null);

  /// 拖动节点时只动这一个计数器：画布重绘，但顶栏/代码面板都不重建。
  final ValueNotifier<int> layoutTick = ValueNotifier(0);

  late NodeGraph _graph;
  NodeGraph get graph => _graph;

  String? selectedNodeId;
  bool running = false;
  bool dirty = false;
  String? currentFileName;

  /// 最近一次另存实际落盘的文件名（已经过重名避让）；另存失败或未另存为 null。
  String? lastSavedFileName;

  /// 兼容旧调用点
  LuaGenResult? get lastGen => codeNotifier.value;
  LuaRunResult? get lastRun => runNotifier.value;
  String? get statusMessage => statusNotifier.value;
  set statusMessage(String? v) => statusNotifier.value = v;

  final List<String> _undo = [];
  final List<String> _redo = [];
  bool get canUndo => _undo.isNotEmpty;
  bool get canRedo => _redo.isNotEmpty;

  int _idSeed = 0;
  Timer? _autosave;
  bool _dragSnapshotTaken = false;
  String? _dragSnapshotJson;

  // ------------------------------------------------------------- 撤销栈

  /// 在会改变图结构的操作前调用
  void pushUndo() {
    _undo.add(jsonEncode(_graph.toJson()));
    if (_undo.length > 40) _undo.removeAt(0);
    _redo.clear();
  }

  void undo() {
    if (_undo.isEmpty) return;
    _redo.add(jsonEncode(_graph.toJson()));
    final raw = _undo.removeLast();
    _graph = NodeGraph.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    selectedNodeId = null;
    _afterStructureChange(autosave: true);
  }

  void redo() {
    if (_redo.isEmpty) return;
    _undo.add(jsonEncode(_graph.toJson()));
    final raw = _redo.removeLast();
    _graph = NodeGraph.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    selectedNodeId = null;
    _afterStructureChange(autosave: true);
  }

  /// 整图替换（切换工程 / 新建 / 载入示例 / 恢复自动保存）后清空撤销重做栈，
  /// 避免撤销回上一张内存图造成跨工程污染。
  void _clearHistory() {
    _undo.clear();
    _redo.clear();
  }

  void _afterStructureChange({bool autosave = true}) {
    _regenerate();
    dirty = true;
    notifyListeners();
    if (autosave) _scheduleAutosave();
  }

  // ------------------------------------------------------------- 图操作

  String _newId(String type) =>
      '${type}_${DateTime.now().millisecondsSinceEpoch % 100000}_${_idSeed++}';

  GraphNode addNode(String type, Offset pos) {
    pushUndo();
    final spec = NodeRegistry.of(type);
    final node = GraphNode(
      id: _newId(type),
      type: type,
      pos: pos,
      fields: {
        for (final f in spec.fields) f.id: f.defaultValue,
      },
    );
    _graph.nodes.add(node);
    selectedNodeId = node.id;
    _afterStructureChange();
    return node;
  }

  /// 拖动中调用：只更新坐标并刷新画布，不重算代码、不写盘。
  void moveNode(String id, Offset delta) {
    final n = _graph.byId(id);
    if (n == null) return;
    final size = n.size;
    var p = n.pos + delta;
    p = Offset(
      p.dx.clamp(0.0, 5000.0 - size.width),
      p.dy.clamp(0.0, 5000.0 - size.height),
    );
    n.pos = p;
    layoutTick.value++;
  }

  void beginNodeDrag() {
    if (_dragSnapshotTaken) return;
    _dragSnapshotTaken = true;
    _dragSnapshotJson = jsonEncode(_graph.toJson());
    pushUndo();
  }

  void endNodeDrag() {
    if (!_dragSnapshotTaken) return;
    _dragSnapshotTaken = false;
    final before = _dragSnapshotJson;
    _dragSnapshotJson = null;
    // 位移为 0（或拖完又拖回原位）的拖拽：撤掉本次压入的空快照，
    // 避免撤销栈里出现一份与当前状态相同的冗余条目。
    final moved = before != null && before != jsonEncode(_graph.toJson());
    if (!moved && before != null && _undo.isNotEmpty) {
      _undo.removeLast();
    }
    // 确有位移才置脏并排程自动保存；纯按下 / 松开不写盘。
    if (moved) {
      dirty = true;
      _scheduleAutosave();
    }
  }

  void duplicateNode(String id) {
    final n = _graph.byId(id);
    if (n == null) return;
    pushUndo();
    final copy =
        n.copyWith(id: _newId(n.type), pos: n.pos + const Offset(28, 28));
    _graph.nodes.add(copy);
    selectedNodeId = copy.id;
    _afterStructureChange();
  }

  void deleteNode(String id) {
    if (_graph.byId(id) == null) return;
    pushUndo();
    _graph.removeNode(id);
    if (selectedNodeId == id) selectedNodeId = null;
    _afterStructureChange();
  }

  void unlinkNode(String id) {
    final hadLinks =
        _graph.links.any((l) => l.fromNode == id || l.toNode == id);
    if (!hadLinks) return;
    pushUndo();
    _graph.links
        .removeWhere((l) => l.fromNode == id || l.toNode == id);
    _afterStructureChange();
  }

  void setField(String nodeId, String fieldId, String value) {
    final n = _graph.byId(nodeId);
    if (n == null) return;
    if (n.fields[fieldId] == value) return;
    pushUndo();
    n.fields[fieldId] = value;
    // func 参数收缩后，指向已消失 pN 端口的旧连线一并清掉，避免悬空线残留。
    if (n.type == 'func' && fieldId == 'params') {
      _graph.pruneDanglingLinks();
    }
    _afterStructureChange();
  }

  void setLiteral(String nodeId, String portId, String value) {
    final n = _graph.byId(nodeId);
    if (n == null) return;
    if (n.literals[portId] == value) return;
    pushUndo();
    n.literals[portId] = value;
    _afterStructureChange();
  }

  bool connect(String fromNode, String fromPort, String toNode, String toPort) {
    if (fromNode == toNode) return false;
    final src = _graph.byId(fromNode);
    final dst = _graph.byId(toNode);
    if (src == null || dst == null) return false;
    final outSpec = src.spec.outputById(fromPort);
    final inSpec = dst.spec.inputById(toPort);
    if (outSpec == null || inSpec == null) return false;
    if (outSpec.type.isExec != inSpec.type.isExec) return false;
    // 数据端口按蓝图侧同一套兼容规则校验：any 通配，其余严格相等。
    if (!outSpec.type.isExec &&
        !PortTypeX.dataCompatible(outSpec.type, inSpec.type)) {
      return false;
    }
    final candidate = GraphLink(
      fromNode: fromNode,
      fromPort: fromPort,
      toNode: toNode,
      toPort: toPort,
      isExec: outSpec.type.isExec,
    );
    // 完全相同的连线已存在：视为无操作，不压空快照。
    if (_graph.links.any((l) => l.sameTarget(candidate))) return true;
    pushUndo();
    // exec 端口一对一；数据输入一对一
    if (outSpec.type.isExec) _graph.removeLinksFrom(fromNode, fromPort);
    _graph.removeLinksInto(toNode, toPort);
    _graph.links.add(candidate);
    _afterStructureChange();
    return true;
  }

  void deleteLink(GraphLink link) {
    pushUndo();
    _graph.links.removeWhere((l) => l.sameTarget(link));
    _afterStructureChange();
  }

  void autoLayout() {
    pushUndo();
    applyAutoLayout(_graph);
    _afterStructureChange();
  }

  void selectNode(String? id) {
    selectedNodeId = id;
    notifyListeners();
  }

  // ------------------------------------------------------------- 生成/运行

  void _regenerate() {
    codeNotifier.value = LuaGenerator(_graph).generate();
  }

  Future<void> run() async {
    if (running) return;
    _regenerate();
    running = true;
    statusNotifier.value = null;
    notifyListeners();
    final sw = Stopwatch()..start();
    final code = lastGen?.code ?? '';
    try {
      final result = await engine.run(code);
      sw.stop();
      runNotifier.value = result;
      running = false;
      statusNotifier.value = result.success
          ? L10n.t('运行完成 · ${sw.elapsedMilliseconds}ms',
              'Finished · ${sw.elapsedMilliseconds}ms')
          : (result.timedOut
              ? L10n.t('执行超时', 'Timed out')
              : L10n.t('运行出错', 'Runtime error'));
    } catch (e) {
      // 引擎抛出未捕获异常（isolate 启动失败等）：复位运行态并把失败写入结果，
      // 避免界面卡在「运行中」且用户看不到原因。
      sw.stop();
      runNotifier.value = LuaRunResult(
        success: false,
        output: '',
        error: L10n.t('运行失败：$e', 'Run failed: $e'),
      );
      running = false;
      statusNotifier.value = L10n.t('运行出错', 'Runtime error');
    }
    notifyListeners();
  }

  void clearRun() {
    runNotifier.value = null;
    statusNotifier.value = null;
    notifyListeners();
  }

  void loadSample() => loadGraph(buildSampleGraph());

  /// 载入任意一张图（内置示例、模板或外部来源）。
  void loadGraph(NodeGraph graph) {
    _clearHistory();
    _graph = graph;
    if (_graph.startNode == null) {
      _graph.nodes.add(
          GraphNode(id: _newId('start'), type: 'start', pos: const Offset(60, 60)));
    }
    selectedNodeId = null;
    currentFileName = null;
    _afterStructureChange();
    dirty = false;
    notifyListeners();
  }

  void newGraph() {
    _clearHistory();
    _graph = NodeGraph(name: L10n.t('未命名', 'Untitled'));
    _graph.nodes
        .add(GraphNode(id: 'start', type: 'start', pos: const Offset(60, 60)));
    selectedNodeId = null;
    currentFileName = null;
    _regenerate();
    dirty = false;
    notifyListeners();
  }

  void replaceGraph(NodeGraph g) {
    _clearHistory();
    _graph = g;
    if (_graph.startNode == null) {
      _graph.nodes.add(
          GraphNode(id: _newId('start'), type: 'start', pos: const Offset(60, 60)));
    }
    selectedNodeId = null;
    _regenerate();
    dirty = false;
    notifyListeners();
  }

  void renameGraph(String name) {
    if (_graph.name == name) return;
    pushUndo();
    _graph.name = name;
    dirty = true;
    notifyListeners();
    _scheduleAutosave();
  }

  // ------------------------------------------------------------- 持久化

  void _scheduleAutosave() {
    _autosave?.cancel();
    _autosave = Timer(const Duration(milliseconds: 1200), () {
      store.save('__autosave', _graph).catchError((_) {});
    });
  }

  /// 另存工程。返回是否落盘成功；失败时不清 dirty、不记文件名，异常不外抛打断 UI。
  Future<bool> saveAs(String name) async {
    if (_graph.name.trim().isEmpty ||
        _graph.name == L10n.t('未命名', 'Untitled')) {
      _graph.name = name;
    }
    try {
      // 重名避让：已存在时追加 -2、-3…，不再静默覆盖旧文件。
      final fileName = await store.uniqueFileName(name);
      await store.save(fileName, _graph);
      currentFileName = fileName;
      lastSavedFileName = fileName;
      dirty = false;
      await store.registerProject(fileName, name: _graph.name);
      statusMessage =
          L10n.t('已保存到本地：$fileName', 'Saved locally: $fileName');
    } catch (_) {
      lastSavedFileName = null;
      statusMessage =
          L10n.t('保存失败，请重试', 'Save failed; please retry');
      notifyListeners();
      return false;
    }
    notifyListeners();
    return true;
  }

  Future<void> loadFile(String name) async {
    NodeGraph? g;
    try {
      g = await store.load(name);
    } catch (_) {
      statusMessage = L10n.t('工程文件损坏，无法打开',
          'Project file is corrupted and cannot be opened');
      notifyListeners();
      return;
    }
    if (g == null) return;
    currentFileName = name;
    replaceGraph(g);
    dirty = false;
    await store.registerProject(name, name: g.name);
    statusMessage = L10n.t('已打开：$name', 'Opened: $name');
    notifyListeners();
  }

  /// 恢复自动保存的工程图。
  ///
  /// 返回值：`true` = 真正完成换图（autosave 存在且通过守护校验，已替换当前画布）；
  /// `false` = 未换图——文件不存在、解析抛错，或被「坏空图守护」拒绝。
  /// 被拒绝时不清撤销 / 重做栈、不动 dirty、不换图、不重生成，仅在状态栏提示。
  Future<bool> restoreAutosave() async {
    NodeGraph? g;
    try {
      g = await store.load('__autosave');
    } catch (_) {
      return false;
    }
    if (g == null) return false;
    // 解析成功但节点全部被判无效得到空图；当前图非空时拒绝用坏档覆盖，
    // 保留现有画布并在状态栏提示。异常路径（文件不存在 / 解析抛错）维持既有静默。
    if (g.nodes.isEmpty && _graph.nodes.isNotEmpty) {
      statusMessage = L10n.t(
          '自动保存损坏，已保留当前内容',
          'Auto-save is corrupted; current work kept');
      notifyListeners();
      return false;
    }
    _clearHistory();
    _graph = g;
    _regenerate();
    dirty = false;
    notifyListeners();
    return true;
  }

  @override
  void dispose() {
    L10n.notifier.removeListener(_onLanguageChanged);
    _autosave?.cancel();
    layoutTick.dispose();
    codeNotifier.dispose();
    runNotifier.dispose();
    statusNotifier.dispose();
    super.dispose();
  }
}
