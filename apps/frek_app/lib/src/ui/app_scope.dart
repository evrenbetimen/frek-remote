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

/// Hands the keyboard between the stage and the panel chrome.
///
/// The stage owns the keyboard by default, which is what makes typing go to the
/// remote. Moving it to the panels is an explicit act, so it goes through this
/// one object instead of each panel reaching into another's focus nodes.
class StageKeyboard {
  /// Registered by the stage; moves focus where typing becomes text for the
  /// remote again.
  void Function()? focusStage;

  /// Registered by the transfer panel; moves focus into its controls.
  void Function()? focusPanel;

  bool get hasStage => focusStage != null;

  bool get hasPanel => focusPanel != null;

  void toStage() => focusStage?.call();

  void toPanel() => focusPanel?.call();
}

class StageKeyboardScope extends InheritedWidget {
  const StageKeyboardScope({required this.keyboard, required super.child, super.key});

  final StageKeyboard keyboard;

  static StageKeyboard? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<StageKeyboardScope>()?.keyboard;

  @override
  bool updateShouldNotify(StageKeyboardScope oldWidget) => keyboard != oldWidget.keyboard;
}
