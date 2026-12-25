import 'dart:async';

import 'package:crdt/crdt.dart';
import 'package:flutter_surrealdb/flutter_surrealdb.dart';
import 'package:metis/adapter.dart';
import 'package:metis/adapter/json_diff.dart';
import 'package:metis/adapter/migration.dart';
import 'package:metis/adapter/sync/fields.dart';
import 'package:metis/adapter/sync/repo.dart';
import 'package:metis/client.dart';
import 'package:metis/store.dart';
import 'package:uuid/uuid.dart';

extension AdapterCrdtExt on AdapterSurrealDB {
  Future<CrdtAdapter> setCrdtAdapter({
    required Set<SyncTable> tablesToSync,
    String crdtTableName = "crdt",
    String migrationTableName = "_version",
    String? name,
  }) async {
    return await setAdapter(
        CrdtAdapter(
          db: this,
          tablesToSync: tablesToSync,
          crdtTableName: crdtTableName,
          migrationTableName: migrationTableName,
        ),
        name: name);
  }
}

class CrdtAdapterRepo extends SyncRepo {
  /// Version of the sync repo protocol (wire format of /querySyncData and the
  /// push semantics). Bumped when the format changes so mixed-version peers
  /// fail negotiation with VersionMismatchException instead of
  /// misinterpreting each other's requests. v2: offset pagination -> cursor
  /// pagination, push applies only strictly-newer HLCs. v3: heads and field
  /// documents for tables synced with a [FieldCrdt].
  static const version = 3;

  final CrdtAdapter adapter;

  CrdtAdapterRepo({
    required this.adapter,
  });

  Future<List<SyncData>> _querySyncData(DBRecord? after, int limit) async {
    // Keyset pagination (see SyncRepo.querySyncData): the cursor is the last
    // row's record id, which stays valid while rows are inserted concurrently.
    final data = await adapter.db.query(
        """
              RETURN SELECT * FROM type::table(\$table) ${after == null ? '' : 'WHERE id > \$after'} ORDER BY id LIMIT \$limit;
              """
            .trim(),
        vars: {
          "limit": limit,
          "table": adapter.crdtTableName,
          if (after != null) "after": adapter._getSyncRecord(after),
        });
    final List<dynamic> list = data[0];
    return list.map((e) => SyncData.fromDB(e)).toList();
  }

  @override
  Stream<SyncData> querySyncData(DBRecord? after, int limit) {
    return _querySyncData(after, limit).asStream().expand((e) => e);
  }

  @override
  Future<SyncData?> getSyncData(DBRecord id) async {
    if (!adapter.tablesToSync.any((e) => e.table.tb == id.tb)) return null;
    return adapter._getSyncData(id);
  }

  @override
  Future<dynamic> pull(SyncData meta) async {
    if (!adapter.tablesToSync.any((e) => e.table.tb == meta.entry.tb)) {
      return null;
    }
    if (adapter._fieldSchemas.containsKey(meta.entry.tb)) {
      final doc = await adapter.db
          .writeTransaction((txn) => adapter._readFieldDoc(txn, meta.entry));
      return doc?.toWire();
    }
    final data = await adapter.db.select(meta.entry);
    return data;
  }

