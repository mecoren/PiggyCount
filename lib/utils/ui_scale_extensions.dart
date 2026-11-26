import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../providers/font_scale_provider.dart';
import '../services/ui/ui_scale_service.dart';

/// 为double类型添加UI缩放扩展
extension UIScaleDouble on double {
  /// 根据当前上下文和用户设置缩放数值
  double scaled(BuildContext context, WidgetRef ref) {
    final userScale = ref.watch(effectiveFontScaleProvider);
    return UIScaleService.scale(context, this, userScale);
  }
}

/// 为int类型添加UI缩放扩展
extension UIScaleInt on int {
  /// 根据当前上下文和用户设置缩放数值
  double scaled(BuildContext context, WidgetRef ref) {
    final userScale = ref.watch(effectiveFontScaleProvider);
    return UIScaleService.scale(context, toDouble(), userScale);
  }
}

/// 为EdgeInsets添加UI缩放扩展
extension UIScaleEdgeInsets on EdgeInsets {
  /// 根据当前上下文和用户设置缩放边距
  EdgeInsets scaled(BuildContext context, WidgetRef ref) {
    final userScale = ref.watch(effectiveFontScaleProvider);
    return UIScaleService.scaleEdgeInsets(context, this, userScale);
  }
}

/// 为BorderRadius添加UI缩放扩展
extension UIScaleBorderRadius on BorderRadius {
  /// 根据当前上下文和用户设置缩放圆角
  BorderRadius scaled(BuildContext context, WidgetRef ref) {
    final userScale = ref.watch(effectiveFontScaleProvider);
    return UIScaleService.scaleBorderRadius(context, this, userScale);
  }
}
