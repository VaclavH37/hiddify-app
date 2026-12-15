/// The tag prefix of a direct node: an exit with its own server that egresses
/// there instead of routing through the tier's hub.
///
/// The middleware emits at most one, always last, with the same tag and server
/// in the primary and standby configs (MW-REFERRAL-CODE-CLIENT-HANDOVER.md
/// §5.1). Everything that judges the hub must leave it out: it answers when the
/// hub is dead, and it fails when the hub is fine.
///
/// The core keeps the same literal (hiddify-core/v2/config/direct_node.go,
/// `DirectNodeTagPrefix`), where it keeps the node out of "Fastest server". A
/// design test on each side pins it.
const directNodeTagPrefix = 'EXIT-[SPECIAL]';

/// Whether an outbound tag names a direct node.
bool isDirectNodeTag(String tag) => tag.startsWith(directNodeTagPrefix);
