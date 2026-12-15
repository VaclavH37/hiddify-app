import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/profile/model/hub_reachability.dart';
import 'package:hiddify/features/profile/model/url_test_snapshot.dart';
import 'package:hiddify/hiddifycore/generated/google/protobuf/timestamp.pb.dart';
import 'package:hiddify/hiddifycore/generated/v2/hcore/hcore.pb.dart';

/// The fast path reads what is in use from the selector's chosen entry, and
/// judges the hub by every location in the full list.
void main() {
  final at = DateTime.utc(2026, 10, 18, 1, 47, 40);

  OutboundInfo info(String tag, int delay, {bool group = false}) =>
      OutboundInfo(tag: tag, urlTestDelay: delay, isGroup: group, urlTestTime: Timestamp.fromDateTime(at));

  // The selector as the core reports it in the full stream: the url-test group
  // it has chosen (carrying its chosen location's result) and every location.
  final selector = OutboundGroup(
    tag: 'select',
    selected: 'lowest',
    items: [
      info('lowest', 65535, group: true),
      info('EXIT-Los Angeles', 65535),
      info('EXIT-Tokyo', 180),
      info('direct §hide§', 20),
    ],
  );

  test('what is in use is the chosen entry, with its own result', () {
    final snapshot = urlTestSnapshotOf([selector]);
    expect(snapshot.selected, [(delay: 65535, testedAt: at)]);
  });

  test('every location once, without the groups or hidden outbounds', () {
    final snapshot = urlTestSnapshotOf([selector]);
    expect(snapshot.all, [(delay: 65535, testedAt: at), (delay: 180, testedAt: at)]);
  });

  test('a location listed by several groups counts once', () {
    final lowest = OutboundGroup(
      tag: 'lowest',
      selected: 'EXIT-Los Angeles',
      items: [info('EXIT-Los Angeles', 65535), info('EXIT-Tokyo', 180)],
    );
    final snapshot = urlTestSnapshotOf([selector, lowest]);
    expect(snapshot.all, hasLength(2));
    expect(snapshot.selected, hasLength(2));
  });

  test('an untested location reads as untested', () {
    final snapshot = urlTestSnapshotOf([
      OutboundGroup(
        tag: 'select',
        selected: 'EXIT-Tokyo',
        items: [OutboundInfo(tag: 'EXIT-Tokyo')],
      ),
    ]);
    expect(snapshot.all, [(delay: 0, testedAt: null)]);
  });

  test('no session: nothing in use and no locations', () {
    final snapshot = urlTestSnapshotOf(const []);
    expect(snapshot.selected, isEmpty);
    expect(snapshot.all, isEmpty);
  });

  group('a direct node', () {
    // The middleware's `EXIT-[SPECIAL] …` exit dials its own server, not the hub.
    const special = 'EXIT-[SPECIAL] Tokyo, JP🇯🇵';

    OutboundGroup selectorChoosing(String chosen) => OutboundGroup(
      tag: 'select',
      selected: chosen,
      items: [
        info('lowest', 65535, group: true),
        info('EXIT-Los Angeles', 65535),
        info('EXIT-Tokyo', 65535),
        info(special, 120),
      ],
    );
    final lowest = OutboundGroup(
      tag: 'lowest',
      selected: 'EXIT-Los Angeles',
      items: [info('EXIT-Los Angeles', 65535), info('EXIT-Tokyo', 65535)],
    );

    test('is never among the locations that judge the hub', () {
      // A dead hub with a healthy direct node: only the hub's exits decide, and
      // they all timed out.
      final snapshot = urlTestSnapshotOf([selectorChoosing('lowest'), lowest]);
      expect(snapshot.all, [(delay: 65535, testedAt: at), (delay: 65535, testedAt: at)]);
    });

    test('is what is in use when the user chose it', () {
      final snapshot = urlTestSnapshotOf([selectorChoosing(special), lowest]);
      expect(snapshot.selected, contains((delay: 120, testedAt: at)));
    });

    test('a dead hub behind a healthy direct node is still a dead hub', () {
      // End to end through the watch: the re-test's fresh results from the hub's
      // exits all time out, and the direct node answering does not save it.
      List<OutboundGroup> groupsAt(DateTime when, {required int specialDelay}) {
        OutboundInfo item(String tag, int delay, {bool group = false}) =>
            OutboundInfo(tag: tag, urlTestDelay: delay, isGroup: group, urlTestTime: Timestamp.fromDateTime(when));
        return [
          OutboundGroup(
            tag: 'select',
            selected: 'lowest',
            items: [
              item('lowest', 65535, group: true),
              item('EXIT-Los Angeles', 65535),
              item('EXIT-Tokyo', 65535),
              item(special, specialDelay),
            ],
          ),
          OutboundGroup(
            tag: 'lowest',
            selected: 'EXIT-Los Angeles',
            items: [item('EXIT-Los Angeles', 65535), item('EXIT-Tokyo', 65535)],
          ),
        ];
      }

      final watch = UrlTestWatch();
      expect(watch.observe(urlTestSnapshotOf(groupsAt(at, specialDelay: 120)), at), UrlTestWatchStep.armWindow);
      final retestAt = at.add(hubUrlTestWindow);
      expect(watch.windowElapsed(retestAt), UrlTestWatchStep.retest);
      final fresh = retestAt.add(const Duration(seconds: 3));
      expect(watch.observe(urlTestSnapshotOf(groupsAt(fresh, specialDelay: 120)), fresh), UrlTestWatchStep.confirm);
    });

    test('usesDirectNode follows the choice', () {
      expect(usesDirectNode([selectorChoosing(special), lowest]), isTrue);
      expect(usesDirectNode([selectorChoosing('lowest'), lowest]), isFalse);
      expect(usesDirectNode([selectorChoosing('EXIT-Tokyo'), lowest]), isFalse);
      expect(usesDirectNode(const []), isFalse);
    });
  });
}
