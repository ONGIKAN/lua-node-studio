import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path_provider/path_provider.dart';

import '../models/graph.dart';

/// 自动存档的可恢复状态。
enum AutosaveStatus { missing, usable, corrupted }

/// 简易本地工程存储：应用文档目录 / LuaNodeStudio/*.json
class ProjectStore {
  ProjectStore({Directory? directory}) : _overrideDir = directory;

  /// 测试时可指定目录，避免依赖 path_provider 插件。
  final Directory? _overrideDir;
  Directory? _cached;

  Future<Directory> _dir() async {
    if (_cached != null) return _cached!;
    final Directory dir;
    if (_overrideDir != null) {
      dir = _overrideDir;
    } else {
      final base = await getApplicationDocumentsDirectory();
      dir = Directory('${base.path}${Platform.pathSeparator}LuaNodeStudio');
    }
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    _cached = dir;
    return dir;
  }

  Future<File> _file(String name) async {
    final dir = await _dir();
    final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return File('${dir.path}${Platform.pathSeparator}$safe.json');
  }

  Future<void> save(String name, NodeGraph graph) async {
    final f = await _file(name);
    await f.writeAsString(jsonEncode(graph.toJson()));
  }

  /// 读取工程文件。
  ///
  /// - 文件不存在：返回 `null`；
  /// - 文件存在但内容损坏（非法 JSON / 结构不符）：抛出 [FormatException]，
  ///   由上层标记为「损坏工程」，不再静默丢弃。
  Future<NodeGraph?> load(String name) async {
    final f = await _file(name);
    if (!await f.exists()) return null;
    final raw = await f.readAsString();
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('工程文件应当是一个 JSON 对象');
    }
    return NodeGraph.fromJson(decoded);
  }

  Future<List<String>> list() async {
    final dir = await _dir();
    final files = await dir
        .list()
        .where((e) => e is File && e.path.endsWith('.json'))
        .toList();
    final names = files
        .map((e) => e.path.split(Platform.pathSeparator).last.replaceAll('.json', ''))
        .where((n) => !n.startsWith('__'))
        .toList()
      ..sort();
    return names;
  }

  Future<void> delete(String name) async {
    final f = await _file(name);
    if (await f.exists()) await f.delete();
  }

  Future<String> directoryPath() async => (await _dir()).path;

  // ------------------------------------------------------------- 项目管理

  static const String _metaFileName = '__projects.json';

  Future<File> _projectsMetaFile() async {
    final dir = await _dir();
    return File('${dir.path}${Platform.pathSeparator}$_metaFileName');
  }

  Future<Map<String, dynamic>> _readProjectMeta() async {
    try {
      final f = await _projectsMetaFile();
      if (!await f.exists()) return {};
      final raw = await f.readAsString();
      final map = jsonDecode(raw);
      return map is Map<String, dynamic> ? map : {};
    } catch (_) {
      return {};
    }
  }

  Future<void> _writeProjectMeta(Map<String, dynamic> meta) async {
    try {
      final f = await _projectsMetaFile();
      await f.writeAsString(jsonEncode(meta));
    } catch (_) {
      // 元数据写失败不影响工程本身的读写
    }
  }

  /// 读取工程；文件损坏或不存在时返回 `null`（调用方按「打不开」处理）。
  Future<NodeGraph?> safeLoad(String name) async {
    try {
      return await load(name);
    } catch (_) {
      return null;
    }
  }

  /// 列出所有用户工程（不含 `__` 开头的内部文件），按修改时间倒序。
  Future<List<ProjectInfo>> listProjects() async {
    final dir = await _dir();
    final meta = await _readProjectMeta();
    final infos = <ProjectInfo>[];
    await for (final e in dir.list()) {
      if (e is! File) continue;
      final fileName = e.path.split(Platform.pathSeparator).last;
      if (!fileName.endsWith('.json')) continue;
      final name = fileName.substring(0, fileName.length - 5);
      if (name.startsWith('__')) continue;
      DateTime modified;
      try {
        modified = (await e.stat()).modified;
      } catch (_) {
        modified = DateTime.fromMillisecondsSinceEpoch(0);
      }
      final metaEntry = meta[name];
      final displayName =
          (metaEntry is Map && metaEntry['name'] is String)
              ? metaEntry['name'] as String
              : name;
      NodeGraph? g;
      var corrupted = false;
      try {
        g = await load(name);
      } catch (_) {
        corrupted = true;
      }
      infos.add(ProjectInfo(
        fileName: name,
        name: displayName,
        updatedAt: modified,
        nodeCount: g?.nodes.length ?? 0,
        corrupted: corrupted,
      ));
    }
    infos.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return infos;
  }

  /// 登记/更新一个用户工程在项目列表里的展示名与更新时间。
  Future<void> registerProject(String fileName, {required String name}) async {
    final meta = await _readProjectMeta();
    meta[fileName] = {
      'name': name,
      'updatedAt': DateTime.now().toIso8601String(),
    };
    await _writeProjectMeta(meta);
  }

  /// 删除工程文件与它的元数据。
  Future<void> forgetProject(String fileName) async {
    await delete(fileName);
    final meta = await _readProjectMeta();
    meta.remove(fileName);
    await _writeProjectMeta(meta);
  }

  /// 重命名工程：同时改文件名、JSON 内的图名和元数据。
  Future<String?> renameProject(String fileName, String newName) async {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) return null;
    final target = await uniqueFileName(trimmed);
    if (target == fileName) {
      // 只是改图名
      NodeGraph? g;
      try {
        g = await load(fileName);
      } catch (_) {
        return null;
      }
      if (g != null) {
        g.name = trimmed;
        await save(fileName, g);
      }
      await registerProject(fileName, name: trimmed);
      return fileName;
    }
    NodeGraph? g;
    try {
      g = await load(fileName);
    } catch (_) {
      return null;
    }
    if (g == null) return null;
    g.name = trimmed;
    await save(target, g);
    await delete(fileName);
    final meta = await _readProjectMeta();
    meta.remove(fileName);
    await _writeProjectMeta(meta);
    await registerProject(target, name: trimmed);
    return target;
  }

  /// 把一段 JSON 文本导入成工程，返回文件名；JSON 非法时抛出 [FormatException]。
  Future<String> importJson(String raw, {String? name}) async {
    final map = jsonDecode(raw);
    if (map is! Map<String, dynamic>) {
      throw const FormatException('工程文件应当是一个 JSON 对象');
    }
    final g = NodeGraph.fromJson(map);
    final fileName = await uniqueFileName(
        (name ?? g.name).trim().isEmpty ? '导入的工程' : (name ?? g.name).trim());
    if (g.name.trim().isEmpty) g.name = fileName;
    await save(fileName, g);
    await registerProject(fileName, name: g.name);
    return fileName;
  }

  /// 生成一个不冲突的安全文件名（已存在时追加 -2、-3…）。
  Future<String> uniqueFileName(String desired) async {
    final base = desired
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final safe = base.isEmpty ? '未命名' : base;
    final dir = await _dir();
    var candidate = safe;
    var i = 2;
    while (await File('${dir.path}${Platform.pathSeparator}$candidate.json')
        .exists()) {
      candidate = '$safe-$i';
      i++;
    }
    return candidate;
  }

  /// 判断上次自动存档是否可用于恢复。
  ///
  /// 读盘 + 解析整体放在后台 isolate（[Isolate.run]）：主 isolate 只解析出目录
  /// 绝对路径字符串传进去，isolate 内回传三态代码（int），不跨 isolate 传
  /// `NodeGraph` 对象或枚举。这是 O(n) 全量解析，与首页 `listProjects` 解析
  /// 每个工程同成本类别。
  /// - [AutosaveStatus.missing]：文件确实不存在；
  /// - [AutosaveStatus.usable]：解析成功且至少保留 1 个节点；
  /// - [AutosaveStatus.corrupted]：其余一切「打不开」——非法 JSON / 非对象 /
  ///   解析后节点为空，读盘异常、isolate 派发或结果回传失败也落这里。
  Future<AutosaveStatus> autosaveStatus() async {
    try {
      // 路径在主 isolate 用既有 `_file()` 算好（文件名净化与扩展名只有一处），
      // isolate 里只拿绝对路径字符串，不重复实现命 name → path 的规则。
      final path = (await _file('__autosave')).path;
      final code = await Isolate.run(() => _inspectAutosaveAt(path));
      return switch (code) {
        1 => AutosaveStatus.usable,
        0 => AutosaveStatus.missing,
        _ => AutosaveStatus.corrupted,
      };
    } catch (_) {
      // 目录解析失败 / 读盘异常 / JSON 非法 / 结构不符 / isolate 派发失败，
      // 一律「现在恢复不了」。
      return AutosaveStatus.corrupted;
    }
  }

  /// isolate 内执行：同步读文件 → `jsonDecode` → `NodeGraph.fromJson`，返回三态代码。
  /// 0 = missing，1 = usable，2 = corrupted。入参是完整文件路径（可发送的 String）。
  static int _inspectAutosaveAt(String path) {
    final f = File(path);
    if (!f.existsSync()) return 0;
    try {
      final raw = f.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return 2;
      final g = NodeGraph.fromJson(decoded);
      return g.nodes.isNotEmpty ? 1 : 2;
    } catch (_) {
      return 2;
    }
  }

  // ------------------------------------------------------------- 设置项

  /// 设置保存在 `__settings.json`，文件名以 `__` 开头，不会出现在工程列表里。
  Future<File> _settingsFile() async {
    final dir = await _dir();
    return File('${dir.path}${Platform.pathSeparator}__settings.json');
  }

  Future<Map<String, dynamic>> _readSettings() async {
    try {
      final f = await _settingsFile();
      if (!await f.exists()) return {};
      final raw = await f.readAsString();
      final map = jsonDecode(raw);
      return map is Map<String, dynamic> ? map : {};
    } catch (_) {
      return {};
    }
  }

  Future<String?> loadSetting(String key) async {
    final map = await _readSettings();
    final v = map[key];
    return v is String ? v : null;
  }

  Future<void> saveSetting(String key, String value) async {
    final map = await _readSettings();
    map[key] = value;
    try {
      final f = await _settingsFile();
      await f.writeAsString(jsonEncode(map));
    } catch (_) {
      // 写设置失败不影响主流程
    }
  }
}

/// 项目列表里的一条用户工程。
class ProjectInfo {
  const ProjectInfo({
    required this.fileName,
    required this.name,
    required this.updatedAt,
    required this.nodeCount,
    this.corrupted = false,
  });

  final String fileName;
  final String name;
  final DateTime updatedAt;
  final int nodeCount;

  /// 工程文件存在但内容损坏（非法 JSON / 结构不符），无法正常打开。
  final bool corrupted;
}