  @override
  Future<void> push(SyncData meta, dynamic data) async {
    if (!adapter.tablesToSync.any((e) => e.table.tb == meta.entry.tb)) {
      return;
    }
    final schema = adapter._fieldSchemas[meta.entry.tb];
    if (schema != null) {
      if (!FieldDoc.isWire(data)) return;
      await adapter._applyFieldDoc(schema, meta.entry,
          FieldDoc.fromWire(Map<String, dynamic>.from(data as Map)));
      return;
    }
    final payload =
        data is Map ? (Map<String, dynamic>.from(data)..remove('id')) : data;
    // The initiator compares HLCs before pushing, but between its comparison
    // and this apply a concurrent sync or live push may have written a newer
    // version to this row. Apply only if the incoming HLC is strictly newer;
    // an equal HLC is the same write (a no-op that must not restamp the row),
    // an older one loses last-write-wins. The check and the writes share one
    // ID-based transaction, so they are atomic even while other pushes run
    // concurrently on the same connection; writeTransaction retries the
    // whole body when such a concurrent writer makes the store reject the
    // commit. (ID-based transactions, not raw BEGIN/COMMIT strings: those
    // bind to the session, and a second concurrent one on the same
    // connection fails the query.)
    await adapter.db.writeTransaction((txn) async {
      final currRow = await txn.select(adapter._getSyncRecord(meta.entry));
      if (currRow != null) {
        final curr = SyncData.fromDB(Map<String, dynamic>.from(currRow as Map));
        if (meta.hlc.compareTo(curr.hlc) <= 0) return;
      }
      if (data == null) {
        // Raw DELETE instead of the delete method: the record is not
        // guaranteed to exist, and deleting a missing record must not fail.
        await txn.query('DELETE FROM \$entry;', vars: {'entry': meta.entry});
      } else {
        await txn.query('UPSERT \$entry CONTENT \$data;',
            vars: {'entry': meta.entry, 'data': payload});
      }
      await txn.query('UPSERT \$meta CONTENT \$crdt;', vars: {
        'meta': adapter._getSyncRecord(meta.entry),
        'crdt': meta.toDB(),
      });
    });
  }

  @override
  Future<SyncRepoData> getSyncPointData() async {
    return SyncRepoData(
        version: version,
        entries: (await adapter.db
                .query('COUNT(SELECT * FROM type::table(\$table))', vars: {
          "table": adapter.crdtTableName,
        }))
            .first,
        tables: adapter.tablesToSync);
  }
}

class CrdtAdapter extends Adapter {
  /// The name of the table that stores the CRDT data.
  final String crdtTableName;

  /// Name of the migration table that should be used.
  final String migrationTableName;

  /// The tables that should be synced.
  final Set<SyncTable> tablesToSync;
  static const version = 3;

  late final Map<String, FieldCrdt> _fieldSchemas = {
    for (final t in tablesToSync)
      if (t.fields != null) t.table.tb: t.fields!,
  };

  /// Holds the per-field stamps of tables synced with a [FieldCrdt], one row
  /// per record, keyed like the CRDT table.
  String get fieldsTableName => '${crdtTableName}_fields';

  static bool _validIdentifier(String name) =>
      RegExp(r'^[a-zA-Z0-9_]+$').hasMatch(name);

  static void _checkIdentifier(String name, String what) {
    if (!_validIdentifier(name)) {
      throw ArgumentError.value(name, what,
          'must be a valid identifier (alphanumeric and underscore only)');
    }
  }

  CrdtAdapter({
    required super.db,
    required this.tablesToSync,
    this.crdtTableName = "crdt",
    this.migrationTableName = "_version",
  }) {
    if (crdtTableName.isEmpty) {
      throw ArgumentError.value(
          crdtTableName, 'crdtTableName', 'must not be empty');
    }
    if (migrationTableName.isEmpty) {
      throw ArgumentError.value(
          migrationTableName, 'migrationTableName', 'must not be empty');
    }
    if (tablesToSync.isEmpty) {
      throw ArgumentError.value(
          tablesToSync, 'tablesToSync', 'must not be empty');
    }
    _checkIdentifier(crdtTableName, 'crdtTableName');
    _checkIdentifier(migrationTableName, 'migrationTableName');
    for (final t in tablesToSync) {
      _checkIdentifier(t.table.tb, 'synced table name');
      t.fields?.validate();
    }
  }

  String? _nodeId;

  String get nodeId {
    final node = _nodeId;
    if (node == null) {
      throw StateError('nodeId accessed before init()');
    }
    return node;
  }

