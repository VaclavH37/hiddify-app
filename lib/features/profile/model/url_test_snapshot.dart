import 'package:hiddify/features/profile/model/direct_node.dart';
import 'package:hiddify/features/profile/model/hub_reachability.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';

/// The fast path's two views of the core's outbound groups: what is in use,
/// and every location.
///
/// Read from the full outbounds stream, where a group lists all its members
/// (the main stream lists only each group's chosen one, which is how a single
/// failing location came to read as a dead hub, 2026-10-18).
///
/// - selected: each group's chosen entry, by the group's own `selected` tag. The
///   per-item `isSelected` flag is not used: the core builds one record per
///   outbound and shares it between groups, so a later group overwrites what an
///   earlier one set. A chosen entry that is itself a group (the selector's
///   "lowest") carries its own chosen location's result.
/// - all: every location once, by tag. Groups are left out, since they only
///   repeat a member's result, and so are hidden internal outbounds. So is a
///   direct node: it has its own server, so its answer says nothing about the
///   hub, and a healthy one used to make a dead hub read as alive. It stays in
///   [selected] when it is in use, where its answer is the user's traffic.
UrlTestSnapshot urlTestSnapshotOf(List<OutboundGroup> groups) {
  ExitObservation observed(OutboundInfo item) =>
      (delay: item.urlTestDelay, testedAt: item.hasUrlTestTime() ? item.urlTestTime.toDateTime() : null);

  final selected = <ExitObservation>[];
  final locations = <String, ExitObservation>{};
  for (final group in groups) {
    for (final item in group.items) {
      if (item.tag.contains('§hide§')) continue;
      if (item.tag == group.selected) selected.add(observed(item));
      if (!item.isGroup && !isDirectNodeTag(item.tag)) locations[item.tag] = observed(item);
    }
  }
  return (selected: selected, all: locations.values.toList());
}

/// Whether the location in use is a direct node: some group has one as its
/// chosen entry.
///
/// "Fastest server" never chooses one (the core keeps them out of it), so in
/// practice this is the user having picked it. The hub checks that probe
/// through the location in use then measure the direct node's server, not the
/// hub, so they stand down while it is true.
bool usesDirectNode(List<OutboundGroup> groups) => groups.any((group) => isDirectNodeTag(group.selected));
