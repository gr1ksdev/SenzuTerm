import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../../data/models/machine_profile.dart' show localMachineId;
import '../../data/services/local_runtime_service.dart';

/// Looks up the [LocalRuntimeService] for [machineId], supporting both the
/// multi-distro [LocalRuntimes] provider used in production and single-runtime
/// `LocalRuntimeService?` overrides in widget tests.
LocalRuntimeService? localRuntimeOf(BuildContext context, String machineId, {bool watch = false}) {
  final runtimes = watch ? context.watch<LocalRuntimes?>() : context.read<LocalRuntimes?>();
  if (runtimes != null) return runtimes.forMachine(machineId);
  if (machineId == localMachineId) {
    return watch ? context.watch<LocalRuntimeService?>() : context.read<LocalRuntimeService?>();
  }
  return null;
}

/// Returns all active on-device [LocalRuntimeService] instances in display order.
List<LocalRuntimeService> localRuntimesOf(BuildContext context, {bool watch = false}) {
  final runtimes = watch ? context.watch<LocalRuntimes?>() : context.read<LocalRuntimes?>();
  if (runtimes != null) return runtimes.all;
  final single = watch ? context.watch<LocalRuntimeService?>() : context.read<LocalRuntimeService?>();
  return single == null ? const [] : [single];
}
