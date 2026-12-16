// find_contact error paths, with the Android side mocked.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<String> find({required int status, Map? reply}) {
    m.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (c) async {
        if (c.method == 'checkPermissionStatus') return status;
        throw PlatformException(
          code: 'PermissionHandler.PermissionManager',
          message: 'A request for permissions is already running',
        );
      },
    );
    m.setMockMethodCallHandler(
      const MethodChannel('jarvis/actions'),
      (_) async => reply,
    );
    return phoneTools(Settings())
        .firstWhere((t) => t.name == 'find_contact')
        .run({'name': 'Mom'});
  }

  test('granted: works even while another request is open', () async {
    final r = await find(
      status: 1,
      reply: {
        'ok': true,
        'contacts': [
          {'name': 'Mom', 'number': '123456', 'label': 'Mobile'},
        ],
      },
    );
    expect(r, 'Mom — Mobile: 123456');
  });

  test('not granted + request throws: explains instead of throwing', () async {
    expect(await find(status: 0), contains('could not be requested'));
  });

  test('lookup failure is not reported as "no match"', () async {
    final r = await find(status: 1, reply: {'ok': false, 'message': 'boom'});
    expect(r, 'Contact lookup failed: boom');
  });
}
