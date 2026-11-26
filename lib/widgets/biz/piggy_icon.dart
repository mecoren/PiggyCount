import 'package:flutter/material.dart';

/// 应用图标 widget。
///
/// 历史上基于 `assets/piggy.svg`（SVG + currentColor 着色），
/// 现使用统一的透明背景 PNG 主图标，资源与启动页 / 分享海报共用
/// `assets/logo2.png`（与 `assets/icon/icon_master.png` 字节完全相同，
/// 后者仅留作图标生成的设计源、不再打进包内），
/// 不再支持主题色着色（新图标本身为彩色插画）。
class PiggyIcon extends StatelessWidget {
  final double size;

  const PiggyIcon({super.key, this.size = 256});

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      'assets/logo2.png',
      width: size,
      height: size,
      // 原图 1024²（解码 4MB），10 处调用点里多数用不到这个尺寸
      cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
      fit: BoxFit.contain,
    );
  }
}