  Future<String> _ensureNodeId() async {
    final store = KeyValueStore(db, migrationTableName);
    const key = 'crdt_node';
    String? node;
    try {
      node = await store.get(key) as String?;
    } catch (_) {
      // Selecting from a table that does not exist yet errors instead of returning null. The set below creates it implicitly.
    }
    if (node == null) {
      node = const Uuid().v4();
      await store.set(key, node);
    }
    if (!Uuid.isValidUUID(fromString: node)) {
      throw StateError('Stored CRDT node id is not a valid UUID: $node');
    }
    return node;
  }

  @override
  Future<void> init() async {
    _nodeId = await _ensureNodeId();
    final migration = MigrationAdapter(
      db: db,
      version: version,
      migrationName: "crdt$crdtTableName",
      onMigrate: onMigrate,
      onCreate: onCreate,
      migrationTableName: migrationTableName,
    );
    await migration.init();
    await migration.dispose();
    await _initTableSync();
  }

  Future<void> onCreate(SurrealDB db) async {
    //This is a possible injection point but as far as I can tell its not possible to use the vars for a define statement
    await db.query("""
        DEFINE TABLE $crdtTableName SCHEMAFULL;
        DEFINE FIELD timestamp ON TABLE $crdtTableName TYPE datetime COMMENT 'The Timestamp of the HLC when the record was last modified';
        DEFINE FIELD count ON TABLE $crdtTableName TYPE int COMMENT 'The count of the HLC';
        DEFINE FIELD deleted ON TABLE $crdtTableName TYPE bool COMMENT 'If the record was deleted';
        DEFINE FIELD entry ON TABLE $crdtTableName TYPE record COMMENT 'The record that was modified';
        DEFINE FIELD node ON TABLE $crdtTableName TYPE string COMMENT 'The node id of the replica that last wrote the record';
        DEFINE FIELD heads ON TABLE $crdtTableName TYPE option<object> FLEXIBLE COMMENT 'Per node, the newest write this row has seen';
        """
        .trim());
  }

  Future<void> onMigrate(SurrealDB db, int from, int to) async {
    if (from < 2) {
      await db.query(
          'DEFINE FIELD IF NOT EXISTS node ON TABLE $crdtTableName TYPE string '
          'MIGRATE EXISTING ROWS AS v2_node_backfill USING "";');
      await db.query('UPDATE type::table(\$table) SET node = \$node;', vars: {
        "table": crdtTableName,
        "node": nodeId,
      });
    }
    if (from < 3) {
      await db.query('DEFINE FIELD IF NOT EXISTS heads ON TABLE $crdtTableName '
          'TYPE option<object> FLEXIBLE;');
    }
  }

  String get _eventScriptKey => 'crdt_events_$crdtTableName';

  Future<void> _initTableSync({bool force = false}) async {
    final script = _syncEventScript();
    final store = KeyValueStore(db, migrationTableName);
    if (!force) {
      try {
        if (await store.get(_eventScriptKey) == script) return;
      } catch (_) {
        // Missing migration table: nothing applied yet.
      }
    }
    await db.query(script);
    await store.set(_eventScriptKey, script);
  }

  Future<void> _forgetEventScript() async {
    try {
      await KeyValueStore(db, migrationTableName).delete(_eventScriptKey);
    } catch (_) {
      // Missing migration table: nothing to forget.
    }
  }

