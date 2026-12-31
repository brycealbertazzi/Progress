// Runs the real services and app against the local Firebase emulators.
// See firebase/tests/run_app_test.sh. Uses a demo project id, which can never
// reach the live project.
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:progress/config/firebase_options.dart';
import 'package:progress/main.dart';
import 'package:progress/models/exercise_type.dart';
import 'package:progress/models/workout_log.dart';
import 'package:progress/services/auth_service.dart';
import 'package:progress/services/database_service.dart';

const _quick = Duration(seconds: 3);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late final service = DatabaseService.instance; // needs Firebase running
  var n = 0;

  Future<String> signUp() async {
    final cred = await FirebaseAuth.instance.createUserWithEmailAndPassword(
      email: 'u${DateTime.now().microsecondsSinceEpoch}_${n++}@example.com',
      password: 'password',
    );
    return cred.user!.uid;
  }

  Future<Map<String, dynamic>?> serverExercise(String uid, String id) async {
    await FirebaseFirestore.instance.waitForPendingWrites();
    final doc = await FirebaseFirestore.instance
        .doc('users/$uid/exercises/$id')
        .get(const GetOptions(source: Source.server));
    return doc.data();
  }

  setUpAll(() async {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform
          .copyWith(projectId: 'demo-progress'),
    );
    await FirebaseAuth.instance.useAuthEmulator('127.0.0.1', 9099);
    FirebaseFirestore.instance.useFirestoreEmulator('127.0.0.1', 8080);
    FirebaseFunctions.instanceFor(region: 'us-west2')
        .useFunctionsEmulator('127.0.0.1', 5001);
    await AuthService.instance.initialize();
  });

  tearDown(() async {
    await FirebaseFirestore.instance.enableNetwork();
    await FirebaseAuth.instance.signOut();
  });

  testWidgets('a new account loads empty', (_) async {
    await signUp();
    final data = await service.loadData();
    expect(data.exercises, isEmpty);
    expect(data.groups, isEmpty);
  });

  testWidgets('exercises and logs round-trip', (_) async {
    final uid = await signUp();
    final second = await service.createExercise('Plank', ExerciseType.timeBased, true, 1);
    final first = await service.createExercise('Bench', ExerciseType.repBased, false, 0);

    final late = await service.addLog(
        first.id, WorkoutLog(date: DateTime(2026, 2, 10), weight: 102.5, totalReps: 8));
    await service.addLog(
        first.id, WorkoutLog(date: DateTime(2026, 2, 9), weight: 100, totalReps: 10));
    await service.addLog(
        first.id, WorkoutLog(date: DateTime(2026, 2, 10), weight: 105, totalReps: 5));
    await service.addLog(second.id,
        WorkoutLog(date: DateTime(2026, 2, 9), totalTime: 90, isHoursUsed: true));

    var ex = (await service.loadData()).exercises;
    expect(ex.map((e) => e.name), ['Bench', 'Plank']);
    // By date, then by when they were added.
    expect(ex[0].logs.map((l) => l.weight), [100, 102.5, 105]);
    expect(ex[0].logs[0].date, DateTime(2026, 2, 9));
    expect(ex[1].exerciseType, ExerciseType.timeBased);
    expect(ex[1].isBodyweightOnly, true);
    expect(ex[1].logs.single.totalTime, 90);
    expect(ex[1].logs.single.isHoursUsed, true);

    final before = (await serverExercise(uid, first.id))!['logs'][late.id]['created_at'];
    await service.updateLog(WorkoutLog(
        id: late.id, date: DateTime(2026, 2, 10), weight: 110, totalReps: 3));
    await service.updateExercise(first.id, name: 'Bench Press', isBodyweightOnly: true);
    await service.reorderExercise(first.id, 5);
    final saved = (await serverExercise(uid, first.id))!;
    expect(saved['name'], 'Bench Press');
    expect(saved['is_bodyweight_only'], true);
    expect(saved['order_index'], 5);
    expect(saved['logs'][late.id]['weight'], 110);
    expect(saved['logs'][late.id]['created_at'], before);

    await service.deleteLog(late.id!);
    ex = (await service.loadData()).exercises;
    expect(ex.map((e) => e.name), ['Plank', 'Bench Press']);
    expect(ex[1].logs.map((l) => l.weight), [100, 105]);

    await service.deleteExercise(first.id);
    expect(await serverExercise(uid, first.id), isNull);
  });

  testWidgets('deleting a group removes subgroups and keeps exercises', (_) async {
    await signUp();
    final push = await service.createGroup('Push', orderIndex: 0);
    final chest = await service.createGroup('Chest', parentGroupId: push.id, orderIndex: 0);
    final legs = await service.createGroup('Legs', orderIndex: 1);
    final fly = await service.createExercise('Fly', ExerciseType.repBased, false, 0, groupId: chest.id);
    final squat = await service.createExercise('Squat', ExerciseType.repBased, false, 1);
    await service.moveExerciseToGroup(squat.id, legs.id, 0);
    await service.renameGroup(legs.id, 'Leg day');
    await service.loadData();

    await service.deleteGroup(push.id);
    final data = await service.loadData();
    expect(data.groups.map((g) => g.name), ['Leg day']);
    final byId = {for (final e in data.exercises) e.id: e};
    expect(byId[fly.id]!.groupId, isNull);
    expect(byId[squat.id]!.groupId, legs.id);
  });

  testWidgets('saving works offline and syncs afterwards', (_) async {
    final uid = await signUp();
    final ex = await service.createExercise('Row', ExerciseType.repBased, false, 0);
    await FirebaseFirestore.instance.waitForPendingWrites();
    await service.loadData();
    await FirebaseFirestore.instance.disableNetwork();

    final log = await service
        .addLog(ex.id, WorkoutLog(date: DateTime(2026, 3, 1), weight: 60, totalReps: 12))
        .timeout(_quick);
    final offline = await service.loadData().timeout(_quick);
    expect(offline.exercises.single.logs.single.weight, 60);

    await FirebaseFirestore.instance.enableNetwork();
    expect((await serverExercise(uid, ex.id))!['logs'][log.id]['weight'], 60);
  });

  testWidgets('offline with nothing cached is an error, not an empty account', (_) async {
    await signUp();
    await FirebaseFirestore.instance.disableNetwork();
    await expectLater(service.loadData().timeout(_quick), throwsA(predicate((e) => '$e'.contains('No internet connection'))));
  });

  testWidgets('app: sign in, see data, delete account', (tester) async {
    Future<void> waitFor(Finder f) async {
      for (var i = 0; i < 100 && f.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(f, findsWidgets);
      // Let the route or menu animation finish. pumpAndSettle would hang on spinners.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await tester.pumpWidget(const ProgressApp());
    await waitFor(find.textContaining('Google'));

    await signUp();
    await waitFor(find.byType(PopupMenuButton<String>));
    await service.createExercise('Deadlift', ExerciseType.repBased, false, 0);
    await FirebaseFirestore.instance.waitForPendingWrites();

    // Rebuild from scratch, as on a relaunch with a saved session.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(const ProgressApp());
    await waitFor(find.text('Deadlift'));

    await tester.tap(find.byType(PopupMenuButton<String>));
    await waitFor(find.text('Delete Account'));
    await tester.tap(find.text('Delete Account'));
    await waitFor(find.text('Delete Everything'));
    await tester.tap(find.text('Delete Everything'));
    await waitFor(find.textContaining('Google'));
    expect(FirebaseAuth.instance.currentUser, isNull);
  });
}
