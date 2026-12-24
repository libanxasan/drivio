import 'dart:convert';

import 'package:driving_telemetry/driving_telemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

LocationSample _sample(
  int index, {
  bool mocked = false,
  double accuracy = 8,
}) =>
    LocationSample(
      timestampMillis: 1700000000000 + index * 1000,
      latitude: 11.57 + index * 0.0005,
      longitude: 43.14 + index * 0.0005,
      speedMps: 10,
      headingDegrees: 45,
      accuracyMeters: accuracy,
      isMocked: mocked,
    );

void main() {
  group('OsrmClient', () {
    test('splits long traces into overlapping batches, filters mocked fixes, and parses matchings', () async {
      final requestedUrls = <Uri>[];
      final client = OsrmClient(
        configuration: const OsrmConfiguration(
          baseUrl: 'https://osrm.example.test',
          profile: 'driving',
          maximumPointsPerRequest: 3,
        ),
        client: MockClient((request) async {
          requestedUrls.add(request.url);
          return http.Response(
            jsonEncode({
              'code': 'Ok',
              'matchings': [
                {
                  'distance': 125.5,
                  'duration': 12.0,
                  'confidence': 0.91,
                  'geometry': {
                    'type': 'LineString',
                    'coordinates': [
                      [43.14, 11.57],
                      [43.141, 11.571],
                    ],
                  },
                  'legs': [
                    {
                      'steps': [
                        {'name': 'Rue de Venise'},
                        {'name': '  '},
                        {'name': 'Rue de Venise'},
                      ],
                    },
                  ],
                },
              ],
              'tracepoints': [{}, {}, null],
            }),
            200,
          );
        }),
      );
      addTearDown(client.close);

      // 5 valid + 1 mocked -> 5 valid points split into [0,1,2] and [2,3,4] (overlapping index 2).
      final samples = <LocationSample>[
        _sample(0, accuracy: 2), // clamped to radius 5
        _sample(1, mocked: true), // filtered out
        _sample(2, accuracy: 150), // clamped to radius 100
        _sample(3, accuracy: 12),
        _sample(4, accuracy: 10),
        _sample(5, accuracy: 10),
      ];

      final result = await client.matchTrace(samples);
      expect(requestedUrls, hasLength(2));
      expect(requestedUrls.first.path, contains('/match/v1/driving/'));
      expect(requestedUrls.first.queryParameters['radiuses'], '5;100;12');
      expect(requestedUrls.last.queryParameters['radiuses'], '12;10;10');
      expect(result.subMatches, hasLength(2));
      expect(result.totalDistanceMeters, closeTo(251.0, 1e-6));
      expect(result.subMatches.first.roadNames, ['Rue de Venise']);
      expect(result.tracepointCount, 5);
      expect(result.matchedTracepointCount, 4);
    });

    test('rejects fewer than 2 valid samples and surfaces HTTP or OSRM error codes', () async {
      final httpFail = OsrmClient(
        client: MockClient((_) async => http.Response('rate limited', 429)),
      );
      addTearDown(httpFail.close);

      await expectLater(
        httpFail.matchTrace([_sample(0)]),
        throwsArgumentError,
      );
      await expectLater(
        httpFail.matchTrace([_sample(0), _sample(1, mocked: true)]),
        throwsArgumentError,
      );
      await expectLater(
        httpFail.matchTrace([_sample(0), _sample(1)]),
        throwsA(isA<OsrmException>()),
      );

      final codeFail = OsrmClient(
        client: MockClient(
          (_) async => http.Response(jsonEncode({'code': 'NoMatch'}), 200),
        ),
      );
      addTearDown(codeFail.close);

      await expectLater(
        codeFail.matchTrace([_sample(0), _sample(1)]),
        throwsA(
          isA<OsrmException>().having(
            (e) => e.message,
            'message',
            contains('NoMatch'),
          ),
        ),
      );
    });
  });
}
