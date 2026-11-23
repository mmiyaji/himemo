import 'package:cryptography/cryptography.dart';

import '../../security/data/encryption_service.dart';
import '../../security/data/secure_key_value_store.dart';
import '../../security/data/storage_serial_executor.dart';
import '../../security/data/sync_v2_device_admin_store.dart';
import 'sync_v2_enrollment_store.dart';
import 'sync_v2_generation_registration.dart';

/// Device-only registration authority for the Android encrypted note store.
class SyncV2DeviceLocalRegistration
    implements SyncV2GenerationRegistrationTransport {
  SyncV2DeviceLocalRegistration(this._store);

  final SecureKeyValueStore _store;
  static const account = 'android-device-local';
  static const _proofKey = 'security.sync_v2.device_local.registration.v1';

  @override
  Future<String> readCurrentAccountId() async => account;

  @override
  Future<String?> readRegistration() => _store.read(_proofKey);

  @override
  Future<void> prepareGeneration(String generationId) async {}

  @override
  Future<void> publishRegistration(String encryptedProof) async {
    final previous = await readRegistration();
    if (previous == encryptedProof) return;
    if (previous != null) throw const SyncV2RegistrationConflict();
    await _store.write(_proofKey, encryptedProof);
  }

  Future<SyncV2RegisteredNormalProfile> open(
    SyncV2EnrollmentStore enrollments,
    SyncV2DeviceAdminStore deviceAdminStore,
  ) => StorageSerialExecutor.run(_store, _proofKey, () async {
    final registration = SyncV2GenerationRegistration(this, enrollments);
    final pending = await enrollments.readPendingRegistration();
    if (pending != null) {
      pending.syncKey.destroy();
      return registration.resumePending();
    }
    final enrollment = await enrollments.readForAccount(account);
    if (enrollment != null) {
      enrollment.syncKey.destroy();
      return registration.restoreEnrolled(accountId: account);
    }
    if (await readRegistration() != null) {
      throw StateError('Device-local enrollment is missing');
    }

    final adminKey = SecretKey(EncryptionService().generateKeyBytes());
    SyncV2PreparedRegistration? prepared;
    try {
      prepared = await registration.prepare(
        accountId: account,
        adminKey: adminKey,
      );
      // Store the administrator credential before committing the generation.
      // Opening ordinary notes installs only the normal profile access.
      await deviceAdminStore.save(
        accountId: account,
        generationId: prepared.generationId,
        adminKey: adminKey,
      );
      return await registration.publishPrepared(prepared);
    } finally {
      prepared?.destroy();
      adminKey.destroy();
    }
  });
}