  String _syncEventScript() {
    final out = StringBuffer();
    if (_fieldSchemas.isNotEmpty) {
      out.writeln('DEFINE TABLE IF NOT EXISTS $fieldsTableName SCHEMALESS;');
    }
    for (final table in tablesToSync) {
      final schema = table.fields;
      if (schema != null) {
        final body = fieldEventBody(schema,
            crdtTable: crdtTableName,
            fieldsTable: fieldsTableName,
            nodeId: nodeId);
        out.writeln(
            'DEFINE EVENT OVERWRITE sync ON ${table.table.tb} THEN {\n$body};');
        continue;
      }
      final target = 'type::record("$crdtTableName",'
          '[record::tb(\$value.id),record::id(\$value.id)])';
      //TODO: This is a possible injection point but as far as I can tell its not possible to use the vars for a define statement 2.0
      out.writeln("""
          DEFINE EVENT OVERWRITE sync ON ${table.table.tb} THEN {
          // Writes that do not change the record (remote applies of data we
          // already hold, re-saves of unchanged state) must not restamp the
          // CRDT row: the new HLC would look like a fresh local change and
          // echo back and forth between replicas forever.
          IF \$before == \$after { RETURN NULL; };
          let \$entry = $target;
          let \$now = time::now();
          let \$deleted = \$event == "DELETE";
          let \$curr = SELECT * from ONLY \$entry;
          IF \$curr==null {
              UPSERT $target SET timestamp=\$now, count=0, deleted=\$deleted, entry=\$value.id, node='$nodeId';
              RETURN NULL;
          };
          IF \$now <= \$curr.timestamp {
              UPSERT $target SET timestamp=\$curr.timestamp, count=\$curr.count+1, deleted=\$deleted, entry=\$value.id, node='$nodeId';
              RETURN NULL;
          };
          UPSERT $target SET timestamp=\$now, count=0, deleted=\$deleted, entry=\$value.id, node='$nodeId';
          RETURN NULL;
          };
        """);
    }
    return out.toString();
  }

  Future<void>? _unstampedPause;
  int _unstampedUsers = 0;

  /// Runs [body] with change tracking off, so its writes keep the rows'
  /// existing timestamps. Meant for migrations, which rewrite every row and
  /// would otherwise make the last device to upgrade win everywhere. Other
  /// writes during [body] go untracked as well, so run it before anything
  /// else touches the database.
  Future<T> runUnstamped<T>(Future<T> Function() body) async {
    _unstampedUsers++;
    try {
      await (_unstampedPause ??= _removeSyncEvents());
      return await body();
    } finally {
      if (--_unstampedUsers == 0) {
        _unstampedPause = null;
        await _initTableSync(force: true);
      }
    }
  }

  Future<void> _removeSyncEvents() async {
    await _forgetEventScript();
    for (final table in tablesToSync) {
      await db.query('REMOVE EVENT IF EXISTS sync ON ${table.table.tb};');
    }
  }

  DBRecord _getFieldsRecord(DBRecord record) {
    return DBRecord(fieldsTableName, [record.tb, record.id]);
  }

  Future<FieldDoc?> _readFieldDoc(
      SurrealTransaction txn, DBRecord record) async {
    final crdtRow = await txn.select(_getSyncRecord(record));
    if (crdtRow == null) return null;
    final meta = SyncData.fromDB(Map<String, dynamic>.from(crdtRow as Map));
    final side = await txn.select(_getFieldsRecord(record));
    final row = meta.deleted ? null : await txn.select(record);
    final (stamps, marks) = FieldDoc.parseFields(side?['fields'] as Map?);
    return FieldDoc(
      row: row == null
          ? null
          : (Map<String, dynamic>.from(row as Map)..remove('id')),
      deleted: meta.deleted || row == null,
      hlc: meta.hlc,
      base: side?['base'] == null
          ? meta.hlc
          : FieldDoc.stampFromDB(side!['base']),
      stamps: stamps,
      marks: marks,
      heads: meta.heads ?? {meta.hlc.nodeId: meta.hlc},
    );
  }

  FieldCrdt _fieldSchema(DBRecord record) {
    final schema = _fieldSchemas[record.tb];
    if (schema == null) {
      throw ArgumentError.value(
          record, 'record', 'is not in a table synced with a FieldCrdt');
    }
    return schema;
  }

  static bool _sameElement(Object? a, Object? b) =>
      a == b || jsonValueEquals(a, b);

