import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:provider/provider.dart';

import '../models/manual_ad_model.dart';
import '../providers/app_manager_provider.dart';

class AdBannerCard extends StatefulWidget {
  final VoidCallback? onClose;
  final ManualAdModel? ad;
  final EdgeInsetsGeometry? padding;
  final Color? backgroundColor;
  final bool safeAreaBottom;

  const AdBannerCard({
    super.key,
    this.onClose,
    this.ad,
    this.padding,
    this.backgroundColor,
    this.safeAreaBottom = false,
  });

  @override
  State<AdBannerCard> createState() => _AdBannerCardState();
}

class _AdBannerCardState extends State<AdBannerCard> {
  int? _trackedImpressionAdId;

  void _trackImpression(ManualAdModel? ad, AppManagerProvider manager) {
    if (ad == null || ad.id <= 0 || _trackedImpressionAdId == ad.id) return;
    _trackedImpressionAdId = ad.id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      manager.trackManualAd(
        ad: ad,
        eventType: 'impression',
        metadata: <String, dynamic>{'surface': 'ad_banner_card'},
      );
    });
  }

  void _handleAdClick(ManualAdModel? ad, String url, AppManagerProvider manager) async {
    if (ad != null && ad.id > 0) {
      await manager.trackManualAd(
        ad: ad,
        eventType: 'click',
        metadata: <String, dynamic>{'surface': 'ad_banner_card'},
      );
    }
    final uri = Uri.tryParse(url.trim());
    if (uri != null) {
      try {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      } catch (_) {}
    }
  }

  Widget _wrapOuter(Widget child) {
    Widget result = child;
    if (widget.padding != null) {
      result = Padding(padding: widget.padding!, child: result);
    }
    if (widget.backgroundColor != null) {
      result = Container(color: widget.backgroundColor, child: result);
    }
    if (widget.safeAreaBottom) {
      result = SafeArea(top: false, child: result);
    }
    return result;
  }

  bool _hasRenderableTextAd(ManualAdModel ad) {
    final hasText = ad.title.trim().isNotEmpty ||
        (ad.subtitle != null && ad.subtitle!.trim().isNotEmpty);
    return hasText && ad.targetUrl.trim().isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    final manager = context.watch<AppManagerProvider>();
    final activeAd = widget.ad ?? manager.activeAd;

    if (activeAd == null) {
      return const SizedBox.shrink();
    }

    if (activeAd.isImageAd && activeAd.imageUrl.isNotEmpty) {
      _trackImpression(activeAd, manager);
      return _wrapOuter(_buildImageAd(context, activeAd, manager));
    }

    if (_hasRenderableTextAd(activeAd)) {
      _trackImpression(activeAd, manager);
      return _wrapOuter(_buildTextAd(context, activeAd, manager));
    }

    return const SizedBox.shrink();
  }

  Widget _buildImageAd(
    BuildContext context,
    ManualAdModel ad,
    AppManagerProvider manager,
  ) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE5E7EB)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.04),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(15),
        child: Stack(
          children: [
            InkWell(
              onTap: () => _handleAdClick(ad, ad.targetUrl, manager),
              child: Image.network(
                ad.imageUrl,
                height: 80,
                width: double.infinity,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => _hasRenderableTextAd(ad)
                    ? _buildTextAd(context, ad, manager)
                    : const SizedBox.shrink(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildTextAd(
    BuildContext context,
    ManualAdModel ad,
    AppManagerProvider manager,
  ) {
    final String title = ad.title.trim();
    final String subtitle = ad.subtitle?.trim() ?? '';
    final String targetUrl = ad.targetUrl.trim();
    final String actionText =
        ad.buttonText.trim().isNotEmpty ? ad.buttonText.trim() : 'عرض التفاصيل';

    if ((title.isEmpty && subtitle.isEmpty) || targetUrl.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE5E7EB)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.02),
            blurRadius: 8,
            offset: const Offset(0, 3),
          ),
        ],
      ),
      child: Row(
        textDirection: TextDirection.rtl,
        children: [
          // Content (Right in RTL)
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  textDirection: TextDirection.rtl,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF3F4F6),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: const Text(
                        'إعلان',
                        style: TextStyle(
                          fontFamily: 'Tajawal',
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF6B7280),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontFamily: 'Tajawal',
                          fontWeight: FontWeight.w800,
                          fontSize: 13,
                          color: Color(0xFF111827),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontFamily: 'Tajawal',
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: Color(0xFF6B7280),
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(width: 10),

          // Actions (Left in RTL): Button then Close icon
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              InkWell(
                onTap: () => _handleAdClick(ad, targetUrl, manager),
                borderRadius: BorderRadius.circular(8),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFC1121F),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    actionText,
                    style: const TextStyle(
                      fontFamily: 'Tajawal',
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: Colors.white,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
