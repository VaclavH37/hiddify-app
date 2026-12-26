import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fpdart/fpdart.dart';
import 'package:hiddify/features/connection/data/connection_repository.dart';
import 'package:hiddify/features/connection/model/connection_failure.dart';
import 'package:hiddify/features/profile/data/profile_path_resolver.dart';
import 'package:hiddify/features/profile/model/profile_entity.dart';
import 'package:hiddify/features/settings/data/config_option_repository.dart';
import 'package:hiddify/features/settings/model/config_option_failure.dart';
import 'package:hiddify/hiddifycore/rayn_core_service.dart';
import 'package:hiddify/singbox/model/singbox_config_option.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

/// The app's settings are what turn the tunnel on: the core's own defaults have
/// none. A core that rejected them used to be started regardless, and could say
/// "Connected" with no VPN.
void main() {
  late _Core core;
  late ConnectionRepositoryImpl repository;
  final profile = ProfileEntity.local(id: 'p', active: true, name: 'n', lastUpdate: DateTime(2026));

  setUp(() {
    core = _Core();
    final dir = Directory.systemTemp;
    repository = ConnectionRepositoryImpl(
      ref: _Ref(),
      directories: (baseDir: dir, workingDir: dir, tempDir: dir),
      singbox: core,
      configOptionRepository: _Options(),
      profilePathResolver: ProfilePathResolver(dir),
    );
  });

  for (final (name, act) in [
    ('connect', (ConnectionRepositoryImpl r) => r.connect(profile, false)),
    ('reconnect', (ConnectionRepositoryImpl r) => r.reconnect(profile, false)),
  ]) {
    test('$name stops when the core did not take the settings', () async {
      core.applying = left('cannot reach the local core to apply settings');
      final result = await act(repository).run();
      expect(result.isLeft(), isTrue);
      final failure = result.getLeft().toNullable()!;
      expect(failure, isA<UnexpectedConnectionFailure>());
      expect((failure as UnexpectedConnectionFailure).error, contains('apply settings'));
      expect(core.calls, isNot(contains('start')));
      expect(core.calls, isNot(contains('restart')));
    });
  }

  test('the settings are applied before anything else is tried', () async {
    final result = await repository.applyConfigOption(profile).run();
    expect(result.isRight(), isTrue);
    expect(core.calls, ['changeOptions']);
  });
}

class _Core extends Fake implements RaynCoreService {
  final calls = <String>[];
  Either<String, Unit> applying = right(unit);

  @override
  TaskEither<String, Unit> setup() => TaskEither.of(unit);

  @override
  TaskEither<String, Unit> changeOptions(SingboxConfigOption options) => TaskEither(() async {
    calls.add('changeOptions');
    return applying;
  });

  @override
  TaskEither<ConnectionFailure, Unit> start(String sealedPath, String content, String name, bool disableMemoryLimit) {
    calls.add('start');
    return TaskEither.of(unit);
  }

  @override
  TaskEither<String, Unit> restart(String content, String name, bool disableMemoryLimit) {
    calls.add('restart');
    return TaskEither.of(unit);
  }
}

class _Options extends Fake implements ConfigOptionRepository {
  @override
  Either<ConfigOptionFailure, SingboxConfigOption> fullOptionsOverrided(String? profileOverride) => right(_Option());
}

class _Option extends Fake implements SingboxConfigOption {}

class _Ref extends Fake implements Ref {}
