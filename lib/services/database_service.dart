import 'dart:async';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import '../models/exercise.dart';
import '../models/exercise_group.dart';
import '../models/exercise_type.dart';
import '../models/workout_log.dart';

typedef _Json = Map<String, dynamic>;

/// Firestore layout:
///   users/{uid}/groups/{groupId}
///   users/{uid}/exercises/{exerciseId}, with workout logs in a `logs` map keyed
///   by log id. Embedding them keeps a full load to one read per exercise.
///
/// Writes apply to the on-device cache at once and sync in the background, so
/// saving works offline. A Firestore write's future only completes once the
/// server confirms it, so these methods must not await it.
class DatabaseService {
  static final DatabaseService instance = DatabaseService._();
  DatabaseService._();

  final _db = FirebaseFirestore.instance;

  /// The screens refer to a log by its id alone, but it lives in its exercise.
  final _exerciseIdByLogId = <String, String>{};

  DocumentReference<_Json> get _user =>
      _db.collection('users').doc(FirebaseAuth.instance.currentUser!.uid);
  CollectionReference<_Json> get _exercises => _user.collection('exercises');
  CollectionReference<_Json> get _groups => _user.collection('groups');

  void _sync(Future<void> write) {
    unawaited(write.catchError((Object e, StackTrace st) {
      debugPrint('[Database] write rejected: $e\n$st');
    }));
  }

  Future<({List<Exercise> exercises, List<ExerciseGroup> groups})> loadData() async {
    final (exerciseDocs, groupDocs) = await (
      _exercises.orderBy('order_index').get(),
      _groups.orderBy('order_index').get(),
    ).wait;

    // Offline with nothing cached looks the same as an empty account. Report it
    // rather than showing the user that their workouts are gone.
    if (exerciseDocs.docs.isEmpty &&
        groupDocs.docs.isEmpty &&
        exerciseDocs.metadata.isFromCache) {
      throw Exception('No internet connection');
    }

    final groups = groupDocs.docs
        .map((d) => ExerciseGroup.fromJson({...d.data(), 'id': d.id}))
        .toList();
    final exercises = exerciseDocs.docs
        .map((d) =>
            Exercise.fromJson({...d.data(), 'id': d.id}, _logsFrom(d)))
        .toList();

    // Firestore has no foreign keys, so a group deleted on another device can
    // leave a dangling reference. Show those items at the top level instead of
    // letting them disappear.
    final groupIds = groups.map((g) => g.id).toSet();
    for (final e in exercises) {
      if (!groupIds.contains(e.groupId)) e.groupId = null;
    }
    for (final g in groups) {
      if (!groupIds.contains(g.parentGroupId)) g.parentGroupId = null;
    }

    return (exercises: exercises, groups: groups);
  }

  List<WorkoutLog> _logsFrom(QueryDocumentSnapshot<_Json> exercise) {
    final logs = (exercise.data()['logs'] as _Json? ?? const {})
        .entries
        .map((e) => (id: e.key, json: e.value as _Json))
        .toList()
      ..sort((a, b) {
        final byDate =
            (a.json['date'] as String).compareTo(b.json['date'] as String);
        return byDate != 0 ? byDate : _createdAt(a.json).compareTo(_createdAt(b.json));
      });
    for (final log in logs) {
      _exerciseIdByLogId[log.id] = exercise.id;
    }
    return logs
        .map((l) => WorkoutLog.fromJson({...l.json, 'id': l.id}))
        .toList();
  }

  static Timestamp _createdAt(_Json json) =>
      json['created_at'] as Timestamp? ?? Timestamp(0, 0);

  // Keep for backward compatibility — screens that only need exercises
  Future<List<Exercise>> loadExercises() async {
    final data = await loadData();
    return data.exercises;
  }