  Future<DateTime?> fieldChangedAt(DBRecord record, String path,
      {Object? element}) async {
    final schema = _fieldSchema(record);
    final doc = await db.writeTransaction((txn) => _readFieldDoc(txn, record));
    if (doc == null || doc.deleted) return null;
    final row = doc.row!;
    if (element == null) {
      final explicit = doc.stamps[path];
      if (explicit != null) return explicit.dateTime;
      final fallback = schema.lww[path];
      return jsonValueEquals(row[path] ?? fallback, fallback)
          ? null
          : doc.base.dateTime;
    }
    final mark = doc.marks[path]
        ?.where((mark) => _sameElement(mark.value, element))
        .lastOrNull;
    if (mark != null) return mark.stamp.dateTime;
    final present = ((row[path] as List?) ?? const [])
        .any((value) => _sameElement(value, element));
    return present ? doc.base.dateTime : null;
  }

  Future<void> backdateField(DBRecord record, String path, DateTime at,
      {Iterable<Object?>? elements}) async {
    _fieldSchema(record);
    await db.writeTransaction((txn) async {
      final doc = await _readFieldDoc(txn, record);
      if (doc == null || doc.deleted) return;
      final now = DateTime.now().toUtc();
      final stamp = Hlc(at.isAfter(now) ? now : at, 0, nodeId);
      final hlc = now.isAfter(doc.hlc.dateTime)
          ? Hlc(now, 0, nodeId)
          : Hlc(doc.hlc.dateTime, doc.hlc.counter + 1, nodeId);
      final stamps = {...doc.stamps};
      final marks = {...doc.marks};
      if (elements == null) {
        stamps[path] = stamp;
      } else {
        final row = ((doc.row![path] as List?) ?? const []);
        final old = doc.marks[path] ?? const <SetMark>[];
        marks[path] = [
          for (final mark in old)
            if (elements.any((e) => _sameElement(mark.value, e)))
              SetMark(mark.value, stamp, mark.present)
            else
              mark,
          // Elements present since the row's base carry no mark of their own.
          for (final element in elements)
            if (!old.any((mark) => _sameElement(mark.value, element)))
              SetMark(element, stamp,
                  row.any((value) => _sameElement(value, element))),
        ];
      }
      final heads = {...doc.heads, nodeId: hlc};
      final updated = FieldDoc(
        row: doc.row,
        deleted: false,
        hlc: hlc,
        base: doc.base,
        stamps: stamps,
        marks: marks,
        heads: heads,
      );
      await txn.query('UPSERT \$meta CONTENT \$crdt;', vars: {
        'meta': _getSyncRecord(record),
        'crdt': SyncData(hlc: hlc, deleted: false, entry: record, heads: heads)
            .toDB(),
      });
      await txn.query('UPSERT \$side CONTENT \$fields;', vars: {
        'side': _getFieldsRecord(record),
        'fields': updated.sidecarToDB(),
      });
    });
  }

  Future<void> _applyFieldDoc(
      FieldCrdt schema, DBRecord record, FieldDoc incoming) async {
    await db.writeTransaction((txn) async {
      final current = await _readFieldDoc(txn, record);
      final FieldDoc result;
      if (current == null) {
        result = incoming;
      } else {
        switch (compareHeads(incoming.heads, current.heads)) {
          case SyncOrder.older:
          case SyncOrder.same:
            return;
          case SyncOrder.newer:
            result = incoming;
          case SyncOrder.concurrent:
            result = mergeFieldDocs(schema, current, incoming);
        }
      }
      if (result.deleted) {
        await txn.query('DELETE FROM \$entry;', vars: {'entry': record});
      } else {
        await txn.query('UPSERT \$entry CONTENT \$data;',
            vars: {'entry': record, 'data': result.row});
      }
      await txn.query('UPSERT \$meta CONTENT \$crdt;', vars: {
        'meta': _getSyncRecord(record),
        'crdt': SyncData(
                hlc: result.hlc,
                deleted: result.deleted,
                entry: record,
                heads: result.heads)
            .toDB(),
      });
      await txn.query('UPSERT \$side CONTENT \$fields;', vars: {
        'side': _getFieldsRecord(record),
        'fields': result.sidecarToDB(),
      });
    });
  }

