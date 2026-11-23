import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:himemo/features/home/domain/note_entry.dart';
import 'package:himemo/features/home/presentation/home_page.dart';
import 'package:himemo/features/home/presentation/home_providers.dart';
import 'package:himemo/features/sync/presentation/sync_v2_workspace.dart';
import 'package:himemo/l10n/app_strings.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/sync_v2_workspace_fixture.dart';

class _CaptureSave extends NotesController {
  NoteEntry? saved;
  NoteEntry? original;
  @override
  List<NoteEntry> build() => [];
  @override
  Future<void> upsert(NoteEntry note, {NoteEntry? editingBase}) async {
    saved = note;
    original = editingBase;
  }

  @override
  Future<void> cleanupCommittedAttachmentDrafts(NoteEntry draft) async {}
}

Future<
  ({
    ProviderContainer container,
    SyncV2WorkspaceController workspace,
    _CaptureSave notes,
  })
>
_openHarness(WidgetTester tester, {NoteEntry? editing}) async {
  SharedPreferences.setMockInitialValues({});
  final workspace = (await tester.runAsync(() => createSyncV2TestWorkspace()))!;
  final notes = _CaptureSave();
  final container = ProviderContainer(
    overrides: [
      syncV2WorkspaceProvider.overrideWithValue(workspace),
      notesControllerProvider.overrideWith(() => notes),
    ],
  );
  addTearDown(() {
    container.dispose();
    workspace.dispose();
  });
  await container
      .read(lastNoteEditorSettingsControllerProvider.notifier)
      .remember(mode: NoteEditorMode.quick, vaultId: 'everyday');
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: const [AppStrings.delegate],
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => TextButton(
              onPressed: () => showNoteEditorSheet(context, ref, note: editing),
              child: const Text('Compose'),
            ),
          ),
        ),
      ),
    ),
  );
  return (container: container, workspace: workspace, notes: notes);
}

