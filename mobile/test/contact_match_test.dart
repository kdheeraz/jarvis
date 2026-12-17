// Calling the right person: matching, and never dialling invented numbers.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jarvis_mobile/contact_match.dart';
import 'package:jarvis_mobile/phone_tools.dart';
import 'package:jarvis_mobile/settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final m = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var book = <Map>[];
  final dialled = <String>[];

  Map c(String name, String number, {String? id, String label = 'Mobile'}) => {
    'id': id ?? name,
    'name': name,
    'number': number,
    'label': label,
  };

  setUp(() {
    dialled.clear();
    Pending.action.value = null;
    NumberSource.said = '';
    NumberSource.found = '';
    m.setMockMethodCallHandler(
      const MethodChannel('flutter.baseflow.com/permissions/methods'),
      (_) async => 1,
    );
    m.setMockMethodCallHandler(const MethodChannel('jarvis/actions'), (
      x,
    ) async {
      if (x.method == 'contacts') return {'ok': true, 'contacts': book};
      dialled.add('${(x.arguments as Map)['number']}');
      return {'ok': true, 'message': ''};
    });
    book = [
      c('Vikram Rao', '9000000001'),
      c('Dhiraj Kumar', '9000000002'),
      c('Rahul Sharma', '9000000003'),
      c('Rahul Verma', '9000000004'),
      c('Mummy', '9000000005'),
      c('Dr. Shreya (Clinic)', '+91 90000 00006'),
    ];
  });

  /// Confirmations off, so anything dialled here was dialled unasked.
  Future<String> call(String who) =>
      phoneTools(Settings()..confirmActions = false)
          .firstWhere((t) => t.name == 'call_contact')
          .run({'who': who});

  test('part of a word is not a match: "Ram" never calls Vikram', () async {
    expect(await call('Ram'), contains('No contact'));
    expect(dialled, isEmpty);
  });

  test('other spellings are found, but asked about first', () async {
    for (final (said, want) in [
      ('Dheeraj', 'Dhiraj Kumar'),
      ('Dheeraj Kumar', 'Dhiraj Kumar'),
      ('Shreeya', 'Dr. Shreya (Clinic)'),
      ('mom', 'Mummy'),
      ('Vik', 'Vikram Rao'),
      ('Vikrem', 'Vikram Rao'),
    ]) {
      Pending.action.value = null;
      expect(await call(said), contains('CONFIRMATION'), reason: said);
      expect(Pending.action.value!.summary, contains(want), reason: said);
    }
    expect(dialled, isEmpty);
  });

  test('first name or any case is a clear match', () async {
    await call('vikram');
    await call('shreya');
    expect(dialled, ['9000000001', '+91 90000 00006']);
  });

  test('several people: asks, never picks', () async {
    final r = await call('Rahul');
    expect(r, allOf(contains('Rahul Sharma'), contains('Rahul Verma')));
    expect(dialled, isEmpty);
    await call('Rahul Verma');
    expect(dialled, ['9000000004']);
  });

  test('two people saved under the same name: asks', () async {
    book = [c('Amit', '9111111111', id: '1'), c('Amit', '9222222222', id: '2')];
    expect(await call('Amit'), contains('Ask the user which one'));
    // The same person on phone and SIM is fine.
    book = [
      c('Amit', '9111111111', id: '1'),
      c('Amit', '+919111111111', id: '2'),
    ];
    await call('Amit');
    expect(dialled, ['9111111111']);
  });

  test('a number the model made up is never dialled', () async {
    NumberSource.said = 'call Dheeraj';
    expect(await call('9876543210'), contains('not in the contacts'));
    expect(Pending.action.value, isNull);
    expect(dialled, isEmpty);
  });

  test(
    'a contact\'s number chosen by the model is confirmed by name',
    () async {
      NumberSource.said = 'call Rahul';
      expect(await call('+91 9000000003'), contains('Rahul Sharma'));
      expect(dialled, isEmpty);
    },
  );

  test('a number the user said is dialled', () async {
    NumberSource.said = 'call 98765 43210';
    await call('9876543210');
    expect(dialled, ['9876543210']);
  });

  test('unrelated names do not match', () {
    for (final (a, b) in [
      ('Ram', 'Vikram'),
      ('Ali', 'Alisha'),
      ('Sara', 'Suresh'),
      ('Amit', 'Sumit'),
      ('Anil', 'Sunil'),
      ('Mom', 'Mohan'),
      ('Rohit', 'Mohit'),
    ]) {
      expect(nameScore(a, b), lessThan(sureScore), reason: '$a/$b');
      if (a != 'Ali') expect(nameScore(a, b), 0, reason: '$a/$b');
    }
  });
}
