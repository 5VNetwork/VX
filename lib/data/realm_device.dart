// Copyright (C) 2026 5V Network LLC <5vnetwork@proton.me>
//
// This program is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program.  If not, see <https://www.gnu.org/licenses/>.

import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:vx/main.dart' hide App;
import 'package:vx/pref_helper.dart';
import 'package:vx/utils/realm.dart';
import 'package:vx/utils/realm_url_crypto.dart';

class RealmPeerDevice {
  const RealmPeerDevice({
    required this.deviceId,
    required this.name,
    required this.realmUrl,
  });

  final String deviceId;
  final String name;

  /// Encrypted blob from cloud, or plaintext for legacy entries.
  final String realmUrl;

  bool get isEncrypted => isEncryptedRealmUrl(realmUrl);

  String get realmAddr => realmUrl;
}

class FileTransferPeerDevice {
  const FileTransferPeerDevice({
    required this.deviceId,
    required this.name,
    required this.fileTransferUrl,
  });

  final String deviceId;
  final String name;

  /// hysteria2+realm share URL, or an encrypted blob for legacy entries.
  final String fileTransferUrl;

  bool get isEncrypted => isEncryptedRealmUrl(fileTransferUrl);
}

class RealmDeviceService {
  RealmDeviceService({required this.deviceId, required this.prefHelper});

  final String deviceId;
  final SharedPreferences prefHelper;

  Future<void> updateRealmDeviceInfo({
    required String name,
    required String realmUrl,
    String cloudEncryptionPassword = '',
  }) async {
    prefHelper.setRealmDeviceName(name);
    prefHelper.setRealmDeviceRealmUrl(realmUrl);

    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      throw StateError('Not signed in');
    }

    final urlForCloud = cloudEncryptionPassword.isNotEmpty
        ? encryptRealmUrl(realmUrl, cloudEncryptionPassword)
        : realmUrl;

    await _upsertDeviceRow(
      userId: userId,
      columns: {'name': name, 'realm_url': urlForCloud},
      functionBody: {'name': name, 'realmUrl': urlForCloud},
    );
  }

  /// Updates this device's row in `device_id_tokens`, creating it through the
  /// `insert-deviceIdToken` edge function when it does not exist yet.
  ///
  /// The `deviceIdRefreshTime` pref is not a reliable signal that the row
  /// exists (it may have been evicted by the 10-device limit, created under
  /// another account, or the insert may have failed), and an UPDATE that
  /// matches no rows succeeds silently. So the update returns the affected
  /// rows and falls back to inserting when there are none.
  Future<void> _upsertDeviceRow({
    required String userId,
    required Map<String, dynamic> columns,
    required Map<String, dynamic> functionBody,
  }) async {
    final updated = await supabase
        .from('device_id_tokens')
        .update({
          ...columns,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('device_id', deviceId)
        .eq('user_id', userId)
        .select('device_id');
    if (updated.isEmpty) {
      final token = supabase.auth.currentSession?.accessToken ?? '';
      await supabase.functions.invoke(
        'insert-deviceIdToken',
        headers: {'Authorization': 'Bearer $token'},
        body: jsonEncode({
          'deviceId': deviceId,
          'fcmToken': prefHelper.fcmToken,
          ...functionBody,
        }),
      );
    }
    prefHelper.setDeviceIdUpdateTime(DateTime.now());
  }

  Future<List<RealmPeerDevice>> fetchRealmPeerDevices() async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      return [];
    }
    final rows = await supabase
        .from('device_id_tokens')
        .select('device_id, name, realm_url')
        .eq('user_id', userId)
        .not('realm_url', 'is', null);
    return rows
        .where(
          (row) => row['device_id'] != deviceId && row['realm_url'] != null,
        )
        .map(
          (row) => RealmPeerDevice(
            deviceId: row['device_id'] as String,
            name: (row['name'] as String?) ?? row['device_id'] as String,
            realmUrl: row['realm_url'] as String,
          ),
        )
        .toList();
  }

  Future<void> updateFileTransferUrl(
    String fileTransferUrl, {
    String cloudEncryptionPassword = '',
    String? name,
  }) async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null || fileTransferUrl.trim().isEmpty) {
      return;
    }

    final urlForCloud = cloudEncryptionPassword.trim().isNotEmpty
        ? encryptRealmUrl(fileTransferUrl.trim(), cloudEncryptionPassword)
        : fileTransferUrl.trim();
    if (name != null && name.trim().isNotEmpty) {
      prefHelper.setRealmDeviceName(name.trim());
    }
    final deviceName =
        prefHelper.realmDeviceName ?? await defaultRealmDeviceName();
    await _upsertDeviceRow(
      userId: userId,
      columns: {'name': deviceName, 'file_transfer_url': urlForCloud},
      functionBody: {'name': deviceName, 'fileTransferUrl': urlForCloud},
    );
  }

  Future<void> deleteFileTransferUrl() async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      return;
    }
    await supabase
        .from('device_id_tokens')
        .update({
          'file_transfer_url': null,
          'updated_at': DateTime.now().toIso8601String(),
        })
        .eq('device_id', deviceId)
        .eq('user_id', userId);
  }

  Future<bool> hasPublishedFileTransferUrl() async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      return false;
    }
    final row = await supabase
        .from('device_id_tokens')
        .select('file_transfer_url')
        .eq('device_id', deviceId)
        .eq('user_id', userId)
        .maybeSingle();
    return (row?['file_transfer_url'] as String?)?.isNotEmpty == true;
  }

  Future<List<FileTransferPeerDevice>> fetchFileTransferPeerDevices() async {
    final userId = supabase.auth.currentUser?.id;
    if (userId == null) {
      return [];
    }
    final rows = await supabase
        .from('device_id_tokens')
        .select('device_id, name, file_transfer_url')
        .eq('user_id', userId)
        .not('file_transfer_url', 'is', null);
    return rows
        .where(
          (row) =>
              row['device_id'] != deviceId &&
              (row['file_transfer_url'] as String?)?.isNotEmpty == true,
        )
        .map(
          (row) => FileTransferPeerDevice(
            deviceId: row['device_id'] as String,
            name: (row['name'] as String?) ?? row['device_id'] as String,
            fileTransferUrl: row['file_transfer_url'] as String,
          ),
        )
        .toList();
  }
}