Future<void> _openEditor(WidgetTester tester) async {
  await tester.tap(find.text('Compose'));
  await _finishTransition(tester);
  final input = find.byKey(const Key('note-content-input'));
  for (var i = 0; i < 50 && input.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(input, findsOneWidget);
}

Future<void> _finishTransition(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump();
}

void main() {
  testWidgets(
    'an open private draft hides text and save until its profile reopens',
    (tester) async {
      final harness = await _openHarness(tester);
      await tester.runAsync(
        () => harness.workspace.createProfile('Private', '5678'),
      );
      final vaultId = harness.workspace.selectedProfileId!;
      final session = harness.container.read(
        unlockedPrivateProfileVaultIdProvider.notifier,
      );
      session.unlock(vaultId);
      await _openEditor(tester);
      final input = find.byKey(const Key('note-content-input'));
      await tester.enterText(input, 'Text for private profile only');
      showDialog<void>(
        context: tester.element(input),
        builder: (_) =>
            const AlertDialog(content: Text('Private editor dialog')),
      );
      await _finishTransition(tester);
      session.lock();
      await _finishTransition(tester);
      expect(find.text('Text for private profile only'), findsNothing);
      expect(find.text('Private editor dialog'), findsNothing);
      expect(find.byKey(const Key('save-note-button')), findsNothing);
      expect(
        find.byKey(const Key('unlock-locked-note-editor')),
        findsOneWidget,
      );
      expect(harness.notes.saved, isNull);

      await tester.runAsync(() => harness.workspace.unlockPrivate('5678'));
      session.unlock(vaultId);
      await _finishTransition(tester);
      expect(find.text('Text for private profile only'), findsOneWidget);
      await tester.tap(find.byKey(const Key('save-note-button')));
      await _finishTransition(tester);
      expect(harness.notes.saved?.vaultId, vaultId);
      expect(harness.notes.saved?.title, 'Text for private profile only');
    },
  );

  testWidgets(
    'closing or saving a normal note preserves a locked legacy private draft',
    (tester) async {
      final harness = await _openHarness(tester);
      await tester.runAsync(
        () => harness.workspace.createProfile('Private', '5678'),
      );
      final vaultId = harness.workspace.selectedProfileId!;
      final drafts = harness.container.read(noteEditorDraftStoreProvider);
      final prefs = await SharedPreferences.getInstance();
      const legacyKey = 'notes.editor_draft.v2';
      final key = drafts.newRecordKey();
      await tester.runAsync(
        () => drafts.save(
          key,
          NoteEditorDraftSnapshot(
            createdAt: DateTime.utc(2026),
            isPinned: false,
            editorMode: NoteEditorMode.quick,
            vaultId: vaultId,
            tags: const [],
            quickContent: 'A saved private draft',
            quickAttachments: const [],
            richBlocks: const [],
          ),
        ),
      );
      final envelope = prefs.getString(key)!;
      await prefs.setString(legacyKey, envelope);
      await prefs.remove(key);
      harness.workspace.lockPrivate();

      await _openEditor(tester);
      final input = find.byKey(const Key('note-content-input'));
      expect(find.text('A saved private draft'), findsNothing);
      Navigator.of(tester.element(input)).pop();
      await _finishTransition(tester);
      expect(prefs.getString(legacyKey), envelope);
      await _openEditor(tester);
      await tester.enterText(input, 'A normal note');
      await tester.pump(const Duration(milliseconds: 450));
      await tester.tap(find.byKey(const Key('save-note-button')));
      await _finishTransition(tester);
      expect(harness.notes.saved?.vaultId, 'everyday');
      expect(prefs.getString(legacyKey), envelope);
      await tester.runAsync(() => harness.workspace.unlockPrivate('5678'));
      final restored = await tester.runAsync(() => drafts.load(vaultId));
      expect(restored?.snapshot.quickContent, 'A saved private draft');
    },
  );

  test('moving one draft to a vault preserves its existing draft', () async {
    SharedPreferences.setMockInitialValues({});
    final workspace = await createSyncV2TestWorkspace();
    addTearDown(workspace.dispose);
    await workspace.createProfile('Private', '5678');
    final privateId = workspace.selectedProfileId!;
    final container = ProviderContainer(
      overrides: [syncV2WorkspaceProvider.overrideWithValue(workspace)],
    );
    addTearDown(container.dispose);
    final drafts = container.read(noteEditorDraftStoreProvider);
    NoteEditorDraftSnapshot snapshot(String vaultId, String text) =>
        NoteEditorDraftSnapshot(
          createdAt: DateTime.utc(2026),
          isPinned: false,
          editorMode: NoteEditorMode.quick,
          vaultId: vaultId,
          tags: const [],
          quickContent: text,
          quickAttachments: const [],
          richBlocks: const [],
        );
    final originalKey = drafts.newRecordKey();
    final movingKey = drafts.newRecordKey();
    await drafts.save(
      originalKey,
      snapshot(privateId, 'Original private draft'),
    );
    await drafts.save(movingKey, snapshot('everyday', 'Moving draft'));
    await drafts.save(movingKey, snapshot(privateId, 'Moving draft'));
    expect(await drafts.load('everyday'), isNull);
    final first = (await drafts.load(privateId))!;
    expect(first.snapshot.quickContent, 'Moving draft');
    await drafts.clear(first.storageKey);
    expect(
      (await drafts.load(privateId))?.snapshot.quickContent,
      'Original private draft',
    );
  });

  testWidgets('editing the text of an archived note keeps its archive date', (
    tester,
  ) async {
    final archivedAt = DateTime.utc(2026, 9);
    final note = NoteEntry(
      id: 'archived',
      vaultId: 'everyday',
      title: 'Old title',
      body: 'Old body',
      createdAt: DateTime.utc(2026),
      archivedAt: archivedAt,
      editorMode: NoteEditorMode.quick,
    );
    final harness = await _openHarness(tester, editing: note);
    await _openEditor(tester);
    await tester.enterText(
      find.byKey(const Key('note-content-input')),
      'New title',
    );
    await tester.tap(find.byKey(const Key('save-note-button')));
    await _finishTransition(tester);
    expect(harness.notes.saved?.title, 'New title');
    expect(harness.notes.saved?.archivedAt, archivedAt);
    expect(harness.notes.original, same(note));
  });
}