  Future<Exercise> createExercise(
    String name,
    ExerciseType type,
    bool isBodyweightOnly,
    int orderIndex, {
    String? groupId,
  }) async {
    final doc = _exercises.doc();
    final data = {
      'name': name,
      'exercise_type': type == ExerciseType.timeBased ? 'timeBased' : 'repBased',
      'is_bodyweight_only': isBodyweightOnly,
      'order_index': orderIndex,
      'group_id': groupId,
      'created_at': Timestamp.now(),
      'logs': <String, dynamic>{},
    };
    _sync(doc.set(data));
    return Exercise.fromJson({...data, 'id': doc.id}, []);
  }

  Future<void> updateExercise(
      String id, {required String name, required bool isBodyweightOnly}) async {
    _sync(_exercises.doc(id).update({
      'name': name,
      'is_bodyweight_only': isBodyweightOnly,
    }));
  }

  Future<void> reorderExercise(String id, int orderIndex) async {
    _sync(_exercises.doc(id).update({'order_index': orderIndex}));
  }

  Future<void> moveExerciseToGroup(
      String exerciseId, String? groupId, int orderIndex) async {
    _sync(_exercises.doc(exerciseId).update({
      'group_id': groupId,
      'order_index': orderIndex,
    }));
  }

  Future<ExerciseGroup> createGroup(
    String name, {
    String? parentGroupId,
    required int orderIndex,
  }) async {
    final doc = _groups.doc();
    final data = {
      'name': name,
      'parent_group_id': parentGroupId,
      'order_index': orderIndex,
    };
    _sync(doc.set(data));
    return ExerciseGroup.fromJson({...data, 'id': doc.id});
  }

  Future<void> renameGroup(String id, String name) async {
    _sync(_groups.doc(id).update({'name': name}));
  }

  /// Deletes the group and its subgroups. Their exercises are kept, ungrouped.
  Future<void> deleteGroup(String id) async {
    // loadData has already cached everything, so this works offline too.
    const cached = GetOptions(source: Source.cache);
    final (groupDocs, exerciseDocs) =
        await (_groups.get(cached), _exercises.get(cached)).wait;

    final doomed = {id};
    var before = 0;
    while (doomed.length != before) {
      before = doomed.length;
      doomed.addAll(groupDocs.docs
          .where((g) => doomed.contains(g.data()['parent_group_id']))
          .map((g) => g.id));
    }

    final batch = _db.batch();
    for (final groupId in doomed) {
      batch.delete(_groups.doc(groupId));
    }
    for (final e in exerciseDocs.docs) {
      if (doomed.contains(e.data()['group_id'])) {
        batch.update(e.reference, {'group_id': null});
      }
    }
    _sync(batch.commit());
  }

  Future<void> reorderGroup(String id, int orderIndex) async {
    _sync(_groups.doc(id).update({'order_index': orderIndex}));
  }

  Future<void> moveGroupToParent(
      String groupId, String? parentGroupId, int orderIndex) async {
    _sync(_groups.doc(groupId).update({
      'parent_group_id': parentGroupId,
      'order_index': orderIndex,
    }));
  }

  Future<WorkoutLog> addLog(String exerciseId, WorkoutLog log) async {
    final logId = _exercises.doc().id;
    _exerciseIdByLogId[logId] = exerciseId;
    _sync(_exercises.doc(exerciseId).update({
      FieldPath(['logs', logId]): {
        ...log.toJson(),
        'created_at': Timestamp.now(),
      },
    }));
    return log.copyWith(id: logId);
  }

  Future<void> updateLog(WorkoutLog log) async {
    // Field by field, so created_at is left alone.
    _sync(_exerciseOf(log.id!).update({
      for (final MapEntry(:key, :value) in log.toJson().entries)
        FieldPath(['logs', log.id!, key]): value,
    }));
  }

  Future<void> deleteExercise(String id) async {
    _sync(_exercises.doc(id).delete());
  }

  Future<void> deleteLog(String id) async {
    _sync(_exerciseOf(id).update({
      FieldPath(['logs', id]): FieldValue.delete(),
    }));
  }

  DocumentReference<_Json> _exerciseOf(String logId) {
    final exerciseId = _exerciseIdByLogId[logId];
    if (exerciseId == null) throw StateError('Unknown workout log $logId');
    return _exercises.doc(exerciseId);
  }
}
