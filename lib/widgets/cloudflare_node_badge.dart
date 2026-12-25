import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:vx/utils/cloudflare_node_optimizer.dart';

/// 节点名后的 Cloudflare 标识：CF 节点显示官方橙色云图标，普通节点显示带斜杠的云图标。
class CloudflareNodeBadge extends StatelessWidget {
  const CloudflareNodeBadge({super.key, required this.tag, this.size = 16});

  final VxNodeTag tag;
  final double size;

  @override
  Widget build(BuildContext context) {
    final isCloudflare = tag == VxNodeTag.cloudflare;
    return Padding(
      padding: const EdgeInsets.only(left: 4),
      child: SvgPicture.asset(
        isCloudflare
            ? 'assets/icons/cloudflare.svg'
            : 'assets/icons/cloudflare_off.svg',
        width: size,
        height: size,
        fit: BoxFit.contain,
        semanticsLabel: isCloudflare ? 'Cloudflare' : 'Not Cloudflare',
      ),
    );
  }
}
