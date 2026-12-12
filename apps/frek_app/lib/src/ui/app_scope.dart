/// Makes [AppModel] available to the widget tree without a state-management
/// package: one `ChangeNotifier`, inherited.
library;

import 'package:flutter/widgets.dart';

import '../state/app_model.dart';

class AppScope extends InheritedNotifier<AppModel> {
  const AppScope({required AppModel model, required super.child, super.key})
    : super(notifier: model);

  static AppModel of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<AppScope>();
    assert(scope != null, 'AppScope is missing above this widget');
    return scope!.notifier!;
  }
}
