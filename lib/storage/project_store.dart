import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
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

  /// 写操作串行化链：后一次写排队在前一次完成后执行，不叠写、不丢写。
  /// 链尾 Future，仅在 [_writePending] 为真时用于后续写排队。
  Future<void> _writeChain = Future.value();

  /// 是否有写操作在途（串行链上存在未完成的写）。
  var _writePending = false;

  /// 在途写序号令牌：每次入队自增；只有最后一个完成时才清 [_writePending]，
  /// 避免先完成的写误清状态、让后入队的写丢失排队。
  int _writeSeq = 0;

  /// 临时文件命名后缀：`.<safe>.json.tmp`，只有该规则内的残留会被清理。
  static const String _tmpSuffix = '.json.tmp';

  /// 目录临时残留是否已在首次访问时懒清理过。
  var _tempCleaned = false;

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
    if (!_tempCleaned) {
      _tempCleaned = true;
      await _cleanupTempFiles(dir);
    }
    _cached = dir;
    return dir;
  }

  /// 清理上次异常退出留下的本规则临时文件；规则外文件一律不碰。
  Future<void> _cleanupTempFiles(Directory dir) async {
    await for (final e in dir.list()) {
      if (e is! File) continue;
      final name = e.path.split(Platform.pathSeparator).last;
      // 只认 `._<safe>.json.tmp`：去掉 `._` 前缀与 `.json.tmp` 后缀后须非空。
      if (!name.startsWith('._') || !name.endsWith(_tmpSuffix)) continue;
      final inner = name.substring(2, name.length - _tmpSuffix.length);
      if (inner.isEmpty) continue;
      await _deleteQuietly(e);
    }
  }

  /// 静默删除临时文件（删除失败不抛）。
  Future<void> _deleteQuietly(File f) async {
    try {
      await f.delete();
    } catch (_) {}
  }

  /// 把一次写操作排到串行链上；链上某次失败不污染后续写入。
  ///
  /// 空闲（无在途写）时直接执行 [op]，不额外经过一次 microtask 跳；
  /// 有在途写时才排队到链尾。完成回调按在途令牌判断是否为最后一个，
  /// 只有最后一个完成时才清 pending，并发入队仍然严格串行。
  Future<T> _serialize<T>(Future<T> Function() op) {
    final mySeq = ++_writeSeq;
    final Future<T> run = _writePending
        ? _writeChain.then<T>((_) => op())
        : op();
    _writePending = true;
    _writeChain = run.then<void>(
      (_) {},
      onError: (_) {},
    ).whenComplete(() {
      if (mySeq == _writeSeq) _writePending = false;
    });
    return run;
  }

  /// 等待当前写入链全部排干（测试与「读盘前先排水」的生产路径都用）。
  ///
  /// 返回到链尾 Future：它完成时最后一次写的 `whenComplete` 已把
  /// `_writePending` 复位，调用方可据此确认没有在途写。
  ///
  /// 生产侧也用它：页面 `dispose()` 里的落盘不能 await，紧接着重新进入同一页时
  /// 若先读盘就会读到上一次写的旧值（AI 会话恢复曾因此读空）。读盘前先等这条链
  /// 排干，比「读空就重试」的猜时间做法确定。
  Future<void> flushPendingWrites() => _writeChain;

  /// 测试注入：强制 rename 步骤失败。
  @visibleForTesting
  bool debugForceRenameFailure = false;

  /// 测试注入：元数据临界区屏障。读完 `__projects.json` 后、改 meta 之前等待其
  /// 释放，用于在并发用例里固定交错顺序；生产路径始终为 `null`，不产生等待。
  @visibleForTesting
  Completer<void>? metaBarrier;

  /// 原子写：同目录临时文件全量写入后，rename 覆盖目标。
  ///
  /// - 临时文件：`._<safe>.json.tmp`（与目标同目录、同卷）；
  /// - rename 成功前目标文件不被触碰，写一半崩溃后目标仍是旧版本；
  /// - rename 失败退化为直接覆盖写目标（既有非原子路径）并清理残留临时文件；
  ///   兜底写成功则正常返回，兜底写也失败才上抛异常。
  Future<void> _atomicWrite(String name, String content) async {
    final dir = await _dir();
    final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final target = File('${dir.path}${Platform.pathSeparator}$safe.json');
    final tmp = File('${dir.path}${Platform.pathSeparator}._$safe$_tmpSuffix');

    try {
      await writeTempForAtomic(tmp, content);
    } catch (e) {
      await _deleteQuietly(tmp);
      rethrow;
    }

    try {
      await renameForAtomic(tmp, target.path);
    } catch (renameError) {
      // rename 失败（Windows 真机未验）：退化为直接覆盖写目标，再清临时文件。
      Object? fallbackError;
      try {
        await writeFallbackForAtomic(target, content);
      } catch (e) {
        fallbackError = e;
      } finally {
        await _deleteQuietly(tmp);
      }
      if (fallbackError != null) {
        // 兜底覆盖写也失败：目标仍是旧档，把兜底这次的异常上抛，不隐瞒。
        debugPrint(
            'ProjectStore: atomic rename and fallback direct write both '
            'failed for $safe.json: $fallbackError');
        throw fallbackError;
      }
      // 兜底覆盖写成功：目标已是新档，仅留痕，正常返回，不把失败抛给上层。
      debugPrint(
          'ProjectStore: atomic rename failed for $safe.json, fell back to '
          'direct write: $renameError');
    }
  }

  /// 临时文件写入 seam（测试覆写可模拟写入中断）。
  @visibleForTesting
  Future<void> writeTempForAtomic(File tmp, String content) =>
      tmp.writeAsString(content, flush: true);

  /// rename 步骤 seam（测试覆写 / 配合 [debugForceRenameFailure] 模拟 rename 失败）。
  @visibleForTesting
  Future<void> renameForAtomic(File tmp, String targetPath) async {
    if (debugForceRenameFailure) {
      throw const FileSystemException('forced rename failure');
    }
    await tmp.rename(targetPath);
  }

  /// 兜底覆盖写 seam（测试覆写可模拟兜底写也失败）。
  @visibleForTesting
  Future<void> writeFallbackForAtomic(File target, String content) =>
      target.writeAsString(content, flush: true);

  Future<File> _file(String name) async {
    final dir = await _dir();
    final safe = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return File('${dir.path}${Platform.pathSeparator}$safe.json');
  }

  Future<void> save(String name, NodeGraph graph) =>
      _serialize(() => _saveUnserialized(name, graph));

  /// 非序列化保存工程图（只在 `_serialize` 闭包内部调用；不再二次排队，避免自死锁）。
  Future<void> _saveUnserialized(String name, NodeGraph graph) =>
      _atomicWrite(name, jsonEncode(graph.toJson()));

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
  static const String _metaStem = '__projects';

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

  /// 非序列化持久化元数据（只在 `_serialize` 闭包内部调用；不再二次排队，避免
  /// 自死锁）。写失败的静默口径由各入口闭包内的 `catch (_)` 兜底，与旧实现一致。
  Future<void> _persistMeta(Map<String, dynamic> meta) =>
      _atomicWrite(_metaStem, jsonEncode(meta));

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
  ///
  /// 读-改-写整体进串行链；落盘失败按旧口径静默吞掉，不向调用方抛错。
  Future<void> registerProject(String fileName, {required String name}) =>
      _serialize(() async {
        final meta = await _readProjectMeta();
        await metaBarrier?.future;
        meta[fileName] = {
          'name': name,
          'updatedAt': DateTime.now().toIso8601String(),
        };
        try {
          await _persistMeta(meta);
        } catch (_) {
          // 元数据写失败不影响工程本身的读写，口径同旧实现
        }
      });

  /// 删除工程文件与它的元数据。
  ///
  /// 文件删除 + 读-改-写整体进串行链；元数据落盘失败静默吞掉。
  Future<void> forgetProject(String fileName) =>
      _serialize(() async {
        await delete(fileName);
        final meta = await _readProjectMeta();
        await metaBarrier?.future;
        meta.remove(fileName);
        try {
          await _persistMeta(meta);
        } catch (_) {
          // 元数据写失败不影响工程本身的读写，口径同旧实现
        }
      });

  /// 重命名工程：同时改文件名、JSON 内的图名和元数据。
  ///
  /// 整段临界区进串行链；读盘损坏 / 图不存在仍按旧口径早返回 `null`。
  Future<String?> renameProject(String fileName, String newName) =>
      _serialize(() async {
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
            await _saveUnserialized(fileName, g);
          }
          final meta = await _readProjectMeta();
          await metaBarrier?.future;
          meta[fileName] = {
            'name': trimmed,
            'updatedAt': DateTime.now().toIso8601String(),
          };
          try {
            await _persistMeta(meta);
          } catch (_) {
            // 元数据写失败静默吞掉，口径同旧实现
          }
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
        await _saveUnserialized(target, g);
        await delete(fileName);
        final meta = await _readProjectMeta();
        await metaBarrier?.future;
        meta.remove(fileName);
        meta[target] = {
          'name': trimmed,
          'updatedAt': DateTime.now().toIso8601String(),
        };
        try {
          await _persistMeta(meta);
        } catch (_) {
          // 元数据写失败静默吞掉，口径同旧实现
        }
        return target;
      });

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
    try {
      // 读-改-写整体进链：并发调用时按调用顺序排队，后写者不被先读到的旧值覆盖。
      await _serialize(() async {
        final map = await _readSettings();
        map[key] = value;
        await _atomicWrite('__settings', jsonEncode(map));
      });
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
