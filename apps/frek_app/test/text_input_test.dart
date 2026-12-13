/// The text path: which key takes which route, and which slice of an editing
/// value is new. Both are pure, so the behaviour a Turkish layout or a CJK
/// input method depends on is tested without a window or an input method.
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:frek_app/src/agent/input.dart';
import 'package:frek_app/src/agent/text_input.dart';

TextEditingValue _value(String text, {TextRange composing = TextRange.empty}) =>
    TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
      composing: composing,
    );

void main() {
  group('TextCommitter', () {
    test('forwards only what is new', () {
      final committer = TextCommitter();
      expect(committer.next(_value('ç')), 'ç');
      expect(committer.next(_value('çğ')), 'ğ');
      expect(committer.next(_value('çğıöşü')), 'ıöşü');
      expect(committer.next(_value('çğıöşü')), isNull);
    });

    test('says nothing while a composition is open', () {
      final committer = TextCommitter();
      // Option+u on a Turkish layout: the ¨ preview is not text to send.
      expect(
        committer.next(_value('¨', composing: const TextRange(start: 0, end: 1))),
        isNull,
      );
      // Committed as û.
      expect(committer.next(_value('û')), 'û');
    });

    test('a CJK conversion is sent once, after it is committed', () {
      final committer = TextCommitter();
      expect(
        committer.next(_value('k', composing: const TextRange(start: 0, end: 1))),
        isNull,
      );
      expect(
        committer.next(_value('か', composing: const TextRange(start: 0, end: 1))),
        isNull,
      );
      expect(committer.next(_value('家')), '家');
    });

    test('a shrink resyncs instead of inventing deletions', () {
      final committer = TextCommitter();
      expect(committer.next(_value('abc')), 'abc');
      // Backspace: the raw key did the deleting, so nothing is sent here.
      expect(committer.next(_value('ab')), isNull);
      expect(committer.next(_value('abd')), 'd');
    });

    test('a reset starts over', () {
      final committer = TextCommitter();
      expect(committer.next(_value('ç')), 'ç');
      committer.reset();
      expect(committer.forwarded, isEmpty);
      expect(committer.next(_value('ç')), 'ç');
    });
  });

  group('text envelope', () {
    test('is the core input shape, and empty text is not sent', () {
      expect(textEvent('çğıöşü'), {
        'text': {'text': 'çğıöşü'},
      });
      expect(textEvent(''), isNull);
    });
  });
}