  Future<void> removeSyncTable(SyncTable table) async {
    final name = table.table.tb;
    _checkIdentifier(name, 'synced table name');
    await _forgetEventScript();
    await db.query('REMOVE EVENT IF EXISTS sync ON $name;');
  }

  DBRecord _getSyncRecord(DBRecord record) {
    return DBRecord(crdtTableName, [record.tb, record.id]);
  }

  Future<SyncData?> _getSyncData(DBRecord id) async {
    final entry = await db.select(
      _getSyncRecord(id),
    );
    if (entry != null && entry.isNotEmpty) {
      return SyncData.fromDB(entry);
    } else {
      return null;
    }
  }

  Future<void> sync(SyncRepo remote,
      {int chunkSize = 50,
      void Function(int progress, int total)? onProgress}) async {
    await syncRepo.sync(remote, chunkSize: chunkSize, onProgress: onProgress);
  }

  SyncRepo get syncRepo => CrdtAdapterRepo(adapter: this);

  final _changeController = StreamController<DBRecord>.broadcast();
  StreamSubscription<Notification>? _changeLiveSub;
  bool _changeLiveStarting = false;

  /// Live feed of local changes: yields the record id of every entry whose
  /// CRDT row changed, in write order. Backed by a LIVE SELECT on the CRDT
  /// table, established lazily on the first watch and shared by all
  /// listeners; it re-establishes itself with a fixed delay when the
  /// subscription ends or fails, and errors are forwarded on the stream.
  Stream<DBRecord> watchChanges() {
    _ensureChangeLive();
    return _changeController.stream;
  }

  void _ensureChangeLive() {
    if (_changeLiveSub != null || _changeLiveStarting) return;
    _changeLiveStarting = true;
    () async {
      try {
        final result = await db.query('LIVE SELECT * FROM $crdtTableName;');
        final id = result[0];
        final liveId =
            id is UuidValue ? id : UuidValue.fromString(id as String);
        _changeLiveSub = db.liveOf(liveId).listen((event) {
          final entry = _changeEntry(event);
          if (entry != null && !_changeController.isClosed) {
            _changeController.add(entry);
          }
        }, onError: (Object e, StackTrace s) {
          if (!_changeController.isClosed) _changeController.addError(e, s);
          _teardownChangeLive();
        }, onDone: _teardownChangeLive);
      } catch (e, s) {
        if (!_changeController.isClosed) _changeController.addError(e, s);
        _changeLiveStarting = false;
        _scheduleChangeLiveRetry();
      }
    }();
  }

  /// A dead live query must be replaced, or no further changes would be
  /// reported; retrying forever with a fixed delay keeps live consumers
  /// working across engine restarts without them knowing about it.
  void _teardownChangeLive() {
    _changeLiveSub?.cancel();
    _changeLiveSub = null;
    _changeLiveStarting = false;
    _scheduleChangeLiveRetry();
  }

  Timer? _changeLiveRetry;

  void _scheduleChangeLiveRetry() {
    if (_changeLiveRetry != null || _changeController.isClosed) return;
    _changeLiveRetry = Timer(const Duration(seconds: 5), () {
      _changeLiveRetry = null;
      _ensureChangeLive();
    });
  }

  static DBRecord? _changeEntry(Notification event) {
    if (event.action == Action.delete) {
      // CRDT rows are tombstoned (deleted = true), never removed, so a
      // delete notification can only come from table maintenance; the entry
      // id is not recoverable from it either.
      return null;
    }
    final result = event.result;
    if (result is Map) {
      final entry = result['entry'];
      if (entry is DBRecord) return entry;
    }
    return null;
  }

  @override
  Future<void> dispose() async {
    _changeController.close();
    _changeLiveRetry?.cancel();
    await _changeLiveSub?.cancel();
  }
}
