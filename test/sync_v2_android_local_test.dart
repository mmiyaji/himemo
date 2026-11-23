import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:himemo/app/app_flavor.dart';
import 'package:himemo/features/home/domain/note_entry.dart';
import 'package:himemo/features/home/presentation/home_providers.dart';
import 'package:himemo/features/security/data/secure_key_value_store.dart';
import 'package:himemo/features/security/data/sync_v2_device_admin_store.dart';
import 'package:himemo/features/sync/data/sync_v2_device_local_registration.dart';
import 'package:himemo/features/sync/data/sync_v2_enrollment_store.dart';
import 'package:himemo/features/sync/data/sync_v2_generation_registration.dart';
import 'package:himemo/features/sync/presentation/sync_v2_device_security_settings.dart';
import 'package:himemo/features/sync/presentation/sync_v2_note_store_provider.dart';
import 'package:himemo/features/sync/presentation/sync_v2_workspace.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Android settings explain device storage before initialization',
    (tester) async {
      await tester.pumpWidget(
        const ProviderScope(
          child: MaterialApp(
            home: Scaffold(body: SyncV2DeviceSecuritySettings()),
          ),
        ),
      );
      expect(
        find.textContaining('Notes are encrypted on this device'),
        findsOneWidget,
      );
      expect(find.textContaining('set up iCloud sync'), findsNothing);
      expect(find.text('Sync now'), findsNothing);
      expect(find.text('Show pairing QR'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    skip: kIsWeb,
  );

  test(
    'default Android backend can create, reopen and edit encrypted local notes',
    () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      configureFlavor(AppFlavor.production);
      SharedPreferences.setMockInitialValues({});
      final store = MemorySecureKeyValueStore();
      final directory = await Directory.systemTemp.createTemp(
        'himemo-android-local-',
      );
      addTearDown(() => directory.delete(recursive: true));
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      const cloud = MethodChannel('org.ruhenheim.himemo/cloudkit');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final cloudCalls = <String>[];
      messenger.setMockMethodCallHandler(paths, (_) async => directory.path);
      messenger.setMockMethodCallHandler(cloud, (call) async {
        cloudCalls.add(call.method);
        throw StateError('Device-only mode contacted iCloud');
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(cloud, null);
        messenger.setMockMethodCallHandler(paths, null);
      });

      Future<ProviderContainer> open() async {
        final container = ProviderContainer(
          overrides: [
            ...noteBackendOverrides(),
            secureKeyValueStoreProvider.overrideWithValue(store),
          ],
        );
        await container.read(syncV2WorkspaceInitializationProvider);
        final workspace = container.read(syncV2WorkspaceProvider);
        expect(workspace.error, isNull);
        expect(workspace.isDeviceLocal, isTrue);
        expect(workspace.registered, isTrue);
        expect(workspace.adminUnlocked, isFalse);
        expect(workspace.profiles.single.isNormal, isTrue);
        return container;
      }

      Future<void> close(ProviderContainer container) async {
        final workspace = container.read(syncV2WorkspaceProvider);
        await container
            .read(notesControllerProvider.notifier)
            .reloadFromStorage();
        container.dispose();
        await workspace.inbox.close();
      }

      final first = await open();
      final original = NoteEntry(
        id: 'local-memo',
        vaultId: 'everyday',
        title: 'First version',
        body: 'One',
        createdAt: DateTime.utc(2026, 11, 23),
      );
      await first.read(notesControllerProvider.notifier).upsert(original);
      final generation = first.read(syncV2WorkspaceProvider).generationId!;
      await close(first);

      final second = await open();
      final workspace = second.read(syncV2WorkspaceProvider);
      expect(workspace.generationId, generation);
      final controller = second.read(notesControllerProvider.notifier);
      await controller.reloadFromStorage();
      final restored = second.read(notesControllerProvider).single;
      expect(restored.title, original.title);
      await controller.upsert(restored.copyWith(body: 'Two'));
      await workspace.syncNow();
      expect(workspace.lastSyncCompletedAt, isNull);
      await expectLater(
        workspace.deviceTransfer(includeAdministrator: false),
        throwsA(isA<SyncV2WorkspaceException>()),
      );
      expect(
        await workspace.inbox.readOutbox(generationId: generation, limit: 10),
        isEmpty,
      );
      await close(second);

      final third = await open();
      await third.read(notesControllerProvider.notifier).reloadFromStorage();
      expect(third.read(notesControllerProvider).single.body, 'Two');
      expect(
        await SyncV2EnrollmentStore(store)
            .readForAccount(SyncV2DeviceLocalRegistration.account),
        isNull,
      );
      expect(cloudCalls, isEmpty);
      await close(third);
    },
    skip: kIsWeb || noteBackend != 'v2',
  );

  test('interrupted device-only setup resumes the same generation and administrator key', () async {
    final store = _InterruptedRegistrationStore();
    final local = SyncV2DeviceLocalRegistration(store);
    final enrollments = SyncV2EnrollmentStore.deviceLocal(store);
    final admins = SyncV2DeviceAdminStore(store);
    await expectLater(
      local.open(enrollments, admins),
      throwsA(isA<SyncV2RegistrationFailure>()),
    );
    final pending = (await enrollments.readPendingRegistration())!;
    final generation = pending.generationId;
    pending.syncKey.destroy();

    final reopened = await local.open(enrollments, admins);
    addTearDown(reopened.destroy);
    expect(reopened.access.generationId, generation);
    expect(await enrollments.readPendingRegistration(), isNull);
    final adminKey = (await admins.read(
      accountId: SyncV2DeviceLocalRegistration.account,
      generationId: generation,
    ))!;
    addTearDown(adminKey.destroy);
    await SyncV2GenerationRegistration(local, enrollments).verifyAdminKey(
      accountId: SyncV2DeviceLocalRegistration.account,
      adminKey: adminKey,
    );
  });
}

class _InterruptedRegistrationStore extends MemorySecureKeyValueStore {
  bool interrupt = true;

  @override
  Future<void> write(String key, String value) async {
    if (interrupt && key == 'security.sync_v2.device_local.registration.v1') {
      interrupt = false;
      throw StateError('Interrupted proof write');
    }
    await super.write(key, value);
  }
}
