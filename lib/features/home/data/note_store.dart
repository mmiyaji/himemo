import '../domain/note_entry.dart';

/// Persistence boundary used by `NotesController`.
///
/// The encrypted note history backs both iCloud and device-only storage.
abstract interface class NoteStore {
  /// Counts unreadable notes without exposing their contents.
  int unreadableNoteCount(Iterable<String> visibleVaultIds);

  /// Returns every note the store can currently decrypt.
  Future<List<NoteEntry>> load({required List<NoteEntry> fallbackNotes});

  /// Replaces the stored set with [notes].
  ///
  /// When [preserveOmittedPrivateNotes] is true, private notes missing from
  /// [notes] are kept (they are usually omitted because they are locked).
  Future<List<NoteEntry>> save(
    List<NoteEntry> notes, {
    bool preserveOmittedPrivateNotes = false,
  });

  Future<NoteEntry> saveOne(NoteEntry note);

  /// Saves an editor's changes only if the version returned as [base] is
  /// still current, including after a background reload or profile move.
  Future<NoteEntry> saveEdited(NoteEntry note, {required NoteEntry base});

  Future<void> deleteById(String noteId);

  /// Removes the local copy of one vault. It does not delete synced data.
  Future<void> deleteByVaultId(String vaultId);

  Future<int> storagePayloadSizeBytes();
}
