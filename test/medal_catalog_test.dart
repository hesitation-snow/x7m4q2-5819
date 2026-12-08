import 'package:flutter_test/flutter_test.dart';
import 'package:yomiru/api/medal_catalog.dart';
import 'package:yomiru/api/models.dart';

Map<String, dynamic> page(int cur, List<int> ids,
        {int total = 5, int size = 2, bool grouped = false}) =>
    {
      'page_info': {'cur': cur, 'count': total, 'size': size},
      'task_medals': [
        {'task_id': 10, 'name': '任务'}
      ],
      'exchange_medals': grouped
          ? [
              {
                'title': '兑换',
                'items': [
                  for (final id in ids) {'goods_id': id, 'name': '测试勋章 $id'}
                ]
              }
            ]
          : [
              for (final id in ids) {'goods_id': id, 'name': '测试勋章 $id'}
            ],
    };

void main() {
  test('zero-based count metadata does not request an extra empty page',
      () async {
    final calls = <int>[];
    final result = await loadAllMedalPages((number) async {
      calls.add(number);
      if (number > 1) throw StateError('Unexpected extra page');
      return page(number, number == 0 ? [1, 2] : [3], total: 3);
    });
    expect(calls, [0, 1]);
    expect((result['exchange_medals'] as List).length, 3);
  });

  test('normalizes first cursor and keeps test medals on every page', () async {
    final calls = <int>[];
    final result = await loadAllMedalPages((number) async {
      calls.add(number);
      return switch (number) {
        0 => page(1, [1, 2]),
        2 => page(2, [3, 4]),
        3 => page(3, [5]),
        _ => throw StateError('Unexpected page'),
      };
    });
    expect(calls, [0, 2, 3]);
    expect((result['exchange_medals'] as List).length, 5);
    expect((result['exchange_medals'] as List).last['name'], '测试勋章 5');
    expect((result['task_medals'] as List).length, 1);
  });

  test('merges grouped lists and duplicate entries', () async {
    final result = await loadAllMedalPages((number) async => number == 0
        ? page(1, [1, 2], total: 4, grouped: true)
        : page(2, [2, 3, 4], total: 4, grouped: true));
    final groups = result['exchange_medals'] as List;
    expect(groups.length, 1);
    expect((groups.single['items'] as List).length, 4);
  });

  test('does not filter an unpaginated response', () async {
    final result = await loadAllMedalPages((_) async => {
          'goods': [
            {'name': '测试'}
          ]
        });
    expect((result['goods'] as List).single['name'], '测试');
  });

  test('propagates page failures instead of returning partial success',
      () async {
    await expectLater(loadAllMedalPages((number) async {
      if (number == 0) return page(1, [1, 2]);
      throw StateError('offline');
    }), throwsStateError);
  });

  test('rejects repeated pages rather than looping', () async {
    var calls = 0;
    await expectLater(loadAllMedalPages((_) async {
      calls++;
      return page(1, [1, 2]);
    }), throwsStateError);
    expect(calls, 2);
  });

  test('supports explicit final page with zero-based cursor', () async {
    final calls = <int>[];
    final result = await loadAllMedalPages((number) async {
      calls.add(number);
      return {
        ...page(number, [number + 1]),
        'page_info': {'cur': number, 'has_next': number == 0 ? 1 : 0}
      };
    });
    expect(calls, [0, 1]);
    expect((result['exchange_medals'] as List).length, 2);
  });

  test('rejects subsequent page with different cursor but no new items',
      () async {
    await expectLater(
      loadAllMedalPages((number) async => switch (number) {
            0 => page(1, [1, 2], total: 4),
            _ => page(2, [1, 2], total: 4),
          }),
      throwsStateError,
    );
  });

  test('extractTaskMedalMatcherOrNull ignores empty responses and avoids task_id collisions',
      () {
    expect(extractTaskMedalMatcherOrNull(<String, dynamic>{}), isNull);
    expect(
      extractTaskMedalMatcherOrNull({
        'exchange_medals': [
          {'goods_id': 9, 'name': '兑换徽章'}
        ],
      }),
      isNull,
    );

    final matcher = extractTaskMedalMatcherOrNull({
      'task_medals': [
        {
          'title': '签到阶段',
          'items': [
            {
              'task_id': 99,
              'medal_id': 12,
              'name': '每日任务勋章',
              'image': '/medals/task_12.png?v=1',
            },
          ],
        },
        {
          'task_id': 5,
          'name': '纯名称任务勋章',
          'icon': 'https://API.lightnovel.fun/medals/task_name.png#frag',
        },
      ],
    });
    expect(matcher, isNotNull);
    expect(
        matcher!.matches(LKMedal(medalId: 12, name: '任意名称')), isTrue);
    expect(
        matcher.matches(LKMedal(medalId: 1, name: ' 纯名称任务勋章 ')), isTrue);
    expect(
      matcher.matches(LKMedal(
          medalId: 1, image: 'https://api.lightnovel.fun/medals/task_12.png')),
      isTrue,
    );
    expect(matcher.matches(LKMedal(medalId: 99, name: '普通兑换勋章')), isFalse);
    expect(matcher.matches(LKMedal(medalId: 5, name: '同编号兑换勋章')), isFalse);
    expect(
      matcher.matches(LKMedal.fromJson({
        'medal_id': 77,
        'name': '自带标记',
        'category': 'task',
      })),
      isTrue,
    );
  });

  test('selectMyTabDisplayMedals keeps all non-task medals and puts equipped first',
      () {
    final taskMatcher = extractTaskMedalMatcher({
      'task_medals': [
        {'medal_id': 1, 'name': '任务一'},
        {'medal_id': 2, 'name': '任务二'},
      ],
    });
    final medals = [
      LKMedal(medalId: 1, name: '任务一', equipped: true),
      LKMedal(medalId: 10, name: '未佩戴1', equipped: false),
      LKMedal(medalId: 11, name: '已佩戴1', equipped: true),
      LKMedal(medalId: 2, name: '任务二', equipped: false),
      LKMedal(medalId: 12, name: '未佩戴2', equipped: false),
      LKMedal(medalId: 13, name: '已佩戴2', equipped: true),
      LKMedal(medalId: 14, name: '未佩戴3', equipped: false),
      LKMedal(medalId: 15, name: '已佩戴3', equipped: true),
      LKMedal(medalId: 16, name: '未佩戴4', equipped: false),
    ];

    final result = selectMyTabDisplayMedals(medals, taskMatcher);
    expect(result.map((m) => m.name).toList(), [
      '已佩戴1',
      '已佩戴2',
      '已佩戴3',
      '未佩戴1',
      '未佩戴2',
      '未佩戴3',
      '未佩戴4',
    ]);
  });

  test('normalizeMedalImageUrl, null filtering, double IDs, merge and kind check', () {
    expect(
      normalizeMedalImageUrl('//cdn.example.com/medal.png'),
      'https://cdn.example.com/medal.png',
    );
    expect(
      normalizeMedalImageUrl('/medals/a.png'),
      'https://api.lightnovel.fun/medals/a.png',
    );

    final restored = TaskMedalMatcher.fromJson({
      'medal_ids': [12.0, '15'],
      'names': [null, ' 任务徽章 '],
      'images': [null, '//cdn.example.com/task.png'],
    });
    expect(restored.medalIds, {12, 15});
    expect(restored.names, {'任务徽章'});
    expect(restored.images, {'https://cdn.example.com/task.png'});

    final merged = restored.merge(const TaskMedalMatcher(medalIds: {99}));
    expect(merged.medalIds, {12, 15, 99});

    final extracted = extractTaskMedalMatcherOrNull({
      'task': <dynamic>[],
      'task_medal_groups': [
        {
          'medal_id': 77.0,
          'image': '//cdn.example.com/parent.png',
          'stages': [
            {'medal_id': 78.0, 'name': '阶段子勋章'},
          ],
        },
      ],
    });
    expect(extracted, isNotNull);
    expect(extracted!.medalIds, containsAll([77, 78]));

    final medal = LKMedal.fromJson({
      'medal_id': 88,
      'category': 'normal',
      'source': 'task',
    });
    expect(medal.isTask, isTrue);
  });
}
